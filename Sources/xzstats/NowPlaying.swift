import AppKit
import ApplicationServices
import IOKit.hidsystem

struct TrackInfo: Equatable {
    enum Source: Equatable {
        case mediaControl
        case spotify
        case appleMusic
        case foobar2000
    }

    var title: String
    var subtitle: String // artist or app name
    var appName: String
    var isPlaying: Bool
    var artwork: NSImage?
    var tintColor: NSColor?
    var source: Source

    static func == (lhs: TrackInfo, rhs: TrackInfo) -> Bool {
        lhs.title == rhs.title
            && lhs.subtitle == rhs.subtitle
            && lhs.appName == rhs.appName
            && lhs.isPlaying == rhs.isPlaying
            && lhs.source == rhs.source
            && (lhs.artwork == nil) == (rhs.artwork == nil)
    }
}

/// Tracks currently playing media with minimal wakeups.
/// Uses `media-control` CLI stream when installed (universal, incl. foobar2000 artwork),
/// plus built-in DistributedNotificationCenter (Spotify, Apple Music) and foobar2000 file/AX fallback.
final class NowPlaying {
    private static let foobarBundle = "com.foobar2000.mac"
    private static let spotifyBundle = "com.spotify.client"
    private static let musicBundle = "com.apple.Music"
    private static let foobarCachePath = (NSHomeDirectory() as NSString)
        .appendingPathComponent("Library/Caches/foobar2000_nowplaying.txt")

    private let onChange: (TrackInfo?) -> Void
    private let bgQueue = DispatchQueue(label: "xzstats.nowplaying", qos: .utility)

    private var active = false
    private var mediaControlPath: String?
    private var streamProc: Process?
    private var streamState: [String: Any] = [:]
    private var lastArtworkB64: String?
    private var lastArtworkImage: NSImage?
    private var lastArtworkTint: NSColor?
    private var lastSpotifyArtworkURL: String?

    private(set) var current: TrackInfo?

    init(onChange: @escaping (TrackInfo?) -> Void) {
        self.onChange = onChange
    }

    func start() {
        guard !active else { return }
        active = true

        mediaControlPath = ["/opt/homebrew/bin/media-control", "/usr/local/bin/media-control"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }

        if let path = mediaControlPath {
            startMediaControlStream(path)
            return
        }

        let dn = DistributedNotificationCenter.default()
        dn.addObserver(self, selector: #selector(spotifyChanged(_:)),
                       name: .init("com.spotify.client.PlaybackStateChanged"), object: nil)
        dn.addObserver(self, selector: #selector(musicChanged(_:)),
                       name: .init("com.apple.Music.playerInfo"), object: nil)

        queryRunningPlayers()
        pollFallback()
    }

    func stop() {
        guard active else { return }
        active = false
        DistributedNotificationCenter.default().removeObserver(self)
        if let p = streamProc, p.isRunning { p.terminate() }
        streamProc = nil
        streamState.removeAll()
    }

    /// Called on the existing status timer only when `media-control` is not installed,
    /// to pick up foobar2000 track changes without adding a separate timer.
    func pollFallbackIfNeeded() {
        guard active, mediaControlPath == nil else { return }
        pollFallback()
    }

    // MARK: - Transport controls

    func togglePlayPause() {
        if let path = mediaControlPath {
            runCLI(path, args: ["toggle-play-pause"])
            return
        }
        switch current?.source {
        case .spotify: runAppleScript("tell application \"Spotify\" to playpause")
        case .appleMusic: runAppleScript("tell application \"Music\" to playpause")
        default: postMediaKey(NX_KEYTYPE_PLAY)
        }
    }

    func nextTrack() {
        if let path = mediaControlPath {
            runCLI(path, args: ["next-track"])
            return
        }
        switch current?.source {
        case .spotify: runAppleScript("tell application \"Spotify\" to next track")
        case .appleMusic: runAppleScript("tell application \"Music\" to next track")
        default: postMediaKey(NX_KEYTYPE_NEXT)
        }
    }

    func previousTrack() {
        if let path = mediaControlPath {
            runCLI(path, args: ["previous-track"])
            return
        }
        switch current?.source {
        case .spotify: runAppleScript("tell application \"Spotify\" to previous track")
        case .appleMusic: runAppleScript("tell application \"Music\" to previous track")
        default: postMediaKey(NX_KEYTYPE_PREVIOUS)
        }
    }

    func activatePlayer() {
        let bundle: String?
        if let bid = streamState["bundleIdentifier"] as? String, !bid.isEmpty {
            bundle = bid
        } else {
            switch current?.source {
            case .spotify: bundle = Self.spotifyBundle
            case .appleMusic: bundle = Self.musicBundle
            case .foobar2000: bundle = Self.foobarBundle
            default: bundle = nil
            }
        }
        guard let bid = bundle,
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first else { return }
        app.activate()
    }

    // MARK: - media-control stream (optional, universal)

