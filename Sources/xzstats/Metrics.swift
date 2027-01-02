import Darwin
import Foundation

/// `pad` = fixed width output (for the menu bar) so the text never changes length between samples.
func human(_ v: Double, base: Double = 1024, bits: Bool = false, pad: Bool = false) -> String {
    let units = bits ? ["b ", "Kb", "Mb", "Gb", "Tb"] : ["B", "K", "M", "G", "T"]
    var v = v
    var i = 0
    while v >= 1000 && i < units.count - 1 { // < 1000 so the number always fits 3 digits + 1 decimal
        v /= base
        i += 1
    }
    let num = String(format: i == 0 ? (pad ? "%5.0f" : "%.0f") : (pad ? "%5.1f" : "%.1f"), v)
    return num + (pad ? units[i] : units[i].trimmingCharacters(in: .whitespaces))
}

/// Fixed-capacity ring buffer storing (uptimeSeconds, value) samples. O(1) append, zero allocations after init.
struct RingBuffer {
    private var buf: [(t: Double, v: Double)]
    private var head = 0
    private(set) var count = 0

    init(capacity: Int = 150) {
        buf = Array(repeating: (0, 0), count: capacity)
    }

    mutating func append(_ t: Double, _ v: Double) {
        buf[head] = (t, v)
        head = (head + 1) % buf.count
        if count < buf.count { count += 1 }
    }

    /// Returns all points with `t >= cutoff` in chronological order.
    func points(since cutoff: Double) -> [(t: Double, v: Double)] {
        guard count > 0 else { return [] }
        let start = (head - count + buf.count) % buf.count
        var out: [(t: Double, v: Double)] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let p = buf[(start + i) % buf.count]
            if p.t >= cutoff { out.append(p) }
        }
        return out
    }
}

/// Raw samples for the views up to 5 minutes plus one average per minute for the last 24 hours (in memory only).
/// The two use different clocks: raw samples use uptime, minutes use a clock that keeps running during sleep.
struct MetricHistory {
    private static let bucket: Double = 60

    private var recent: RingBuffer
    /// Sampled once a minute, so every range reads the minute averages.
    private let perMinute: Bool
    private var minutes = RingBuffer(capacity: 1440)
    private var bucketStart = 0.0
    private var sum = 0.0
    private var n = 0.0

    /// The default holds 5 minutes of samples at the 1s interval.
    init(capacity: Int = 330, perMinute: Bool = false) {
        recent = RingBuffer(capacity: capacity)
        self.perMinute = perMinute
    }

    func usesRawSamples(_ range: GraphRange) -> Bool { range.usesRawSamples && !perMinute }

    /// Seconds on a monotonic clock that includes time asleep, so "-8h" really means 8 hours ago.
    static func clock() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }

    mutating func append(_ t: Double, _ v: Double, clock: Double) {
        recent.append(t, v)
        if n > 0 && clock - bucketStart >= Self.bucket {
            minutes.append(bucketStart, sum / n)
            sum = 0
            n = 0
        }
        if n == 0 { bucketStart = clock }
        sum += v
        n += 1
    }

    func points(since cutoff: Double) -> [(t: Double, v: Double)] { recent.points(since: cutoff) }

    /// Points for a popup graph. `now` is the right edge, on the same clock as the points.
    func points(range: GraphRange) -> (points: [(t: Double, v: Double)], now: Double) {
        if usesRawSamples(range) {
            let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
            return (recent.points(since: now - Double(range.rawValue)), now)
        }
        let now = Self.clock()
        let current = n > 0 ? [(t: bucketStart, v: sum / n)] : []
        return ((minutes.points(since: now - Double(range.rawValue)) + current), now)
    }
}

/// Reads system stats. Only the metrics passed to `sample` are read; the rest cost nothing.
/// Rate-based values (cpu, net) are nil until two consecutive samples exist.
final class Metrics {
    static let historyWindow: Double = 120 // 2 minutes

    /// Top of a power graph in watts: steps of 10, at least 10 so small changes at idle do not look like spikes.
    static func powerCap(_ points: [(t: Double, v: Double)]) -> Double {
        max(10, ceil((points.map(\.v).max() ?? 0) * 1.15 / 10) * 10)
    }

    private let host = mach_host_self()
    private var pageSize: vm_size_t = 0

    let cores = ProcessInfo.processInfo.activeProcessorCount
    let ramTotal = ProcessInfo.processInfo.physicalMemory

