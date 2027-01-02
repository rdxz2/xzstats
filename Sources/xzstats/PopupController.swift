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
    static let battery = NSColor(white: 0.88, alpha: 1)
    static let power = NSColor(srgbRed: 1.0, green: 0.80, blue: 0.20, alpha: 1)
    static let otherSegment = NSColor(white: 0.48, alpha: 1)

    static func accent(for metric: Metric) -> NSColor {
        switch metric {
        case .cpu, .net: return cpu
        case .load: return load
        case .ram: return ram
        case .swap, .disk: return swap
        case .battery: return battery
        }
    }

    /// Green while plugged in, orange at 20% or less, else neutral.
    static func battery(_ reading: Battery.Reading?) -> NSColor {
        guard let reading else { return battery }
        return reading.pluggedIn ? ram : reading.percent <= 20 ? swap : battery
    }

    /// Opaque monochromatic shades, one per table row, derived from a base color (rank 0 = brightest).
    static func shades(from base: NSColor, count: Int) -> [NSColor] {
        let dark = NSColor(srgbRed: 0.10, green: 0.10, blue: 0.12, alpha: 1)
        return (0..<count).map { i in
            let frac = 0.72 * CGFloat(i) / CGFloat(count - 1)
            return frac == 0 ? base : (base.blended(withFraction: frac, of: dark) ?? base)
        }
    }
}

/// "-18s", "-1m12s", "-3h5m"; "now" below `nowBelow` seconds.
private func formatAge(_ delta: Double, nowBelow: Int = 1) -> String {
    let age = max(0, Int(delta.rounded()))
    if age < nowBelow { return "now" }
    if age < 60 { return "-\(age)s" }
    let (big, small, units) = age < 3600 ? (age / 60, age % 60, ("m", "s")) : (age / 3600, age % 3600 / 60, ("h", "m"))
    return small == 0 ? "-\(big)\(units.0)" : "-\(big)\(units.0)\(small)\(units.1)"
}

/// Clock times in local time.
private func clockFormatter(_ format: String) -> DateFormatter {
    let f = DateFormatter()
    f.dateFormat = format
    return f
}
private let minuteFormat = clockFormatter("HH:mm")
private let secondFormat = clockFormatter("HH:mm:ss")

