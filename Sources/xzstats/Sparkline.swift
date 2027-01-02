import AppKit

struct SparklineSeries {
    let points: [(t: Double, v: Double)]
    let color: NSColor
}

/// Sparkline data and drawing for menu bar items: 1 hour of power use for the battery, 2 minutes for the rest.
struct Sparkline {
    let series: [SparklineSeries]
    let maxY: Double
    let now: Double
    var window = Metrics.historyWindow
    /// A longer pause between samples (sleep, lock) is drawn as a gap.
    var maxGap: Double = 30

    static func data(for metric: Metric, metrics: Metrics, now: Double) -> Sparkline? {
        // 10s extra, so the line runs past the left edge instead of ending at a different spot on every tick
        let cutoff = now - Metrics.historyWindow - 10
        switch metric {
        case .cpu:
            return .init(series: [.init(points: metrics.cpuHistory.points(since: cutoff), color: GraphColor.cpu)], maxY: 100, now: now)
        case .load:
            let pts = metrics.loadHistory.points(since: cutoff)
            let peak = pts.map(\.v).max() ?? 0
            return .init(series: [.init(points: pts, color: GraphColor.load)], maxY: max(1.0, ceil(peak * 1.15 * 2) / 2), now: now)
        case .ram:
            return .init(series: [.init(points: metrics.ramHistory.points(since: cutoff), color: GraphColor.ram)], maxY: Double(metrics.ramTotal), now: now)
        case .swap:
            let pts = metrics.swapHistory.points(since: cutoff)
            let peak = pts.map(\.v).max() ?? 0
            return .init(series: [.init(points: pts, color: GraphColor.swap)], maxY: max(Double(metrics.swapTotal), peak, 1024 * 1024), now: now)
        case .net:
            // Same rule as the bar text: background noise below 1 KB/s counts as 0.
            let clamp = { (p: (t: Double, v: Double)) in (t: p.t, v: p.v < 1000 ? 0 : p.v) }
            let downPts = metrics.downHistory.points(since: cutoff).map(clamp)
            let upPts = metrics.upHistory.points(since: cutoff).map(clamp)
            let peak = max(downPts.map(\.v).max() ?? 0, upPts.map(\.v).max() ?? 0)
            let series: [SparklineSeries] = [
                .init(points: downPts, color: GraphColor.netDown),
                .init(points: upPts, color: GraphColor.netUp),
            ]
            return .init(series: series, maxY: max(peak * 1.15, 1000), now: now)
        case .battery:
            let (points, now) = metrics.powerHistory.points(range: .hour)
            return .init(series: [.init(points: points, color: GraphColor.battery(metrics.battery.reading))], maxY: Metrics.powerCap(points),
                         now: now, window: Double(GraphRange.hour.rawValue), maxGap: GraphRange.maxGap(raw: false))
        case .disk:
            return nil
        }
    }

    /// Line height per Retina pixel column, in pixels (-1 = no data). Compared with `looksSame`
    /// to skip redraws, which are the most expensive part of a tick.
    func signature(size: NSSize) -> [Int16] {
        let cols = Int(size.width * 2)
        let startT = now - window
        var out: [Int16] = []
        out.reserveCapacity(cols * series.count)
        for s in series {
            var i = 0
            for c in 0..<cols {
                let t = startT + (Double(c) + 0.5) / Double(cols) * window
                while i < s.points.count && s.points[i].t < t { i += 1 }
                // After the newest sample the line is held, so a late tick does not count as a change.
                guard i > 0, i == s.points.count || s.points[i].t - s.points[i - 1].t <= maxGap else {
                    out.append(-1)
                    continue
                }
                let a = s.points[i - 1]
                let b = i < s.points.count ? s.points[i] : a
                let v = b.t > a.t ? a.v + (b.v - a.v) * (t - a.t) / (b.t - a.t) : a.v
                out.append(Int16((min(max(v / maxY, 0), 1) * Double(size.height) * 2).rounded()))
            }
        }
        return out
    }

    /// One pixel of difference is allowed: a steady value on a rounding boundary would otherwise flip on every tick.
    static func looksSame(_ a: [Int16], _ b: [Int16]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { ($0 < 0) == ($1 < 0) && abs($0 - $1) <= 1 }
    }

    private func draw(in plot: NSRect, lineWidth: CGFloat = 1.25) {
        guard plot.width > 0, plot.height > 0, maxY > 0 else { return }
        let startT = now - window
        for s in series {
            var segments: [[NSPoint]] = []
            var seg: [NSPoint] = []
            var prevT: Double?
            for p in s.points {
                if let pt = prevT, p.t - pt > maxGap, !seg.isEmpty {
                    segments.append(seg)
                    seg = []
                }
                let nx = min((p.t - startT) / window, 1) // points left of the plot are clipped by the caller
                let ny = min(max(p.v / maxY, 0), 1)
                seg.append(NSPoint(x: plot.minX + nx * plot.width, y: plot.minY + ny * plot.height))
                prevT = p.t
            }
            if !seg.isEmpty { segments.append(seg) }

            for pts in segments {
                if pts.count == 1 {
                    let bar = NSRect(x: pts[0].x - 1.5, y: plot.minY, width: 1.5, height: max(1.5, pts[0].y - plot.minY))
                    s.color.setFill()
                    bar.fill()
                    continue
                }
                let line = NSBezierPath()
                line.move(to: pts[0])
                for p in pts.dropFirst() { line.line(to: p) }

                let fill = line.copy() as! NSBezierPath
                fill.line(to: NSPoint(x: pts.last!.x, y: plot.minY))
                fill.line(to: NSPoint(x: pts.first!.x, y: plot.minY))
                fill.close()
                s.color.withAlphaComponent(0.65).setFill()
                fill.fill()

                s.color.setStroke()
                line.lineWidth = lineWidth
                line.lineJoinStyle = .round
                line.stroke()
            }
        }
    }

    func image(size: NSSize) -> NSImage {
        let img = NSImage(size: size, flipped: false) { rect in
            let bg = NSBezierPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), xRadius: 3, yRadius: 3)
            NSGraphicsContext.saveGraphicsState()
            GraphColor.background.setFill()
            bg.fill()
            bg.addClip()
            draw(in: rect.insetBy(dx: 0.5, dy: 0.5), lineWidth: 1.0)
            NSGraphicsContext.restoreGraphicsState()
            GraphColor.border.setStroke()
            bg.lineWidth = 0.5
            bg.stroke()
            return true
        }
        img.isTemplate = false
        return img
    }
}