    var cpu: Double?
    var load = [0.0, 0.0, 0.0]
    var ramUsed: UInt64 = 0
    var swapUsed: UInt64 = 0
    var swapTotal: UInt64 = 0
    var diskFree: Int64 = 0
    var diskTotal: Int64 = 0
    var down: Double?
    var up: Double?
    var downTotal: UInt64 = 0
    var upTotal: UInt64 = 0

    private(set) var cpuHistory = MetricHistory()
    private(set) var loadHistory = MetricHistory()
    private(set) var ramHistory = MetricHistory()
    private(set) var swapHistory = MetricHistory(capacity: 64) // sampled every 5s
    private(set) var downHistory = MetricHistory()
    private(set) var upHistory = MetricHistory()
    // sampled every minute, so the raw part is not used
    private(set) var chargeHistory = MetricHistory(capacity: 2, perMinute: true)
    private(set) var powerHistory = MetricHistory(capacity: 2, perMinute: true)
    private(set) var pluggedHistory = MetricHistory(capacity: 2, perMinute: true) // 1 = plugged in, 0 = on battery

    let battery = Battery()
    /// `MetricHistory.clock()` of the last battery sample.
    private(set) var batterySampledAt = 0.0

    /// Set by `StatusController` from kernel memory pressure events.
    var pressure = DispatchSource.MemoryPressureEvent.normal

    private var prevTicks: (busy: UInt64, total: UInt64)?
    private var prevNet: [UInt16: (rx: UInt32, tx: UInt32)] = [:]
    private var prevNetTime: UInt64 = 0
    private var lastSwap: UInt64 = 0
    private var lastDisk: UInt64 = 0

    init() {
        host_page_size(host, &pageSize)
    }

    func sample(_ want: Set<Metric>) {
        let now = DispatchTime.now().uptimeNanoseconds
        let t = Double(now) / 1e9
        let clock = MetricHistory.clock()
        if want.contains(.cpu) {
            sampleCPU()
            if let c = cpu { cpuHistory.append(t, c, clock: clock) }
        } else {
            prevTicks = nil; cpu = nil
        }
        if want.contains(.load) {
            getloadavg(&load, 3)
            loadHistory.append(t, load[0], clock: clock)
        }
        if want.contains(.ram) {
            sampleRAM()
            ramHistory.append(t, Double(ramUsed), clock: clock)
        }
        // swap and disk change slowly: refresh at most every 5s / 30s
        if want.contains(.swap) && now - lastSwap >= 5_000_000_000 {
            sampleSwap()
            lastSwap = now
            swapHistory.append(t, Double(swapUsed), clock: clock)
        }
        if want.contains(.disk) && now - lastDisk >= 30_000_000_000 { sampleDisk(); lastDisk = now }
        if want.contains(.net) {
            sampleNet(now)
            if let d = down, let u = up {
                downHistory.append(t, d, clock: clock)
                upHistory.append(t, u, clock: clock)
            }
        } else {
            prevNet.removeAll(keepingCapacity: true); down = nil; up = nil
        }
        if !want.contains(.battery) {
            battery.resetAverage()
            batterySampledAt = 0
        } else if clock - batterySampledAt >= 60 { // this clock runs during sleep, so waking up samples at once
            batterySampledAt = clock
            battery.sample()
            if let r = battery.reading {
                chargeHistory.append(t, Double(r.percent), clock: clock)
                pluggedHistory.append(t, r.pluggedIn ? 1 : 0, clock: clock)
            }
            if let watts = battery.averageWatts { powerHistory.append(t, watts, clock: clock) }
        }
    }

    private func sampleCPU() {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        precondition(r == KERN_SUCCESS, "host_statistics failed: \(r)")
        let t = info.cpu_ticks // user, system, idle, nice
        let busy = UInt64(t.0) + UInt64(t.1) + UInt64(t.3)
        let total = busy + UInt64(t.2)
        if let p = prevTicks, total > p.total {
            cpu = Double(busy - p.busy) / Double(total - p.total) * 100
        }
        prevTicks = (busy, total)
    }

    private func sampleRAM() {
        var s = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let r = withUnsafeMutablePointer(to: &s) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        precondition(r == KERN_SUCCESS, "host_statistics64 failed: \(r)")
        // Same formula as Activity Monitor: app memory + wired + compressed
        let pages = UInt64(s.internal_page_count) - UInt64(s.purgeable_count) + UInt64(s.wire_count) + UInt64(s.compressor_page_count)
        ramUsed = pages * UInt64(pageSize)
    }

    /// Also called by the RAM popup, which shows swap even when the swap metric is off.
    func sampleSwap() {
        var x = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        let r = sysctlbyname("vm.swapusage", &x, &size, nil, 0)
        precondition(r == 0, "sysctl vm.swapusage failed")
        swapUsed = x.xsu_used
        swapTotal = x.xsu_total
    }