/// Simple historical line/area chart drawn with CoreGraphics.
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
    var range = GraphRange.twoMinutes
    /// The points are single samples, not minute averages.
    var raw = true
    /// Time spans with a green background (plugged in).
    var shaded: [(from: Double, to: Double)] = []
    var maxLabel = ""
    var midLabel = ""
    var formatValue: (Double) -> String = { String(format: "%.1f", $0) }

    private var hoverX: CGFloat?
    private var trackingArea: NSTrackingArea?

    override var intrinsicContentSize: NSSize { NSSize(width: MetricCardView.innerWidth, height: 90) }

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

        let window = Double(range.rawValue)
        let startT = now - window
        GraphColor.ram.withAlphaComponent(0.28).setFill()
        for span in shaded {
            let x0 = plot.minX + max((span.from - startT) / window, 0) * plot.width
            let x1 = plot.minX + min((span.to - startT) / window, 1) * plot.width
            NSRect(x: x0, y: plot.minY, width: x1 - x0, height: plot.height).fill()
        }

        // Gridlines (0%, 50%, 100% horizontal; half of the range vertical)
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

        // Plot each series, splitting segments on gaps (e.g. sleep/lock)
        for s in series {
            var segments: [[NSPoint]] = []
            var seg: [NSPoint] = []
            var prevT: Double?
            for p in s.points {
                if let pt = prevT, p.t - pt > GraphRange.maxGap(raw: raw) {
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
        drawLabel(formatAge(window), at: NSPoint(x: plot.minX, y: 2), alignRight: false, attrs: attrs)
        drawLabel(formatAge(window / 2), at: NSPoint(x: midX - 9, y: 2), alignRight: false, attrs: attrs)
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
        let age = now - snapped.t
        let time = (raw ? secondFormat : minuteFormat).string(from: Date(timeIntervalSinceNow: -age))
        let tooltip = NSMutableAttributedString(
            string: "\(formatAge(age)) · \(time) · ",
            attributes: [.font: timeFont, .foregroundColor: GraphColor.axisText]
        )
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

/// Historical 100% stacked column timeline for top processes (oldest -> newest, Metabase style).
private final class ShareBarView: NSView {
    struct HoverItem {
        let label: String
        let percent: Double
        let color: NSColor
        let isHovered: Bool
    }

    struct HoverInfo {
        let time: String
        let items: [HoverItem]
        let rowIndex: Int?
        let midX: CGFloat
    }

    private struct Slice {
        let rect: NSRect
        let label: String
        let percent: Double
        let color: NSColor
        let rowIndex: Int?
    }

    var barHeight: CGFloat = 92
    var totalSlots: Int = 30
    var windowDuration: Double = 1800
    var ticks: [ShareTick] = [] { didSet { rebuildLayout() } }
    var topNames: [String] = [] { didSet { rebuildLayout() } }
    var shades: [NSColor] = [] { didSet { rebuildLayout() } }
    var isRAM = false
    var onHover: ((HoverInfo?) -> Void)?

    private var columns: [(rect: NSRect, date: Date, slices: [Slice])] = []
    private var hoveredCol: Int?
    private var hoveredSlice: Int?
    private var trackingArea: NSTrackingArea?

    private var plotRect: NSRect {
        NSRect(x: 28, y: 15, width: max(0, bounds.width - 34), height: max(0, bounds.height - 23))
    }

    override var intrinsicContentSize: NSSize { NSSize(width: MetricCardView.innerWidth, height: barHeight) }

    override func layout() {
        super.layout()
        rebuildLayout()
    }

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
        guard hoveredCol != nil else { return }
        hoveredCol = nil
        hoveredSlice = nil
        needsDisplay = true
        onHover?(nil)
    }

    private func rebuildLayout() {
        let plot = plotRect
        guard plot.width > 0, plot.height > 0, !ticks.isEmpty else {
            columns = []
            needsDisplay = true
            return
        }
        let n = ticks.count
        let slots = max(n, max(1, totalSlots))
        let slotW = plot.width / CGFloat(slots)
        let gap: CGFloat = slots > 1 ? (slotW >= 4 ? 1.5 : (slotW >= 2.5 ? 1 : 0)) : 0
        let startSlot = slots - n
        var cols: [(NSRect, Date, [Slice])] = []
        cols.reserveCapacity(n)

        for (ci, tick) in ticks.enumerated() {
            let slotIdx = startSlot + ci
            let x = plot.minX + CGFloat(slotIdx) * slotW
            let w = (slotIdx == slots - 1 ? plot.maxX - x : slotW - gap)
            let colRect = NSRect(x: x, y: plot.minY, width: max(0.5, w), height: plot.height)
            var slices: [Slice] = []
            var y = plot.minY

            for (ri, pct) in tick.top.enumerated() where pct > 0.05 {
                let h = plot.height * CGFloat(pct / 100.0)
                let color = ri < shades.count ? shades[ri] : GraphColor.otherSegment
                let name = ri < topNames.count ? topNames[ri] : "Process"
                slices.append(Slice(rect: NSRect(x: colRect.minX, y: y, width: colRect.width, height: h), label: name, percent: pct, color: color, rowIndex: ri))
                y += h
            }
            if tick.other > 0.05 {
                let h = max(0, plot.maxY - y)
                slices.append(Slice(rect: NSRect(x: colRect.minX, y: y, width: colRect.width, height: h), label: isRAM ? "Other / System" : "Other", percent: tick.other, color: GraphColor.otherSegment, rowIndex: nil))
            } else if let last = slices.popLast() {
                let snapped = NSRect(x: last.rect.minX, y: last.rect.minY, width: last.rect.width, height: max(0, plot.maxY - last.rect.minY))
                slices.append(Slice(rect: snapped, label: last.label, percent: last.percent, color: last.color, rowIndex: last.rowIndex))
            }
            cols.append((colRect, tick.date, slices))
        }
        columns = cols
        needsDisplay = true
    }

    private func updateHover(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard let ci = columns.firstIndex(where: { pt.x >= $0.rect.minX && pt.x <= $0.rect.maxX + 1.5 }) else {
            clearHover()
            return
        }
        let col = columns[ci]
        let si = col.slices.firstIndex(where: { pt.y >= $0.rect.minY && pt.y <= $0.rect.maxY }) ?? col.slices.indices.last
        guard ci != hoveredCol || si != hoveredSlice else { return }
        hoveredCol = ci
        hoveredSlice = si
        needsDisplay = true

        guard !col.slices.isEmpty else {
            onHover?(nil)
            return
        }
        let items = col.slices.enumerated().map { idx, s in
            HoverItem(label: s.label, percent: s.percent, color: s.color, isHovered: idx == si)
        }
        let rowIdx = si.flatMap { $0 < col.slices.count ? col.slices[$0].rowIndex : nil }
        onHover?(HoverInfo(time: "\(formatAge(-col.date.timeIntervalSinceNow, nowBelow: 5)) · \(minuteFormat.string(from: col.date))", items: items, rowIndex: rowIdx, midX: col.rect.midX))
    }

    override func draw(_ dirtyRect: NSRect) {
        let outer = bounds.insetBy(dx: 0.5, dy: 0.5)
        let bg = NSBezierPath(roundedRect: outer, xRadius: 6, yRadius: 6)
        GraphColor.background.setFill()
        bg.fill()
        GraphColor.border.setStroke()
        bg.lineWidth = 1
        bg.stroke()

        let plot = plotRect
        guard plot.width > 0, plot.height > 0 else { return }

        // Horizontal gridlines (0%, 50%, 100%)
        let grid = NSBezierPath()
        for frac in [0.0, 0.5, 1.0] {
            let y = plot.minY + plot.height * frac
            grid.move(to: NSPoint(x: plot.minX, y: y))
            grid.line(to: NSPoint(x: plot.maxX, y: y))
        }
        GraphColor.grid.setStroke()
        grid.lineWidth = 0.5
        grid.stroke()

        // Stacked columns
        for (ci, col) in columns.enumerated() {
            let dimmed = hoveredCol != nil && hoveredCol != ci
            for (si, s) in col.slices.enumerated() {
                let alpha: CGFloat = dimmed ? 0.38 : (hoveredCol == ci && hoveredSlice != nil && hoveredSlice != si ? 0.72 : 1.0)
                s.color.withAlphaComponent(alpha).setFill()
                s.rect.fill()
            }
            if hoveredCol == ci {
                NSColor(white: 1, alpha: 0.65).setStroke()
                let box = NSBezierPath(rect: col.rect.insetBy(dx: 0.5, dy: 0.5))
                box.lineWidth = 0.75
                box.stroke()
            }
        }

        // Y-axis labels (0%, 50%, 100%) and X-axis time labels
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 8.5, weight: .regular),
            .foregroundColor: GraphColor.axisText,
        ]
        drawAxisLabel("100%", at: NSPoint(x: plot.minX - 3, y: plot.maxY - 9), alignRight: true, attrs: attrs)
        drawAxisLabel("50%", at: NSPoint(x: plot.minX - 3, y: plot.minY + plot.height * 0.5 - 5), alignRight: true, attrs: attrs)
        drawAxisLabel("0%", at: NSPoint(x: plot.minX - 3, y: plot.minY - 2), alignRight: true, attrs: attrs)

        drawAxisLabel(formatAge(windowDuration), at: NSPoint(x: plot.minX, y: 2), alignRight: false, attrs: attrs)
        let midStr = NSAttributedString(string: formatAge(windowDuration * 0.5), attributes: attrs)
        midStr.draw(at: NSPoint(x: plot.midX - midStr.size().width * 0.5, y: 2))
        drawAxisLabel("now", at: NSPoint(x: plot.maxX, y: 2), alignRight: true, attrs: attrs)
    }

    private func drawAxisLabel(_ text: String, at pt: NSPoint, alignRight: Bool, attrs: [NSAttributedString.Key: Any]) {
        let str = NSAttributedString(string: text, attributes: attrs)
        let x = alignRight ? pt.x - str.size().width : pt.x
        str.draw(at: NSPoint(x: x, y: pt.y))
    }
}

