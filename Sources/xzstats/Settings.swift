import Foundation

enum Metric: String, CaseIterable {
    case cpu, load, ram, swap, disk, net, battery

    var title: String {
        switch self {
        case .cpu: return "CPU usage"
        case .load: return "CPU load"
        case .ram: return "RAM"
        case .swap: return "Swap"
        case .disk: return "Disk"
        case .net: return "Network"
        case .battery: return "Battery"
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
        case .battery: return "B"
        }
    }
}

/// Time range of the popup graph. Up to 5m shows every sample, longer ones use one average per minute.
enum GraphRange: Int, CaseIterable {
    case twoMinutes = 120, fiveMinutes = 300, halfHour = 1800, hour = 3600, sixHours = 21600, halfDay = 43200, day = 86400

    var title: String {
        switch self {
        case .twoMinutes: return "2m"
        case .fiveMinutes: return "5m"
        case .halfHour: return "30m"
        case .hour: return "1h"
        case .sixHours: return "6h"
        case .halfDay: return "12h"
        case .day: return "24h"
        }
    }

    var usesRawSamples: Bool { rawValue <= 300 }

    /// A longer pause between points (sleep, lock) is drawn as a gap.
    static func maxGap(raw: Bool) -> Double { raw ? 30 : 150 }
}

enum Settings {
    static let intervals = [1, 2, 3, 5]
    static let topIntervals = [10, 30, 60, 300, 600, 1800]
    private static let d = UserDefaults.standard

    static func registerDefaults() {
        var defaults: [String: Any] = [
            "interval": 2,
            "topInterval": 1800,
            "netBits": false,
            "menuBarGraphs": true,
            "graphRange": GraphRange.twoMinutes.rawValue,
            "batteryRange": GraphRange.day.rawValue,
            "topByNow": false,
        ]
        for m in Metric.allCases {
            defaults["show_" + m.rawValue] = m != .battery // macOS has its own battery item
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

    static var netBits: Bool {
        get { d.bool(forKey: "netBits") }
        set { d.set(newValue, forKey: "netBits") }
    }

    static var menuBarGraphs: Bool {
        get { d.bool(forKey: "menuBarGraphs") }
        set { d.set(newValue, forKey: "menuBarGraphs") }
    }

    static var graphRange: GraphRange {
        get { GraphRange(rawValue: d.integer(forKey: "graphRange")) ?? .twoMinutes }
        set { d.set(newValue.rawValue, forKey: "graphRange") }
    }

    /// Separate from `graphRange`: the battery popup defaults to 24h.
    static var batteryRange: GraphRange {
        get { GraphRange(rawValue: d.integer(forKey: "batteryRange")) ?? .day }
        set { d.set(newValue.rawValue, forKey: "batteryRange") }
    }

    /// Rank the top tables by the latest sample instead of the window average.
    static var topByNow: Bool {
        get { d.bool(forKey: "topByNow") }
        set { d.set(newValue, forKey: "topByNow") }
    }

    static func shown(_ m: Metric) -> Bool { d.bool(forKey: "show_" + m.rawValue) }
    static func setShown(_ m: Metric, _ on: Bool) { d.set(on, forKey: "show_" + m.rawValue) }
}
