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
    private static let d = UserDefaults.standard

    static func registerDefaults() {
        var defaults: [String: Any] = [
            "interval": 2,
            "netBits": false,
            "menuBar": true,
            "menuBarGraphs": true,
            "dockStats": true,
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

    static var netBits: Bool {
        get { d.bool(forKey: "netBits") }
        set { d.set(newValue, forKey: "netBits") }
    }

    static var menuBar: Bool {
        get { d.bool(forKey: "menuBar") }
        set { d.set(newValue, forKey: "menuBar") }
    }

    static var menuBarGraphs: Bool {
        get { d.bool(forKey: "menuBarGraphs") }
        set { d.set(newValue, forKey: "menuBarGraphs") }
    }

    static var dockStats: Bool {
        get { d.bool(forKey: "dockStats") }
        set { d.set(newValue, forKey: "dockStats") }
    }

    static func shown(_ m: Metric) -> Bool { d.bool(forKey: "show_" + m.rawValue) }
    static func setShown(_ m: Metric, _ on: Bool) { d.set(on, forKey: "show_" + m.rawValue) }
}
