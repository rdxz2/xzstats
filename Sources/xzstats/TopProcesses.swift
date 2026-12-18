import Foundation

struct TopEntry {
    let name: String
    let avg: String
    let p90: String
    let percent: Double
}

/// Samples per-process CPU, RAM, and network usage in the background (every min(60s, refreshInterval)),
/// keeping a rolling window matching the configured refresh interval to compute average and p90 per process.
/// Displayed top-10 lists refresh on the configured schedule or on manual refresh.
/// Fires `onAlert` when the top-1 CPU or MEM process stays #1 for more than `alertTicks` consecutive refreshes.
final class TopProcesses {
    private struct TopStreak {
        var name: String?
        var ticks = 0
        var alerted = false
    }

    private(set) var displayRefreshInterval: Double = 1800
    private(set) var windowDuration: Double = 1800
    private(set) var sampleInterval: Double = 60
    private(set) var alertTicks: Int = 3
    var onAlert: ((_ process: String, _ metric: String, _ duration: String) -> Void)?

    private struct PsProc {
        let name: String
        let pcpu: Double
        let rssBytes: UInt64
        let cpuSeconds: Double
    }

    private struct RawSnapshot {
        let uptime: Double
        let wallDate: Date
        let ps: [Int32: PsProc]
        let net: [Int32: (name: String, bytes: UInt64)]
    }

    private struct IntervalSample {
        let uptime: Double
        let dt: Double
        let cpuSecs: [String: Double]
        let ramBytes: [String: UInt64]
        let netBytes: [String: UInt64]
    }

    private let cores: Double
    private let ramTotal: UInt64
    private let queue = DispatchQueue(label: "local.xzstats.top", qos: .utility)

    private var lastRaw: RawSnapshot?
    private var intervals: [IntervalSample] = []
    private var lastSampleUptime: Double = 0
    private var lastDisplayUptime: Double = 0
    private var cpuStreak = TopStreak()
    private var memStreak = TopStreak()
    private(set) var isRefreshing = false

    private(set) var cpu: [TopEntry] = []
    private(set) var load: [TopEntry] = []
    private(set) var ram: [TopEntry] = []
    private(set) var net: [TopEntry] = []
    private(set) var lastUpdated: Date?
    private(set) var windowSeconds: Double = 0
    private(set) var sampleCount: Int = 0

    init(cores: Int, ramTotal: UInt64) {
        self.cores = Double(max(cores, 1))
        self.ramTotal = ramTotal
    }

    func entries(for metric: Metric) -> [TopEntry] {
        switch metric {
        case .cpu: return cpu
        case .load: return load
        case .ram: return ram
        case .net: return net
        case .swap, .disk: return []
        }
    }

    func configure(refreshInterval: Int, alertTicks: Int) {
        let newRefresh = Double(max(refreshInterval, 1))
        let newAlert = max(alertTicks, 0)
        guard newRefresh != displayRefreshInterval || newAlert != self.alertTicks else { return }
        displayRefreshInterval = newRefresh
        windowDuration = newRefresh
        sampleInterval = min(60.0, newRefresh)
        self.alertTicks = newAlert
        cpuStreak = TopStreak()
        memStreak = TopStreak()
        if let latest = lastRaw {
            let cutoff = latest.uptime - windowDuration
            intervals.removeAll { $0.uptime < cutoff }
        }
    }

    /// Called from the main tick loop. Samples in the background and publishes top-10
    /// on startup and every `displayRefreshInterval` seconds.
    func tick(nowUptime: Double, onDisplayUpdate: (() -> Void)? = nil) {
        guard lastSampleUptime == 0 || nowUptime - lastSampleUptime >= sampleInterval else { return }
        lastSampleUptime = nowUptime
        let shouldPublish = lastDisplayUptime == 0 || nowUptime - lastDisplayUptime >= displayRefreshInterval
        if shouldPublish { lastDisplayUptime = nowUptime }
        collect(publish: shouldPublish, isScheduled: true, completion: onDisplayUpdate)
    }

    /// Immediately takes a fresh sample and publishes updated top-10 lists.
    /// Does not reset the fixed display refresh schedule or advance alert ticks.
    func refreshNow(completion: (() -> Void)? = nil) {
        collect(publish: true, isScheduled: false, completion: completion)
    }