/// One Top-10 process row with color dot and faint proportional background bar.
private final class TopRowView: NSView {
    let name = NSTextField(labelWithString: "")
    let latest: NSTextField
    let avg: NSTextField
    let p90: NSTextField
    let pct: NSTextField

    private var fraction: CGFloat = 0
    private var barColor: NSColor = .clear
    private var dotColor: NSColor = .clear
    private var isHighlighted = false
    private let processMenu: ProcessMenu

    init(width: CGFloat, processMenu: ProcessMenu, latest: NSTextField, avg: NSTextField, p90: NSTextField, pct: NSTextField) {
        self.processMenu = processMenu
        self.latest = latest
        self.avg = avg
        self.p90 = p90
        self.pct = pct
        super.init(frame: .zero)

        name.font = .systemFont(ofSize: 10.5, weight: .regular)
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        name.setContentHuggingPriority(.init(1), for: .horizontal)

        let stack = NSStackView(views: [name, latest, avg, p90, pct])
        stack.orientation = .horizontal
        stack.distribution = .fill
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 1, left: 12, bottom: 1, right: 2)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(entry: TopEntry, barColor: NSColor, dotColor: NSColor) {
        name.stringValue = entry.name
        latest.stringValue = entry.now
        avg.stringValue = entry.avg
        p90.stringValue = entry.p90
        pct.stringValue = String(format: "%.1f%%", entry.percent)
        self.fraction = CGFloat(min(max(entry.percent / 100.0, 0), 1))
        self.barColor = barColor
        self.dotColor = dotColor
        needsDisplay = true
    }

