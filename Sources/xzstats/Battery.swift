import Foundation
import IOKit
import IOKit.ps

/// Battery details for the popup. Read only while a popup is open, never from the background timer.
final class Battery {
    /// Maximum capacity as macOS reports it. The raw registry values do not match System Settings.
    private var health: String?
    private var healthRequested = false

    /// Two lines of text, or nil on a Mac without a battery. (~2ms: one powerd IPC call + one registry read)
    func text() -> String? {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let list = IOPSCopyPowerSourcesList(info).takeRetainedValue() as [CFTypeRef]
        let sources = list.compactMap { IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any] }
        guard let ps = sources.first(where: { $0[kIOPSTypeKey] as? String == kIOPSInternalBatteryType }),
              let percent = ps[kIOPSCurrentCapacityKey] as? Int else { return nil }
        loadHealth()

        let state: String
        if ps[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue {
            state = Self.duration(ps[kIOPSTimeToEmptyKey] as? Int, suffix: "left") ?? "on battery"
        } else if ps[kIOPSIsChargingKey] as? Bool == true {
            state = Self.duration(ps[kIOPSTimeToFullChargeKey] as? Int, suffix: "to full") ?? "charging"
        } else {
            state = "plugged in, not charging"
        }

        var details: [String] = []
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        defer { IOObjectRelease(service) }
        func property(_ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(service, key as CFString, nil, 0)?.takeRetainedValue()
        }
        if let milliwatts = (property("PowerTelemetryData") as? [String: Any])?["SystemLoad"] as? Int, milliwatts > 0 {
            details.append(String(format: "%.1f W", Double(milliwatts) / 1000))
        }
        if let health { details.append("health \(health)") }
        if let cycles = property("CycleCount") as? Int { details.append("\(cycles) cycles") }
        return "\(percent)% · \(state)\n" + details.joined(separator: " · ")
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
