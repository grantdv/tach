import AppKit
import ServiceManagement

/// Owns the status item and the sampling loop.
///
/// Thread model:
///   - sampler queue (1 dedicated thread): sample → ring buffer → render image
///   - main queue: the ONLY work is assigning the finished image to the button
///     (microseconds), beating the watchdog, and updating the menu title.
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let samplerQueue = DispatchQueue(label: "tach.sampler", qos: .utility)
    private let ring = RingBuffer()
    private let cpu = CPUSampler()
    private let gpu = GPUSampler()
    private let net = NetworkSampler()
    private let disk = DiskSampler()
    private let memory = MemorySampler()
    private let watchdog: Watchdog
    private var heartbeat: Timer?
    private var itemLostSince: CFAbsoluteTime?

    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var loginItem: NSMenuItem!
    private var aboutWindow: NSWindow?
    private var menuOpen = false
    // Last values actually drawn in the bar + dropdown. The whole display is
    // a pure function of these six strings (graph window tails are the same
    // values), so an unchanged set means an unchanged screen — skip the
    // image set + label updates, the app's biggest system-side cost (CA
    // display pass + status-item XPC).
    private var lastShownStrings: (String, String, String, String, String, String)?
    private var lastShownConfig: BarConfig?

    // Menu bar customization (issue #1). Mutated on main (menu actions),
    // read on the sampler queue (tick) — lock-guarded. The submenu structure
    // is built once; only checkmark states ever change, which is safe even
    // while the menu is open.
    private var barConfig = BarConfig.load()
    private let barConfigLock = NSLock()
    private var barMenuShowCPU: NSMenuItem!
    private var barMenuShowGPU: NSMenuItem!
    private var barMenuShowRAM: NSMenuItem!
    private var barMenuColorCPU: NSMenu!
    private var barMenuColorGPU: NSMenu!
    private var barMenuColorRAM: NSMenu!
    private var netSeparator: NSMenuItem!
    private var diskSeparator: NSMenuItem!
    private var gridItem: NSMenuItem!
    private var graphItem: NSMenuItem!
    private var netDetailItems: [NSMenuItem] = []
    private var diskDetailItems: [NSMenuItem] = []
    private var cpuValueLabel: NSTextField!
    private var gpuValueLabel: NSTextField!
    private var netValueLabel: NSTextField!
    private var diskValueLabel: NSTextField!
    private var ramValueLabel: NSTextField!
    private var swapValueLabel: NSTextField!
    private var cpuGraph: GraphView!
    private var ramGraph: GraphView!
    private var netGraph: GraphView!
    private var diskGraph: GraphView!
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
        graphItem = NSMenuItem()
        graphItem.view = buildGraphBlockView()
        menu.addItem(graphItem)
        diskSeparator = .separator()
        menu.addItem(.separator())

        // Menu bar customization (issue #1): which metrics show and their
        // colors. Static structure — see barConfig notes above.
        let barMenu = NSMenu(title: "Menu Bar")
        barMenuShowCPU = NSMenuItem(title: "Show CPU", action: #selector(toggleShowCPU), keyEquivalent: "")
        barMenuShowGPU = NSMenuItem(title: "Show GPU", action: #selector(toggleShowGPU), keyEquivalent: "")
        barMenuShowRAM = NSMenuItem(title: "Show RAM", action: #selector(toggleShowRAM), keyEquivalent: "")
        for item in [barMenuShowCPU!, barMenuShowGPU!, barMenuShowRAM!] {
            item.target = self
            barMenu.addItem(item)
        }
        barMenu.addItem(.separator())
        barMenuColorCPU = addColorSubmenu(to: barMenu, title: "CPU color")
        barMenuColorGPU = addColorSubmenu(to: barMenu, title: "GPU color")
        barMenuColorRAM = addColorSubmenu(to: barMenu, title: "RAM color")
        let barItem = NSMenuItem(title: "Menu Bar", action: nil, keyEquivalent: "")
        barItem.submenu = barMenu
        menu.addItem(barItem)

        menu.addItem(NSMenuItem(title: "About Tach", action: #selector(showAboutWindow), keyEquivalent: ""))
        loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLoginItem), keyEquivalent: "")
        menu.addItem(loginItem)
        menu.addItem(NSMenuItem(title: "Quit Tach", action: #selector(quit), keyEquivalent: "q"))
        refreshLoginItemState()
        // netSeparator / diskSeparator are inserted on demand by updateDetail,
        // so empty sections don't leave stacked separators behind.
        netSeparator = .separator()
        gridItem = statsItem
        menu.delegate = self
        statusItem.menu = menu

        let hb = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.watchdog.beat()
            self.checkStatusItemAlive()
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
            usleep(1_000_000)   // 1 Hz — the dropdown reads the same ring, no fast path needed
        }
    }

    private func tick() {
        // Stale guard: if a sampler fails, keep showing the last known sample
        // rather than lying with a partial one. If we have no sample at all,
        // leave the placeholder in place.
        guard let cpuStat = cpu.sample(), let memStat = memory.sample() else { return }

        let sample = Sample(
            date: Date(),
            cpu: cpuStat,
            gpu: gpu.sample().map { GPUStat(overallPct: $0) },
            net: net.sample(),
            disk: disk.sample(),
            memory: memStat
        )
        ring.push(sample)

        // Window arrays for the dropdown graphs. Built here on the sampler
        // queue: the ring buffer is owned by this queue, so it must not be
        // read from the main thread. (Four 60-element maps per second.)
        let hist = ring.ordered
        let cpuHist = hist.map { $0.cpu.overallPct }
        let ramHist = hist.map { $0.memory.usedPct }
        let netHist = hist.map { $0.net.map { $0.upBps + $0.downBps } ?? 0 }
        let diskHist = hist.map { $0.disk.map { $0.readBps + $0.writeBps } ?? 0 }

        let cpuStr = "\(Int(sample.cpu.overallPct.rounded()))%"
        let gpuStr = sample.gpu.map { "\(Int($0.overallPct.rounded()))%" } ?? "—"
        let netStr = sample.net.map { Self.formatSpeed(up: $0.upBps, down: $0.downBps) } ?? "—"
        let diskStr = sample.disk.map { "R\(Self.mbs($0.readBps)) W\(Self.mbs($0.writeBps))" } ?? "—"
        let ramStr = "\(Int(sample.memory.usedPct.rounded()))%"
        let swapStr = Self.byteFormatter.string(fromByteCount: Int64(sample.memory.swapBytes))
        let shown = (cpuStr, gpuStr, netStr, diskStr, ramStr, swapStr)

        let image = MenuBarRenderer.render(sample: sample, config: self.lockedBarConfig())

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // A config change (visibility/color) also requires a re-render
            // even when every displayed string is unchanged.
            let cfg = self.lockedBarConfig()
            if let last = self.lastShownStrings, last == shown, self.lastShownConfig == cfg { return }
            self.lastShownStrings = shown
            self.lastShownConfig = cfg
            self.statusItem.button?.image = image
            self.cpuValueLabel.stringValue = cpuStr
            self.gpuValueLabel.stringValue = gpuStr
            self.netValueLabel.stringValue = netStr
            self.diskValueLabel.stringValue = diskStr
            self.ramValueLabel.stringValue = ramStr
            self.swapValueLabel.stringValue = swapStr
            self.cpuGraph.values = cpuHist
            self.ramGraph.values = ramHist
            self.netGraph.values = netHist
            self.diskGraph.values = diskHist

            // Breakdown rows (hidden entirely when there is no data).
            self.updateDetail(&self.netDetailItems, after: self.netSeparator,
                              titles: sample.net.map { s in
                s.slices.map { sl in
                    "\(Self.pad(sl.localName, to: 20))  ▲\(Self.mbs(sl.upBps)) ▼\(Self.mbs(sl.downBps))"
                }
            } ?? [])
            self.updateDetail(&self.diskDetailItems, after: self.diskSeparator,
                              titles: sample.disk.map { s in
                s.slices.map { sl in
                    "\(Self.pad(sl.name, to: 22))  R\(Self.mbs(sl.readBps)) W\(Self.mbs(sl.writeBps))"
                }
            } ?? [])
        }
    }

    /// Keeps the plain-text breakdown rows after a separator in sync.
    /// Plain NSMenuItems (no custom views) — the menu lays these out itself.
    ///
    /// While the menu is open (tracking) we never insert or remove items:
    /// a structural change reflows the menu mid-gesture, which has moved rows
    /// out from under the user's cursor (and once, into Quit). Open-state
    /// updates are in-place text changes on existing rows only; the row set
    /// is reconciled on the next tick with the menu closed.
    private func updateDetail(_ store: inout [NSMenuItem], after separator: NSMenuItem, titles: [String]) {
        let old = store.map(\.title)
        guard titles != old else { return }

        if titles.count == old.count {
            for (item, title) in zip(store, titles) {
                item.title = title
                item.attributedTitle = NSAttributedString(
                    string: title,
                    attributes: [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)]
                )
            }
            return
        }

        guard !menuOpen else { return }   // structural change: wait for menu closed

        for item in store { menu.removeItem(item) }
        store.removeAll(keepingCapacity: true)
        if titles.isEmpty {
            if let i = menu.items.firstIndex(where: { $0 === separator }) {
                menu.removeItem(at: i)
            }
            return
        }
        if !menu.items.contains(where: { $0 === separator }) {
            if separator === netSeparator {
                menu.insertItem(separator, at: menu.index(of: graphItem) + 1)
            } else {
                // Disk rows go after the last net row (or after the net sep).
                var anchor: NSMenuItem = graphItem
                if let last = netDetailItems.last { anchor = last }
                else if menu.items.contains(where: { $0 === netSeparator }) { anchor = netSeparator }
                menu.insertItem(separator, at: menu.index(of: anchor) + 1)
            }
        }
        var index = menu.index(of: separator) + 1
        for title in titles {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.attributedTitle = NSAttributedString(
                string: title,
                attributes: [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)]
            )
            menu.insertItem(item, at: index)
            store.append(item)
            index += 1
        }
    }

    /// Pure frame-based layout — no Auto Layout, no NSGridView.
    /// NSMenu sizes a custom item view from its frame, and a constraint-based
    /// container resolves to zero (empty dropdown). Fixed coordinates mean
    /// the layout can never reflow as digits change.
    private func buildStatsGridView() -> NSView {
        func label(_ s: String, x: CGFloat, y: CGFloat, width: CGFloat, right: Bool = false) -> NSTextField {
            let f = NSTextField(labelWithString: s)
            f.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            f.frame = NSRect(x: x, y: y, width: width, height: 16)
            if right { f.alignment = .right }
            return f
        }

        // Row tops (bottom-up y): CPU 46, GPU 30, Net 14, Disk -2 → use 46/30/14/0.
        // Left column:  label x=12 w=24, value x=40 w=44 (right-aligned).
        // Right column: label x=130 w=32, value x=166 w=56 (right-aligned).
        let y = ["CPU": 46.0, "GPU": 30.0, "Net": 14.0, "Disk": 0.0]

        cpuValueLabel  = label("—", x: 40,  y: y["CPU"]!,  width: 76, right: true)
        gpuValueLabel  = label("—", x: 40,  y: y["GPU"]!,  width: 76, right: true)
        netValueLabel  = label("—", x: 40,  y: y["Net"]!,  width: 76, right: true)
        diskValueLabel = label("—", x: 40,  y: y["Disk"]!, width: 76, right: true)
        ramValueLabel  = label("—", x: 166, y: y["CPU"]!,  width: 56, right: true)
        swapValueLabel = label("—", x: 166, y: y["GPU"]!,  width: 56, right: true)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 232, height: 62))
        for (name, yPos) in y {
            container.addSubview(label(name, x: 12, y: yPos, width: 24))
        }
        container.addSubview(label("RAM", x: 130, y: y["CPU"]!, width: 32))
        container.addSubview(label("Swap", x: 130, y: y["GPU"]!, width: 32))
        for v in [cpuValueLabel, gpuValueLabel, netValueLabel, diskValueLabel, ramValueLabel, swapValueLabel].compactMap({ $0 }) {
            container.addSubview(v)
        }
        return container
    }

    /// Four 60 s graphs: CPU and RAM on a fixed 0–100 % scale, Net and Disk
    /// autoscaled to the window maximum (floored at 1 MB/s so quiet traffic
    /// doesn't amplify noise). Same fixed-frame discipline as the grid.
    private func buildGraphBlockView() -> NSView {
        let rowH: CGFloat = 28, gap: CGFloat = 6, pad: CGFloat = 8
        let width: CGFloat = 232
        let graphX: CGFloat = 44, graphW: CGFloat = width - graphX - 12
        let height = pad * 2 + rowH * 4 + gap * 3
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))

        func row(_ title: String, y: CGFloat) -> GraphView {
            let l = NSTextField(labelWithString: title)
            l.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            l.frame = NSRect(x: 12, y: y + (rowH - 16) / 2, width: 28, height: 16)
            container.addSubview(l)
            let g = GraphView(frame: NSRect(x: graphX, y: y, width: graphW, height: rowH))
            container.addSubview(g)
            return g
        }

        // Top → bottom: CPU, RAM, Net, Disk (non-flipped: larger y = higher).
        cpuGraph = row("CPU", y: pad + 3 * (rowH + gap))
        ramGraph = row("RAM", y: pad + 2 * (rowH + gap))
        netGraph = row("Net", y: pad + (rowH + gap))
        diskGraph = row("Disk", y: pad)
        cpuGraph.fixedScale = 100
        ramGraph.fixedScale = 100
        netGraph.scaleFloor = 1_000_000
        diskGraph.scaleFloor = 1_000_000
        return container
    }

    /// Compact speed formats for the dropdown value cells (≈9 chars max).
    static func mbs(_ bps: Double) -> String {
        String(format: "%.1f", bps / 1_000_000)
    }
    static func formatSpeed(up: Double, down: Double) -> String {
        "▲\(mbs(up)) ▼\(mbs(down))"
    }
    static func pad(_ s: String, to width: Int) -> String {
        s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
    }

    // NSMenuDelegate — used only to know whether the dropdown is open, so
    // structural row changes are deferred out of the user's gesture.
    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        refreshBarMenuState()
    }

    // MARK: - Menu bar customization (issue #1)

    private func lockedBarConfig() -> BarConfig {
        barConfigLock.lock()
        defer { barConfigLock.unlock() }
        return barConfig
    }

    private func setBarConfig(_ transform: (inout BarConfig) -> Void) {
        barConfigLock.lock()
        transform(&barConfig)
        barConfig.save()
        barConfigLock.unlock()
        refreshBarMenuState()
    }

    @objc private func toggleShowCPU() { toggleBarMetric(\.showCPU, item: barMenuShowCPU) }
    @objc private func toggleShowGPU() { toggleBarMetric(\.showGPU, item: barMenuShowGPU) }
    @objc private func toggleShowRAM() { toggleBarMetric(\.showRAM, item: barMenuShowRAM) }

    /// Flip one metric's visibility. The last visible metric can't be hidden
    /// — an empty menu bar slot is worse than a stubborn checkbox.
    private func toggleBarMetric(_ keyPath: WritableKeyPath<BarConfig, Bool>, item: NSMenuItem) {
        let cfg = lockedBarConfig()
        let visibleCount = [cfg.showCPU, cfg.showGPU, cfg.showRAM].filter { $0 }.count
        if cfg[keyPath: keyPath] && visibleCount == 1 { return }
        setBarConfig { $0[keyPath: keyPath].toggle() }
    }

    @objc private func chooseColor(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        switch sender.menu?.title {
        case "CPU color": setBarConfig { $0.cpuColor = key }
        case "GPU color": setBarConfig { $0.gpuColor = key }
        case "RAM color": setBarConfig { $0.ramColor = key }
        default: break
        }
    }

    /// "CPU color ▸"-style submenu: Default + the fixed palette. The palette
    /// key rides in representedObject (titles are capitalized for display).
    private func addColorSubmenu(to parent: NSMenu, title: String) -> NSMenu {
        let submenu = NSMenu(title: title)
        let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        holder.submenu = submenu
        parent.addItem(holder)
        for key in BarConfig.paletteKeys {
            let item = NSMenuItem(title: key.capitalized, action: #selector(chooseColor(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = key
            submenu.addItem(item)
        }
        return submenu
    }

    private func refreshBarMenuState() {
        let cfg = lockedBarConfig()
        barMenuShowCPU.state = cfg.showCPU ? .on : .off
        barMenuShowGPU.state = cfg.showGPU ? .on : .off
        barMenuShowRAM.state = cfg.showRAM ? .on : .off
        markColorItem(in: barMenuColorCPU, matching: cfg.cpuColor)
        markColorItem(in: barMenuColorGPU, matching: cfg.gpuColor)
        markColorItem(in: barMenuColorRAM, matching: cfg.ramColor)
    }

    private func markColorItem(in submenu: NSMenu, matching key: String) {
        for item in submenu.items {
            item.state = (item.representedObject as? String == key) ? .on : .off
        }
    }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    /// About window. Deliberately a non-modal window rather than an NSAlert:
    /// A healthy process can still lose its item: FrontBoard sometimes fails
    /// to re-create the NSStatusItem scene after a display change (XPC race,
    /// "Error creating FBSScene ... NSStatusItemView") and the item never
    /// comes back. A live item always owns an NSStatusBarWindow, so a
    /// windowless button for > 5 s is the tell. The 5 s persistence also
    /// swallows the async scene registration right after launch.
    private func checkStatusItemAlive() {
        if statusItem.button?.window == nil {
            if itemLostSince == nil {
                itemLostSince = CFAbsoluteTimeGetCurrent()
            } else if let since = itemLostSince,
                      CFAbsoluteTimeGetCurrent() - since > 5.0 {
                itemLostSince = nil
                watchdog.reportItemLost()
            }
        } else {
            itemLostSince = nil
        }
    }

    /// a modal loop runs in modal-panel run-loop mode, where the watchdog
    /// heartbeat timer (.common mode) would stop firing — a box left open
    /// >5 s would trip the self-restart. orderFront is non-blocking, so the
    /// run loop keeps beating while the window sits open.
    ///
    /// Created once, retained; re-clicking just brings it forward.
    @objc private func showAboutWindow() {
        if aboutWindow == nil { aboutWindow = makeAboutWindow() }
        NSApp.activate(ignoringOtherApps: true)
        aboutWindow?.makeKeyAndOrderFront(nil)
    }

    private func makeAboutWindow() -> NSWindow {
        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.1.0"
        let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
        let osString = ProcessInfo.processInfo.operatingSystemVersionString
            .replacingOccurrences(of: "Version ", with: "")

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 216),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        window.title = "About Tach"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        let content = window.contentView!

        func label(_ text: String, y: CGFloat, size: CGFloat,
                   weight: NSFont.Weight = .regular, color: NSColor = .labelColor) {
            let l = NSTextField(labelWithString: text)
            l.font = NSFont.systemFont(ofSize: size, weight: weight)
            l.textColor = color
            l.frame = NSRect(x: 24, y: y, width: 420 - 48, height: size + 8)
            content.addSubview(l)
        }

        label("Tach \(version)", y: 164, size: 18, weight: .bold)
        label("A lightweight menu bar system monitor for Apple Silicon.",
              y: 136, size: 12, color: .secondaryLabelColor)
        label("Designed and built by Grant.", y: 114, size: 12)

        let sep = NSBox(frame: NSRect(x: 24, y: 94, width: 372, height: 1))
        sep.boxType = .separator
        content.addSubview(sep)

        label("Single process — no helpers, no IPC, no modals.",
              y: 68, size: 11, color: .secondaryLabelColor)
        label("Stale-value guard + self-watchdog: it recovers, you don't force-quit.",
              y: 50, size: 11, color: .secondaryLabelColor)
        label("macOS \(osString) · arm64 · build \(build)",
              y: 22, size: 11, color: .tertiaryLabelColor)

        window.center()
        return window
    }

    /// SMAppService.mainApp registers the running bundle as a login item.
    /// Failures are shown in the menu title rather than swallowed — a silent
    /// "Launch at Login" that doesn't launch is exactly the iStat class of
    /// bug this app exists to avoid.
    @objc private func toggleLoginItem() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
            refreshLoginItemState()
        } catch {
            loginItem.title = "Launch at Login (failed)"
            loginItem.toolTip = error.localizedDescription
        }
    }

    private func refreshLoginItemState() {
        switch SMAppService.mainApp.status {
        case .enabled:
            loginItem.title = "Launch at Login"
            loginItem.state = .on
            loginItem.toolTip = nil
        case .requiresApproval:
            loginItem.title = "Launch at Login (needs approval in System Settings)"
            loginItem.state = .off
            loginItem.toolTip = "Enable it under System Settings → General → Login Items"
        default:   // .notRegistered, .failed
            loginItem.title = "Launch at Login"
            loginItem.state = .off
            loginItem.toolTip = nil
        }
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }
}
