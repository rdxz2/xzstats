import AppKit

final class StatusController: NSObject {
    private let metrics = Metrics()
    private var items: [Metric: NSStatusItem] = [:] // one menu bar item per metric
    private var popup: PopupController!
    private var timer: DispatchSourceTimer?
    private var pauseReasons = Set<String>()
    private var settingsWindow: SettingsWindowController?

    // cached settings, refreshed by reloadSettings()
    private var shownSet = Set<Metric>()
    private var bits = false
    private var interval = 2

    func start() {
        popup = PopupController(onSettings: { [weak self] in self?.openSettings() })

        // A new status item appears left of the previous ones, so create in reverse to get CPU leftmost.
        for (i, m) in Metric.allCases.enumerated().reversed() {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            let btn = item.button!
            btn.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            btn.target = self
            btn.action = #selector(itemClicked(_:))
            btn.tag = i
            btn.sendAction(on: [.leftMouseDown, .rightMouseDown])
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
        if popup.isOpen {
            if let m = popup.currentMetric, !shownSet.contains(m) {
                popup.close()
            } else {
                popup.update(metrics: metrics, bits: bits)
            }
        }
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
        metrics.sample(shownSet)
        updateTitle()
        if popup.isOpen { popup.update(metrics: metrics, bits: bits) }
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

    @objc private func itemClicked(_ sender: NSStatusBarButton) {
        let m = Metric.allCases[sender.tag]
        popup.toggle(m, relativeTo: sender, metrics: metrics, bits: bits)
    }

    private func openSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(onChange: { [weak self] in self?.reloadSettings() },
                                                      onClose: { [weak self] in self?.settingsWindow = nil })
        }
        settingsWindow!.show()
    }
}
