import Foundation

struct TopEntry {
    let name: String
    let now: String
    let avg: String
    let p90: String
    let percent: Double
}

struct ShareTick {
    /// Wall clock: uptime stops during sleep.
    let date: Date
    /// Shares (0..100) for the processes in the table, aligned by row index.
    let top: [Double]
    let other: Double
}

/// Samples per-process CPU, RAM, energy, and network usage in the background (every min(60s, window)),
/// keeping a rolling window to compute average and p90 per process.
/// Tables rank by window average, or by the latest sample when `Settings.topByNow` is on.
/// Tables and share charts are re-ranked together on every sample.
final class TopProcesses {
    private(set) var windowDuration: Double = 1800
    private(set) var sampleInterval: Double = 60

    private struct PsProc {
        let name: String
        let pcpu: Double
        /// Memory footprint like Activity Monitor (includes compressed memory).
        /// Resident size for processes of root and other users, whose footprint needs root.
        let ramBytes: UInt64
        let cpuSeconds: Double
        /// Total energy used so far. nil for processes of root and other users (needs root).
        let joules: Double?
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
        let date: Date
        let dt: Double
        let ramUsed: UInt64
        let cpuSecs: [String: Double]
        let ramBytes: [String: UInt64]
        let joules: [String: Double]
        let netDownBytes: [String: UInt64]
        let netUpBytes: [String: UInt64]
    }

    private let cores: Double
    private let ramTotal: UInt64
    private let queue = DispatchQueue(label: "local.xzstats.top", qos: .utility)

    private var lastRaw: RawSnapshot?
    private var intervals: [IntervalSample] = []
    private var lastSampleUptime: Double = 0
    private(set) var isRefreshing = false