    /// The labels never need clicks, so the whole row gets the right-click.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func menu(for event: NSEvent) -> NSMenu? { processMenu.menu(for: name.stringValue) }

    func setHighlighted(_ highlighted: Bool) {
        guard isHighlighted != highlighted else { return }
        isHighlighted = highlighted
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if isHighlighted {
            let full = NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3)
            barColor.withAlphaComponent(0.12).setFill()
            full.fill()
        }
        if fraction > 0 {
            let barW = max(2, bounds.width * fraction)
            let bar = NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: barW, height: bounds.height), xRadius: 3, yRadius: 3)
            barColor.withAlphaComponent(isHighlighted ? 0.30 : 0.14).setFill()
            bar.fill()
        }
        let dot = NSBezierPath(ovalIn: NSRect(x: 3, y: (bounds.height - 6) * 0.5, width: 6, height: 6))
        dotColor.setFill()
        dot.fill()
    }
}

/// Reusable top-process section: optional title, historical stacked bar, column header, and rows.
private final class TopSectionView: NSView {
    private static let avgWidth: CGFloat = 50
    private static let p90Width: CGFloat = 50
    private static let pctWidth: CGFloat = 44

    let shareBar = ShareBarView()
    private let shades: [NSColor]
    private let rows: [TopRowView]
    private let emptyLabel = NSTextField(labelWithString: "No activity yet")
    private let nowHeader = NSButton(title: "Now", target: nil, action: #selector(sortChanged(_:)))
    private let avgHeader = NSButton(title: "Avg", target: nil, action: #selector(sortChanged(_:)))
    private let onSortChange: () -> Void

    var onHover: ((ShareBarView.HoverInfo?, ShareBarView) -> Void)?

    init(title: String?, color: NSColor, width: CGFloat, rowCount: Int, barHeight: CGFloat, pctHeader: String, isRAM: Bool, processMenu: ProcessMenu, onSortChange: @escaping () -> Void) {
        self.onSortChange = onSortChange
        self.shades = GraphColor.shades(from: color, count: rowCount)

        func makeCol(_ w: CGFloat, color: NSColor, size: CGFloat = 10) -> NSTextField {
            let f = NSTextField(labelWithString: "")
            f.font = .monospacedSystemFont(ofSize: size, weight: .regular)
            f.textColor = color
            f.alignment = .right
            f.setContentHuggingPriority(.required, for: .horizontal)
            f.setContentCompressionResistancePriority(.required, for: .horizontal)
            f.widthAnchor.constraint(equalToConstant: w).isActive = true
            return f
        }

        rows = (0..<rowCount).map { _ in
            TopRowView(
                width: width,
                processMenu: processMenu,
                latest: makeCol(Self.avgWidth, color: .labelColor),
                avg: makeCol(Self.avgWidth, color: .secondaryLabelColor),
                p90: makeCol(Self.p90Width, color: .secondaryLabelColor),
                pct: makeCol(Self.pctWidth, color: .labelColor)
            )
        }

        super.init(frame: .zero)
        shareBar.barHeight = barHeight
        shareBar.shades = shades
        shareBar.isRAM = isRAM

        let nameCol = NSTextField(labelWithString: "Process")
        nameCol.font = .systemFont(ofSize: 9.5, weight: .medium)
        nameCol.textColor = .tertiaryLabelColor
        nameCol.setContentHuggingPriority(.init(1), for: .horizontal)

        for (b, tip) in [(nowHeader, "Rank by the latest sample"), (avgHeader, "Rank by the average of the window")] {
            b.isBordered = false
            b.alignment = .right
            b.target = self
            b.toolTip = tip
            b.widthAnchor.constraint(equalToConstant: Self.avgWidth).isActive = true
        }
        let p90Col = makeCol(Self.p90Width, color: .tertiaryLabelColor, size: 9.5)
        p90Col.stringValue = "P90"
        let pctCol = makeCol(Self.pctWidth, color: .tertiaryLabelColor, size: 9.5)
        pctCol.stringValue = pctHeader

        let colHeader = NSStackView(views: [nameCol, nowHeader, avgHeader, p90Col, pctCol])
        colHeader.orientation = .horizontal
        colHeader.distribution = .fill
        colHeader.alignment = .centerY
        colHeader.spacing = 6
        colHeader.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 2)
        colHeader.widthAnchor.constraint(equalToConstant: width).isActive = true

        emptyLabel.font = .systemFont(ofSize: 10.5, weight: .regular)
        emptyLabel.textColor = .tertiaryLabelColor

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false

        if let title {
            let header = NSTextField(labelWithString: title)
            header.font = .systemFont(ofSize: 10.5, weight: .semibold)
            header.textColor = color
            stack.addArrangedSubview(header)
            stack.setCustomSpacing(3, after: header)
        }
        stack.addArrangedSubview(shareBar)
        stack.setCustomSpacing(4, after: shareBar)
        stack.addArrangedSubview(colHeader)
        stack.setCustomSpacing(3, after: colHeader)
        for row in rows { stack.addArrangedSubview(row) }
        stack.addArrangedSubview(emptyLabel)

        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        shareBar.onHover = { [weak self] info in
            guard let self else { return }
            for (i, row) in self.rows.enumerated() {
                row.setHighlighted(info?.rowIndex == i)
            }
            self.onHover?(info, self.shareBar)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func sortChanged(_ sender: NSButton) {
        Settings.topByNow = sender === nowHeader
        onSortChange()
    }

    func clearHover() {
        shareBar.clearHover()
    }

    func update(entries: [TopEntry], history: [ShareTick], windowDuration: Double, sampleInterval: Double) {
        emptyLabel.isHidden = !entries.isEmpty
        for (b, title, active) in [(nowHeader, "Now", Settings.topByNow), (avgHeader, "Avg", !Settings.topByNow)] {
            b.attributedTitle = NSAttributedString(string: active ? title + " ▾" : title, attributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 9.5, weight: active ? .semibold : .regular),
                .foregroundColor: active ? NSColor.labelColor : .tertiaryLabelColor,
            ])
        }
        shareBar.isHidden = entries.isEmpty || history.isEmpty
        shareBar.windowDuration = windowDuration
        shareBar.totalSlots = max(1, Int((windowDuration / max(sampleInterval, 1)).rounded()))
        shareBar.topNames = entries.map(\.name)
        shareBar.ticks = history

        for (i, row) in rows.enumerated() {
            if i < entries.count {
                let color = i < shades.count ? shades[i] : GraphColor.otherSegment
                row.isHidden = false
                row.configure(entry: entries[i], barColor: color, dotColor: color)
            } else {
                row.isHidden = true
            }
        }
    }
}

/// One metric card: title, detail value, optional history graph, and optional Top process section(s).
private final class MetricCardView: NSView {
    static let cardWidth: CGFloat = 372
    static let innerWidth: CGFloat = 356

