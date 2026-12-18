import AppKit
import ServiceManagement

/// The single global settings window. Created on open, released on close.
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let onChange: () -> Void
    private let onClose: () -> Void

    init(onChange: @escaping () -> Void, onClose: @escaping () -> Void) {
        self.onChange = onChange
        self.onClose = onClose
        window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()

        let interval = NSPopUpButton()
        interval.addItems(withTitles: Settings.intervals.map { "\($0) s" })
        interval.selectItem(at: Settings.intervals.firstIndex(of: Settings.interval) ?? 1)
        interval.target = self
        interval.action = #selector(intervalChanged(_:))

        let topInterval = NSPopUpButton()
        topInterval.addItems(withTitles: Settings.topIntervals.map { secs in
            secs >= 60 ? "\(secs) s (\(secs / 60)m)" : "\(secs) s"
        })
        topInterval.selectItem(at: Settings.topIntervals.firstIndex(of: Settings.topInterval) ?? (Settings.topIntervals.count - 1))
        topInterval.target = self
        topInterval.action = #selector(topIntervalChanged(_:))

        let topAlert = NSPopUpButton()
        topAlert.addItems(withTitles: Settings.topAlertTicksOptions.map { n in
            if n == 0 { return "Off" }
            return n == 1 ? "1 tick" : "\(n) ticks"
        })
        topAlert.selectItem(at: Settings.topAlertTicksOptions.firstIndex(of: Settings.topAlertTicks) ?? 3)
        topAlert.target = self
        topAlert.action = #selector(topAlertChanged(_:))

        let unit = NSPopUpButton()
        unit.addItems(withTitles: ["MB/s (bytes)", "Mbps (bits)"])
        unit.selectItem(at: Settings.netBits ? 1 : 0)
        unit.target = self
        unit.action = #selector(unitChanged(_:))

        let login = NSButton(checkboxWithTitle: "Launch at login", target: self, action: #selector(loginChanged(_:)))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off

        let menuBarGraphs = NSButton(checkboxWithTitle: "Show graphs", target: self, action: #selector(menuBarGraphsChanged(_:)))
        menuBarGraphs.state = Settings.menuBarGraphs ? .on : .off

        let metricButtons = Metric.allCases.map { m in
            let b = NSButton(checkboxWithTitle: m.title, target: self, action: #selector(metricChanged(_:)))
            b.identifier = NSUserInterfaceItemIdentifier(m.rawValue)
            b.state = Settings.shown(m) ? .on : .off
            return b
        }
        let metricsList = NSStackView(views: [menuBarGraphs] + metricButtons)
        metricsList.orientation = .vertical
        metricsList.alignment = .leading
        metricsList.spacing = 6
        metricsList.edgeInsets = NSEdgeInsets(top: 0, left: 18, bottom: 0, right: 0)

        let menuCol = NSStackView(views: [NSTextField(labelWithString: "Show in menu bar"), metricsList])
        menuCol.orientation = .vertical
        menuCol.alignment = .leading
        menuCol.spacing = 6

        let rows: [NSView] = [
            NSStackView(views: [NSTextField(labelWithString: "Refresh every"), interval]),
            NSStackView(views: [NSTextField(labelWithString: "Refresh top 10 every"), topInterval]),
            NSStackView(views: [NSTextField(labelWithString: "Alert if in top 1 more than"), topAlert]),
            menuCol,
            NSStackView(views: [NSTextField(labelWithString: "Network unit"), unit]),
            login,
        ]

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)

        window.title = "xzstats Settings"
        window.contentView = stack
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
    }

    func show() {
        NSApp.activate()
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
    }

    @objc private func intervalChanged(_ s: NSPopUpButton) {
        Settings.interval = Settings.intervals[s.indexOfSelectedItem]
        onChange()
    }

    @objc private func topIntervalChanged(_ s: NSPopUpButton) {
        Settings.topInterval = Settings.topIntervals[s.indexOfSelectedItem]
        onChange()
    }

    @objc private func topAlertChanged(_ s: NSPopUpButton) {
        Settings.topAlertTicks = Settings.topAlertTicksOptions[s.indexOfSelectedItem]
        onChange()
    }

    @objc private func unitChanged(_ s: NSPopUpButton) {
        Settings.netBits = s.indexOfSelectedItem == 1
        onChange()
    }

    @objc private func menuBarGraphsChanged(_ s: NSButton) {
        Settings.menuBarGraphs = s.state == .on
        onChange()
    }

    @objc private func metricChanged(_ s: NSButton) {
        // keep at least one metric enabled so Settings stays reachable
        if s.state == .off && Metric.allCases.filter({ Settings.shown($0) }).count == 1 {
            s.state = .on
            NSSound.beep()
            return
        }
        Settings.setShown(Metric(rawValue: s.identifier!.rawValue)!, s.state == .on)
        onChange()
    }

    @objc private func loginChanged(_ s: NSButton) {
        if s.state == .on { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
        // reflect what macOS actually accepted (it may need approval in System Settings)
        s.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }
}