    private func startMediaControlStream(_ path: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = ["stream"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        streamProc = proc

        var buffer = Data()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                self?.handleStreamLine(line)
            }
        }
        try? proc.run()
    }

    private func handleStreamLine(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = obj["payload"] as? [String: Any] else { return }
        let isDiff = (obj["diff"] as? Bool) ?? false

        if !isDiff {
            streamState = payload
        } else {
            for (k, v) in payload {
                if v is NSNull { streamState.removeValue(forKey: k) } else { streamState[k] = v }
            }
        }

        guard let title = streamState["title"] as? String, !title.isEmpty else {
            publish(nil)
            return
        }

        let artist = (streamState["artist"] as? String) ?? ""
        let bundle = (streamState["bundleIdentifier"] as? String) ?? ""
        let appName = appDisplayName(bundleID: bundle)
        let subtitle = artist.isEmpty ? appName : artist
        let playing = (streamState["playing"] as? Bool) ?? false

        var artwork: NSImage?
        var tint: NSColor?
        if let b64 = streamState["artworkData"] as? String, !b64.isEmpty {
            if b64 == lastArtworkB64 {
                artwork = lastArtworkImage
                tint = lastArtworkTint
            } else if let imgData = Data(base64Encoded: b64), let img = NSImage(data: imgData) {
                lastArtworkB64 = b64
                lastArtworkImage = img
                lastArtworkTint = Self.dominantTint(from: img)
                artwork = img
                tint = lastArtworkTint
            }
        } else {
            artwork = appIcon(bundleID: bundle)
            tint = nil
        }

        publish(TrackInfo(
            title: title,
            subtitle: subtitle,
            appName: appName,
            isPlaying: playing,
            artwork: artwork,
            tintColor: tint,
            source: .mediaControl
        ))
    }

    // MARK: - Distributed notifications (Spotify & Apple Music)

    @objc private func spotifyChanged(_ note: Notification) {
        applyPlayerState(.spotify, info: note.userInfo)
    }

    @objc private func musicChanged(_ note: Notification) {
        applyPlayerState(.appleMusic, info: note.userInfo)
    }

    /// Notifications only fire on change, so ask a running player once at startup for what it is doing now.
    private func queryRunningPlayers() {
        for (source, bundle, app) in [(TrackInfo.Source.appleMusic, Self.musicBundle, "Music"),
                                      (.spotify, Self.spotifyBundle, "Spotify")] {
            // never `tell` a player that is not running: that would launch it
            guard !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty else { continue }
            bgQueue.async { [weak self] in
                let script = "tell application \"\(app)\" to return (player state as string) & \"|\" & (name of current track) & \"|\" & (artist of current track)"
                var err: NSDictionary?
                guard let out = NSAppleScript(source: script)?.executeAndReturnError(&err).stringValue else { return }
                let parts = out.components(separatedBy: "|")
                guard parts.count == 3, parts[0] == "playing" else { return }
                DispatchQueue.main.async {
                    self?.applyPlayerState(source, info: ["Player State": "Playing", "Name": parts[1], "Artist": parts[2]])
                }
            }
        }
    }

    private func applyPlayerState(_ source: TrackInfo.Source, info: [AnyHashable: Any]?) {
        guard let info else { return }
        let state = (info["Player State"] as? String) ?? ""
        if state == "Stopped" {
            if current?.source == source { publish(nil) }
            return
        }
        let title = (info["Name"] as? String) ?? ""
        guard !title.isEmpty else { return }
        let isSpotify = source == .spotify
        let appName = isSpotify ? "Spotify" : "Music"
        let artist = (info["Artist"] as? String) ?? appName
        let playing = state == "Playing"
        publish(TrackInfo(
            title: title,
            subtitle: artist,
            appName: appName,
            isPlaying: playing,
            artwork: isSpotify ? (lastArtworkImage ?? appIcon(bundleID: Self.spotifyBundle)) : appIcon(bundleID: Self.musicBundle),
            tintColor: isSpotify ? lastArtworkTint : nil,
            source: source
        ))
        if isSpotify { fetchSpotifyArtwork(title: title, artist: artist, playing: playing) }
    }

    private func fetchSpotifyArtwork(title: String, artist: String, playing: Bool) {
        bgQueue.async { [weak self] in
            guard let self else { return }
            let script = NSAppleScript(source: "tell application \"Spotify\" to return artwork url of current track")
            var err: NSDictionary?
            guard let urlStr = script?.executeAndReturnError(&err).stringValue,
                  !urlStr.isEmpty, urlStr != self.lastSpotifyArtworkURL,
                  let url = URL(string: urlStr) else { return }
            self.lastSpotifyArtworkURL = urlStr
            URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
                guard let self, let data, let img = NSImage(data: data) else { return }
                let tint = Self.dominantTint(from: img)
                self.lastArtworkImage = img
                self.lastArtworkTint = tint
                DispatchQueue.main.async {
                    guard var cur = self.current, cur.source == .spotify, cur.title == title else { return }
                    cur.artwork = img
                    cur.tintColor = tint
                    self.current = cur
                    self.onChange(cur)
                }
            }.resume()
        }
    }

    // MARK: - foobar2000 & initial fallback

    private func pollFallback() {
        // Don't override an actively playing Spotify/Music session with foobar2000 idle state.
        if let cur = current, (cur.source == .spotify || cur.source == .appleMusic), cur.isPlaying { return }

        if let fb = readFoobar2000() {
            publish(fb)
            return
        }
        if current?.source == .foobar2000 {
            publish(nil)
        }
    }

    private func readFoobar2000() -> TrackInfo? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.foobarBundle).first else {
            return nil
        }

        // 1. foo-now-playing cache file if user installed that component.
        if let raw = try? String(contentsOfFile: Self.foobarCachePath, encoding: .utf8) {
            let lines = raw.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if let first = lines.first {
                let subtitle = lines.count > 1 ? lines[1] : "foobar2000"
                return TrackInfo(
                    title: first,
                    subtitle: subtitle,
                    appName: "foobar2000",
                    isPlaying: true,
                    artwork: app.icon,
                    tintColor: nil,
                    source: .foobar2000
                )
            }
        }

        // 2. Main window title via Accessibility (only when already granted, never prompts).
        guard AXIsProcessTrusted() else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        var winVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winVal) == .success,
              let windows = winVal as? [AXUIElement] else { return nil }
        for win in windows {
            var titleVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleVal) == .success,
                  let title = titleVal as? String, !title.isEmpty else { continue }
            let trimmed = title
                .replacingOccurrences(of: " [foobar2000]", with: "")
                .replacingOccurrences(of: " - foobar2000", with: "")
                .trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.lowercased() == "foobar2000" { continue }
            let parts = trimmed.components(separatedBy: " - ")
            let trackTitle = parts.count >= 2 ? parts.dropFirst().joined(separator: " - ") : trimmed
            let subtitle = parts.count >= 2 ? parts[0] : "foobar2000"
            return TrackInfo(
                title: trackTitle,
                subtitle: subtitle,
                appName: "foobar2000",
                isPlaying: true,
                artwork: app.icon,
                tintColor: nil,
                source: .foobar2000
            )
        }
        return nil
    }

    // MARK: - Helpers

    private func publish(_ info: TrackInfo?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.current == info { return }
            self.current = info
            self.onChange(info)
        }
    }

    private func runCLI(_ path: String, args: [String]) {
        bgQueue.async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
        }
    }

    private func runAppleScript(_ source: String) {
        bgQueue.async {
            var err: NSDictionary?
            NSAppleScript(source: source)?.executeAndReturnError(&err)
        }
    }

    private func postMediaKey(_ key: Int32) {
        var service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }
        var conn: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &conn) == KERN_SUCCESS else { return }
        defer { IOServiceClose(conn) }

        for down in [true, false] {
            var ev = NXEventData()
            ev.compound.subType = Int16(NX_SUBTYPE_AUX_CONTROL_BUTTONS)
            ev.compound.misc.L.0 = (key << 16) | ((down ? 0x0A : 0x0B) << 8)
            let loc = IOGPoint(x: 0, y: 0)
            IOHIDPostEvent(conn, UInt32(NX_SYSDEFINED), loc, &ev, UInt32(kNXEventDataVersion), 0, 0)
        }
        service = 0
    }

    private func appDisplayName(bundleID: String) -> String {
        guard !bundleID.isEmpty else { return "Music" }
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first,
           let name = app.localizedName {
            return name
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return url.deletingPathExtension().lastPathComponent
        }
        return bundleID.components(separatedBy: ".").last ?? bundleID
    }

    private func appIcon(bundleID: String) -> NSImage? {
        guard !bundleID.isEmpty else { return nil }
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            return app.icon
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return nil
    }

    /// Computes a rich dark pill background tint from album artwork (16x16 downsample).
    private static func dominantTint(from image: NSImage) -> NSColor? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let size = 16
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        guard let ctx = CGContext(
            data: &pixels, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: size, height: size))

        var rSum = 0.0, gSum = 0.0, bSum = 0.0, wSum = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[i]) / 255.0
            let g = Double(pixels[i + 1]) / 255.0
            let b = Double(pixels[i + 2]) / 255.0
            let sat = max(r, g, b) - min(r, g, b)
            let w = 0.25 + sat * 2.0
            rSum += r * w; gSum += g * w; bSum += b * w; wSum += w
        }
        guard wSum > 0 else { return nil }
        // Darken so white text and controls stay crisp and readable.
        let r = min(rSum / wSum * 0.55, 0.45)
        let g = min(gSum / wSum * 0.55, 0.45)
        let b = min(bSum / wSum * 0.55, 0.45)
        return NSColor(calibratedRed: r, green: g, blue: b, alpha: 0.92)
    }
}
