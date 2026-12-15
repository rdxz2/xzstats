import AppKit

final class StatusController: NSObject {
    private let metrics = Metrics()
    private lazy var top = TopProcesses(cores: metrics.cores, ramTotal: metrics.ramTotal)
    private let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private var item: NSStatusItem!
    private var popup: PopupController!
    private var timer: DispatchSourceTimer?
    private var pauseReasons = Set<String>()
    private var settingsWindow: SettingsWindowController?

    // cached settings, refreshed by reloadSettings()
    private var shown: [Metric] = []
    private var shownSet = Set<Metric>()
    private var bits = false
    private var interval = 2

    func start() {
        popup = PopupController(
            onSettings: { [weak self] in self?.openSettings() },
            onRefreshTop: { [weak self] in self?.refreshTop() }
        )

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let btn = item.button!
        btn.font = font
        btn.target = self
        btn.action = #selector(itemClicked(_:))
        btn.sendAction(on: [.leftMouseDown, .rightMouseDown])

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
        top.tick(nowUptime: Double(DispatchTime.now().uptimeNanoseconds) / 1e9) { [weak self] in
            self?.updatePopupIfOpen()
        }
    }

    /// Re-read settings, recompute fixed width & hit ranges, rebuild the timer, refresh the bar.
    func reloadSettings() {
        shown = Metric.allCases.filter { Settings.shown($0) }
        shownSet = Set(shown)
        bits = Settings.netBits
        interval = Settings.interval
        updateLayout()
        metrics.sample(shownSet) // prime rate-based metrics
        updateTitle()
        updatePopupIfOpen()
        schedule()
    }

    private func updateLayout() {
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let sepWidth = ("·" as NSString).size(withAttributes: attrs).width
        let segWidths = shown.map { m -> CGFloat in
            let sample: String
            switch m {
            case .cpu, .disk: sample = m.label + "100%"
            case .load: sample = m.label + "99.99"
            case .ram, .swap: sample = m.label + "999.9G"
            case .net: sample = bits ? "↓999.9Kb ↑999.9Kb" : "↓999.9K ↑999.9K"
            }
            return (sample as NSString).size(withAttributes: attrs).width
        }
        let totalTextWidth = segWidths.reduce(0, +) + sepWidth * CGFloat(max(0, shown.count - 1))
        item.length = ceil(totalTextWidth) + 12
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
        top.tick(nowUptime: Double(DispatchTime.now().uptimeNanoseconds) / 1e9) { [weak self] in
            self?.updatePopupIfOpen()
        }
        updatePopupIfOpen()
    }

    private func updateTitle() {
        let text = shown.map { $0.label + metrics.text($0, detail: false, bits: bits) }.joined(separator: "·")
        if item.button!.title != text { item.button!.title = text } // skip redraw when unchanged
    }

    private func updatePopupIfOpen() {
        if popup.isOpen { popup.update(shown: shown, metrics: metrics, top: top, bits: bits) }
    }

    private func refreshTop() {
        top.refreshNow { [weak self] in
            self?.updatePopupIfOpen()
        }
        updatePopupIfOpen()
    }

    @objc private func itemClicked(_ sender: NSStatusBarButton) {
        popup.toggle(shown: shown, relativeTo: sender, metrics: metrics, top: top, bits: bits)
    }

    private func openSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(onChange: { [weak self] in self?.reloadSettings() },
                                                      onClose: { [weak self] in self?.settingsWindow = nil })
        }
        settingsWindow!.show()
    }
}
