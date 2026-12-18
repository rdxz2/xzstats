import Foundation

enum Metric: String, CaseIterable {
    case cpu, load, ram, swap, disk, net

    var title: String {
        switch self {
        case .cpu: return "CPU usage"
        case .load: return "CPU load"
        case .ram: return "RAM"
        case .swap: return "Swap"
        case .disk: return "Disk"
        case .net: return "Network"
        }
    }
}

extension Metric {
    /// Short prefix shown in the menu bar. Network needs none (the arrows say it).
    var label: String {
        switch self {
        case .cpu: return "C"
        case .load: return "L"
        case .ram: return "R"
        case .swap: return "S"
        case .disk: return "D"
        case .net: return ""
        }
    }
}

enum Settings {
    static let intervals = [1, 2, 3, 5]
    static let topIntervals = [10, 30, 60, 300, 600, 1800]
    static let topAlertTicksOptions = [0, 1, 2, 3, 5, 10, 15, 30]
    private static let d = UserDefaults.standard

    static func registerDefaults() {
        var defaults: [String: Any] = [
            "interval": 2,
            "topInterval": 1800,
            "topAlertTicks": 3,
            "netBits": false,
            "menuBarGraphs": true,
        ]
        for m in Metric.allCases {
            defaults["show_" + m.rawValue] = true
        }
        d.register(defaults: defaults)
    }

    static var interval: Int {
        get { d.integer(forKey: "interval") }
        set { d.set(newValue, forKey: "interval") }
    }

    static var topInterval: Int {
        get { d.integer(forKey: "topInterval") }
        set { d.set(newValue, forKey: "topInterval") }
    }

    static var topAlertTicks: Int {
        get { d.integer(forKey: "topAlertTicks") }
        set { d.set(newValue, forKey: "topAlertTicks") }
    }

    static var netBits: Bool {
        get { d.bool(forKey: "netBits") }
        set { d.set(newValue, forKey: "netBits") }
    }

    static var menuBarGraphs: Bool {
        get { d.bool(forKey: "menuBarGraphs") }
        set { d.set(newValue, forKey: "menuBarGraphs") }
    }

    static func shown(_ m: Metric) -> Bool { d.bool(forKey: "show_" + m.rawValue) }
    static func setShown(_ m: Metric, _ on: Bool) { d.set(on, forKey: "show_" + m.rawValue) }
}
