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

        let unit = NSPopUpButton()
        unit.addItems(withTitles: ["MB/s (bytes)", "Mbps (bits)"])
        unit.selectItem(at: Settings.netBits ? 1 : 0)
        unit.target = self
        unit.action = #selector(unitChanged(_:))

        let login = NSButton(checkboxWithTitle: "Launch at login", target: self, action: #selector(loginChanged(_:)))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off

        let rows: [NSView] = [
            NSStackView(views: [NSTextField(labelWithString: "Refresh every"), interval]),
            NSTextField(labelWithString: "Show in menu bar:"),
        ] + Metric.allCases.map { m in
            let b = NSButton(checkboxWithTitle: m.title, target: self, action: #selector(metricChanged(_:)))
            b.identifier = NSUserInterfaceItemIdentifier(m.rawValue)
            b.state = Settings.shown(m) ? .on : .off
            return b
        } + [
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

    @objc private func metricChanged(_ s: NSButton) {
        // keep at least one item visible, otherwise there is no menu bar item left to open Settings from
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
