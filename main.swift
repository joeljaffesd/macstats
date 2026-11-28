// macstats — ultra-light menu bar CPU / memory monitor.
import AppKit
import Darwin

// MARK: - Sampling (all public Mach / sysctl APIs)

let hostPort = mach_host_self()   // cache: each mach_host_self() call adds a port ref
let pageSize = UInt64(vm_kernel_page_size)
let totalRAM = ProcessInfo.processInfo.physicalMemory

struct CPU { var user = 0.0, system = 0.0; var total: Double { user + system } }

struct Mem {
    var app: UInt64 = 0, wired: UInt64 = 0, compressed: UInt64 = 0, cached: UInt64 = 0
    var used: UInt64 { app + wired + compressed }
    var swapUsed: UInt64 = 0, swapTotal: UInt64 = 0
}

enum Pressure: Int32 {
    case normal = 1, warning = 2, critical = 4
    var label: String { switch self { case .normal: "Normal"; case .warning: "Warning"; case .critical: "Critical" } }
    var color: NSColor { switch self { case .normal: .systemGreen; case .warning: .systemYellow; case .critical: .systemRed } }
}

final class Sampler {
    private var prevTicks: [UInt32]?

    func resetCPU() { prevTicks = nil }

    /// CPU utilisation since the previous call (nil on the first call).
    func cpu() -> CPU? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(hostPort, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let t = info.cpu_ticks
        let ticks = [t.0, t.1, t.2, t.3]   // user, system, idle, nice
        defer { prevTicks = ticks }
        guard let p = prevTicks else { return nil }
        let d = zip(ticks, p).map { Double($0 &- $1) }
        let sum = d.reduce(0, +)
        guard sum > 0 else { return CPU() }
        return CPU(user: (d[0] + d[3]) / sum, system: d[1] / sum)
    }

    func memory() -> Mem {
        var m = Mem()
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
            }
        }
        if kr == KERN_SUCCESS {
            let anon = UInt64(vm.internal_page_count), purgeable = UInt64(vm.purgeable_count)
            m.app = (anon > purgeable ? anon - purgeable : 0) * pageSize
            m.wired = UInt64(vm.wire_count) * pageSize
            m.compressed = UInt64(vm.compressor_page_count) * pageSize
            m.cached = (UInt64(vm.external_page_count) + purgeable) * pageSize
        }
        var swap = xsw_usage(); var sz = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &sz, nil, 0) == 0 {
            m.swapUsed = swap.xsu_used; m.swapTotal = swap.xsu_total
        }
        return m
    }

    func pressure() -> Pressure {
        var lvl: Int32 = 1; var sz = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &lvl, &sz, nil, 0)
        return Pressure(rawValue: lvl) ?? .normal
    }

    func loadAvg() -> [Double] {
        var l = [0.0, 0.0, 0.0]
        getloadavg(&l, 3)
        return l
    }
}

// MARK: - Formatting

func gb(_ b: UInt64) -> String { String(format: "%.1f GB", Double(b) / 1_073_741_824) }
/// Pad to 3 chars with figure spaces (same width as digits) so the item never jiggles.
func pct(_ x: Double) -> String {
    let s = String(Int((x * 100).rounded()))
    return String(repeating: "\u{2007}", count: max(0, 3 - s.count)) + s + "%"
}

/// Highlight strength behind each readout (0–1); low enough that text stays legible in light and dark mode.
let highlightAlpha: CGFloat = 0.4

