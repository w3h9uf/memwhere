import MemwhereCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let store = Store(isDemo: CommandLine.arguments.contains("--demo"))
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private var menuBarTimer: Timer?
    private var openTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        popover.behavior = .transient
        popover.delegate = self
        let controller = NSHostingController(rootView: PopoverView(store: store))
        controller.sizingOptions = .preferredContentSize
        popover.contentViewController = controller
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.imagePosition = .imageLeading
        updateMenuBar()
        menuBarTimer = .scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateMenuBar() }
        }
        if CommandLine.arguments.contains("--open") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.toggle() }
        }
    }

    private func updateMenuBar() {
        store.refreshSystem()
        guard let system = store.system, let button = item.button else { return }
        let room = Double(system.room) / Double(1 << 30)
        button.image = Self.icon(used: 1 - Double(system.available) / Double(system.total))
        button.title = String(format: "%.0f GB", room)
        button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        button.setAccessibilityLabel(String(format: "Memwhere, room for a %.0f gigabyte model", room))
    }

    /// A tiny core sample that fills up.
    private static func icon(used: Double) -> NSImage {
        let image = NSImage(size: NSSize(width: 10, height: 16), flipped: false) { rect in
            let frame = rect.insetBy(dx: 1, dy: 1)
            NSColor.black.setStroke()
            let outline = NSBezierPath(rect: frame.insetBy(dx: 0.5, dy: 0.5))
            outline.lineWidth = 1
            outline.stroke()
            NSColor.black.setFill()
            NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height * used).fill()
            return true
        }
        image.isTemplate = true
        return image
    }

    @objc private func toggle() {
        guard let button = item.button else { return }
        if popover.isShown { popover.performClose(nil); return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        Task { await store.refresh() }
        openTimer = .scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.store.refresh() }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        openTimer?.invalidate()
        openTimer = nil
    }
}

/// `--render <folder>` draws each screen to a PNG, for the README and for checking the design.
@MainActor
func render(to folder: String, store: Store) async {
    await store.refresh()
    await store.scanModels()
    let screens: [(String, PopoverView)] = [
        ("memory", PopoverView(store: store)), ("models", PopoverView(store: store, zoomed: .model)),
        ("simulators", PopoverView(store: store, zoomed: .simulator)), ("fit", PopoverView(store: store, page: .fit)),
    ]
    for (name, view) in screens {
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearance)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 300_000_000)
            let size = host.bounds.size
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2),
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { continue }
            bitmap.size = size
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(folder)/\(name)-\(suffix).png"))
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = MainActor.assumeIsolated { AppDelegate() }
if let index = CommandLine.arguments.firstIndex(of: "--render"), index + 1 < CommandLine.arguments.count {
    let folder = CommandLine.arguments[index + 1]
    Task { @MainActor in
        await render(to: folder, store: Store(isDemo: CommandLine.arguments.contains("--demo")))
        exit(0)
    }
} else {
    app.delegate = delegate
}
app.run()