    let metric: Metric
    private let detailLabel = NSTextField(wrappingLabelWithString: "")
    private let graphView = GraphView()
    private let powerGraph = GraphView() // battery only
    private let rangeControl: NSSegmentedControl
    private let onRangeChange: () -> Void
    private let sections: [TopSectionView]
    private let hoverBadge = NSView()
    private let hoverLabel = NSTextField(labelWithString: "")
    private var hoverBadgeLeading: NSLayoutConstraint?
    private var hoverBadgeCenterY: NSLayoutConstraint?

    init(metric: Metric, processMenu: ProcessMenu, onRangeChange: @escaping () -> Void, onSortChange: @escaping () -> Void) {
        self.metric = metric
        self.onRangeChange = onRangeChange
        rangeControl = NSSegmentedControl(labels: GraphRange.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: #selector(rangeChanged(_:)))

        switch metric {
        case .cpu, .load, .ram:
            sections = [TopSectionView(
                title: nil,
                color: GraphColor.accent(for: metric),
                width: Self.innerWidth,
                rowCount: 10,
                barHeight: 92,
                pctHeader: metric == .ram ? "%RAM" : "Share",
                isRAM: metric == .ram,
                processMenu: processMenu,
                onSortChange: onSortChange
            )]
        case .net:
            sections = [
                TopSectionView(title: "↓ Download", color: GraphColor.netDown, width: Self.innerWidth, rowCount: 5, barHeight: 72, pctHeader: "Share", isRAM: false, processMenu: processMenu, onSortChange: onSortChange),
                TopSectionView(title: "↑ Upload", color: GraphColor.netUp, width: Self.innerWidth, rowCount: 5, barHeight: 72, pctHeader: "Share", isRAM: false, processMenu: processMenu, onSortChange: onSortChange),
            ]
        case .battery:
            sections = [TopSectionView(title: "Energy by app (system processes not included)", color: GraphColor.power, width: Self.innerWidth, rowCount: 10, barHeight: 92, pctHeader: "Share", isRAM: false, processMenu: processMenu, onSortChange: onSortChange)]
        case .swap, .disk:
            sections = []
        }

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
        if metric == .disk {
            stack.addArrangedSubview(titleLabel)
        } else {
            rangeControl.controlSize = .mini
            rangeControl.target = self
            let titleRow = NSStackView()
            titleRow.addView(titleLabel, in: .leading)
            titleRow.addView(rangeControl, in: .trailing)
            titleRow.widthAnchor.constraint(equalToConstant: Self.innerWidth).isActive = true
            stack.addArrangedSubview(titleRow)
        }
        switch metric {
        case .disk: stack.addArrangedSubview(detailLabel)
        case .battery: for v in [graphView, powerGraph, detailLabel] { stack.addArrangedSubview(v) }
        default: for v in [detailLabel, graphView] { stack.addArrangedSubview(v) }
        }

        for (i, sec) in sections.enumerated() {
            if i > 0 { stack.setCustomSpacing(8, after: sections[i - 1]) }
            stack.addArrangedSubview(sec)
            sec.onHover = { [weak self] info, bar in
                self?.handleShareHover(info: info, bar: bar)
            }
        }

        addSubview(stack)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.cardWidth),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        if !sections.isEmpty {
            hoverBadge.wantsLayer = true
            hoverBadge.layer?.cornerRadius = 6
            hoverBadge.layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.95).cgColor
            hoverBadge.layer?.borderWidth = 0.75
            hoverBadge.layer?.borderColor = NSColor(white: 1, alpha: 0.28).cgColor
            hoverBadge.isHidden = true
            hoverBadge.translatesAutoresizingMaskIntoConstraints = false

            hoverLabel.maximumNumberOfLines = 0
            hoverLabel.usesSingleLineMode = false
            hoverLabel.translatesAutoresizingMaskIntoConstraints = false
            hoverBadge.addSubview(hoverLabel)
            addSubview(hoverBadge)

            let leading = hoverBadge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8)
            hoverBadgeLeading = leading
            NSLayoutConstraint.activate([
                hoverLabel.topAnchor.constraint(equalTo: hoverBadge.topAnchor, constant: 5),
                hoverLabel.bottomAnchor.constraint(equalTo: hoverBadge.bottomAnchor, constant: -5),
                hoverLabel.leadingAnchor.constraint(equalTo: hoverBadge.leadingAnchor, constant: 7),
                hoverLabel.trailingAnchor.constraint(equalTo: hoverBadge.trailingAnchor, constant: -7),
                leading,
            ])
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func clearHover() {
        graphView.clearHover()
        powerGraph.clearHover()
        for sec in sections { sec.clearHover() }
    }