    private func collect(publish: Bool, isScheduled: Bool, completion: (() -> Void)?) {
        guard !isRefreshing else { return }
        isRefreshing = true
        queue.async { [weak self] in
            guard let self else { return }
            let uptime = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
            let wallDate = Date()
            let psMap = Self.samplePS()
            let netMap = Self.sampleNet(psMap: psMap)
            let snap = RawSnapshot(uptime: uptime, wallDate: wallDate, ps: psMap, net: netMap)

            DispatchQueue.main.async {
                self.record(snap)
                if publish {
                    self.recompute(latest: snap)
                    if isScheduled && !self.intervals.isEmpty {
                        self.checkAlerts()
                    }
                }
                self.isRefreshing = false
                if publish { completion?() }
            }
        }
    }

    private func checkAlerts() {
        guard alertTicks > 0 else { return }
        updateStreak(&cpuStreak, topName: cpu.first?.name, metric: "CPU")
        updateStreak(&memStreak, topName: ram.first?.name, metric: "MEM")
    }

    private func updateStreak(_ streak: inout TopStreak, topName: String?, metric: String) {
        guard let name = topName else {
            streak = TopStreak()
            return
        }
        if streak.name == name {
            streak.ticks += 1
        } else {
            streak = TopStreak(name: name, ticks: 1, alerted: false)
        }
        if streak.ticks > alertTicks && !streak.alerted {
            streak.alerted = true
            let totalSeconds = streak.ticks * Int(displayRefreshInterval)
            onAlert?(name, metric, Self.formatDuration(totalSeconds))
        }
    }

    private static func formatDuration(_ seconds: Int) -> String {
        if seconds % 3600 == 0 {
            let h = seconds / 3600
            return "\(h) \(h == 1 ? "hour" : "hours")"
        }
        if seconds % 60 == 0 {
            let m = seconds / 60
            return "\(m) \(m == 1 ? "minute" : "minutes")"
        }
        return "\(seconds) \(seconds == 1 ? "second" : "seconds")"
    }

    private func record(_ curr: RawSnapshot) {
        if let prev = lastRaw {
            let dt = curr.uptime - prev.uptime
            if dt > 0 {
                var cpuSecs: [String: Double] = [:]
                for (pid, p) in curr.ps {
                    let delta: Double
                    if let old = prev.ps[pid], old.name == p.name {
                        delta = max(0, p.cpuSeconds - old.cpuSeconds)
                    } else {
                        delta = p.cpuSeconds
                    }
                    if delta > 0 { cpuSecs[p.name, default: 0] += delta }
                }

                var ramBytes: [String: UInt64] = [:]
                for p in curr.ps.values where p.rssBytes > 0 {
                    ramBytes[p.name, default: 0] += p.rssBytes
                }

                var netBytes: [String: UInt64] = [:]
                for (pid, n) in curr.net {
                    let delta: UInt64
                    if let old = prev.net[pid], old.name == n.name {
                        delta = n.bytes >= old.bytes ? n.bytes - old.bytes : n.bytes
                    } else {
                        delta = n.bytes
                    }
                    if delta > 0 { netBytes[n.name, default: 0] += delta }
                }

                intervals.append(IntervalSample(
                    uptime: curr.uptime,
                    dt: dt,
                    cpuSecs: cpuSecs,
                    ramBytes: ramBytes,
                    netBytes: netBytes
                ))
            }
        }
        lastRaw = curr

        let cutoff = curr.uptime - windowDuration
        intervals.removeAll { $0.uptime < cutoff }
    }

    private func recompute(latest: RawSnapshot) {
        lastUpdated = latest.wallDate
        sampleCount = intervals.count
        windowSeconds = intervals.reduce(0) { $0 + $1.dt }

        guard !intervals.isEmpty else {
            recomputeFromInitialSnapshot(latest)
            return
        }

        let n = intervals.count
        recomputeCPUAndLoad(n: n)
        recomputeRAM(n: n)
        recomputeNet(n: n)
    }

