import AppKit

/// High-contrast colors for black-background graphs (Activity Monitor style).
enum GraphColor {
    static let background = NSColor.black
    static let border = NSColor(white: 1, alpha: 0.18)
    static let grid = NSColor(white: 1, alpha: 0.18)
    static let axisText = NSColor(white: 0.72, alpha: 1)
    static let cpu = NSColor(srgbRed: 0.22, green: 0.76, blue: 1.0, alpha: 1)
    static let load = NSColor(srgbRed: 0.78, green: 0.45, blue: 1.0, alpha: 1)
    static let ram = NSColor(srgbRed: 0.19, green: 0.85, blue: 0.36, alpha: 1)
    static let swap = NSColor(srgbRed: 1.0, green: 0.65, blue: 0.10, alpha: 1)
    static let netDown = NSColor(srgbRed: 0.22, green: 0.76, blue: 1.0, alpha: 1)
    static let netUp = NSColor(srgbRed: 1.0, green: 0.34, blue: 0.24, alpha: 1)
}

/// Simple 2-minute historical line/area chart drawn with CoreGraphics.
/// Only redrawn while the popup is open.
private final class GraphView: NSView {
    struct Series {
        let points: [(t: Double, v: Double)]
        let color: NSColor
        let label: String?
        var prefix: String = ""
    }

    var series: [Series] = []
    var maxY: Double = 100
    var now: Double = 0
    var maxLabel = ""
    var midLabel = ""
    var formatValue: (Double) -> String = { String(format: "%.1f", $0) }

    private var hoverX: CGFloat?
    private var trackingArea: NSTrackingArea?

    override var intrinsicContentSize: NSSize { NSSize(width: 304, height: 90) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let ta = trackingArea { removeTrackingArea(ta) }
        let ta = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(ta)
        trackingArea = ta
    }

    override func mouseEntered(with event: NSEvent) { updateHover(with: event) }
    override func mouseMoved(with event: NSEvent) { updateHover(with: event) }
    override func mouseExited(with event: NSEvent) { clearHover() }

    func clearHover() {
        guard hoverX != nil else { return }
        hoverX = nil
        needsDisplay = true
    }

    private func updateHover(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        if hoverX != x {
            hoverX = x
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let bg = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        GraphColor.background.setFill()
        bg.fill()
        GraphColor.border.setStroke()
        bg.lineWidth = 1
        bg.stroke()

        let plot = NSRect(x: 8, y: 16, width: bounds.width - 16, height: bounds.height - 32)
        guard plot.width > 0, plot.height > 0, maxY > 0 else { return }

        // Gridlines (0%, 50%, 100% horizontal; -1m vertical)
        let grid = NSBezierPath()
        for frac in [0.0, 0.5, 1.0] {
            let y = plot.minY + plot.height * frac
            grid.move(to: NSPoint(x: plot.minX, y: y))
            grid.line(to: NSPoint(x: plot.maxX, y: y))
        }
        let midX = plot.minX + plot.width * 0.5
        grid.move(to: NSPoint(x: midX, y: plot.minY))
        grid.line(to: NSPoint(x: midX, y: plot.maxY))
        GraphColor.grid.setStroke()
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
                s.color.withAlphaComponent(0.32).setFill()
                fill.fill()

                s.color.setStroke()
                line.lineWidth = 1.75
                line.lineJoinStyle = .round
                line.lineCapStyle = .round
                line.stroke()
            }
        }