    @objc private func rangeChanged(_ s: NSSegmentedControl) {
        if metric == .battery {
            Settings.batteryRange = GraphRange.allCases[s.selectedSegment]
        } else {
            Settings.graphRange = GraphRange.allCases[s.selectedSegment]
        }
        onRangeChange()
    }

    private func handleShareHover(info: ShareBarView.HoverInfo?, bar: ShareBarView) {
        guard let info else {
            hoverBadge.isHidden = true
            return
        }
        let body = NSMutableAttributedString()
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 1.5
        let headerFont = NSFont.monospacedSystemFont(ofSize: 9, weight: .semibold)
        let regularFont = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .regular)
        let boldFont = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .semibold)

        body.append(NSAttributedString(string: "\(info.time)\n", attributes: [
            .font: headerFont,
            .foregroundColor: GraphColor.axisText,
            .paragraphStyle: para,
        ]))

        for (i, item) in info.items.enumerated() {
            let name = item.label.count > 16 ? String(item.label.prefix(15)) + "…" : item.label
            let padded = name.padding(toLength: 16, withPad: " ", startingAt: 0)
            let pctStr = String(format: "%5.1f%%", item.percent)
            let lineFont = item.isHovered ? boldFont : regularFont
            let textColor = item.isHovered ? NSColor.white : NSColor(white: 0.85, alpha: 1)

            body.append(NSAttributedString(string: "● ", attributes: [
                .font: lineFont,
                .foregroundColor: item.color,
                .paragraphStyle: para,
            ]))
            body.append(NSAttributedString(string: "\(padded) \(pctStr)\(i + 1 < info.items.count ? "\n" : "")", attributes: [
                .font: lineFont,
                .foregroundColor: textColor,
                .paragraphStyle: para,
            ]))
        }