    private(set) var cpu: [TopEntry] = []
    private(set) var load: [TopEntry] = []
    private(set) var ram: [TopEntry] = []
    private(set) var energy: [TopEntry] = []
    private(set) var netDown: [TopEntry] = []
    private(set) var netUp: [TopEntry] = []
    private(set) var cpuHistory: [ShareTick] = []
    private(set) var loadHistory: [ShareTick] = []
    private(set) var ramHistory: [ShareTick] = []
    private(set) var energyHistory: [ShareTick] = []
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
        case .battery: return energy
        case .swap, .disk: return []
        }
    }

    func history(for metric: Metric) -> [ShareTick] {
        switch metric {
        case .cpu: return cpuHistory
        case .load: return loadHistory
        case .ram: return ramHistory
        case .net: return netDownHistory
        case .battery: return energyHistory
        case .swap, .disk: return []
        }
    }

    func configure(window: Int) {
        windowDuration = Double(window)
        sampleInterval = min(60.0, windowDuration)
        if let latest = lastRaw {
            let cutoff = latest.uptime - windowDuration
            intervals.removeAll { $0.uptime < cutoff }
        }
    }

    /// Called from the main tick loop. Samples in the background every `sampleInterval` seconds.
    func tick(nowUptime: Double, ramUsed: UInt64, onDisplayUpdate: (() -> Void)? = nil) {
        guard lastSampleUptime == 0 || nowUptime - lastSampleUptime >= sampleInterval else { return }
        lastSampleUptime = nowUptime
        refreshNow(ramUsed: ramUsed, completion: onDisplayUpdate)
    }

    /// Immediately takes a fresh sample. Does not reset the sampling schedule.
    func refreshNow(ramUsed: UInt64, completion: (() -> Void)? = nil) {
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
                self.recompute(latest: snap)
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
                var joules: [String: Double] = [:]
                for (pid, p) in curr.ps {
                    let old = prev.ps[pid].flatMap { $0.name == p.name ? $0 : nil } // nil = new process
                    let delta = max(0, p.cpuSeconds - (old?.cpuSeconds ?? 0))
                    if delta > 0 { cpuSecs[p.name, default: 0] += delta }
                    if let j = p.joules, j > old?.joules ?? 0 { joules[p.name, default: 0] += j - (old?.joules ?? 0) }
                }

                var ramBytes: [String: UInt64] = [:]
                for p in curr.ps.values where p.ramBytes > 0 {
                    ramBytes[p.name, default: 0] += p.ramBytes
                }

                var netDownBytes: [String: UInt64] = [:]
                var netUpBytes: [String: UInt64] = [:]
                for (pid, n) in curr.net {
                    let drx: UInt64
                    let dtx: UInt64
                    if let old = prev.net[pid], old.name == n.name {
                        // nettop sums open connections only, so the total drops when one closes. That is not new traffic.
                        drx = n.rx >= old.rx ? n.rx - old.rx : 0
                        dtx = n.tx >= old.tx ? n.tx - old.tx : 0
                    } else {
                        drx = n.rx
                        dtx = n.tx
                    }
                    if drx > 0 { netDownBytes[n.name, default: 0] += drx }
                    if dtx > 0 { netUpBytes[n.name, default: 0] += dtx }
                }

                intervals.append(IntervalSample(
                    uptime: curr.uptime,
                    date: curr.wallDate,
                    dt: dt,
                    ramUsed: curr.ramUsed,
                    cpuSecs: cpuSecs,
                    ramBytes: ramBytes,
                    joules: joules,
                    netDownBytes: netDownBytes,
                    netUpBytes: netUpBytes
                ))
            }
        }
        lastRaw = curr

        let cutoff = curr.uptime - windowDuration
        intervals.removeAll { $0.uptime < cutoff }
    }

    /// Re-rank existing samples after the sort order changed.
    func rerank() {
        if let latest = lastRaw { recompute(latest: latest) }
    }

    /// Avg, p90 and latest value per process, best 'count' first.
    private func rank(_ samples: [String: [Double]], latest: [String: Double], count: Int) -> [(name: String, now: Double, avg: Double, p90: Double)] {
        let n = intervals.count
        let byNow = Settings.topByNow
        let all = samples.map { name, vals in
            (name: name, now: latest[name] ?? 0, avg: vals.reduce(0, +) / Double(n), p90: Self.p90(vals, totalSamples: n))
        }
        return Array(all.sorted { a, b in
            if byNow && a.now != b.now { return a.now > b.now }
            return a.avg != b.avg ? a.avg > b.avg : a.p90 > b.p90
        }.prefix(count))
    }

    private func recompute(latest: RawSnapshot) {
        lastUpdated = latest.wallDate
        sampleCount = intervals.count
        windowSeconds = intervals.reduce(0) { $0 + $1.dt }

        guard !intervals.isEmpty else {
            recomputeFromInitialSnapshot(latest)
            return
        }

        recomputeCPUAndLoad()
        recomputeRAM()
        (energy, energyHistory) = recomputeRate(count: 10, format: { $0 < 1 ? String(format: "%.0f mW", $0 * 1000) : String(format: "%.1f W", $0) }) { $0.joules }
        let netRate = { (v: Double) in human(v, base: 1000) + "/s" }
        (netDown, netDownHistory) = recomputeRate(count: 5, format: netRate) { $0.netDownBytes.mapValues { Double($0) } }
        (netUp, netUpHistory) = recomputeRate(count: 5, format: netRate) { $0.netUpBytes.mapValues { Double($0) } }
    }

    private func recomputeCPUAndLoad() {
        // CPU seconds per wall second = load; CPU% is the same number spread over all cores.
        var samples: [String: [Double]] = [:]
        var totalSecs: [String: Double] = [:]
        for iv in intervals {
            for (name, secs) in iv.cpuSecs {
                totalSecs[name, default: 0] += secs
                samples[name, default: []].append(secs / iv.dt)
            }
        }
        let last = intervals.last!
        let grandTotal = totalSecs.values.reduce(0, +)
        let ranked = rank(samples, latest: last.cpuSecs.mapValues { $0 / last.dt }, count: 10)

        func entries(_ format: (Double) -> String) -> [TopEntry] {
            ranked.map {
                TopEntry(name: $0.name, now: format($0.now), avg: format($0.avg), p90: format($0.p90),
                         percent: grandTotal > 0 ? (totalSecs[$0.name] ?? 0) / grandTotal * 100 : 0)
            }
        }
        cpu = entries { String(format: "%.1f%%", $0 / cores * 100) }
        load = entries { String(format: "%.2f", $0) }
        cpuHistory = buildShareHistory(topNames: ranked.map(\.name)) { $0.cpuSecs }
        loadHistory = cpuHistory
    }

    private func recomputeRAM() {
        var samples: [String: [Double]] = [:]
        for iv in intervals {
            for (name, bytes) in iv.ramBytes { samples[name, default: []].append(Double(bytes)) }
        }
        let ranked = rank(samples, latest: intervals.last!.ramBytes.mapValues { Double($0) }, count: 10)
        ram = ranked.map {
            TopEntry(name: $0.name, now: human($0.now), avg: human($0.avg), p90: human($0.p90), percent: $0.avg / Double(ramTotal) * 100)
        }
        ramHistory = buildShareHistory(topNames: ranked.map(\.name), totalOf: { Double($0.ramUsed) }) { $0.ramBytes.mapValues { Double($0) } }
    }

    /// Table and share chart for a value that adds up over time (bytes, joules), shown per second.
    private func recomputeRate(count: Int, format: (Double) -> String, valuesOf: (IntervalSample) -> [String: Double]) -> ([TopEntry], [ShareTick]) {
        var samples: [String: [Double]] = [:]
        var totals: [String: Double] = [:]
        for iv in intervals {
            for (name, value) in valuesOf(iv) {
                totals[name, default: 0] += value
                samples[name, default: []].append(value / iv.dt)
            }
        }
        let last = intervals.last!
        let grandTotal = totals.values.reduce(0, +)
        let ranked = rank(samples, latest: valuesOf(last).mapValues { $0 / last.dt }, count: count)
        let entries = ranked.map {
            TopEntry(name: $0.name, now: format($0.now), avg: format($0.avg), p90: format($0.p90),
                     percent: grandTotal > 0 ? (totals[$0.name] ?? 0) / grandTotal * 100 : 0)
        }
        return (entries, buildShareHistory(topNames: ranked.map(\.name), valuesOf: valuesOf))
    }

    /// `totalOf` overrides the 100% base (default: sum of all processes). RAM uses system used memory.
    private func buildShareHistory(
        topNames: [String],
        totalOf: ((IntervalSample) -> Double)? = nil,
        valuesOf: (IntervalSample) -> [String: Double]
    ) -> [ShareTick] {
        intervals.map { iv in
            let map = valuesOf(iv)
            let topValues = topNames.map { map[$0] ?? 0 }
            let named = topValues.reduce(0, +)
            let total = max(totalOf?(iv) ?? map.values.reduce(0, +), named)
            guard total > 0 else {
                return ShareTick(date: iv.date, top: topValues, other: 0)
            }
            return ShareTick(
                date: iv.date,
                top: topValues.map { $0 / total * 100 },
                other: max(0, 100 - named / total * 100)
            )
        }
    }

    private static func snapshotTick(date: Date, entries: [TopEntry]) -> [ShareTick] {
        guard !entries.isEmpty else { return [] }
        var used = 0.0
        let top = entries.map { e -> Double in
            let pct = max(0, min(e.percent, 100 - used))
            used += pct
            return pct
        }
        return [ShareTick(date: date, top: top, other: max(0, 100 - used))]
    }

    /// Fallback used only right after startup before the first 1-minute interval exists.
    private func recomputeFromInitialSnapshot(_ snap: RawSnapshot) {
        var cpuByName: [String: Double] = [:]
        var ramByName: [String: UInt64] = [:]
        for p in snap.ps.values {
            if p.pcpu > 0 { cpuByName[p.name, default: 0] += p.pcpu }
            if p.ramBytes > 0 { ramByName[p.name, default: 0] += p.ramBytes }
        }

        let cpuTotal = cpuByName.values.reduce(0, +)
        let topCPU = cpuByName.sorted { $0.value > $1.value }.prefix(10)
        cpu = topCPU.map { name, pcpu in
            let pct = pcpu / cores
            let share = cpuTotal > 0 ? pcpu / cpuTotal * 100 : 0
            let s = String(format: "%.1f%%", pct)
            return TopEntry(name: name, now: s, avg: s, p90: s, percent: share)
        }
        load = topCPU.map { name, pcpu in
            let l = String(format: "%.2f", pcpu / 100.0)
            let share = cpuTotal > 0 ? pcpu / cpuTotal * 100 : 0
            return TopEntry(name: name, now: l, avg: l, p90: l, percent: share)
        }
        cpuHistory = Self.snapshotTick(date: snap.wallDate, entries: cpu)
        loadHistory = cpuHistory

        let totalRam = Double(ramTotal)
        let topRAM = ramByName.sorted { $0.value > $1.value }.prefix(10)
        ram = topRAM.map { name, bytes in
            let s = human(Double(bytes))
            return TopEntry(name: name, now: s, avg: s, p90: s, percent: totalRam > 0 ? Double(bytes) / totalRam * 100 : 0)
        }
        let topRamBytes = topRAM.map { Double($0.value) }
        let ramDenom = max(Double(snap.ramUsed), topRamBytes.reduce(0, +))
        if ramDenom > 0 {
            var used = 0.0
            let top = topRamBytes.map { b -> Double in
                let pct = max(0, min(b / ramDenom * 100, 100 - used))
                used += pct
                return pct
            }
            ramHistory = [ShareTick(date: snap.wallDate, top: top, other: max(0, 100 - used))]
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
            let list = byName.sorted { $0.value > $1.value }.prefix(5).map { name, bytes in
                let s = human(Double(bytes), base: 1000)
                return TopEntry(name: name, now: "–", avg: s, p90: "–", percent: total > 0 ? Double(bytes) / total * 100 : 0)
            }
            return (list, Self.snapshotTick(date: snap.wallDate, entries: list))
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

    /// Running processes that a table row with this name stands for.
    static func processes(named name: String) -> [(pid: Int32, path: String)] {
        guard let out = runTool("/bin/ps", ["-axo", "pid=,comm="]) else { return [] }
        return out.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2, let pid = Int32(parts[0]) else { return nil }
            let path = parts[1].trimmingCharacters(in: .whitespaces)
            return processName(from: path) == name ? (pid, path) : nil
        }
    }

    private static func samplePS() -> [Int32: PsProc] {
        guard let out = runTool("/bin/ps", ["-axo", "pid=,pcpu=,rss=,time=,comm="]) else { return [:] }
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
            var usage = rusage_info_v6()
            let readable = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
            } == 0
            result[pid] = PsProc(name: name, pcpu: pcpu, ramBytes: readable ? usage.ri_phys_footprint : rssKB * 1024, cpuSeconds: cpuSecs,
                                 joules: readable ? Double(usage.ri_energy_nj) / 1e9 : nil)
        }
        return result
    }

    private static func sampleNet(psMap: [Int32: PsProc]) -> [Int32: (name: String, rx: UInt64, tx: UInt64)] {
        guard let out = runTool("/usr/bin/nettop", ["-P", "-L", "1", "-n", "-J", "bytes_in,bytes_out"]) else { return [:] }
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

/// Runs a command line tool and returns its output. Blocks until it exits.
func runTool(_ path: String, _ args: [String]) -> String? {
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
