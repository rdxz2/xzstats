import Foundation

struct TopEntry {
    let name: String
    let avg: String
    let p90: String
    let percent: Double
}

struct ShareTick {
    let uptime: Double
    /// Shares (0..100) for the ranked top-5 processes, aligned by index.
    let top: [Double]
    let other: Double
}

/// Samples per-process CPU, RAM, and network usage in the background (every min(60s, refreshInterval)),
/// keeping a rolling window matching the configured refresh interval to compute average and p90 per process.
/// Displayed top-10 lists refresh on the configured schedule or on manual refresh.
final class TopProcesses {
    private(set) var displayRefreshInterval: Double = 1800
    private(set) var windowDuration: Double = 1800
    private(set) var sampleInterval: Double = 60

    private struct PsProc {
        let name: String
        let pcpu: Double
        let rssBytes: UInt64
        let cpuSeconds: Double
    }

    private struct RawSnapshot {
        let uptime: Double
        let wallDate: Date
        let ramUsed: UInt64
        let ps: [Int32: PsProc]
        let net: [Int32: (name: String, rx: UInt64, tx: UInt64)]
    }

    private struct IntervalSample {
        let uptime: Double
        let dt: Double
        let ramUsed: UInt64
        let cpuSecs: [String: Double]
        let ramBytes: [String: UInt64]
        let netDownBytes: [String: UInt64]
        let netUpBytes: [String: UInt64]
    }

    private let cores: Double
    private let ramTotal: UInt64
    private let queue = DispatchQueue(label: "local.xzstats.top", qos: .utility)

    private var lastRaw: RawSnapshot?
    private var intervals: [IntervalSample] = []
    private var lastSampleUptime: Double = 0
    private var lastDisplayUptime: Double = 0
    private(set) var isRefreshing = false

