import AppKit

struct SparklineSeries {
    let points: [(t: Double, v: Double)]
    let color: NSColor
}

/// Shared 2-minute sparkline data and drawing used by both Dock tiles and menu bar items.
enum Sparkline {
    static func data(for metric: Metric, metrics: Metrics, now: Double) -> (series: [SparklineSeries], maxY: Double)? {
        let cutoff = now - Metrics.historyWindow
        switch metric {
        case .cpu:
            return ([.init(points: metrics.cpuHistory.points(since: cutoff), color: GraphColor.cpu)], 100)
        case .load:
            let pts = metrics.loadHistory.points(since: cutoff)
            let peak = pts.map(\.v).max() ?? 0
            return ([.init(points: pts, color: GraphColor.load)], max(1.0, ceil(peak * 1.15 * 2) / 2))
        case .ram:
            return ([.init(points: metrics.ramHistory.points(since: cutoff), color: GraphColor.ram)], Double(metrics.ramTotal))
        case .swap:
            let pts = metrics.swapHistory.points(since: cutoff)
            let peak = pts.map(\.v).max() ?? 0
            return ([.init(points: pts, color: GraphColor.swap)], max(Double(metrics.swapTotal), peak, 1024 * 1024))
        case .net:
            let downPts = metrics.downHistory.points(since: cutoff)
            let upPts = metrics.upHistory.points(since: cutoff)
            let peak = max(downPts.map(\.v).max() ?? 0, upPts.map(\.v).max() ?? 0)
            let series: [SparklineSeries] = [
                .init(points: downPts, color: GraphColor.netDown),
                .init(points: upPts, color: GraphColor.netUp),
            ]
            return (series, max(peak * 1.15, 1000))
        case .disk:
            return nil
        }
    }

    static func draw(series: [SparklineSeries], maxY: Double, now: Double, in plot: NSRect, lineWidth: CGFloat = 1.25) {
        guard plot.width > 0, plot.height > 0, maxY > 0 else { return }
        let window = Metrics.historyWindow
        let startT = now - window
        for s in series {
            var segments: [[NSPoint]] = []
            var seg: [NSPoint] = []
            var prevT: Double?
            for p in s.points {
                if let pt = prevT, p.t - pt > 30, !seg.isEmpty {
                    segments.append(seg)
                    seg = []
                }
                let nx = min(max((p.t - startT) / window, 0), 1)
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

    static func image(for metric: Metric, metrics: Metrics, now: Double, size: NSSize) -> NSImage? {
        guard let (series, maxY) = data(for: metric, metrics: metrics, now: now) else { return nil }
        let img = NSImage(size: size, flipped: false) { rect in
            let bg = NSBezierPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), xRadius: 3, yRadius: 3)
            NSGraphicsContext.saveGraphicsState()
            GraphColor.background.setFill()
            bg.fill()
            bg.addClip()
            draw(series: series, maxY: maxY, now: now, in: rect.insetBy(dx: 0.5, dy: 0.5), lineWidth: 1.0)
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
