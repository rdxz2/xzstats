import AppKit

final class StatusController: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let metrics = Metrics()
    private let menu = NSMenu()
    private var detailItems: [Metric: NSMenuItem] = [:]
    private var timer: DispatchSourceTimer?
    private var menuOpen = false
    private var pauseReasons = Set<String>()
    private var settingsWindow: SettingsWindowController?

    // cached settings, refreshed by reloadSettings()
    private var shown: [Metric] = []
    private var shownSet = Set<Metric>()
    private var bits = false
    private var interval = 2

    func start() {
        item.button!.font = .monospacedSystemFont(ofSize: 12, weight: .regular)

        for m in Metric.allCases {
            let mi = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            mi.isEnabled = false
            detailItems[m] = mi
            menu.addItem(mi)
        }
        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(NSMenuItem(title: "Quit xzstats", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.delegate = self
        item.menu = menu

        // Pause sampling whenever nobody can see the bar: sleep, display off, locked screen.
        let ws = NSWorkspace.shared.notificationCenter
        let dn = DistributedNotificationCenter.default()
        for (name, reason, pause) in [
            (NSWorkspace.willSleepNotification, "sleep", true), (NSWorkspace.didWakeNotification, "sleep", false),
            (NSWorkspace.screensDidSleepNotification, "screen", true), (NSWorkspace.screensDidWakeNotification, "screen", false),
        ] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.setPaused(reason, pause) }
        }
        for (name, pause) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            dn.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in self?.setPaused("lock", pause) }
        }

        reloadSettings()
    }

    /// Re-read settings, rebuild the timer, refresh the bar. Called at start and on every settings change.
    func reloadSettings() {
        shown = Metric.allCases.filter { Settings.shown($0) }
        shownSet = Set(shown)
        bits = Settings.netBits
        interval = Settings.interval
        metrics.sample(shownSet) // prime rate-based metrics
        updateTitle()
        schedule()
    }

    private func setPaused(_ reason: String, _ paused: Bool) {
        if paused { pauseReasons.insert(reason) } else { pauseReasons.remove(reason) }
        schedule()
        if !paused && pauseReasons.isEmpty { tick() }
    }

    private func schedule() {
        timer?.cancel()
        timer = nil
        guard pauseReasons.isEmpty else { return }
        let t = DispatchSource.makeTimerSource(queue: .main)
        // 10% leeway lets the kernel coalesce our wakeups with other work
        t.schedule(deadline: .now() + .seconds(interval), repeating: .seconds(interval), leeway: .milliseconds(interval * 100))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func tick() {
        metrics.sample(menuOpen ? Set(Metric.allCases) : shownSet)
        updateTitle()
        if menuOpen { updateDetails() }
    }

    private func updateTitle() {
        let text = shown.isEmpty ? "xzstats" : shown.map { metrics.text($0, detail: false, bits: bits) }.joined(separator: " │ ")
        let button = item.button!
        if button.title != text { button.title = text } // skip redraw when unchanged
    }

    private func updateDetails() {
        for m in Metric.allCases {
            detailItems[m]!.title = "\(m.title): " + metrics.text(m, detail: true, bits: bits)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        metrics.sample(Set(Metric.allCases))
        updateDetails()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
    }

    @objc private func openSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(onChange: { [weak self] in self?.reloadSettings() },
                                                      onClose: { [weak self] in self?.settingsWindow = nil })
        }
        settingsWindow!.show()
    }
}