    private(set) var cpu: [TopEntry] = []
    private(set) var load: [TopEntry] = []
    private(set) var ram: [TopEntry] = []
    private(set) var netDown: [TopEntry] = []
    private(set) var netUp: [TopEntry] = []
    private(set) var cpuHistory: [ShareTick] = []
    private(set) var loadHistory: [ShareTick] = []
    private(set) var ramHistory: [ShareTick] = []
    private(set) var netDownHistory: [ShareTick] = []
    private(set) var netUpHistory: [ShareTick] = []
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
        case .net: return netDown
        case .swap, .disk: return []
        }
    }

    func history(for metric: Metric) -> [ShareTick] {
        switch metric {
        case .cpu: return cpuHistory
        case .load: return loadHistory
        case .ram: return ramHistory
        case .net: return netDownHistory
        case .swap, .disk: return []
        }
    }

    func configure(refreshInterval: Int) {
        let newRefresh = Double(max(refreshInterval, 1))
        guard newRefresh != displayRefreshInterval else { return }
        displayRefreshInterval = newRefresh
        windowDuration = newRefresh
        sampleInterval = min(60.0, newRefresh)
        if let latest = lastRaw {
            let cutoff = latest.uptime - windowDuration
            intervals.removeAll { $0.uptime < cutoff }
        }
    }

    /// Called from the main tick loop. Samples in the background and publishes top-10
    /// on startup and every `displayRefreshInterval` seconds.
    func tick(nowUptime: Double, ramUsed: UInt64, onDisplayUpdate: (() -> Void)? = nil) {
        guard lastSampleUptime == 0 || nowUptime - lastSampleUptime >= sampleInterval else { return }
        lastSampleUptime = nowUptime
        let shouldPublish = lastDisplayUptime == 0 || nowUptime - lastDisplayUptime >= displayRefreshInterval
        if shouldPublish { lastDisplayUptime = nowUptime }
        collect(publish: shouldPublish, ramUsed: ramUsed, completion: onDisplayUpdate)
    }

    /// Immediately takes a fresh sample and publishes updated top-10 lists.
    /// Does not reset the fixed display refresh schedule.
    func refreshNow(ramUsed: UInt64, completion: (() -> Void)? = nil) {
        collect(publish: true, ramUsed: ramUsed, completion: completion)
    }

    private func collect(publish: Bool, ramUsed: UInt64, completion: (() -> Void)?) {
        guard !isRefreshing else { return }
        isRefreshing = true
        queue.async { [weak self] in
            guard let self else { return }
            let uptime = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
            let wallDate = Date()
            let psMap = Self.samplePS()
            let netMap = Self.sampleNet(psMap: psMap)
            let snap = RawSnapshot(uptime: uptime, wallDate: wallDate, ramUsed: ramUsed, ps: psMap, net: netMap)

            DispatchQueue.main.async {
                self.record(snap)
                if publish {
                    self.recompute(latest: snap)
                } else {
                    self.recomputeHistoryOnly()
                }
                self.isRefreshing = false
                completion?()
            }
        }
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

                var netDownBytes: [String: UInt64] = [:]
                var netUpBytes: [String: UInt64] = [:]
                for (pid, n) in curr.net {
                    let drx: UInt64
                    let dtx: UInt64
                    if let old = prev.net[pid], old.name == n.name {
                        drx = n.rx >= old.rx ? n.rx - old.rx : n.rx
                        dtx = n.tx >= old.tx ? n.tx - old.tx : n.tx
                    } else {
                        drx = n.rx
                        dtx = n.tx
                    }
                    if drx > 0 { netDownBytes[n.name, default: 0] += drx }
                    if dtx > 0 { netUpBytes[n.name, default: 0] += dtx }
                }

                intervals.append(IntervalSample(
                    uptime: curr.uptime,
                    dt: dt,
                    ramUsed: curr.ramUsed,
                    cpuSecs: cpuSecs,
                    ramBytes: ramBytes,
                    netDownBytes: netDownBytes,
                    netUpBytes: netUpBytes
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

    /// Updates only the per-tick ShareTick timelines when a background sample lands between display refreshes.
    private func recomputeHistoryOnly() {
        guard !intervals.isEmpty else { return }
        sampleCount = intervals.count
        windowSeconds = intervals.reduce(0) { $0 + $1.dt }
        let cpuNames = cpu.prefix(5).map(\.name)
        let cpuTicks = buildShareHistory(topNames: cpuNames) { $0.cpuSecs }
        cpuHistory = cpuTicks
        loadHistory = cpuTicks
        ramHistory = buildRAMShareHistory(topNames: ram.prefix(5).map(\.name))
        netDownHistory = buildShareHistory(topNames: netDown.prefix(5).map(\.name)) { $0.netDownBytes.mapValues { Double($0) } }
        netUpHistory = buildShareHistory(topNames: netUp.prefix(5).map(\.name)) { $0.netUpBytes.mapValues { Double($0) } }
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

        let topNames = ranked.prefix(5).map(\.name)
        let ticks = buildShareHistory(topNames: topNames) { $0.cpuSecs }
        cpuHistory = ticks
        loadHistory = ticks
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

        let topNames = ranked.prefix(5).map(\.name)
        ramHistory = buildRAMShareHistory(topNames: topNames)
    }

    private func buildRAMShareHistory(topNames: [String]) -> [ShareTick] {
        intervals.map { iv in
            let topBytes = topNames.map { Double(iv.ramBytes[$0] ?? 0) }
            let denom = max(Double(iv.ramUsed), topBytes.reduce(0, +))
            guard denom > 0 else {
                return ShareTick(uptime: iv.uptime, top: Array(repeating: 0, count: topNames.count), other: 0)
            }
            var used = 0.0
            let top = topBytes.map { bytes -> Double in
                let pct = max(0, min(bytes / denom * 100, 100 - used))
                used += pct
                return pct
            }
            return ShareTick(uptime: iv.uptime, top: top, other: max(0, 100 - used))
        }
    }

    private func recomputeNet(n: Int) {
        (netDown, netDownHistory) = recomputeNetDirection(n: n) { $0.netDownBytes }
        (netUp, netUpHistory) = recomputeNetDirection(n: n) { $0.netUpBytes }
    }

    private func recomputeNetDirection(n: Int, bytesOf: (IntervalSample) -> [String: UInt64]) -> ([TopEntry], [ShareTick]) {
        var rateSamples: [String: [Double]] = [:]
        var totalBytes: [String: UInt64] = [:]
        for iv in intervals {
            for (name, bytes) in bytesOf(iv) {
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

        let entries = ranked.map {
            TopEntry(
                name: $0.name,
                avg: human($0.avg, base: 1000) + "/s",
                p90: human($0.p90, base: 1000) + "/s",
                percent: $0.share
            )
        }
        let topNames = ranked.prefix(5).map(\.name)
        let history = buildShareHistory(topNames: topNames) { iv in
            bytesOf(iv).mapValues { Double($0) }
        }
        return (entries, history)
    }

    private func buildShareHistory(topNames: [String], valuesOf: (IntervalSample) -> [String: Double]) -> [ShareTick] {
        intervals.map { iv in
            let map = valuesOf(iv)
            let total = map.values.reduce(0, +)
            guard total > 0 else {
                return ShareTick(uptime: iv.uptime, top: Array(repeating: 0, count: topNames.count), other: 0)
            }
            var used = 0.0
            let top = topNames.map { name -> Double in
                let pct = max(0, min((map[name] ?? 0) / total * 100, 100 - used))
                used += pct
                return pct
            }
            return ShareTick(uptime: iv.uptime, top: top, other: max(0, 100 - used))
        }
    }

    private static func snapshotTick(uptime: Double, entries: [TopEntry]) -> [ShareTick] {
        guard !entries.isEmpty else { return [] }
        var used = 0.0
        let top = entries.prefix(5).map { e -> Double in
            let pct = max(0, min(e.percent, 100 - used))
            used += pct
            return pct
        }
        return [ShareTick(uptime: uptime, top: top, other: max(0, 100 - used))]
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
        cpuHistory = Self.snapshotTick(uptime: snap.uptime, entries: cpu)
        loadHistory = cpuHistory

        let totalRam = Double(ramTotal)
        let topRAM = ramByName.sorted { $0.value > $1.value }.prefix(10)
        ram = topRAM.map { name, bytes in
            let s = human(Double(bytes))
            return TopEntry(name: name, avg: s, p90: s, percent: totalRam > 0 ? Double(bytes) / totalRam * 100 : 0)
        }
        let top5RamBytes = topRAM.prefix(5).map { Double($0.value) }
        let ramDenom = max(Double(snap.ramUsed), top5RamBytes.reduce(0, +))
        if ramDenom > 0 {
            var used = 0.0
            let top = top5RamBytes.map { b -> Double in
                let pct = max(0, min(b / ramDenom * 100, 100 - used))
                used += pct
                return pct
            }
            ramHistory = [ShareTick(uptime: snap.uptime, top: top, other: max(0, 100 - used))]
        } else {
            ramHistory = []
        }

        func snapshotNet(_ pick: (UInt64, UInt64) -> UInt64) -> ([TopEntry], [ShareTick]) {
            var byName: [String: UInt64] = [:]
            for n in snap.net.values {
                let b = pick(n.rx, n.tx)
                if b > 0 { byName[n.name, default: 0] += b }
            }
            let total = Double(byName.values.reduce(0, +))
            let list = byName.sorted { $0.value > $1.value }.prefix(10).map { name, bytes in
                let s = human(Double(bytes), base: 1000)
                return TopEntry(name: name, avg: s, p90: "–", percent: total > 0 ? Double(bytes) / total * 100 : 0)
            }
            return (list, Self.snapshotTick(uptime: snap.uptime, entries: list))
        }
        (netDown, netDownHistory) = snapshotNet { rx, _ in rx }
        (netUp, netUpHistory) = snapshotNet { _, tx in tx }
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

    private static func sampleNet(psMap: [Int32: PsProc]) -> [Int32: (name: String, rx: UInt64, tx: UInt64)] {
        guard let out = run("/usr/bin/nettop", ["-P", "-L", "1", "-n", "-J", "bytes_in,bytes_out"]) else { return [:] }
        var result: [Int32: (name: String, rx: UInt64, tx: UInt64)] = [:]
        for line in out.split(separator: "\n").dropFirst() {
            let cols = line.split(separator: ",", omittingEmptySubsequences: false)
            guard cols.count >= 3,
                  let dot = cols[0].lastIndex(of: "."),
                  let pid = Int32(cols[0][cols[0].index(after: dot)...]),
                  let rx = UInt64(cols[1]),
                  let tx = UInt64(cols[2]) else { continue }
            let name = psMap[pid]?.name ?? String(cols[0][..<dot])
            result[pid] = (name: name, rx: rx, tx: tx)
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
