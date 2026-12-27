import Foundation
import MemwhereCore

struct Overview {
    var snapshot: Snapshot
    var terminal: Terminal
    var showAll = false

    private struct Segment { var name: String; var bytes: UInt64; var color: Terminal.Color; var symbol: String }

    private var segments: [Segment] {
        [
            Segment(name: "Models", bytes: snapshot.ram(.model), color: .magenta, symbol: "█"),
            Segment(name: "Simulators", bytes: snapshot.ram(.simulator), color: .cyan, symbol: "▓"),
            Segment(name: "Coding agents", bytes: snapshot.ram(.agent), color: .yellow, symbol: "▒"),
            Segment(name: "Apps", bytes: snapshot.ram(.app), color: .blue, symbol: "█"),
            Segment(name: "macOS processes", bytes: snapshot.ram(.system), color: .green, symbol: "▓"),
            Segment(name: "Kernel, shared libraries and file cache", bytes: snapshot.unattributed, color: .gray, symbol: "░"),
            Segment(name: "Free", bytes: snapshot.system.free, color: .gray, symbol: "·"),
        ]
    }

    func text() -> String {
        let system = snapshot.system
        var lines = [
            terminal.paint("\(size(system.total)) unified memory", .bold)
                + "   pressure \(system.pressure)   swap \(size(system.swapUsed))",
            "",
            bar(),
            "",
        ]
        for segment in segments where segment.bytes > 0 {
            lines.append("  \(terminal.paint(segment.symbol, segment.color)) \(rightAligned(size(segment.bytes), 8))  \(segment.name)")
        }
        lines += ["", "About \(size(system.available)) can be used before macOS has to compress or swap.", ""]
        lines += section(.model, "MODELS")
        lines += section(.simulator, "SIMULATORS")
        lines += section(.agent, "CODING AGENTS")
        lines += section(.app, "APPS")
        if showAll { lines += section(.system, "MACOS PROCESSES") }
        lines.append(terminal.paint("RAM includes an estimated share of compressed memory. The compressed column is its original size.", .gray))
        return lines.joined(separator: "\n")
    }

    private func bar() -> String {
        let shown = segments.filter { $0.bytes > 0 }
        let total = shown.reduce(0) { $0 + $1.bytes }
        var result = "", used = 0, sum: UInt64 = 0
        // Rounding the running total, not each part, keeps the bar exactly as wide as the terminal.
        for segment in shown {
            sum += segment.bytes
            let end = Int((Double(sum) / Double(total) * Double(terminal.width)).rounded())
            result += terminal.paint(String(repeating: segment.symbol, count: end - used), segment.color)
            used = end
        }
        return result
    }

    private func activity(_ group: MemoryGroup) -> String? {
        guard group.kind != .system else { return nil }
        if group.isWorking == true { return ActivityStatus.working.text }
        // A single look can't tell how long something has been idle, only when it was last known to be used.
        return group.lastActive == nil ? nil : ActivityLog().status(group).text
    }

    private func section(_ kind: GroupKind, _ title: String) -> [String] {
        let all = snapshot.groups.filter { $0.kind == kind }
        guard !all.isEmpty else { return [] }
        let shown = showAll ? all : Array(all.filter { $0.ram >= 100 << 20 }.prefix(8))
        let nameWidth = terminal.width - 38
        var lines = [terminal.paint(padded(title, nameWidth) + "        RAM  compressed  processes", .bold)]
        for group in shown {
            lines.append(padded(truncated("  " + printable(group.name), nameWidth), nameWidth)
                + rightAligned(size(group.ram), 11) + rightAligned(size(group.compressed), 12)
                + rightAligned("\(group.processCount)", 11))
            if kind != .model, kind != .simulator, let activity = activity(group) {
                lines.append(terminal.paint("    \(activity)", .gray))
            }
            if kind == .model {
                let weights = group.mappedWeights > 0
                    ? "\(size(group.mappedWeights)) weights (Activity Monitor shows only \(size(group.footprint)))"
                    : "weights are part of the process's own memory"
                lines.append(terminal.paint(truncated("    \(activity(group).map { $0 + ". " } ?? "")\(printable(group.detail ?? "")): \(weights)", terminal.width), .gray))
            }
            if kind == .simulator, let udid = group.detail {
                lines.append(terminal.paint("    \(activity(group).map { $0 + ": " } ?? "")xcrun simctl shutdown \(udid)", .gray))
            }
        }
        if all.count > shown.count {
            let rest = all.dropFirst(shown.count).reduce(0) { $0 + $1.ram }
            lines.append(terminal.paint("  \(all.count - shown.count) more, \(size(rest)) (--all to show)", .gray))
        }
        return lines + [""]
    }
}

