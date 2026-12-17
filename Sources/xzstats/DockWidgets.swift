import AppKit
import ApplicationServices

/// Content of one Dock tile: metric name, current value, and a 2-minute sparkline underneath.
private final class DockMetricTileView: NSView {
    struct Series {
        let points: [(t: Double, v: Double)]
        let color: NSColor
    }

    let metric: Metric
    private var valueText = "–"
    private var series: [Series] = []
    private var maxY: Double = 100
    private var now: Double = 0

    init(metric: Metric) {
        self.metric = metric
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        // AXSpacerDockItem spans the full Dock height (including top/bottom margins).
        // Match Activity Monitor's Dock tile size: ~87% of the slot pitch, square, centered.
        let side = round(min(bounds.width, bounds.height) * 0.87)
        let box = NSRect(x: round(bounds.midX - side / 2), y: round(bounds.midY - side / 2), width: side, height: side)
        guard box.width > 0, box.height > 0, maxY > 0 else { return }

        let pad = max(3, round(side * 0.11))
        let name = NSAttributedString(string: metric == .net ? "NET" : metric.rawValue.uppercased(), attributes: [
            .font: NSFont.systemFont(ofSize: max(6, round(side * 0.19)), weight: .semibold),
            .foregroundColor: GraphColor.axisText,
        ])
        // shrink the value font until it fits the tile width
        var valueSize: CGFloat = max(7, round(side * 0.27))
        var value: NSAttributedString
        repeat {
            value = NSAttributedString(string: valueText, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: valueSize, weight: .semibold),
                .foregroundColor: NSColor.white,
            ])
            valueSize -= 0.5
        } while value.size().width > box.width - pad * 2 && valueSize > 5

        let nameY = box.maxY - name.size().height - (pad - 1)
        let valueY = nameY - value.size().height + 1

        NSGraphicsContext.saveGraphicsState()
        GraphColor.background.setFill()
        box.fill()
        NSBezierPath.clip(box)
        drawSeries(in: box)
        NSGraphicsContext.restoreGraphicsState()

        name.draw(at: NSPoint(x: box.minX + pad, y: nameY))
        value.draw(at: NSPoint(x: box.minX + pad, y: valueY))
    }

    private func drawSeries(in plot: NSRect) {
        let window = Metrics.historyWindow
        let startT = now - window
        for s in series {
            var segments: [[NSPoint]] = []
            var seg: [NSPoint] = []
            var prevT: Double?
            for p in s.points {
                if let pt = prevT, p.t - pt > 30, !seg.isEmpty {
                    segments.append(seg)
                    seg = []
                }
                let nx = min(max((p.t - startT) / window, 0), 1)
                let ny = min(max(p.v / maxY, 0), 1)
                seg.append(NSPoint(x: plot.minX + nx * plot.width, y: plot.minY + ny * plot.height))
                prevT = p.t
            }
            if !seg.isEmpty { segments.append(seg) }

            for pts in segments {
                if pts.count == 1 {
                    let bar = NSRect(x: pts[0].x - 1.5, y: plot.minY, width: 1.5, height: max(1.5, pts[0].y - plot.minY))
                    s.color.setFill()
                    bar.fill()
                    continue
                }
                let line = NSBezierPath()
                line.move(to: pts[0])
                for p in pts.dropFirst() { line.line(to: p) }

                let fill = line.copy() as! NSBezierPath
                fill.line(to: NSPoint(x: pts.last!.x, y: plot.minY))
                fill.line(to: NSPoint(x: pts.first!.x, y: plot.minY))
                fill.close()
                s.color.withAlphaComponent(0.65).setFill()
                fill.fill()

                s.color.setStroke()
                line.lineWidth = 1.25
                line.lineJoinStyle = .round
                line.stroke()
            }
        }
    }

    func update(metrics: Metrics, bits: Bool, now: Double) {
        self.now = now
        let cutoff = now - Metrics.historyWindow
        switch metric {
        case .cpu:
            valueText = metrics.cpu.map { String(format: "%.0f%%", $0) } ?? "–"
            series = [.init(points: metrics.cpuHistory.points(since: cutoff), color: GraphColor.cpu)]
            maxY = 100
        case .ram:
            valueText = human(Double(metrics.ramUsed))
            series = [.init(points: metrics.ramHistory.points(since: cutoff), color: GraphColor.ram)]
            maxY = Double(metrics.ramTotal)
        case .net:
            let k = bits ? 8.0 : 1.0
            let d = (metrics.down ?? 0) < 1000 ? 0 : (metrics.down ?? 0)
            valueText = "↓" + human(d * k, base: 1000, bits: bits)
            let downPts = metrics.downHistory.points(since: cutoff)
            let upPts = metrics.upHistory.points(since: cutoff)
            let peak = max(downPts.map(\.v).max() ?? 0, upPts.map(\.v).max() ?? 0)
            maxY = max(peak * 1.15, 1000)
            series = [
                .init(points: downPts, color: GraphColor.netDown),
                .init(points: upPts, color: GraphColor.netUp),
            ]
        case .load, .swap, .disk:
            break
        }
        needsDisplay = true
    }
}

