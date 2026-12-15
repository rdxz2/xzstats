import AppKit

/// Simple 30-minute historical line/area chart drawn with CoreGraphics.
/// Only redrawn while the popup is open.
private final class GraphView: NSView {
    struct Series {
        let points: [(t: Double, v: Double)]
        let color: NSColor
        let label: String?
    }

    var series: [Series] = []
    var maxY: Double = 100
    var now: Double = 0
    var maxLabel = ""
    var midLabel = ""

    override var intrinsicContentSize: NSSize { NSSize(width: 260, height: 108) }

    override func draw(_ dirtyRect: NSRect) {
        // Card background
        let bg = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        NSColor.textBackgroundColor.withAlphaComponent(0.45).setFill()
        bg.fill()
        NSColor.separatorColor.withAlphaComponent(0.6).setStroke()
        bg.lineWidth = 1
        bg.stroke()

        let plot = NSRect(x: 8, y: 18, width: bounds.width - 16, height: bounds.height - 36)
        guard plot.width > 0, plot.height > 0, maxY > 0 else { return }

        // Gridlines (0%, 50%, 100% horizontal; -15m vertical)
        let grid = NSBezierPath()
        for frac in [0.0, 0.5, 1.0] {
            let y = plot.minY + plot.height * frac
            grid.move(to: NSPoint(x: plot.minX, y: y))
            grid.line(to: NSPoint(x: plot.maxX, y: y))
        }
        let midX = plot.minX + plot.width * 0.5
        grid.move(to: NSPoint(x: midX, y: plot.minY))
        grid.line(to: NSPoint(x: midX, y: plot.maxY))
        NSColor.separatorColor.withAlphaComponent(0.35).setStroke()
        grid.lineWidth = 0.5
        grid.stroke()

        // Plot each series, splitting segments on gaps > 30s (e.g. sleep/lock)
        let window = Metrics.historyWindow
        let startT = now - window
        for s in series {
            var segments: [[NSPoint]] = []
            var seg: [NSPoint] = []
            var prevT: Double?
            for p in s.points {
                if let pt = prevT, p.t - pt > 30 {
                    if !seg.isEmpty { segments.append(seg); seg = [] }
                }
                let nx = min(max((p.t - startT) / window, 0), 1)
                let ny = min(max(p.v / maxY, 0), 1)
                seg.append(NSPoint(x: plot.minX + nx * plot.width, y: plot.minY + ny * plot.height))
                prevT = p.t
            }
            if !seg.isEmpty { segments.append(seg) }

            for pts in segments {
                if pts.count == 1 {
                    let dot = NSBezierPath(ovalIn: NSRect(x: pts[0].x - 2, y: pts[0].y - 2, width: 4, height: 4))
                    s.color.setFill()
                    dot.fill()
                    continue
                }
                let line = NSBezierPath()
                line.move(to: pts[0])
                for p in pts.dropFirst() { line.line(to: p) }

                let fill = line.copy() as! NSBezierPath
                fill.line(to: NSPoint(x: pts.last!.x, y: plot.minY))
                fill.line(to: NSPoint(x: pts.first!.x, y: plot.minY))
                fill.close()
                s.color.withAlphaComponent(0.14).setFill()
                fill.fill()

                s.color.setStroke()
                line.lineWidth = 1.5
                line.lineJoinStyle = .round
                line.lineCapStyle = .round
                line.stroke()
            }
        }

        // Axis & legend labels
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 9, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        drawLabel(maxLabel, at: NSPoint(x: plot.maxX, y: plot.maxY + 3), alignRight: true, attrs: attrs)
        drawLabel(midLabel, at: NSPoint(x: plot.maxX, y: plot.minY + plot.height * 0.5 + 2), alignRight: true, attrs: attrs)
        drawLabel("-30m", at: NSPoint(x: plot.minX, y: 3), alignRight: false, attrs: attrs)
        drawLabel("-15m", at: NSPoint(x: midX - 12, y: 3), alignRight: false, attrs: attrs)
        drawLabel("now", at: NSPoint(x: plot.maxX, y: 3), alignRight: true, attrs: attrs)

        var lx = plot.minX
        for s in series {
            guard let label = s.label else { continue }
            var legendAttrs = attrs
            legendAttrs[.foregroundColor] = s.color
            let str = NSAttributedString(string: label, attributes: legendAttrs)
            str.draw(at: NSPoint(x: lx, y: plot.maxY + 3))
            lx += str.size().width + 10
        }
    }

    private func drawLabel(_ text: String, at pt: NSPoint, alignRight: Bool, attrs: [NSAttributedString.Key: Any]) {
        guard !text.isEmpty else { return }
        let str = NSAttributedString(string: text, attributes: attrs)
        let x = alignRight ? pt.x - str.size().width : pt.x
        str.draw(at: NSPoint(x: x, y: pt.y))
    }
}