        // Axis & legend labels
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 9, weight: .regular),
            .foregroundColor: GraphColor.axisText,
        ]
        drawLabel(maxLabel, at: NSPoint(x: plot.maxX, y: plot.maxY + 2), alignRight: true, attrs: attrs)
        drawLabel(midLabel, at: NSPoint(x: plot.maxX, y: plot.minY + plot.height * 0.5 + 2), alignRight: true, attrs: attrs)
        drawLabel("-2m", at: NSPoint(x: plot.minX, y: 2), alignRight: false, attrs: attrs)
        drawLabel("-1m", at: NSPoint(x: midX - 9, y: 2), alignRight: false, attrs: attrs)
        drawLabel("now", at: NSPoint(x: plot.maxX, y: 2), alignRight: true, attrs: attrs)

        var lx = plot.minX
        for s in series {
            guard let label = s.label else { continue }
            var legendAttrs = attrs
            legendAttrs[.foregroundColor] = s.color
            let str = NSAttributedString(string: label, attributes: legendAttrs)
            str.draw(at: NSPoint(x: lx, y: plot.maxY + 2))
            lx += str.size().width + 10
        }

        if let hx = hoverX {
            drawHover(at: hx, plot: plot, startT: startT, window: window)
        }
    }

    private func drawHover(at hx: CGFloat, plot: NSRect, startT: Double, window: Double) {
        guard let refPoints = series.first?.points, !refPoints.isEmpty else { return }
        let clampedX = min(max(hx, plot.minX), plot.maxX)
        let hoverT = startT + Double((clampedX - plot.minX) / plot.width) * window
        guard let snapped = refPoints.min(by: { abs($0.t - hoverT) < abs($1.t - hoverT) }) else { return }

        let nx = min(max((snapped.t - startT) / window, 0), 1)
        let px = plot.minX + nx * plot.width

        // Vertical crosshair
        let guide = NSBezierPath()
        guide.move(to: NSPoint(x: px, y: plot.minY))
        guide.line(to: NSPoint(x: px, y: plot.maxY))
        NSColor(white: 1, alpha: 0.45).setStroke()
        guide.lineWidth = 1
        guide.stroke()

        // Dots & value text for each series at snapped timestamp
        let valFont = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .semibold)
        let timeFont = NSFont.monospacedSystemFont(ofSize: 9, weight: .regular)
        let tooltip = NSMutableAttributedString()
        for (i, s) in series.enumerated() {
            guard let pt = s.points.min(by: { abs($0.t - snapped.t) < abs($1.t - snapped.t) }) else { continue }
            let ny = min(max(pt.v / maxY, 0), 1)
            let py = plot.minY + ny * plot.height

            let dot = NSBezierPath(ovalIn: NSRect(x: px - 3, y: py - 3, width: 6, height: 6))
            s.color.setFill()
            dot.fill()
            NSColor.white.setStroke()
            dot.lineWidth = 1
            dot.stroke()

            if i > 0 {
                tooltip.append(NSAttributedString(string: " ", attributes: [.font: valFont]))
            }
            tooltip.append(NSAttributedString(
                string: s.prefix + formatValue(pt.v),
                attributes: [.font: valFont, .foregroundColor: s.color]
            ))
        }

        let age = max(0, Int((now - snapped.t).rounded()))
        let ageText: String
        if age == 0 {
            ageText = "now"
        } else if age < 60 {
            ageText = "-\(age)s"
        } else {
            let m = age / 60, s = age % 60
            ageText = s == 0 ? "-\(m)m" : "-\(m)m\(s)s"
        }
        tooltip.append(NSAttributedString(
            string: " · \(ageText)",
            attributes: [.font: timeFont, .foregroundColor: GraphColor.axisText]
        ))

        let textSize = tooltip.size()
        let padX: CGFloat = 5
        let padY: CGFloat = 2
        let badgeW = ceil(textSize.width) + padX * 2
        let badgeH = ceil(textSize.height) + padY * 2
        var bx = px < plot.midX ? px + 6 : px - badgeW - 6
        bx = min(max(bx, plot.minX + 2), plot.maxX - badgeW - 2)
        let by = plot.maxY - badgeH - 2

        let badge = NSBezierPath(roundedRect: NSRect(x: bx, y: by, width: badgeW, height: badgeH), xRadius: 4, yRadius: 4)
        NSColor(white: 0.1, alpha: 0.92).setFill()
        badge.fill()
        NSColor(white: 1, alpha: 0.28).setStroke()
        badge.lineWidth = 0.75
        badge.stroke()
        tooltip.draw(at: NSPoint(x: bx + padX, y: by + padY))
    }

    private func drawLabel(_ text: String, at pt: NSPoint, alignRight: Bool, attrs: [NSAttributedString.Key: Any]) {
        guard !text.isEmpty else { return }
        let str = NSAttributedString(string: text, attributes: attrs)
        let x = alignRight ? pt.x - str.size().width : pt.x
        str.draw(at: NSPoint(x: x, y: pt.y))
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// One metric card: title, detail value, optional 30m graph, and optional Top 10 table.
private final class MetricCardView: NSView {
    static let cardWidth: CGFloat = 320
    private static let innerWidth: CGFloat = 304
    private static let avgWidth: CGFloat = 50
    private static let p90Width: CGFloat = 50
    private static let pctWidth: CGFloat = 44

    private struct TopRow {
        let stack: NSStackView
        let name: NSTextField
        let avg: NSTextField
        let p90: NSTextField
        let pct: NSTextField
    }

    let metric: Metric
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let graphView = GraphView()
    private let topSection = NSStackView()
    private let topRows: [TopRow]
    private let emptyLabel = NSTextField(labelWithString: "No activity yet")

    init(metric: Metric) {
        self.metric = metric

        func makeCol(_ width: CGFloat, color: NSColor, size: CGFloat = 10) -> NSTextField {
            let f = NSTextField(labelWithString: "")
            f.font = .monospacedSystemFont(ofSize: size, weight: .regular)
            f.textColor = color
            f.alignment = .right
            f.setContentHuggingPriority(.required, for: .horizontal)
            f.setContentCompressionResistancePriority(.required, for: .horizontal)
            f.widthAnchor.constraint(equalToConstant: width).isActive = true
            return f
        }

        let hasTop = metric == .cpu || metric == .load || metric == .ram || metric == .net
        topRows = hasTop ? (0..<10).map { _ in
            let name = NSTextField(labelWithString: "")
            name.font = .systemFont(ofSize: 10.5, weight: .regular)
            name.lineBreakMode = .byTruncatingTail
            name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            name.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let avg = makeCol(Self.avgWidth, color: .secondaryLabelColor)
            let p90 = makeCol(Self.p90Width, color: .secondaryLabelColor)
            let pct = makeCol(Self.pctWidth, color: .labelColor)

            let row = NSStackView(views: [name, avg, p90, pct])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 6
            row.widthAnchor.constraint(equalToConstant: Self.innerWidth).isActive = true
            return TopRow(stack: row, name: name, avg: avg, p90: p90, pct: pct)
        } : []

        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.5).cgColor
        layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.35).cgColor

        let titleLabel = NSTextField(labelWithString: metric.title)
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)

        detailLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.preferredMaxLayoutWidth = Self.innerWidth

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(detailLabel)

        if metric != .disk {
            stack.addArrangedSubview(graphView)
        }

        if hasTop {
            let nameCol = NSTextField(labelWithString: "Process")
            nameCol.font = .systemFont(ofSize: 9.5, weight: .medium)
            nameCol.textColor = .tertiaryLabelColor
            nameCol.setContentHuggingPriority(.defaultLow, for: .horizontal)

            let avgCol = makeCol(Self.avgWidth, color: .tertiaryLabelColor, size: 9.5)
            avgCol.stringValue = "Avg"
            let p90Col = makeCol(Self.p90Width, color: .tertiaryLabelColor, size: 9.5)
            p90Col.stringValue = "P90"
            let pctCol = makeCol(Self.pctWidth, color: .tertiaryLabelColor, size: 9.5)
            pctCol.stringValue = metric == .ram ? "%RAM" : "Share"

            let colHeader = NSStackView(views: [nameCol, avgCol, p90Col, pctCol])
            colHeader.orientation = .horizontal
            colHeader.alignment = .centerY
            colHeader.spacing = 6
            colHeader.widthAnchor.constraint(equalToConstant: Self.innerWidth).isActive = true

            emptyLabel.font = .systemFont(ofSize: 10.5, weight: .regular)
            emptyLabel.textColor = .tertiaryLabelColor

            topSection.orientation = .vertical
            topSection.alignment = .leading
            topSection.spacing = 2
            topSection.addArrangedSubview(colHeader)
            topSection.setCustomSpacing(3, after: colHeader)
            for row in topRows { topSection.addArrangedSubview(row.stack) }
            topSection.addArrangedSubview(emptyLabel)
            stack.addArrangedSubview(topSection)
        }

        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.cardWidth),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func clearHover() {
        graphView.clearHover()
    }

    func update(metrics: Metrics, top: TopProcesses, bits: Bool, now: Double) {
        detailLabel.stringValue = metrics.text(metric, detail: true, bits: bits)

        if metric != .disk {
            let cutoff = now - Metrics.historyWindow
            graphView.now = now
            switch metric {
            case .cpu:
                graphView.series = [.init(points: metrics.cpuHistory.points(since: cutoff), color: GraphColor.cpu, label: nil)]
                graphView.maxY = 100
                graphView.maxLabel = "100%"
                graphView.midLabel = "50%"
                graphView.formatValue = { String(format: "%.1f%%", $0) }
            case .load:
                let pts = metrics.loadHistory.points(since: cutoff)
                let peak = pts.map(\.v).max() ?? 0
                let cap = max(1.0, ceil(peak * 1.15 * 2) / 2)
                graphView.series = [.init(points: pts, color: GraphColor.load, label: nil)]
                graphView.maxY = cap
                graphView.maxLabel = String(format: "%.1f", cap)
                graphView.midLabel = String(format: "%.1f", cap / 2)
                graphView.formatValue = { String(format: "%.2f", $0) }
            case .ram:
                let cap = Double(metrics.ramTotal)
                graphView.series = [.init(points: metrics.ramHistory.points(since: cutoff), color: GraphColor.ram, label: nil)]
                graphView.maxY = cap
                graphView.maxLabel = human(cap)
                graphView.midLabel = human(cap / 2)
                graphView.formatValue = { human($0) }
            case .swap:
                let pts = metrics.swapHistory.points(since: cutoff)
                let peak = pts.map(\.v).max() ?? 0
                let cap = max(Double(metrics.swapTotal), peak, 1024 * 1024)
                graphView.series = [.init(points: pts, color: GraphColor.swap, label: nil)]
                graphView.maxY = cap
                graphView.maxLabel = human(cap)
                graphView.midLabel = human(cap / 2)
                graphView.formatValue = { human($0) }
            case .net:
                let k = bits ? 8.0 : 1.0
                let downPts = metrics.downHistory.points(since: cutoff)
                let upPts = metrics.upHistory.points(since: cutoff)
                let peak = max(downPts.map(\.v).max() ?? 0, upPts.map(\.v).max() ?? 0)
                let cap = max(peak * 1.15, 1000)
                graphView.series = [
                    .init(points: downPts, color: GraphColor.netDown, label: "↓ Down", prefix: "↓"),
                    .init(points: upPts, color: GraphColor.netUp, label: "↑ Up", prefix: "↑"),
                ]
                graphView.maxY = cap
                graphView.maxLabel = human(cap * k, base: 1000, bits: bits) + "/s"
                graphView.midLabel = human(cap * k / 2, base: 1000, bits: bits) + "/s"
                graphView.formatValue = { human($0 * k, base: 1000, bits: bits) + "/s" }
            case .disk:
                break
            }
            graphView.needsDisplay = true
        }

        guard !topRows.isEmpty else { return }
        let entries = top.entries(for: metric)
        emptyLabel.isHidden = !entries.isEmpty
        for (i, row) in topRows.enumerated() {
            if i < entries.count {
                let e = entries[i]
                row.stack.isHidden = false
                row.name.stringValue = e.name
                row.avg.stringValue = e.avg
                row.p90.stringValue = e.p90
                row.pct.stringValue = String(format: "%.1f%%", e.percent)
            } else {
                row.stack.isHidden = true
            }
        }
    }
}

