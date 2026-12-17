import AppKit

final class StatusController: NSObject {
    private static let sparklineSize = NSSize(width: 28, height: 16)

    private let metrics = Metrics()
    private lazy var top = TopProcesses(cores: metrics.cores, ramTotal: metrics.ramTotal)
    private let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private var items: [Metric: NSStatusItem] = [:]
    private var popup: PopupController!
    private var dockWidgets: DockWidgetsController!
    private var timer: DispatchSourceTimer?
    private var pauseReasons = Set<String>()
    private var settingsWindow: SettingsWindowController?

    // cached settings, refreshed by reloadSettings()
    private var menuBar = true
    private var menuBarGraphs = true
    private var shown: [Metric] = []
    private var dockMetrics: [Metric] = []
    private var sampleSet = Set<Metric>()
    private var dockStats = false
    private var bits = false
    private var interval = 2
    private var popupMetric: Metric?

    func start() {
        popup = PopupController(
            onSettings: { [weak self] in self?.openSettings() },
            onRefreshTop: { [weak self] in self?.refreshTop() }
        )

        dockWidgets = DockWidgetsController { [weak self] metric, view in self?.dockStatsClicked(metric, view) }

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

    /// Re-read settings, sync per-metric status items, rebuild the timer, refresh the bar.
    func reloadSettings() {
        dockStats = Settings.dockStats
        menuBar = Settings.menuBar || !dockStats
        menuBarGraphs = Settings.menuBarGraphs
        shown = menuBar ? Metric.allCases.filter { Settings.shown($0) } : []

        let shownSet = Set(shown)
        for (m, existing) in items where !shownSet.contains(m) {
            NSStatusBar.system.removeStatusItem(existing)
            items.removeValue(forKey: m)
        }
        // Insert in reverse order so new items appear left-to-right in Metric.allCases order.
        for m in shown.reversed() where items[m] == nil {
            let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            statusItem.autosaveName = "xzstats.\(m.rawValue)"
            let btn = statusItem.button!
            btn.font = font
            btn.imagePosition = .imageRight
            btn.imageHugsTitle = true
            btn.target = self
            btn.action = #selector(itemClicked(_:))
            btn.sendAction(on: [.leftMouseDown, .rightMouseDown])
            btn.tag = Metric.allCases.firstIndex(of: m)!
            items[m] = statusItem
        }

        dockMetrics = dockStats ? DockWidgetsController.metrics : []
        sampleSet = shownSet.union(dockMetrics)
        bits = Settings.netBits
        interval = Settings.interval
        updateLayout()
        dockWidgets.configure(enabled: dockStats)
        metrics.sample(sampleSet) // prime rate-based metrics
        updateBar()
        dockWidgets.updateStats(metrics: metrics, bits: bits)
        updatePopupIfOpen()
        schedule()
    }

    private func updateLayout() {
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        for m in shown {
            guard let item = items[m] else { continue }
            let sample: String
            switch m {
            case .cpu, .disk: sample = m.label + "100%"
            case .load: sample = m.label + "99.99"
            case .ram, .swap: sample = m.label + "999.9G"
            case .net: sample = bits ? "↓999.9Kb ↑999.9Kb" : "↓999.9K ↑999.9K"
            }
            let textWidth = ceil((sample as NSString).size(withAttributes: attrs).width)
            if menuBarGraphs && m != .disk {
                item.length = textWidth + Self.sparklineSize.width + 6
            } else {
                item.length = textWidth + 4
                item.button?.image = nil
            }
        }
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
        metrics.sample(sampleSet)
        updateBar()
        dockWidgets.updateStats(metrics: metrics, bits: bits)
        top.tick(nowUptime: Double(DispatchTime.now().uptimeNanoseconds) / 1e9) { [weak self] in
            self?.updatePopupIfOpen()
        }
        updatePopupIfOpen()
    }

    private func updateBar() {
        guard !shown.isEmpty else { return }
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        for m in shown {
            guard let btn = items[m]?.button else { continue }
            let text = m.label + metrics.text(m, detail: false, bits: bits)
            if btn.title != text { btn.title = text } // skip redraw when unchanged
            if menuBarGraphs && m != .disk {
                btn.image = Sparkline.image(for: m, metrics: metrics, now: now, size: Self.sparklineSize)
            }
        }
    }

    private func updatePopupIfOpen() {
        if popup.isOpen, let metric = popupMetric {
            popup.update(shown: [metric], metrics: metrics, top: top, bits: bits)
        }
    }

    private func refreshTop() {
        top.refreshNow { [weak self] in
            self?.updatePopupIfOpen()
        }
        updatePopupIfOpen()
    }

    @objc private func itemClicked(_ sender: NSStatusBarButton) {
        let metric = Metric.allCases[sender.tag]
        popupMetric = metric
        popup.toggle(shown: [metric], relativeTo: sender, preferredEdge: .minY, metrics: metrics, top: top, bits: bits)
    }

    private func dockStatsClicked(_ metric: Metric, _ view: NSView) {
        popupMetric = metric
        popup.toggle(shown: [metric], relativeTo: view, preferredEdge: .maxY, metrics: metrics, top: top, bits: bits)
    }

    private func openSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(onChange: { [weak self] in self?.reloadSettings() },
                                                      onClose: { [weak self] in self?.settingsWindow = nil })
        }
        settingsWindow!.show()
    }
}
