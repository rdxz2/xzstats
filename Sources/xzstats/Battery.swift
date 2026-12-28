import Foundation
import IOKit
import IOKit.ps

/// Reads the internal battery. Called once a minute while the battery item is on, and while a popup is open.
final class Battery {
    struct Reading {
        let percent: Int
        let pluggedIn: Bool
        let state: String
        let watts: Double?
        let cycles: Int?
        /// Running total of the power draw in mW and the number of readings in it.
        let loadTotal: (sum: Int, count: Int)?
    }

    /// nil on a Mac without a battery.
    private(set) var reading: Reading?
    /// Average power between the last two `sample()` calls. A single reading is often a short spike.
    private(set) var averageWatts: Double?
    private var previousTotal: (sum: Int, count: Int)?

    /// Maximum capacity as macOS reports it. The raw registry values do not match System Settings.
    private var health: String?
    private var healthRequested = false

    /// ~2ms: one powerd IPC call + one registry read.
    func refresh() {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let list = IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef]
        let sources = list.compactMap { IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any] }
        guard let ps = sources.first(where: { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }),
              let percent = ps[kIOPSCurrentCapacityKey] as? Int else {
            reading = nil
            return
        }

        let pluggedIn = ps[kIOPSPowerSourceStateKey] as? String != kIOPSBatteryPowerValue
        let state: String
        if !pluggedIn {
            state = Self.duration(ps[kIOPSTimeToEmptyKey] as? Int, suffix: "left") ?? "on battery"
        } else if ps[kIOPSIsChargingKey] as? Bool == true {
            state = Self.duration(ps[kIOPSTimeToFullChargeKey] as? Int, suffix: "to full") ?? "charging"
        } else {
            state = "plugged in, not charging"
        }

        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        defer { IOObjectRelease(service) }
        func property(_ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(service, key as CFString, nil, 0)?.takeRetainedValue()
        }
        let telemetry = property("PowerTelemetryData") as? [String: Any]
        var loadTotal: (sum: Int, count: Int)?
        if let sum = telemetry?["AccumulatedSystemLoad"] as? Int, let count = telemetry?["SystemLoadAccumulatorCount"] as? Int {
            loadTotal = (sum, count)
        }
        reading = Reading(percent: percent, pluggedIn: pluggedIn, state: state,
                          watts: (telemetry?["SystemLoad"] as? Int).map { Double($0) / 1000 },
                          cycles: property("CycleCount") as? Int, loadTotal: loadTotal)
    }

    /// Refresh and update the average. macOS renews the totals about once a minute.
    func sample() {
        refresh()
        guard let total = reading?.loadTotal else { return }
        if let p = previousTotal, total.count > p.count {
            averageWatts = Double(total.sum - p.sum) / Double(total.count - p.count) / 1000
        }
        previousTotal = total
    }

    func resetAverage() {
        averageWatts = nil
        previousTotal = nil
    }

    /// Two lines of text, or nil on a Mac without a battery.
    func text() -> String? {
        guard let r = reading else { return nil }
        loadHealth()
        var details: [String] = []
        if let watts = averageWatts ?? r.watts, watts > 0 { details.append(String(format: "%.1f W", watts)) }
        if let health { details.append("health \(health)") }
        if let cycles = r.cycles { details.append("\(cycles) cycles") }
        return "\(r.percent)% · \(r.state)\n" + details.joined(separator: " · ")
    }

    private func loadHealth() {
        guard !healthRequested else { return }
        healthRequested = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let out = runTool("/usr/sbin/system_profiler", ["SPPowerDataType"]) ?? ""
            let line = out.split(separator: "\n").first { $0.contains("Maximum Capacity:") }
            let value = line?.split(separator: ":").last?.trimmingCharacters(in: .whitespaces)
            DispatchQueue.main.async { self?.health = value }
        }
    }

    /// macOS reports -1 while it is still calculating.
    private static func duration(_ minutes: Int?, suffix: String) -> String? {
        guard let minutes, minutes > 0 else { return nil }
        return "\(minutes / 60)h \(minutes % 60)m \(suffix)"
    }
}