/// Manages the single reusable dashboard popover showing all enabled metrics and their top-10 processes.
final class PopupController: NSObject, NSPopoverDelegate {
    private static let colSpacing: CGFloat = 10
    private static let padding: CGFloat = 12
    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private let popover = NSPopover()
    private let rootStack = NSStackView()
    private let headerStack = NSStackView()
    private let headerWidth: NSLayoutConstraint
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let refreshBtn: NSButton
    private let scrollView = NSScrollView()
    private let scrollWidth: NSLayoutConstraint
    private let scrollHeight: NSLayoutConstraint
    private let docView = FlippedView()
    private let gridStack = NSStackView()
    private let cards: [Metric: MetricCardView]

    private let onSettings: () -> Void
    private let onRefreshTop: () -> Void
    private var globalMonitor: Any?
    private var laidOutMetrics: [Metric] = []
    private weak var anchorView: NSView?
    private weak var dismissedAnchor: NSView?
    private var dismissedAt: CFTimeInterval = 0

    var isOpen: Bool { popover.isShown }

    init(onSettings: @escaping () -> Void, onRefreshTop: @escaping () -> Void) {
        self.onSettings = onSettings
        self.onRefreshTop = onRefreshTop

        var map: [Metric: MetricCardView] = [:]
        for m in Metric.allCases { map[m] = MetricCardView(metric: m) }
        cards = map

        let img = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh top 10")!
        refreshBtn = NSButton(image: img, target: nil, action: #selector(refreshTop))
        refreshBtn.isBordered = false
        refreshBtn.toolTip = "Refresh top 10"
        refreshBtn.contentTintColor = .secondaryLabelColor

        headerWidth = headerStack.widthAnchor.constraint(equalToConstant: MetricCardView.cardWidth)
        scrollWidth = scrollView.widthAnchor.constraint(equalToConstant: MetricCardView.cardWidth)
        scrollHeight = scrollView.heightAnchor.constraint(equalToConstant: 200)

        super.init()
        refreshBtn.target = self

        let titleLabel = NSTextField(labelWithString: "xzstats")
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)

        subtitleLabel.font = .systemFont(ofSize: 11, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let settingsBtn = iconButton("gearshape", tooltip: "Settings…", action: #selector(openSettings))
        let quitBtn = iconButton("power", tooltip: "Quit xzstats", action: #selector(quitApp))

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        for v in [titleLabel, subtitleLabel, spacer, refreshBtn, settingsBtn, quitBtn] {
            headerStack.addArrangedSubview(v)
        }
        headerStack.orientation = .horizontal
        headerStack.alignment = .centerY
        headerStack.spacing = 8
        headerWidth.isActive = true

        gridStack.orientation = .vertical
        gridStack.alignment = .leading
        gridStack.spacing = Self.colSpacing
        gridStack.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(gridStack)
        NSLayoutConstraint.activate([
            gridStack.topAnchor.constraint(equalTo: docView.topAnchor),
            gridStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
        ])

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.autohidesScrollers = true
        scrollView.documentView = docView
        scrollWidth.isActive = true
        scrollHeight.isActive = true

        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 8
        rootStack.edgeInsets = NSEdgeInsets(top: 10, left: Self.padding, bottom: 10, right: Self.padding)
        rootStack.addArrangedSubview(headerStack)
        rootStack.addArrangedSubview(scrollView)

        let vc = NSViewController()
        vc.view = rootStack
        popover.contentViewController = vc
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
    }

    func toggle(shown: [Metric], relativeTo view: NSView, preferredEdge: NSRectEdge = .minY, metrics: Metrics, top: TopProcesses, bits: Bool) {
        if popover.isShown {
            let sameAnchor = anchorView === view
            close()
            if sameAnchor { return }
        }
        let wasDismissedSame = dismissedAnchor === view && (CACurrentMediaTime() - dismissedAt) < 0.5
        dismissedAnchor = nil
        if wasDismissedSame { return }

        anchorView = view
        update(shown: shown, metrics: metrics, top: top, bits: bits)
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: preferredEdge)
        // Transient popover on an accessory app needs a global click monitor to dismiss reliably.
        if globalMonitor == nil {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                guard let self else { return }
                let mouse = NSEvent.mouseLocation
                if let popWin = self.popover.contentViewController?.view.window, popWin.frame.contains(mouse) {
                    return
                }
                if let v = self.anchorView, let win = v.window,
                   win.convertToScreen(v.convert(v.bounds, to: nil)).contains(mouse) {
                    self.dismissedAnchor = v
                    self.dismissedAt = CACurrentMediaTime()
                } else {
                    self.dismissedAnchor = nil
                }
                self.close()
            }
        }
    }

    func update(shown: [Metric], metrics: Metrics, top: TopProcesses, bits: Bool) {
        let cols = shown.count >= 2 ? 2 : 1
        let gridW = CGFloat(cols) * MetricCardView.cardWidth + CGFloat(cols - 1) * Self.colSpacing
        if laidOutMetrics != shown {
            rebuildGrid(shown: shown, gridWidth: gridW)
            laidOutMetrics = shown
        }

        let hasAnyTop = shown.contains { $0 == .cpu || $0 == .load || $0 == .ram || $0 == .net }
        refreshBtn.isHidden = !hasAnyTop
        refreshBtn.isEnabled = !top.isRefreshing
        if hasAnyTop {
            let timeStr = top.lastUpdated.map { Self.timeFmt.string(from: $0) } ?? "…"
            if top.sampleCount > 0 {
                let span = top.windowSeconds >= 60
                    ? "\(Int((top.windowSeconds / 60).rounded()))m"
                    : "\(Int(top.windowSeconds))s"
                subtitleLabel.stringValue = "Top 10 (\(span), \(top.sampleCount) samples) · \(timeStr)"
            } else {
                subtitleLabel.stringValue = "Top 10 (snapshot) · \(timeStr)"
            }
        } else {
            subtitleLabel.stringValue = ""
        }

        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1e9
        for m in shown {
            cards[m]?.update(metrics: metrics, top: top, bits: bits, now: now)
        }

        gridStack.layoutSubtreeIfNeeded()
        let gridSize = gridStack.fittingSize
        docView.frame = NSRect(origin: .zero, size: NSSize(width: gridW, height: gridSize.height))

        let screenH = (NSScreen.main?.visibleFrame.height ?? 800) - 96
        let visibleH = min(gridSize.height, max(240, screenH))
        headerWidth.constant = gridW
        scrollWidth.constant = gridW
        scrollHeight.constant = visibleH
        scrollView.hasVerticalScroller = gridSize.height > visibleH + 1

        rootStack.layoutSubtreeIfNeeded()
        let fit = rootStack.fittingSize
        if popover.contentSize != fit { popover.contentSize = fit }
    }

    private func rebuildGrid(shown: [Metric], gridWidth: CGFloat) {
        for v in gridStack.arrangedSubviews {
            gridStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        var i = 0
        while i < shown.count {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .top
            row.spacing = Self.colSpacing
            row.addArrangedSubview(cards[shown[i]]!)
            if i + 1 < shown.count {
                row.addArrangedSubview(cards[shown[i + 1]]!)
            }
            gridStack.addArrangedSubview(row)
            i += 2
        }
    }

    @objc private func refreshTop() {
        refreshBtn.isEnabled = false
        onRefreshTop()
    }

    func close() {
        popover.performClose(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        anchorView = nil
        for card in cards.values { card.clearHover() }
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