    private func recomputeCPUAndLoad(n: Int) {
        var cpuSamples: [String: [Double]] = [:]
        var loadSamples: [String: [Double]] = [:]
        var totalCpuSecs: [String: Double] = [:]

        for iv in intervals {
            for (name, secs) in iv.cpuSecs {
                totalCpuSecs[name, default: 0] += secs
                cpuSamples[name, default: []].append(secs / (iv.dt * cores) * 100)
                loadSamples[name, default: []].append(secs / iv.dt)
            }
        }

        let grandTotal = totalCpuSecs.values.reduce(0, +)
        let ranked = cpuSamples.map { name, vals -> (name: String, avg: Double, p90: Double, share: Double) in
            let avg = vals.reduce(0, +) / Double(n)
            let p90 = Self.p90(vals, totalSamples: n)
            let share = grandTotal > 0 ? (totalCpuSecs[name] ?? 0) / grandTotal * 100 : 0
            return (name, avg, p90, share)
        }
        .sorted { $0.avg != $1.avg ? $0.avg > $1.avg : $0.p90 > $1.p90 }
        .prefix(10)

        cpu = ranked.map {
            TopEntry(name: $0.name, avg: String(format: "%.1f%%", $0.avg), p90: String(format: "%.1f%%", $0.p90), percent: $0.share)
        }

        load = ranked.map { item in
            let vals = loadSamples[item.name] ?? []
            let avg = vals.reduce(0, +) / Double(n)
            let p90 = Self.p90(vals, totalSamples: n)
            return TopEntry(name: item.name, avg: String(format: "%.2f", avg), p90: String(format: "%.2f", p90), percent: item.share)
        }
    }

    private func recomputeRAM(n: Int) {
        var ramSamples: [String: [Double]] = [:]
        for iv in intervals {
            for (name, bytes) in iv.ramBytes {
                ramSamples[name, default: []].append(Double(bytes))
            }
        }
        let total = Double(ramTotal)
        let ranked = ramSamples.map { name, vals -> (name: String, avg: Double, p90: Double) in
            let avg = vals.reduce(0, +) / Double(n)
            let p90 = Self.p90(vals, totalSamples: n)
            return (name, avg, p90)
        }
        .sorted { $0.avg != $1.avg ? $0.avg > $1.avg : $0.p90 > $1.p90 }
        .prefix(10)

        ram = ranked.map {
            TopEntry(name: $0.name, avg: human($0.avg), p90: human($0.p90), percent: total > 0 ? $0.avg / total * 100 : 0)
        }
    }

    private func recomputeNet(n: Int) {
        var rateSamples: [String: [Double]] = [:]
        var totalBytes: [String: UInt64] = [:]
        for iv in intervals {
            for (name, bytes) in iv.netBytes {
                totalBytes[name, default: 0] += bytes
                rateSamples[name, default: []].append(Double(bytes) / iv.dt)
            }
        }
        let grandTotal = Double(totalBytes.values.reduce(0, +))
        let ranked = rateSamples.map { name, vals -> (name: String, avg: Double, p90: Double, share: Double) in
            let avg = vals.reduce(0, +) / Double(n)
            let p90 = Self.p90(vals, totalSamples: n)
            let share = grandTotal > 0 ? Double(totalBytes[name] ?? 0) / grandTotal * 100 : 0
            return (name, avg, p90, share)
        }
        .sorted { $0.avg != $1.avg ? $0.avg > $1.avg : $0.p90 > $1.p90 }
        .prefix(10)

        net = ranked.map {
            TopEntry(
                name: $0.name,
                avg: human($0.avg, base: 1000) + "/s",
                p90: human($0.p90, base: 1000) + "/s",
                percent: $0.share
            )
        }
    }

    /// Fallback used only right after startup before the first 1-minute interval exists.
    private func recomputeFromInitialSnapshot(_ snap: RawSnapshot) {
        var cpuByName: [String: Double] = [:]
        var ramByName: [String: UInt64] = [:]
        for p in snap.ps.values {
            if p.pcpu > 0 { cpuByName[p.name, default: 0] += p.pcpu }
            if p.rssBytes > 0 { ramByName[p.name, default: 0] += p.rssBytes }
        }

        let cpuTotal = cpuByName.values.reduce(0, +)
        let topCPU = cpuByName.sorted { $0.value > $1.value }.prefix(10)
        cpu = topCPU.map { name, pcpu in
            let pct = pcpu / cores
            let share = cpuTotal > 0 ? pcpu / cpuTotal * 100 : 0
            let s = String(format: "%.1f%%", pct)
            return TopEntry(name: name, avg: s, p90: s, percent: share)
        }
        load = topCPU.map { name, pcpu in
            let l = String(format: "%.2f", pcpu / 100.0)
            let share = cpuTotal > 0 ? pcpu / cpuTotal * 100 : 0
            return TopEntry(name: name, avg: l, p90: l, percent: share)
        }

        let totalRam = Double(ramTotal)
        ram = ramByName.sorted { $0.value > $1.value }.prefix(10).map { name, bytes in
            let s = human(Double(bytes))
            return TopEntry(name: name, avg: s, p90: s, percent: totalRam > 0 ? Double(bytes) / totalRam * 100 : 0)
        }

        var netByName: [String: UInt64] = [:]
        for n in snap.net.values where n.bytes > 0 {
            netByName[n.name, default: 0] += n.bytes
        }
        let netTotal = Double(netByName.values.reduce(0, +))
        net = netByName.sorted { $0.value > $1.value }.prefix(10).map { name, bytes in
            let s = human(Double(bytes), base: 1000)
            return TopEntry(name: name, avg: s, p90: "–", percent: netTotal > 0 ? Double(bytes) / netTotal * 100 : 0)
        }
    }

