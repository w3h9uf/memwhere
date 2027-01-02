import MemwhereCore
import SwiftUI

struct MenuBarOptions: OptionSet {
    let rawValue: Int
    static let percent = MenuBarOptions(rawValue: 1)
    static let available = MenuBarOptions(rawValue: 2)
    static let largest = MenuBarOptions(rawValue: 4)
    static let processor = MenuBarOptions(rawValue: 8)
    static let standard: MenuBarOptions = [.percent, .available]
    static let all: [(String, MenuBarOptions)] = [
        ("Show Percentage in Use", .percent), ("Show Memory Left", .available), ("Show Largest User", .largest),
        ("Show Processor in Use", .processor),
    ]

    static var saved: MenuBarOptions {
        get { (UserDefaults.standard.object(forKey: "menuBar") as? Int).map(MenuBarOptions.init) ?? .standard }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "menuBar") }
    }
}

/// Numbers over a strip that shows, to scale, what the memory is used for.
struct MenuBarLabel: View {
    var system: SystemMemory
    var snapshot: Snapshot?
    var options: MenuBarOptions
    var processor: Double?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !text.isEmpty {
                Text(text).font(.system(size: 11, weight: .semibold)).monospacedDigit().fixedSize()
            }
            strip.frame(height: text.isEmpty ? 8 : 4)
        }
        .frame(minWidth: 40)
        .fixedSize()
        .foregroundStyle(system.pressure == "normal" ? Color.primary : Layer.model.color)
    }

    private var text: String {
        var parts: [String] = []
        if options.contains(.percent) { parts.append(percent(system.used, of: system.total)) }
        if options.contains(.available) { parts.append(String(format: "%.0f GB left", Double(system.available) / Double(1 << 30))) }
        if options.contains(.largest), let snapshot,
           let top = Layer.allCases.filter({ $0.kind != nil }).max(by: { snapshot.bytes($0) < snapshot.bytes($1) }) {
            parts.append("\(top.title) \(percent(snapshot.bytes(top), of: system.total))")
        }
        if options.contains(.processor), let processor { parts.append(String(format: "CPU %.0f%%", processor * 100)) }
        return parts.joined(separator: "  ")
    }

    private var strip: some View {
        Canvas { context, canvas in
            context.fill(Path(CGRect(origin: .zero, size: canvas)), with: .color(.primary.opacity(0.25)))
            var x: CGFloat = 0
            func add(_ bytes: UInt64, _ color: Color) {
                let width = canvas.width * Double(bytes) / Double(system.total)
                context.fill(Path(CGRect(x: x, y: 0, width: width, height: canvas.height)), with: .color(color))
                x += width
            }
            var known: UInt64 = 0
            if let snapshot {
                for layer in Layer.allCases where layer.kind != nil {
                    add(snapshot.bytes(layer), layer.color)
                    known += snapshot.bytes(layer)
                }
            }
            if system.used > known { add(system.used - known, .primary.opacity(0.7)) }
        }
    }

    @MainActor
    func image() -> NSImage? {
        // Menu bar text follows the wallpaper, not just the system theme.
        let dark = NSApp.windows.first { $0.className.contains("StatusBar") }?.effectiveAppearance
            .bestMatch(from: [.aqua, .darkAqua, .vibrantDark, .vibrantLight]).map { $0 == .darkAqua || $0 == .vibrantDark } ?? true
        let renderer = ImageRenderer(content: environment(\.colorScheme, dark ? .dark : .light))
        renderer.scale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        return renderer.nsImage
    }
}
