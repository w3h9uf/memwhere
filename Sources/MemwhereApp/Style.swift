import MemwhereCore
import SwiftUI

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                           blue: CGFloat(hex & 255) / 255, alpha: 1)
        })
    }

    static let surface = Color(light: 0xF4F6F5, dark: 0x14191A)
    static let raised = Color(light: 0xFFFFFF, dark: 0x1E2526)
    static let ink = Color(light: 0x14191A, dark: 0xEDF1EF)
    static let quiet = Color(light: 0x5C6866, dark: 0x93A09D)
    static let hairline = Color(light: 0xBAC4C1, dark: 0x4A5657)
}

/// One layer of the core sample. Free space and the kernel are layers too, so the column always adds up.
enum Layer: Hashable, CaseIterable {
    case free, model, simulator, agent, app, system, kernel
    /// Several kinds added up. Never a layer of memory.
    case mixed

    static let allCases: [Layer] = [.free, .model, .simulator, .agent, .app, .system, .kernel]

    var kind: GroupKind? {
        switch self {
        case .model: return .model
        case .simulator: return .simulator
        case .agent: return .agent
        case .app: return .app
        case .system: return .system
        case .free, .kernel, .mixed: return nil
        }
    }

    var title: String {
        switch self {
        case .free: return "Unused"
        case .model: return "Models"
        case .simulator: return "Simulators"
        case .agent: return "Coding agents"
        case .app: return "Apps"
        case .system: return "macOS processes"
        case .kernel: return "Kernel and file cache"
        case .mixed: return "Smaller"
        }
    }

    var color: Color {
        switch self {
        case .free: return .clear
        case .model: return Color(light: 0xF2541B, dark: 0xFF6A33)
        case .simulator: return Color(light: 0x12908C, dark: 0x25B0AA)
        case .agent: return Color(light: 0xE0A80F, dark: 0xF2C230)
        case .app: return Color(light: 0x2F6FB5, dark: 0x4C8FD6)
        case .system: return Color(light: 0x5F8F4E, dark: 0x79AC66)
        case .kernel: return Color(light: 0x9AA6A3, dark: 0x5B6866)
        case .mixed: return .quiet
        }
    }
}

func size(_ bytes: UInt64) -> String {
    let gigabytes = Double(bytes) / Double(1 << 30)
    if gigabytes >= 99.95 { return String(format: "%.0f GB", gigabytes) }
    if gigabytes >= 0.995 { return String(format: "%.1f GB", gigabytes) }
    return String(format: "%.0f MB", Double(bytes) / Double(1 << 20))
}

func percent(_ bytes: UInt64, of total: UInt64) -> String {
    let value = Double(bytes) / Double(max(1, total)) * 100
    return value > 0 && value < 1 ? "<1%" : String(format: "%.0f%%", value)
}

extension SystemMemory {
    var used: UInt64 { total - available }
}

extension Snapshot {
    func bytes(_ layer: Layer) -> UInt64 {
        switch layer {
        case .free: return system.free
        case .kernel: return unattributed
        default: return layer.kind.map(ram) ?? 0
        }
    }

    func groups(_ layer: Layer) -> [MemoryGroup] { groups.filter { $0.kind == layer.kind } }

    /// The groups worth a row of their own, with the long tail added up in one last row.
    func foldedGroups(_ layer: Layer) -> [MemoryGroup] {
        let all = groups(layer)
        let shown = all.prefix(12).filter { $0.ram >= 100 << 20 }
        let rest = all.dropFirst(shown.count)
        guard rest.count > 1, var tail = rest.first else { return all }
        for group in rest.dropFirst() {
            tail.ram += group.ram
            tail.compressed += group.compressed
            tail.processCount += group.processCount
        }
        tail.name = "\(rest.count) smaller"
        tail.detail = nil
        tail.lastActive = nil
        tail.isWorking = nil
        return shown + [tail]
    }
}

extension MemoryGroup {
    var simulatorUDID: String? { kind == .simulator ? detail : nil }
}