/// Manages the single reusable popover shown when clicking a menu bar widget.
final class PopupController: NSObject, NSPopoverDelegate {
    private let popover = NSPopover()
    private let titleLabel = NSTextField(labelWithString: "")
    private let graphView = GraphView()
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let stack: NSStackView
    private let onSettings: () -> Void
    private var globalMonitor: Any?

    private(set) var currentMetric: Metric?
    var isOpen: Bool { popover.isShown }

    init(onSettings: @escaping () -> Void) {
        self.onSettings = onSettings
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        detailLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.preferredMaxLayoutWidth = 260

        stack = NSStackView()
        super.init()

        let settingsBtn = iconButton("gearshape", tooltip: "Settings…", action: #selector(openSettings))
        let quitBtn = iconButton("power", tooltip: "Quit xzstats", action: #selector(quitApp))

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [titleLabel, spacer, settingsBtn, quitBtn])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        stack.addArrangedSubview(header)
        stack.addArrangedSubview(graphView)
        stack.addArrangedSubview(detailLabel)

        header.widthAnchor.constraint(equalToConstant: 260).isActive = true

        let vc = NSViewController()
        vc.view = stack
        popover.contentViewController = vc
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
    }

    func toggle(_ metric: Metric, relativeTo button: NSStatusBarButton, metrics: Metrics, bits: Bool) {
        if popover.isShown && currentMetric == metric {
            close()
            return
        }
        if popover.isShown { popover.performClose(nil) }
        currentMetric = metric
        update(metrics: metrics, bits: bits)
        stack.layoutSubtreeIfNeeded()
        popover.contentSize = stack.fittingSize
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // Transient popover on an accessory app needs a global click monitor to dismiss reliably.
        if globalMonitor == nil {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                self?.close()
            }
        }
    }

    func update(metrics: Metrics, bits: Bool) {
        guard let m = currentMetric else { return }
        titleLabel.stringValue = m.title
        detailLabel.stringValue = metrics.text(m, detail: true, bits: bits)

        let hasGraph = m != .disk
        graphView.isHidden = !hasGraph
        guard hasGraph else { return }

        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        let cutoff = now - Metrics.historyWindow
        graphView.now = now

        switch m {
        case .cpu:
            graphView.series = [.init(points: metrics.cpuHistory.points(since: cutoff), color: .systemBlue, label: nil)]
            graphView.maxY = 100
            graphView.maxLabel = "100%"
            graphView.midLabel = "50%"
        case .load:
            let pts = metrics.loadHistory.points(since: cutoff)
            let peak = pts.map(\.v).max() ?? 0
            let top = max(1.0, ceil(peak * 1.15 * 2) / 2)
            graphView.series = [.init(points: pts, color: .systemPurple, label: nil)]
            graphView.maxY = top
            graphView.maxLabel = String(format: "%.1f", top)
            graphView.midLabel = String(format: "%.1f", top / 2)
        case .ram:
            let top = Double(metrics.ramTotal)
            graphView.series = [.init(points: metrics.ramHistory.points(since: cutoff), color: .systemGreen, label: nil)]
            graphView.maxY = top
            graphView.maxLabel = human(top)
            graphView.midLabel = human(top / 2)
        case .swap:
            let pts = metrics.swapHistory.points(since: cutoff)
            let peak = pts.map(\.v).max() ?? 0
            let top = max(Double(metrics.swapTotal), peak, 1024 * 1024)
            graphView.series = [.init(points: pts, color: .systemOrange, label: nil)]
            graphView.maxY = top
            graphView.maxLabel = human(top)
            graphView.midLabel = human(top / 2)
        case .net:
            let k = bits ? 8.0 : 1.0
            let downPts = metrics.downHistory.points(since: cutoff)
            let upPts = metrics.upHistory.points(since: cutoff)
            let peak = max(downPts.map(\.v).max() ?? 0, upPts.map(\.v).max() ?? 0)
            let top = max(peak * 1.15, 1000)
            graphView.series = [
                .init(points: downPts, color: .systemBlue, label: "↓ Down"),
                .init(points: upPts, color: .systemOrange, label: "↑ Up"),
            ]
            graphView.maxY = top
            graphView.maxLabel = human(top * k, base: 1000, bits: bits) + "/s"
            graphView.midLabel = human(top * k / 2, base: 1000, bits: bits) + "/s"
        case .disk:
            break
        }
        graphView.needsDisplay = true
    }

    func close() {
        popover.performClose(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        currentMetric = nil
        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
    }

    private func iconButton(_ symbol: String, tooltip: String, action: Selector) -> NSButton {
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)!
        let btn = NSButton(image: img, target: self, action: action)
        btn.isBordered = false
        btn.toolTip = tooltip
        btn.contentTintColor = .secondaryLabelColor
        return btn
    }

    @objc private func openSettings() {
        close()
        onSettings()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
