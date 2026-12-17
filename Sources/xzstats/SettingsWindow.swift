import AppKit
import ApplicationServices
import ServiceManagement

/// The single global settings window. Created on open, released on close.
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let window: NSWindow
    private let onChange: () -> Void
    private let onClose: () -> Void
    private var menuBarGraphsButton: NSButton!
    private var metricButtons: [NSButton] = []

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

        let unit = NSPopUpButton()
        unit.addItems(withTitles: ["MB/s (bytes)", "Mbps (bits)"])
        unit.selectItem(at: Settings.netBits ? 1 : 0)
        unit.target = self
        unit.action = #selector(unitChanged(_:))

        let login = NSButton(checkboxWithTitle: "Launch at login", target: self, action: #selector(loginChanged(_:)))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off

        let dockStats = NSButton(checkboxWithTitle: "Show in Dock (CPU, RAM, NET)", target: self, action: #selector(dockStatsChanged(_:)))
        dockStats.state = Settings.dockStats ? .on : .off

        let menuBar = NSButton(checkboxWithTitle: "Show in menu bar", target: self, action: #selector(menuBarChanged(_:)))
        menuBar.state = Settings.menuBar ? .on : .off

        menuBarGraphsButton = NSButton(checkboxWithTitle: "Show graphs", target: self, action: #selector(menuBarGraphsChanged(_:)))
        menuBarGraphsButton.state = Settings.menuBarGraphs ? .on : .off
        menuBarGraphsButton.isEnabled = Settings.menuBar

        metricButtons = Metric.allCases.map { m in
            let b = NSButton(checkboxWithTitle: m.title, target: self, action: #selector(metricChanged(_:)))
            b.identifier = NSUserInterfaceItemIdentifier(m.rawValue)
            b.state = Settings.shown(m) ? .on : .off
            b.isEnabled = Settings.menuBar
            return b
        }
        let metricsList = NSStackView(views: [menuBarGraphsButton] + metricButtons)
        metricsList.orientation = .vertical
        metricsList.alignment = .leading
        metricsList.spacing = 6
        metricsList.edgeInsets = NSEdgeInsets(top: 0, left: 18, bottom: 0, right: 0)

        let menuCol = NSStackView(views: [menuBar, metricsList])
        menuCol.orientation = .vertical
        menuCol.alignment = .leading
        menuCol.spacing = 6

        let axView: NSView
        if AXIsProcessTrusted() {
            let lbl = NSTextField(labelWithString: "Accessibility: granted. Drag the Dock tiles to move them.")
            lbl.font = .systemFont(ofSize: 11)
            lbl.textColor = .secondaryLabelColor
            axView = lbl
        } else {
            let btn = NSButton(title: "Grant Accessibility…", target: self, action: #selector(requestAX))
            btn.bezelStyle = .rounded
            axView = btn
        }

        let sep = NSBox()
        sep.boxType = .separator

        let rows: [NSView] = [
            NSStackView(views: [NSTextField(labelWithString: "Refresh every"), interval]),
            menuCol,
            NSStackView(views: [NSTextField(labelWithString: "Network unit"), unit]),
            sep,
            dockStats,
            axView,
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
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
    }

    @objc private func intervalChanged(_ s: NSPopUpButton) {
        Settings.interval = Settings.intervals[s.indexOfSelectedItem]
        onChange()
    }

    @objc private func unitChanged(_ s: NSPopUpButton) {
        Settings.netBits = s.indexOfSelectedItem == 1
        onChange()
    }

    @objc private func menuBarChanged(_ s: NSButton) {
        // keep at least one visible surface to open Settings from
        if s.state == .off && (!Settings.dockStats || !AXIsProcessTrusted()) {
            s.state = .on
            NSSound.beep()
            return
        }
        Settings.menuBar = s.state == .on
        menuBarGraphsButton.isEnabled = Settings.menuBar
        metricButtons.forEach { $0.isEnabled = Settings.menuBar }
        onChange()
    }

    @objc private func menuBarGraphsChanged(_ s: NSButton) {
        Settings.menuBarGraphs = s.state == .on
        onChange()
    }

    @objc private func metricChanged(_ s: NSButton) {
        // keep at least one metric enabled when the menu bar item is shown
        if s.state == .off && Metric.allCases.filter({ Settings.shown($0) }).count == 1 {
            s.state = .on
            NSSound.beep()
            return
        }
        Settings.setShown(Metric(rawValue: s.identifier!.rawValue)!, s.state == .on)
        onChange()
    }

    @objc private func dockStatsChanged(_ s: NSButton) {
        if s.state == .off && !Settings.menuBar {
            s.state = .on
            NSSound.beep()
            return
        }
        Settings.dockStats = s.state == .on
        onChange()
    }

    @objc private func requestAX() {
        DockWidgetsController.requestAccessibilityPrompt()
    }

    @objc private func loginChanged(_ s: NSButton) {
        if s.state == .on { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
        // reflect what macOS actually accepted (it may need approval in System Settings)
        s.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }
}