    private func sampleDisk() {
        // statfs is a single cheap syscall. (URLResourceValues "important usage" goes through CacheDelete IPC, ~20ms per call.)
        var fs = statfs()
        precondition(statfs("/", &fs) == 0, "statfs failed")
        diskFree = Int64(fs.f_bavail) * Int64(fs.f_bsize)
        diskTotal = Int64(fs.f_blocks) * Int64(fs.f_bsize)
    }

    private func sampleNet(_ now: UInt64) {
        var head: UnsafeMutablePointer<ifaddrs>?
        precondition(getifaddrs(&head) == 0, "getifaddrs failed")
        defer { freeifaddrs(head) }
        var rxDelta: UInt64 = 0
        var txDelta: UInt64 = 0
        var havePrev = false
        var p = head
        while let a = p?.pointee {
            p = a.ifa_next
            // en* = Wi-Fi / ethernet / thunderbolt. Skips lo0 and VPN/virtual interfaces that would double count.
            guard let addr = a.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
                  a.ifa_flags & UInt32(IFF_UP) != 0,
                  String(cString: a.ifa_name).hasPrefix("en") else { continue }
            let index = addr.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { $0.pointee.sdl_index }
            let data = a.ifa_data.assumingMemoryBound(to: if_data.self).pointee
            // if_data counters are 32 bit and wrap, so use wrapping subtraction
            if let old = prevNet[index] {
                rxDelta += UInt64(data.ifi_ibytes &- old.rx)
                txDelta += UInt64(data.ifi_obytes &- old.tx)
                havePrev = true
            }
            prevNet[index] = (data.ifi_ibytes, data.ifi_obytes)
        }
        downTotal += rxDelta
        upTotal += txDelta
        if havePrev {
            let secs = Double(now - prevNetTime) / 1e9
            down = Double(rxDelta) / secs
            up = Double(txDelta) / secs
        }
        prevNetTime = now
    }

    /// One line of text for a metric. `detail` = long form for the menu, else fixed-width compact form for the bar.
    func text(_ m: Metric, detail: Bool, bits: Bool) -> String {
        let pad = !detail
        switch m {
        case .cpu:
            guard let c = cpu else { return detail ? "–" : "  –%" }
            return detail ? String(format: "%.1f%% (%d cores)", c, cores) : String(format: "%3.0f%%", c)
        case .load:
            return detail ? String(format: "%.2f  %.2f  %.2f  (1/5/15 min)", load[0], load[1], load[2]) : String(format: "%5.2f", load[0])
        case .ram:
            let pct = Double(ramUsed) / Double(ramTotal) * 100
            guard detail else { return human(Double(ramUsed), pad: true) }
            let level = pressure == .critical ? "critical" : pressure == .warning ? "high" : "normal"
            return "\(human(Double(ramUsed))) / \(human(Double(ramTotal))) (\(String(format: "%.0f", pct))%)\n"
                + "pressure \(level) · swap \(human(Double(swapUsed))) / \(human(Double(swapTotal)))"
        case .swap:
            return detail ? "\(human(Double(swapUsed))) / \(human(Double(swapTotal)))" : human(Double(swapUsed), pad: true)
        case .disk:
            guard diskTotal > 0 else { return detail ? "–" : "  –%" }
            let pct = Double(diskTotal - diskFree) / Double(diskTotal) * 100
            return detail ? String(format: "%.0f%% used, ", pct) + "\(human(Double(diskFree))) free of \(human(Double(diskTotal)))" : String(format: "%3.0f%%", pct)
        case .battery:
            if detail { return battery.text() ?? "–" }
            // average only: a single reading is often a short spike, so the first minute shows a dash
            return battery.averageWatts.map { String(format: $0 < 99.95 ? "%4.1fW" : "%4.0fW", $0) } ?? "   –W"
        case .net:
            let k = bits ? 8.0 : 1.0
            let dash = String(repeating: " ", count: bits ? 6 : 5) + "–"
            // In the bar, clamp sub-1KB/s background noise to 0 so idle traffic doesn't trigger redraws.
            let fmt = { (v: Double) -> String in
                let clamped = (!detail && v < 1000) ? 0 : v
                return human(clamped * k, base: 1000, bits: bits, pad: pad)
            }
            let d = down.map(fmt) ?? dash
            let u = up.map(fmt) ?? dash
            return detail ? "↓ \(d)/s  ↑ \(u)/s  (total ↓ \(human(Double(downTotal))) ↑ \(human(Double(upTotal))))" : "↓\(d) ↑\(u)"
        }
    }
}
