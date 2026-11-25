import AppKit

/// Filled area graph over a rolling window of samples.
///
/// Pure frame-based drawing in draw(_:) — no layers, no animation, no Auto
/// Layout. The right edge is "now"; the window fills from the left as the
/// ring buffer accumulates.
final class GraphView: NSView {
    /// Oldest → newest. Reassigned wholesale on the main queue each tick.
    var values: [Double] = [] { didSet { needsDisplay = true } }

    /// Fixed vertical scale (e.g. 100 for percentages). nil = autoscale to
    /// the window maximum, never below `scaleFloor`.
    var fixedScale: Double?
    var scaleFloor: Double = 1

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        // Empty window: just a baseline so the slot is visible.
        guard values.count >= 2 else {
            let p = NSBezierPath()
            p.move(to: CGPoint(x: 0, y: 0.5))
            p.line(to: CGPoint(x: bounds.width, y: 0.5))
            NSColor.separatorColor.setStroke()
            p.lineWidth = 1
            p.stroke()
            return
        }

        let top = fixedScale ?? max(values.max() ?? scaleFloor, scaleFloor)
        guard top > 0 else { return }
        let stepX = bounds.width / CGFloat(values.count - 1)
        let maxH = bounds.height - 1

        let fill = NSBezierPath()
        let line = NSBezierPath()
        fill.move(to: CGPoint(x: 0, y: 0))
        for (i, v) in values.enumerated() {
            let pt = CGPoint(x: CGFloat(i) * stepX,
                             y: min(CGFloat(v / top), 1.0) * maxH)
            if i == 0 { line.move(to: pt) }
            fill.line(to: pt)
            line.line(to: pt)
        }
        fill.line(to: CGPoint(x: bounds.width, y: 0))
        fill.close()

        NSColor.secondaryLabelColor.withAlphaComponent(0.25).setFill()
        fill.fill()
        NSColor.secondaryLabelColor.setStroke()
        line.lineWidth = 1
        line.stroke()
    }
}
