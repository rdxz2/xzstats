import AppKit

final class StatusController: NSObject {
    private static let sparklineSize = NSSize(width: 28, height: 16)
    /// A graph alone does not redraw an item more often than this (seconds). See `updateBar`.
    private static let graphInterval = 15.0

    private let metrics = Metrics()
    private lazy var top = TopProcesses(cores: metrics.cores, ramTotal: metrics.ramTotal)
    private let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private var items: [Metric: NSStatusItem] = [:]
    private var popup: PopupController!
    private var timer: DispatchSourceTimer?
    private var pressureSource: DispatchSourceMemoryPressure!
    private var sparklineSignatures: [Metric: [Int16]] = [:]
    private var sparklineDrawnAt: [Metric: Double] = [:]
    private var batteryDrawnAt = 0.0
    private var batteryColor: NSColor?
    private var pauseReasons = Set<String>()
    private var settingsWindow: SettingsWindowController?

    // cached settings, refreshed by reloadSettings()
    private var menuBarGraphs = true
    private var shown: [Metric] = []
    private var sampleSet = Set<Metric>()
    private var bits = false
    private var interval = 2
    private var popupMetric: Metric?

    func start() {
        popup = PopupController(
            onSettings: { [weak self] in self?.openSettings() },
            onRefreshTop: { [weak self] in self?.refreshTop() },
            onViewChange: { [weak self] in self?.updatePopupIfOpen() },
            onSortChange: { [weak self] in
                self?.top.rerank()
                self?.updatePopupIfOpen()
            }
        )

        // The kernel sends an event only when the level changes, so there is nothing to poll.
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let r = sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0)
        precondition(r == 0, "sysctl kern.memorystatus_vm_pressure_level failed")
        metrics.pressure = .init(rawValue: UInt(level)) // same values as the event: 1 normal, 2 warning, 4 critical
        pressureSource = DispatchSource.makeMemoryPressureSource(eventMask: .all, queue: .main)
        pressureSource.setEventHandler { [weak self] in
            guard let self else { return }
            self.metrics.pressure = self.pressureSource.data
            self.items[.ram]?.button?.title = "" // force a redraw in the new color
            self.updateBar()
            self.updatePopupIfOpen()
        }
        pressureSource.resume()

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
        top.tick(nowUptime: Double(DispatchTime.now().uptimeNanoseconds) / 1e9, ramUsed: metrics.ramUsed) { [weak self] in
            self?.updatePopupIfOpen()
        }
    }

    /// Re-read settings, sync per-metric status items, rebuild the timer, refresh the bar.
    func reloadSettings() {
        menuBarGraphs = Settings.menuBarGraphs
        shown = Metric.allCases.filter { Settings.shown($0) }
        if shown.isEmpty { shown = [.cpu] }

        let shownSet = Set(shown)
        for (m, existing) in items where !shownSet.contains(m) {
            NSStatusBar.system.removeStatusItem(existing)
            items.removeValue(forKey: m)
            sparklineSignatures[m] = nil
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

        sampleSet = shownSet
        bits = Settings.netBits
        interval = Settings.interval
        top.configure(window: Settings.topInterval)
        updateLayout()
        metrics.sample(sampleSet) // prime rate-based metrics
        updateBar()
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
            case .battery: sample = m.label + "99.9W"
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
                sparklineSignatures[m] = nil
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
        top.tick(nowUptime: Double(DispatchTime.now().uptimeNanoseconds) / 1e9, ramUsed: metrics.ramUsed) { [weak self] in
            self?.updatePopupIfOpen()
        }
        updatePopupIfOpen()
    }

    /// macOS renders the whole item again on any change, and text alone costs as much as text plus graph.
    /// So a graph is updated together with the text, and on its own only every `graphInterval`.
    private func updateBar() {
        guard !shown.isEmpty else { return }
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        for m in shown {
            guard let btn = items[m]?.button else { continue }
            let text = m.label + metrics.text(m, detail: false, bits: bits)
            let textChanged = btn.title != text
            if textChanged { // skip redraw when unchanged
                if m == .ram && metrics.pressure != .normal {
                    // orange, not yellow: yellow is unreadable on a light menu bar
                    let color = metrics.pressure == .critical ? NSColor.systemRed : .systemOrange
                    btn.attributedTitle = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
                } else {
                    btn.title = text
                }
            }
            if m == .battery && btn.image != nil && metrics.batterySampledAt == batteryDrawnAt { continue } // new data once a minute
            let graphDue = textChanged || btn.image == nil || now - (sparklineDrawnAt[m] ?? 0) >= Self.graphInterval
            if menuBarGraphs, graphDue, let sparkline = Sparkline.data(for: m, metrics: metrics, now: now) {
                if m == .battery {
                    batteryDrawnAt = metrics.batterySampledAt
                    if batteryColor != sparkline.series[0].color { sparklineSignatures[m] = nil } // same line, new color
                    batteryColor = sparkline.series[0].color
                }
                let signature = sparkline.signature(size: Self.sparklineSize)
                if !Sparkline.looksSame(sparklineSignatures[m] ?? [], signature) {
                    sparklineSignatures[m] = signature
                    sparklineDrawnAt[m] = now
                    btn.image = sparkline.image(size: Self.sparklineSize)
                }
            }
        }
    }

    private func updatePopupIfOpen() {
        if popup.isOpen, let metric = popupMetric {
            popup.update(shown: [metric], metrics: metrics, top: top, bits: bits)
        }
    }

    private func refreshTop() {
        top.refreshNow(ramUsed: metrics.ramUsed) { [weak self] in
            self?.updatePopupIfOpen()
        }
        updatePopupIfOpen()
    }

    @objc private func itemClicked(_ sender: NSStatusBarButton) {
        let metric = Metric.allCases[sender.tag]
        popupMetric = metric
        popup.toggle(shown: [metric], relativeTo: sender, preferredEdge: .minY, metrics: metrics, top: top, bits: bits)
    }

    private func openSettings() {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(onChange: { [weak self] in self?.reloadSettings() },
                                                      onClose: { [weak self] in self?.settingsWindow = nil })
        }
        settingsWindow!.show()
    }
}
