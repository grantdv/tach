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
    private let gpu = GPUSampler()
    private let memory = MemorySampler()
    private let watchdog: Watchdog
    private var heartbeat: Timer?

    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var cpuValueLabel: NSTextField!
    private var gpuValueLabel: NSTextField!
    private var netValueLabel: NSTextField!
    private var diskValueLabel: NSTextField!
    private var ramValueLabel: NSTextField!
    private var swapValueLabel: NSTextField!
    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useGB, .useMB]
        f.countStyle = .memory   // binary: GB/MB the way the system reports RAM
        return f
    }()

    override init() {
        watchdog = Watchdog()
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = MenuBarRenderer.placeholder()

        menu = NSMenu()
        // Two-column stats grid — left column is the "activity" column
        // (Net and Disk arrive in M3), right column is memory:
        //   CPU   <val>     RAM   <val>
        //   GPU   <val>     Swap  <val>
        //   Net    —
        //   Disk   —
        let statsItem = NSMenuItem()
        statsItem.view = buildStatsGridView()
        menu.addItem(statsItem)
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

        let sample = Sample(date: Date(), cpu: cpuStat, gpu: gpu.sample().map { GPUStat(overallPct: $0) }, memory: memStat)
        ring.push(sample)

        let image = MenuBarRenderer.render(sample: sample)

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusItem.button?.image = image
            self.cpuValueLabel.stringValue = "\(Int(sample.cpu.overallPct.rounded()))%"
            self.gpuValueLabel.stringValue = sample.gpu.map { "\(Int($0.overallPct.rounded()))%" } ?? "—"
            self.ramValueLabel.stringValue = "\(Int(sample.memory.usedPct.rounded()))%"
            self.swapValueLabel.stringValue = Self.byteFormatter.string(fromByteCount: Int64(sample.memory.swapBytes))
        }
    }

    private func buildStatsGridView() -> NSView {
        func label(_ s: String, right: Bool = false) -> NSTextField {
            let f = NSTextField(labelWithString: s)
            f.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            if right { f.alignment = .right }
            return f
        }
        cpuValueLabel = label("—", right: true)
        gpuValueLabel = label("—", right: true)
        netValueLabel = label("—", right: true)
        diskValueLabel = label("—", right: true)
        ramValueLabel = label("—", right: true)
        swapValueLabel = label("—", right: true)

        let grid = NSGridView(views: [
            [label("CPU"), cpuValueLabel, NSGridCell.emptyContentView, label("RAM"), ramValueLabel],
            [label("GPU"), gpuValueLabel, NSGridCell.emptyContentView, label("Swap"), swapValueLabel],
            [label("Net"), netValueLabel, NSGridCell.emptyContentView, NSGridCell.emptyContentView, NSGridCell.emptyContentView],
            [label("Disk"), diskValueLabel, NSGridCell.emptyContentView, NSGridCell.emptyContentView, NSGridCell.emptyContentView],
        ])
        grid.rowSpacing = 6
        grid.columnSpacing = 8
        grid.column(at: 2).width = 20          // gap between the two columns
        grid.column(at: 1).width = 48          // fixed value widths: no jitter as digits change
        grid.column(at: 4).width = 60

        let container = NSView()
        container.addSubview(grid)
        grid.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            grid.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            grid.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            grid.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -8),
        ])
        return container
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }
}
