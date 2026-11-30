import AppKit

/// Per-metric menu bar display settings (issue #1): which metrics are shown
/// and the color of each. Persisted in UserDefaults.
///
/// Colors are a fixed palette chosen to stay legible on BOTH light and dark
/// menu bars, not a free color picker: predictable results, no NSColorPanel
/// state, no "white text on a light bar" foot-shots. "default" means the
/// system-tinted (template) appearance — the v1.0 look.
///
/// Threading: mutated on the main thread (menu actions), read on the sampler
/// queue (tick). AppController guards it with a lock.
struct BarConfig: Codable, Equatable {
    var showCPU = true
    var showGPU = false   // dropdown-only by design; opt-in here
    var showRAM = true

    var cpuColor = "default"
    var gpuColor = "default"
    var ramColor = "default"

    static let defaultKey = "default"
    static let paletteKeys = ["default", "red", "orange", "green", "blue", "purple"]

    /// Fixed hues, legible on light and dark menu bars alike.
    static let palette: [String: NSColor] = [
        "default": .labelColor,
        "red":    NSColor(calibratedRed: 0.91, green: 0.26, blue: 0.24, alpha: 1),
        "orange": NSColor(calibratedRed: 0.94, green: 0.53, blue: 0.10, alpha: 1),
        "green":  NSColor(calibratedRed: 0.11, green: 0.62, blue: 0.29, alpha: 1),
        "blue":   NSColor(calibratedRed: 0.13, green: 0.44, blue: 0.90, alpha: 1),
        "purple": NSColor(calibratedRed: 0.58, green: 0.30, blue: 0.85, alpha: 1),
    ]

    var isAllDefault: Bool {
        cpuColor == Self.defaultKey && gpuColor == Self.defaultKey && ramColor == Self.defaultKey
    }

    static func load() -> BarConfig {
        guard let data = UserDefaults.standard.data(forKey: "barConfig"),
              let config = try? JSONDecoder().decode(BarConfig.self, from: data)
        else { return BarConfig() }
        return config
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: "barConfig")
    }
}
