import AppKit

/// Pure function: Sample → NSImage. No layout engine, no diffing.
/// Output is a fixed-width, monospaced template image, so the menu bar text
/// never reflows — reflow is the thing that triggers menu bar relayout storms.
///
/// Rendering happens on the sampler queue; NSBitmapImageRep + a manual
/// NSGraphicsContext is thread-safe (unlike NSImage.lockFocus off-main).
enum MenuBarRenderer {
    private static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
    private static let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.black,  // template image: system tints it for light/dark
    ]

    static func render(sample: Sample) -> NSImage {
        render(text: format(sample))
    }

    static func placeholder() -> NSImage {
        render(text: "CPU  --  GPU  --  RAM  --")
    }

    static func format(_ sample: Sample) -> String {
        // Fixed-width fields: 3 chars for a 0-100 percent, zero-padded.
        // M3 will prepend network (e.g. "▲1.2 ▼0.8") once that sampler lands.
        let g = sample.gpu.map { pct($0.overallPct) } ?? "--"
        return "CPU \(pct(sample.cpu.overallPct))  GPU \(g)  RAM \(pct(sample.memory.usedPct))"
    }

    private static func pct(_ v: Double) -> String {
        String(format: "%3.0f", v.rounded())
    }

    private static func render(text: String) -> NSImage {
        let str = text as NSString
        let textSize = str.size(withAttributes: attrs)
        let width = Int(ceil(textSize.width)) + 4
        let height = 18

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else {
            return NSImage(size: NSSize(width: width, height: height))
        }
        rep.size = NSSize(width: width, height: height)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        str.draw(at: NSPoint(x: 2, y: (CGFloat(height) - textSize.height) / 2), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: NSSize(width: width, height: height))
        image.addRepresentation(rep)
        image.isTemplate = true   // adapts to light/dark menu bar automatically
        return image
    }
}