/// Borderless, transparent window over one Dock tile. Mouse events pass through to the Dock,
/// so the Dock handles dragging the tile natively (real reflow animation).
private final class DockTilePanel: NSPanel {
    init(content: NSView) {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        contentView = content
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Makes `com.apple.dock` hold exactly `count` blank `spacer-tile`s (existing ones keep their place,
/// missing ones go to the end, extra ones are dropped from the end).
/// The Dock strips custom keys from tile data, so any spacer tile counts as ours.
/// Returns true if the Dock was restarted.
private func syncDockSpacers(count: Int) -> Bool {
    let domain = "com.apple.dock" as CFString
    let key = "persistent-apps" as CFString
    let apps = (CFPreferencesCopyAppValue(key, domain) as? [[String: Any]]) ?? []
    let isSpacer = { (tile: [String: Any]) in (tile["tile-type"] as? String) == "spacer-tile" }
    let have = apps.filter(isSpacer).count
    guard have != count else { return false }

    var kept = 0
    var updated = apps.filter { tile in
        guard isSpacer(tile) else { return true }
        kept += 1
        return kept <= count
    }
    for _ in have..<max(have, count) {
        updated.append(["tile-data": [String: Any](), "tile-type": "spacer-tile"])
    }
    CFPreferencesSetAppValue(key, updated as CFPropertyList, domain)
    CFPreferencesAppSynchronize(domain)

    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
    p.arguments = ["Dock"]
    try? p.run()
    return true
}

/// Shows CPU, RAM and NET as three separate native Dock tiles, each with a sparkline.
/// Each tile is a blank `spacer-tile`, so you drag it like any Dock icon. Needs Accessibility to find them.
/// Spacer tiles cannot be told apart, so the left-most tile is always CPU, then RAM, then NET.
final class DockWidgetsController: NSObject {
    static let metrics: [Metric] = [.cpu, .ram, .net]

    private let tiles = DockWidgetsController.metrics.map { DockMetricTileView(metric: $0) }
    private let panels: [DockTilePanel]
    private let onClick: (Metric, NSView) -> Void

    private var enabled = false
    private var dockHidden = false
    private var pressed: Int?
    private var pressPoint = NSPoint.zero
    private var isDragging = false
    private var mouseMonitor: Any?
    private var dragMonitor: Any?
    private var moveMonitor: Any?
    private var moveTimer: Timer?
    private var axWaitTimer: Timer?

    init(onClick: @escaping (Metric, NSView) -> Void) {
        self.onClick = onClick
        panels = tiles.map { DockTilePanel(content: $0) }
        super.init()

        // Earlier versions saved a Dock slot or a pill position. The Dock owns the tile positions now.
        for key in ["dockSlotIndex", "dockPillOrigin", "dockPosition", "dockMusic", "didRemoveDockSpacers"] {
            UserDefaults.standard.removeObject(forKey: key)
        }

        NotificationCenter.default.addObserver(self, selector: #selector(dockLayoutChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            ws.addObserver(self, selector: #selector(dockLayoutChanged), name: name, object: nil)
        }
        ws.addObserver(self, selector: #selector(spaceChanged),
                       name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        ws.addObserver(self, selector: #selector(appActivated),
                       name: NSWorkspace.didActivateApplicationNotification, object: nil)
        // Dock settings changed (tile size, position, auto-hide)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(dockPrefsChanged),
            name: .init("com.apple.dock.prefchanged"), object: nil)
    }

    deinit {
        stopMonitors()
        axWaitTimer?.invalidate()
    }

    static func requestAccessibilityPrompt() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    func configure(enabled: Bool) {
        self.enabled = enabled
        guard enabled else {
            stopMonitors()
            axWaitTimer?.invalidate()
            axWaitTimer = nil
            panels.forEach { $0.orderOut(nil) }
            _ = syncDockSpacers(count: 0)
            return
        }
        if AXIsProcessTrusted() {
            start()
            return
        }
        if !UserDefaults.standard.bool(forKey: "didPromptAX") {
            UserDefaults.standard.set(true, forKey: "didPromptAX")
            Self.requestAccessibilityPrompt()
        }
        guard axWaitTimer == nil else { return }
        axWaitTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            guard AXIsProcessTrusted() else { return }
            t.invalidate()
            self.axWaitTimer = nil
            self.start()
        }
    }

    private func start() {
        let restarted = syncDockSpacers(count: tiles.count)
        startMonitors()
        scheduleReposition(after: restarted ? [0.8, 1.8] : [0])
    }

    func updateStats(metrics: Metrics, bits: Bool) {
        guard enabled else { return }
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        for (tile, panel) in zip(tiles, panels) where panel.isVisible {
            tile.update(metrics: metrics, bits: bits, now: now)
        }
    }

    // MARK: - Mouse: click, and drag of a Dock tile (handled by the Dock itself)

    private func startMonitors() {
        if mouseMonitor == nil {
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] e in
                self?.handleMouse(e)
            }
        }
        // Dock auto-hide: re-check only while the mouse is near the bottom edge or the Dock is shown.
        let autohide = UserDefaults(suiteName: "com.apple.dock")?.bool(forKey: "autohide") ?? false
        if autohide, moveMonitor == nil {
            moveMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
                self?.handleMouseMoved()
            }
        } else if !autohide, let m = moveMonitor {
            NSEvent.removeMonitor(m)
            moveMonitor = nil
        }
    }

    private func stopMonitors() {
        for m in [mouseMonitor, dragMonitor, moveMonitor] {
            if let m { NSEvent.removeMonitor(m) }
        }
        mouseMonitor = nil
        dragMonitor = nil
        moveMonitor = nil
        moveTimer?.invalidate()
        moveTimer = nil
    }

    private func handleMouse(_ event: NSEvent) {
        let p = NSEvent.mouseLocation
        if event.type == .leftMouseDown {
            guard let i = panels.firstIndex(where: { $0.isVisible && $0.frame.contains(p) }) else { return }
            pressed = i
            pressPoint = p
            isDragging = false
            dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] _ in
                guard let self, !self.isDragging else { return }
                let now = NSEvent.mouseLocation
                guard hypot(now.x - self.pressPoint.x, now.y - self.pressPoint.y) >= 4 else { return }
                // The Dock lifted a tile and slides the others: hide all overlays until it settles
                self.isDragging = true
                self.panels.forEach { $0.orderOut(nil) }
            }
            return
        }
        guard let i = pressed else { return }
        pressed = nil
        if let m = dragMonitor {
            NSEvent.removeMonitor(m)
            dragMonitor = nil
        }
        if isDragging {
            isDragging = false
            scheduleReposition(after: [0.35, 1.2])
        } else {
            onClick(tiles[i].metric, tiles[i])
        }
    }

    private func handleMouseMoved() {
        guard let screen = NSScreen.main, moveTimer == nil else { return }
        guard NSEvent.mouseLocation.y <= screen.frame.minY + 96 || !dockHidden else { return }
        moveTimer = Timer.scheduledTimer(withTimeInterval: 0.16, repeats: false) { [weak self] _ in
            self?.moveTimer = nil
            self?.reposition()
        }
    }

    // MARK: - Placement over the spacer tiles

    @objc private func dockPrefsChanged() {
        if enabled, AXIsProcessTrusted() { startMonitors() }
        dockLayoutChanged()
    }

    @objc private func dockLayoutChanged() { scheduleReposition(after: [0.35, 1.2]) }

    @objc private func spaceChanged() { scheduleReposition(after: [0, 0.35, 1.0]) }

    @objc private func appActivated() { reposition() }

    /// The Dock moves icons with an animation, so read its layout again after it settles.
    private func scheduleReposition(after delays: [TimeInterval]) {
        for d in delays {
            DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in self?.reposition() }
        }
    }

    private func reposition() {
        guard enabled, !isDragging, let fallback = NSScreen.main ?? NSScreen.screens.first else { return }
        let frames = spacerFrames(screen: fallback)
        let screen = frames.first.flatMap { f in NSScreen.screens.first { $0.frame.intersects(f) } } ?? fallback
        dockHidden = (frames.first.map { $0.maxY <= screen.frame.minY + 4 } ?? true) || isFullScreen(on: screen)
        for (i, panel) in panels.enumerated() {
            guard !dockHidden, i < frames.count else {
                panel.orderOut(nil)
                continue
            }
            if panel.frame != frames[i] { panel.setFrame(frames[i], display: true) }
            if !panel.isVisible { panel.orderFront(nil) }
        }
    }

    /// True if a fullscreen window covers `screen` (native macOS fullscreen Space or borderless fullscreen).
    private func isFullScreen(on screen: NSScreen) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let primaryH = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let cgScreen = CGRect(x: screen.frame.minX, y: primaryH - screen.frame.maxY,
                              width: screen.frame.width, height: screen.frame.height)
        let autohide = UserDefaults(suiteName: "com.apple.dock")?.bool(forKey: "autohide") ?? false
        var candidatePIDs = Set<pid_t>()
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowAlpha as String] as? Double ?? 0) > 0,
                  let dict = w[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict),
                  rect.intersects(cgScreen),
                  rect.maxY >= cgScreen.maxY - 2,
                  rect.height >= cgScreen.height - 60 else { continue }
            if !autohide && rect.width >= cgScreen.width - 2 && rect.height >= cgScreen.height - 2 {
                return true
            }
            if let pid = w[kCGWindowOwnerPID as String] as? pid_t {
                candidatePIDs.insert(pid)
            }
        }
        for pid in candidatePIDs {
            if hasFullScreenWindow(pid: pid, on: cgScreen) { return true }
        }
        return false
    }

    private func hasFullScreenWindow(pid: pid_t, on cgScreen: CGRect) -> Bool {
        let axApp = AXUIElementCreateApplication(pid)
        var winsVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsVal) == .success,
              let wins = winsVal as? [AXUIElement] else { return false }
        for win in wins {
            var fsVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fsVal) == .success,
                  (fsVal as? Bool) == true else { continue }
            var posVal: CFTypeRef?
            var sizeVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posVal) == .success,
                  AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &sizeVal) == .success else {
                return true
            }
            var pt = CGPoint.zero
            var sz = CGSize.zero
            AXValueGetValue(posVal as! AXValue, .cgPoint, &pt)
            AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz)
            if CGRect(origin: pt, size: sz).intersects(cgScreen) { return true }
        }
        return false
    }

    // MARK: - Accessibility Dock geometry

    /// Frames of the blank tiles in the Dock, left to right, in screen coordinates (bottom-left origin).
    private func spacerFrames(screen: NSScreen) -> [NSRect] {
        guard AXIsProcessTrusted(),
              let dockApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
            return []
        }
        let axDock = AXUIElementCreateApplication(dockApp.processIdentifier)
        var childrenVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axDock, kAXChildrenAttribute as CFString, &childrenVal) == .success,
              let list = (childrenVal as? [AXUIElement])?.first(where: { axString($0, kAXRoleAttribute) == kAXListRole }) else {
            return []
        }
        var itemsVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(list, kAXChildrenAttribute as CFString, &itemsVal) == .success,
              let items = itemsVal as? [AXUIElement] else { return [] }

        let primaryH = NSScreen.screens.first?.frame.height ?? screen.frame.height
        return items.filter { axString($0, kAXSubroleAttribute) == "AXSpacerDockItem" }.compactMap { item in
            var posVal: CFTypeRef?
            var sizeVal: CFTypeRef?
            guard AXUIElementCopyAttributeValue(item, kAXPositionAttribute as CFString, &posVal) == .success,
                  AXUIElementCopyAttributeValue(item, kAXSizeAttribute as CFString, &sizeVal) == .success else { return nil }
            var pt = CGPoint.zero
            var sz = CGSize.zero
            AXValueGetValue(posVal as! AXValue, .cgPoint, &pt)
            AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz)
            guard sz.width > 0, sz.height > 0 else { return nil }
            return NSRect(x: pt.x, y: primaryH - pt.y - sz.height, width: sz.width, height: sz.height)
        }
    }

    private func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success else { return nil }
        return val as? String
    }
}