        hoverLabel.attributedStringValue = body
        let badgeW = ceil(hoverLabel.intrinsicContentSize.width) + 14
        let colX = 8 + info.midX
        let targetX = info.midX < Self.innerWidth * 0.5 ? colX + 10 : colX - badgeW - 10
        hoverBadgeLeading?.constant = min(max(targetX, 8), Self.cardWidth - 8 - badgeW)

        hoverBadgeCenterY?.isActive = false
        let cy = hoverBadge.centerYAnchor.constraint(equalTo: bar.centerYAnchor)
        cy.isActive = true
        hoverBadgeCenterY = cy
        hoverBadge.isHidden = false
    }

    func update(metrics: Metrics, top: TopProcesses, bits: Bool) {
        if metric == .ram { metrics.sampleSwap() }
        detailLabel.stringValue = metrics.text(metric, detail: true, bits: bits)

        if metric != .disk {
            let range = metric == .battery ? Settings.batteryRange : Settings.graphRange
            rangeControl.selectedSegment = GraphRange.allCases.firstIndex(of: range)!
            graphView.range = range
            func points(_ history: MetricHistory) -> [(t: Double, v: Double)] {
                let (points, right) = history.points(range: range)
                graphView.now = right
                graphView.raw = history.usesRawSamples(range)
                return points
            }
            switch metric {
            case .cpu:
                graphView.series = [.init(points: points(metrics.cpuHistory), color: GraphColor.cpu, label: nil)]
                graphView.maxY = 100
                graphView.maxLabel = "100%"
                graphView.midLabel = "50%"
                graphView.formatValue = { String(format: "%.1f%%", $0) }
            case .load:
                let pts = points(metrics.loadHistory)
                let peak = pts.map(\.v).max() ?? 0
                let cap = max(1.0, ceil(peak * 1.15 * 2) / 2)
                graphView.series = [.init(points: pts, color: GraphColor.load, label: nil)]
                graphView.maxY = cap
                graphView.maxLabel = String(format: "%.1f", cap)
                graphView.midLabel = String(format: "%.1f", cap / 2)
                graphView.formatValue = { String(format: "%.2f", $0) }
            case .ram:
                let cap = Double(metrics.ramTotal)
                graphView.series = [.init(points: points(metrics.ramHistory), color: GraphColor.ram, label: nil)]
                graphView.maxY = cap
                graphView.maxLabel = human(cap)
                graphView.midLabel = human(cap / 2)
                graphView.formatValue = { human($0) }
            case .swap:
                let pts = points(metrics.swapHistory)
                let peak = pts.map(\.v).max() ?? 0
                let cap = max(Double(metrics.swapTotal), peak, 1024 * 1024)
                graphView.series = [.init(points: pts, color: GraphColor.swap, label: nil)]
                graphView.maxY = cap
                graphView.maxLabel = human(cap)
                graphView.midLabel = human(cap / 2)
                graphView.formatValue = { human($0) }
            case .net:
                let k = bits ? 8.0 : 1.0
                let downPts = points(metrics.downHistory)
                let upPts = points(metrics.upHistory)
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
            case .battery:
                graphView.series = [.init(points: points(metrics.chargeHistory), color: GraphColor.battery, label: "Charge")]
                graphView.maxY = 100
                graphView.maxLabel = "100%"
                graphView.midLabel = "50%"
                graphView.formatValue = { String(format: "%.0f%%", $0) }

                let plugged = points(metrics.pluggedHistory)
                graphView.shaded = plugged.indices.filter { plugged[$0].v > 0 }.map { i in
                    // up to the next point, or one minute at a gap and at the newest point
                    let next = i + 1 < plugged.count ? plugged[i + 1].t : .infinity
                    return (plugged[i].t, next - plugged[i].t <= GraphRange.maxGap(raw: false) ? next : plugged[i].t + 60)
                }

                let power = points(metrics.powerHistory)
                let cap = Metrics.powerCap(power)
                powerGraph.range = range
                powerGraph.now = graphView.now
                powerGraph.raw = graphView.raw
                powerGraph.shaded = graphView.shaded
                powerGraph.series = [.init(points: power, color: GraphColor.power, label: "Power use")]
                powerGraph.maxY = cap
                powerGraph.maxLabel = String(format: "%.0f W", cap)
                powerGraph.midLabel = String(format: "%.0f W", cap / 2)
                powerGraph.formatValue = { String(format: "%.1f W", $0) }
                powerGraph.needsDisplay = true
            case .disk:
                break
            }
            graphView.needsDisplay = true
        }

        guard !sections.isEmpty else { return }
        if metric == .net {
            sections[0].update(entries: top.netDown, history: top.netDownHistory, windowDuration: top.windowDuration, sampleInterval: top.sampleInterval)
            sections[1].update(entries: top.netUp, history: top.netUpHistory, windowDuration: top.windowDuration, sampleInterval: top.sampleInterval)
        } else {
            sections[0].update(entries: top.entries(for: metric), history: top.history(for: metric), windowDuration: top.windowDuration, sampleInterval: top.sampleInterval)
        }
    }
}

