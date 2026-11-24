import AppKit

/// Owns the status item and the sampling loop.
///
/// Thread model:
///   - sampler queue (1 dedicated thread): sample → ring buffer → render image
///   - main queue: the ONLY work is assigning the finished image to the button
///     (microseconds), beating the watchdog, and updating the menu title.
final class AppController: NSObject, NSApplicationDelegate {
    private let samplerQueue = DispatchQueue(label: "tach.sampler", qos: .utility)
    private let ring = RingBuffer()
    private let cpu = CPUSampler()
    private let memory = MemorySampler()
    private let watchdog: Watchdog
    private var heartbeat: Timer?

    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var menuStatItem: NSMenuItem!

    override init() {
        watchdog = Watchdog()
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = MenuBarRenderer.placeholder()

        menu = NSMenu()
        menuStatItem = NSMenuItem(title: "starting…", action: nil, keyEquivalent: "")
        menuStatItem.isEnabled = false
        menu.addItem(menuStatItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Tach", action: #selector(quit), keyEquivalent: "q"))
        statusItem.menu = menu   // M2 replaces this with the dropdown window

        let hb = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.watchdog.beat()
        }
        hb.tolerance = 0.05
        RunLoop.main.add(hb, forMode: .common)
        heartbeat = hb
        watchdog.start()

        samplerQueue.async { [weak self] in
            self?.sampleLoop()
        }
    }

    /// Runs forever on the sampler queue — one blocked thread, which is fine.
    private func sampleLoop() {
        while true {
            tick()
            usleep(1_000_000)   // 1 Hz; M2 will add the dropdown-driven fast path
        }
    }

    private func tick() {
        // Stale guard: if a sampler fails, keep showing the last known sample
        // rather than lying with a partial one. If we have no sample at all,
        // leave the placeholder in place.
        guard let cpuStat = cpu.sample(), let memStat = memory.sample() else { return }

        let sample = Sample(date: Date(), cpu: cpuStat, memory: memStat)
        ring.push(sample)

        let image = MenuBarRenderer.render(sample: sample)
        let menuTitle = "CPU \(Int(sample.cpu.overallPct.rounded()))%   RAM \(Int(sample.memory.usedPct.rounded()))%"

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusItem.button?.image = image
            self.menuStatItem.title = menuTitle
        }
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }
}
