import AppKit

/// Pure function: (Sample, BarConfig) → NSImage. No layout engine, no diffing.
/// Output is a fixed-width, monospaced image, so the menu bar text never
/// reflows — reflow is the thing that triggers menu bar relayout storms.
///
/// With the v1.0 config (all colors "default") the image is a template and
/// the system tints it for light/dark. If any metric has a custom palette
/// color, the image goes non-template and the palette colors are baked in —
/// those hues were picked to stay legible on both light and dark menu bars.
///
/// Rendering happens on the sampler queue; NSBitmapImageRep + a manual
/// NSGraphicsContext is thread-safe (unlike NSImage.lockFocus off-main).
enum MenuBarRenderer {
    private static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
    private static let templateAttrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.black,  // template image: system tints it for light/dark
    ]

    /// v1.0 behavior: CPU + RAM, system-tinted.
    static func render(sample: Sample) -> NSImage {
        render(sample: sample, config: BarConfig())
    }

    /// Config-aware bar (issue #1): one segment per visible metric, each in
    /// its chosen palette color.
    static func render(sample: Sample, config: BarConfig) -> NSImage {
        var segments: [(text: String, key: String)] = []
        if config.showCPU {
            segments.append(("CPU \(pct(sample.cpu.overallPct))", config.cpuColor))
        }
        if config.showGPU {
            // " --" keeps the 3-char field width pct() produces.
            segments.append(("GPU \(sample.gpu.map { pct($0.overallPct) } ?? " --")", config.gpuColor))
        }
        if config.showRAM {
            segments.append(("RAM \(pct(sample.memory.usedPct))", config.ramColor))
        }
        // AppController refuses to hide the last visible metric, but don't
        // render an empty image if that's ever violated.
        guard !segments.isEmpty else { return placeholder() }

        let colored = segments.contains { $0.key != BarConfig.defaultKey }

        let str: NSAttributedString
        if colored {
            let mutable = NSMutableAttributedString(
                string: segments.map(\.text).joined(separator: "  "),
                attributes: [
                    .font: font,
                    .foregroundColor: NSColor.labelColor,
                ]
            )
            var offset = 0
            for seg in segments {
                let len = (seg.text as NSString).length
                mutable.addAttribute(.foregroundColor,
                                     value: BarConfig.palette[seg.key] ?? .labelColor,
                                     range: NSRange(location: offset, length: len))
                offset += len + 2
            }
            str = mutable
        } else {
            str = NSAttributedString(
                string: segments.map(\.text).joined(separator: "  "),
                attributes: templateAttrs
            )
        }

        return draw(str, template: !colored)
    }

    static func placeholder() -> NSImage {
        draw(NSAttributedString(string: "CPU  --  RAM  --", attributes: templateAttrs),
             template: true)
    }

    private static func pct(_ v: Double) -> String {
        String(format: "%3.0f", v.rounded())
    }

    private static func draw(_ str: NSAttributedString, template: Bool) -> NSImage {
        let textSize = str.size()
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
        str.draw(at: NSPoint(x: 2, y: (CGFloat(height) - textSize.height) / 2))
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: NSSize(width: width, height: height))
        image.addRepresentation(rep)
        image.isTemplate = template   // template: system tints for light/dark
        return image
    }
}