/// Manages the single reusable dashboard popover showing all enabled metrics and their top-10 processes.
final class PopupController: NSObject, NSPopoverDelegate {
    private static let colSpacing: CGFloat = 10
    private static let padding: CGFloat = 12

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
    private let batteryLabel = NSTextField(wrappingLabelWithString: "")

    private let onSettings: () -> Void
    private let onRefreshTop: () -> Void
    private var globalMonitor: Any?
    private var laidOutMetrics: [Metric] = []
    private weak var anchorView: NSView?
    private weak var dismissedAnchor: NSView?
    private var dismissedAt: CFTimeInterval = 0

    var isOpen: Bool { popover.isShown }

    init(onSettings: @escaping () -> Void, onRefreshTop: @escaping () -> Void, onViewChange: @escaping () -> Void, onSortChange: @escaping () -> Void) {
        self.onSettings = onSettings
        self.onRefreshTop = onRefreshTop

        let popover = popover
        let processMenu = ProcessMenu(willShowAlert: { popover.performClose(nil) })
        var map: [Metric: MetricCardView] = [:]
        for m in Metric.allCases {
            map[m] = MetricCardView(metric: m, processMenu: processMenu, onRangeChange: onViewChange, onSortChange: onSortChange)
        }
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

        batteryLabel.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        batteryLabel.textColor = .secondaryLabelColor
        rootStack.addArrangedSubview(batteryLabel)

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

        let hasAnyTop = shown.contains { $0 != .swap && $0 != .disk }
        refreshBtn.isHidden = !hasAnyTop
        refreshBtn.isEnabled = !top.isRefreshing
        if hasAnyTop {
            let timeStr = top.lastUpdated.map { minuteFormat.string(from: $0) } ?? "…"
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

        metrics.battery.refresh()
        for m in shown {
            cards[m]?.update(metrics: metrics, top: top, bits: bits)
        }

        // The battery item has its own popup with these lines.
        let batteryText = Settings.shown(.battery) ? nil : metrics.battery.text()
        batteryLabel.stringValue = batteryText.map { "Battery \($0)" } ?? ""
        batteryLabel.isHidden = batteryText == nil

        gridStack.layoutSubtreeIfNeeded()
        let gridSize = gridStack.fittingSize
        docView.frame = NSRect(origin: .zero, size: NSSize(width: gridW, height: gridSize.height))

        let screenH = (NSScreen.main?.visibleFrame.height ?? 800) - 136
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