/// CPU highlight: green under 50%, yellow under 80%, red above.
func cpuLevelColor(_ x: Double) -> NSColor {
    x < 0.5 ? .systemGreen : x < 0.8 ? .systemYellow : .systemRed
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let interval: TimeInterval = 2
    let sampler = Sampler()
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var timer: Timer?
    var pressureSource: DispatchSourceMemoryPressure?
    var menuOpen = false

    var cpu = CPU()
    var pressure = Pressure.normal
    var lastTitle = ""

    // Menu rows
    let cpuRow = NSMenuItem(), loadRow = NSMenuItem()
    let pressureRow = NSMenuItem(), usedRow = NSMenuItem(), appRow = NSMenuItem()
    let wiredRow = NSMenuItem(), compRow = NSMenuItem(), cachedRow = NSMenuItem(), swapRow = NSMenuItem()

    let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)

    func applicationDidFinishLaunching(_ n: Notification) {
        menu.autoenablesItems = false
        menu.delegate = self
        for r in [cpuRow, loadRow] { menu.addItem(r) }
        menu.addItem(.separator())
        for r in [pressureRow, usedRow, appRow, wiredRow, compRow, cachedRow, swapRow] { menu.addItem(r) }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit macstats", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu

        pressure = sampler.pressure()
        _ = sampler.cpu()   // prime the CPU delta
        render()

        // Memory pressure: event-driven, no polling.
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            self.pressure = self.sampler.pressure()
            self.render()
        }
        src.resume()
        pressureSource = src

        // Stop sampling while the display is asleep or the user is switched out.
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.stop() }
        }
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.start() }
        }
        start()
    }

    func start() {
        guard timer == nil else { return }
        sampler.resetCPU(); _ = sampler.cpu()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = interval / 4          // let macOS coalesce wakeups
        RunLoop.main.add(t, forMode: .common) // keep updating while the menu is open
        timer = t
    }

    func stop() { timer?.invalidate(); timer = nil }

    func tick() {
        if let c = sampler.cpu() { cpu = c }
        render()
    }

    func render() {
        let mem = sampler.memory()
        let memFrac = Double(mem.used) / Double(totalRAM)
        let cpuText = "CPU \(pct(cpu.total))", memText = "MEM \(pct(memFrac))"
        let cpuColor = cpuLevelColor(cpu.total)
        guard let button = item.button else { return }
        // Text colour is baked into the image, so the menu bar's light/dark state is part of the key.
        // (Polled here rather than KVO-observed: observing effectiveAppearance on a status button
        // feeds back into its own redraws and pegs the CPU.)
        let appearanceName = button.effectiveAppearance.name.rawValue
        let key = cpuText + memText + pressure.label + cpuColor.description + appearanceName
        if key != lastTitle {   // only redraw when something visible changed
            lastTitle = key
            button.title = ""
            button.image = pills([(cpuText, cpuColor), (memText, pressure.color)], appearance: button.effectiveAppearance)
        }
        if menuOpen { fillMenu(mem) }
    }

    /// Draws each readout as text on a rounded, tinted pill.
    func pills(_ parts: [(String, NSColor)], appearance: NSAppearance) -> NSImage {
        let padX: CGFloat = 6, gap: CGFloat = 4
        let height = min(18, NSStatusBar.system.thickness - 4)
        let attrs: [NSAttributedString.Key: Any] = [.font: font]
        let sizes = parts.map { ($0.0 as NSString).size(withAttributes: attrs) }
        let width = sizes.reduce(0) { $0 + ceil($1.width) + 2 * padX } + gap * CGFloat(parts.count - 1)
        // Rasterise once into a bitmap: a drawing-handler image gets re-run every time the
        // menu bar re-renders itself, which is constantly.
        let scale = item.button?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ceil(width * scale)), pixelsHigh: Int(ceil(height * scale)),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        appearance.performAsCurrentDrawingAppearance {
            var textAttrs = attrs
            textAttrs[.foregroundColor] = NSColor.labelColor
            var x: CGFloat = 0
            for (part, size) in zip(parts, sizes) {
                let w = ceil(size.width) + 2 * padX
                let r = NSRect(x: x, y: 0, width: w, height: height)
                part.1.withAlphaComponent(highlightAlpha).setFill()
                NSBezierPath(roundedRect: r, xRadius: height / 2, yRadius: height / 2).fill()
                (part.0 as NSString).draw(at: NSPoint(x: x + padX, y: (height - size.height) / 2), withAttributes: textAttrs)
                x += w + gap
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        img.isTemplate = false
        return img
    }

    func fillMenu(_ mem: Mem) {
        let l = sampler.loadAvg()
        cpuRow.title = String(format: "CPU  %.1f%%   (user %.1f%%, system %.1f%%)", cpu.total * 100, cpu.user * 100, cpu.system * 100)
        loadRow.title = String(format: "Load average  %.2f  %.2f  %.2f", l[0], l[1], l[2])
        pressureRow.title = "Memory pressure  \(pressure.label)"
        usedRow.title = "Memory used  \(gb(mem.used)) of \(gb(totalRAM))"
        appRow.title = "    App memory  \(gb(mem.app))"
        wiredRow.title = "    Wired  \(gb(mem.wired))"
        compRow.title = "    Compressed  \(gb(mem.compressed))"
        cachedRow.title = "Cached files  \(gb(mem.cached))"
        swapRow.title = "Swap used  \(gb(mem.swapUsed)) of \(gb(mem.swapTotal))"
    }

    func menuWillOpen(_ m: NSMenu) { menuOpen = true; fillMenu(sampler.memory()) }
    func menuDidClose(_ m: NSMenu) { menuOpen = false }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