struct ModelsReport {
    var models: [DiskModel]
    var snapshot: Snapshot
    var context: Int
    var terminal: Terminal

    func text() -> String {
        guard !models.isEmpty else {
            return "No GGUF or safetensors models found. If yours are somewhere unusual, add --dir <folder>."
        }
        let nameWidth = terminal.width - 50
        var lines = [
            terminal.paint("Room for a \(size(snapshot.room)) model right now", .bold) + "   (GPU limit \(size(snapshot.system.gpuLimit)))",
            "",
            terminal.paint(padded("MODEL", nameWidth) + "   on disk      needs  fits now?", .bold),
        ]
        for model in models {
            var name = printable(model.name)
            if let group = model.duplicateGroup { name = "[\(group)] " + name }
            lines.append(padded(truncated(name, nameWidth), nameWidth) + rightAligned(size(model.bytes), 10)
                + rightAligned("~" + size(model.memoryNeeded(context: context)), 11) + "  " + verdict(model))
        }
        lines += ["", terminal.paint("\"needs\" is an estimate: weights, cache for \(context) tokens (--context) and working space.", .gray)]
        lines += stoppable()
        lines += duplicates()
        return lines.joined(separator: "\n")
    }

    private func verdict(_ model: DiskModel) -> String {
        if model.missingShards > 0 { return terminal.paint("incomplete, \(model.missingShards) files missing", .red) }
        switch snapshot.fit(model, context: context) {
        case .loaded: return terminal.paint("already loaded", .magenta)
        case .fits: return terminal.paint("yes", .green)
        case .short(let bytes): return terminal.paint("no, short by \(size(bytes))", .yellow)
        case .exceedsGPULimit: return terminal.paint("no, over the GPU limit", .red)
        }
    }

    private func stoppable() -> [String] {
        let isShort = models.contains { if case .short = snapshot.fit($0, context: context) { return true } else { return false } }
        guard isShort, !snapshot.stoppable.isEmpty else { return [] }
        return ["", terminal.paint("To make room, stopping these frees up to:", .bold)]
            + snapshot.stoppable.map { "  \(rightAligned(size($0.ram), 8))  \(printable($0.name))" }
    }

    private func duplicates() -> [String] {
        let groups = Dictionary(grouping: models.filter { $0.duplicateGroup != nil }) { $0.duplicateGroup! }
        guard !groups.isEmpty else { return [] }
        var lines = ["", terminal.paint("Same weights stored more than once:", .bold)]
        for (number, copies) in groups.sorted(by: { $0.key < $1.key }) {
            lines.append("  [\(number)] \(copies.count) copies")
            for copy in copies {
                let more = copy.files.count > 1 ? " and \(copy.files.count - 1) more" : ""
                let path = (copy.files[0] as NSString).abbreviatingWithTildeInPath
                lines.append("      \(copy.source): \(printable(path))\(more)")
            }
        }
        return lines + [terminal.paint("Compared by tensor layout and sampled data, not every byte. Copies made in Finder may already share storage.", .gray)]
    }
}