    /// Nearest-rank 90th percentile over `totalSamples` intervals (treating missing intervals as 0).
    private static func p90(_ positiveValues: [Double], totalSamples n: Int) -> Double {
        guard n > 0, !positiveValues.isEmpty else { return 0 }
        let idx = min(max(Int(ceil(0.9 * Double(n))) - 1, 0), n - 1)
        let zeros = max(0, n - positiveValues.count)
        if idx < zeros { return 0 }
        let sorted = positiveValues.sorted()
        return sorted[min(idx - zeros, sorted.count - 1)]
    }

    // MARK: - Subprocess collectors

    private static func run(_ path: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }

    private static func samplePS() -> [Int32: PsProc] {
        guard let out = run("/bin/ps", ["-axo", "pid=,pcpu=,rss=,time=,comm="]) else { return [:] }
        var result: [Int32: PsProc] = [:]
        for line in out.split(separator: "\n") {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(maxSplits: 4, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 5,
                  let pid = Int32(parts[0]),
                  let pcpu = Double(parts[1]),
                  let rssKB = UInt64(parts[2]),
                  let cpuSecs = parseCPUTime(parts[3]) else { continue }
            let name = processName(from: String(parts[4]))
            result[pid] = PsProc(name: name, pcpu: pcpu, rssBytes: rssKB * 1024, cpuSeconds: cpuSecs)
        }
        return result
    }

    private static func sampleNet(psMap: [Int32: PsProc]) -> [Int32: (name: String, bytes: UInt64)] {
        guard let out = run("/usr/bin/nettop", ["-P", "-L", "1", "-n", "-J", "bytes_in,bytes_out"]) else { return [:] }
        var result: [Int32: (name: String, bytes: UInt64)] = [:]
        for line in out.split(separator: "\n").dropFirst() {
            let cols = line.split(separator: ",", omittingEmptySubsequences: false)
            guard cols.count >= 3,
                  let dot = cols[0].lastIndex(of: "."),
                  let pid = Int32(cols[0][cols[0].index(after: dot)...]),
                  let rx = UInt64(cols[1]),
                  let tx = UInt64(cols[2]) else { continue }
            let name = psMap[pid]?.name ?? String(cols[0][..<dot])
            result[pid] = (name: name, bytes: rx + tx)
        }
        return result
    }

    // MARK: - Parsing helpers

    /// Parses ps `time` formats: `MM:SS.cc`, `HH:MM:SS`, `D-HH:MM:SS`.
    private static func parseCPUTime(_ s: Substring) -> Double? {
        var rest = s
        var days = 0.0
        if let dash = rest.firstIndex(of: "-") {
            guard let d = Double(rest[..<dash]) else { return nil }
            days = d
            rest = rest[rest.index(after: dash)...]
        }
        let comps = rest.split(separator: ":")
        if comps.count == 2, let m = Double(comps[0]), let sec = Double(comps[1]) {
            return days * 86400 + m * 60 + sec
        }
        if comps.count == 3, let h = Double(comps[0]), let m = Double(comps[1]), let sec = Double(comps[2]) {
            return days * 86400 + h * 3600 + m * 60 + sec
        }
        return nil
    }

    private static func processName(from path: String) -> String {
        if let r = path.range(of: ".app/") ?? (path.hasSuffix(".app") ? path.range(of: ".app") : nil) {
            let prefix = path[..<r.lowerBound]
            if let slash = prefix.lastIndex(of: "/") {
                return String(prefix[prefix.index(after: slash)...])
            }
            return String(prefix)
        }
        if let slash = path.lastIndex(of: "/") {
            return String(path[path.index(after: slash)...])
        }
        return path
    }
}
