import MemwhereCore
import ServiceManagement
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let store = Store(isDemo: CommandLine.arguments.contains("--demo"))
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private var menuBarTimer: Timer?
    private var openTimer: Timer?
    private var compositionTimer: Timer?
    private var activityTimer: Timer?
    private var processorTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        popover.behavior = .transient
        popover.delegate = self
        let controller = NSHostingController(rootView: PopoverView(store: store))
        controller.sizingOptions = .preferredContentSize
        popover.contentViewController = controller
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        updateMenuBar()
        menuBarTimer = .scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateMenuBar() }
        }
        // Looking at every process costs a few seconds of CPU, so the colors refresh far less often than the numbers.
        Task { await store.refresh(); updateMenuBar() }
        compositionTimer = .scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.store.refresh(); self?.updateMenuBar() }
        }
        activityTimer = .scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                // Left in front of an empty chair doesn't count as being used.
                let anyInput = CGEventType(rawValue: ~0)!
                let away = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) > 120
                if !away, let front = NSWorkspace.shared.frontmostApplication { self?.store.noteFrontmost(front.processIdentifier) }
                self?.store.watchActivity()
            }
        }
        if CommandLine.arguments.contains("--open") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.toggle() }
        }
    }

    private func updateMenuBar() {
        store.refreshSystem()
        guard let system = store.system, let button = item.button else { return }
        button.image = MenuBarLabel(system: system, snapshot: store.snapshot, options: .saved, processor: store.processorShare).image()
        button.title = ""
        button.imagePosition = .imageOnly
        let summary = "\(percent(system.used, of: system.total)) of memory in use, \(size(system.available)) available"
        let largest = store.snapshot?.groups.prefix(5).map { "\(size($0.ram))  \($0.name)" } ?? []
        button.toolTip = ([summary] + largest).joined(separator: "\n")
        button.setAccessibilityLabel("Memwhere, \(summary)")
    }

    private func showOptions() {
        let menu = NSMenu()
        for (title, option) in MenuBarOptions.all {
            let entry = NSMenuItem(title: title, action: #selector(toggleOption), keyEquivalent: "")
            entry.target = self
            entry.tag = option.rawValue
            entry.state = MenuBarOptions.saved.contains(option) ? .on : .off
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Memwhere", action: #selector(NSApplication.terminate), keyEquivalent: "q"))
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
            if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            NSAlert(error: error).runModal()
        }
    }

    @objc private func toggleOption(_ sender: NSMenuItem) {
        MenuBarOptions.saved.formSymmetricDifference(MenuBarOptions(rawValue: sender.tag))
        updateMenuBar()
    }

    @objc private func toggle() {
        guard let button = item.button else { return }
        if NSApp.currentEvent?.type == .rightMouseUp { showOptions(); return }
        if popover.isShown { popover.performClose(nil); return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        store.watchProcessor()
        processorTimer = .scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.store.watchProcessor() }
        }
        Task { await store.refresh() }
        openTimer = .scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.store.refresh() }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        openTimer?.invalidate()
        openTimer = nil
        processorTimer?.invalidate()
        processorTimer = nil
        store.stopWatchingProcessor()
    }
}

/// `--render <folder>` draws each screen to a PNG, for the README and for checking the design.
@MainActor
func render(to folder: String, store: Store) async {
    await store.refresh()
    await store.scanModels()
    store.watchProcessor()
    try? await Task.sleep(nanoseconds: 3_000_000_000)
    store.watchProcessor()
    let screens: [(String, PopoverView)] = [
        ("memory", PopoverView(store: store)), ("models", PopoverView(store: store, zoomed: .model)),
        ("simulators", PopoverView(store: store, zoomed: .simulator)), ("fit", PopoverView(store: store, page: .fit)),
        ("processor", PopoverView(store: store, page: .processor)), ("queue", PopoverView(store: store, page: .queue)),
    ]
    if let system = store.system {
        let every = MenuBarOptions([.percent, .available, .largest, .processor])
        for (name, options) in [("bar-default", MenuBarOptions.standard), ("bar-everything", every)] {
            let label = MenuBarLabel(system: system, snapshot: store.snapshot, options: options, processor: 0.96)
            let renderer = ImageRenderer(content: label.padding(6).background(Color.black).environment(\.colorScheme, .dark))
            renderer.scale = 4
            if let image = renderer.cgImage {
                try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: "\(folder)/\(name).png"))
            }
        }
    }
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
