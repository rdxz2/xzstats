import AppKit

final class StatusController: NSObject, NSMenuDelegate {
    private let metrics = Metrics()
    private var items: [Metric: NSStatusItem] = [:] // one menu bar item per metric
    private var openMenu: NSMenu?
    private var timer: DispatchSourceTimer?
    private var menuOpen = false
    private var pauseReasons = Set<String>()
    private var settingsWindow: SettingsWindowController?

    // cached settings, refreshed by reloadSettings()
    private var shownSet = Set<Metric>()
    private var bits = false
    private var interval = 2

    func start() {
        // A new status item appears left of the previous ones, so create in reverse to get CPU leftmost.
        for m in Metric.allCases.reversed() {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item.button!.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            item.menu = makeMenu()
            items[m] = item
        }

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
        shownSet = Set(Metric.allCases.filter { Settings.shown($0) })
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
        for m in Metric.allCases {
            let item = items[m]!
            item.isVisible = shownSet.contains(m)
            guard item.isVisible else { continue }
            let text = m.label + metrics.text(m, detail: false, bits: bits)
            if item.button!.title != text { item.button!.title = text } // skip redraw when unchanged
        }
    }

    /// Every item gets its own menu (an NSMenu can only hang off one status item), all with the same content.
    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        for _ in Metric.allCases {
            let mi = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            mi.isEnabled = false
            menu.addItem(mi)
        }
        menu.addItem(.separator())
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)
        menu.addItem(NSMenuItem(title: "Quit xzstats", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.delegate = self
        return menu
    }

    private func updateDetails() {
        for (i, m) in Metric.allCases.enumerated() {
            openMenu!.items[i].title = "\(m.title): " + metrics.text(m, detail: true, bits: bits)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        openMenu = menu
        menuOpen = true
        metrics.sample(Set(Metric.allCases))
        updateDetails()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuOpen = false
        openMenu = nil
    }

    @objc private func openSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(onChange: { [weak self] in self?.reloadSettings() },
                                                      onClose: { [weak self] in self?.settingsWindow = nil })
        }
        settingsWindow!.show()
    }
}
