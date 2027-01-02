import MemwhereCore
import SwiftUI

func cores(_ value: Double) -> String { String(format: value < 0.1 ? "%.2f" : "%.1f", value) }

/// The same core sample as memory, but of the processor: the whole column is every core this Mac has.
struct ProcessorPage: View {
    @ObservedObject var store: Store
    var snapshot: Snapshot
    @State private var hovered: String?

    private let columnWidth: CGFloat = 72
    private let height = PopoverView.contentHeight

    private struct Row: Identifiable {
        var id: String
        var name: String
        var layer: Layer
        var cores: Double
        var note: String
    }

    var body: some View {
        if let use = store.processor {
            let rows = rows(use)
            HStack(alignment: .top, spacing: 18) {
                CoreSample(slabs: slabs(use, rows), highlighted: hovered).frame(width: columnWidth, height: height, alignment: .topLeading)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(rows) { row in
                            line(row).onHover { hovered = $0 ? row.id : nil }
                        }
                    }
                }
                .scrollIndicators(.never)
            }
            .frame(height: height, alignment: .top)
        } else {
            Text("Measuring for a moment…").foregroundStyle(Color.quiet).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func line(_ row: Row) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                RoundedRectangle(cornerRadius: 1.5).fill(row.layer.color).frame(width: 9, height: 9)
                Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                Text(cores(row.cores)).font(.system(size: 17, weight: .semibold).width(.condensed)).monospacedDigit()
            }
            Text(row.note).font(.system(size: 11)).foregroundStyle(Color.quiet).monospacedDigit()
                .fixedSize(horizontal: false, vertical: true).padding(.leading, 16)
        }
        .padding(.vertical, 8)
        .overlay(alignment: .top) { Rectangle().fill(Color.hairline).frame(height: 1) }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func rows(_ use: ProcessorUse) -> [Row] {
        let all = snapshot.groups.compactMap { group -> Row? in
            guard let share = use.shares[group.id], share.cores >= 0.005, let layer = Layer.allCases.first(where: { $0.kind == group.kind }) else { return nil }
            return Row(id: group.id, name: group.name, layer: layer, cores: share.cores, note: note(group, share))
        }.sorted { $0.cores > $1.cores }
        var shown = Array(all.prefix(9).filter { $0.cores >= 0.05 })
        let rest = all.dropFirst(shown.count)
        if rest.count == 1 {
            shown += rest
        } else if rest.count > 1 {
            shown.append(Row(id: "rest", name: "\(rest.count) smaller", layer: .mixed, cores: rest.reduce(0) { $0 + $1.cores }, note: "Everything else we can see"))
        }
        if use.unattributed >= 0.05 {
            shown.append(Row(id: "kernel", name: "macOS itself", layer: .kernel, cores: use.unattributed,
                             note: "Kernel, system services, and processes too short to catch"))
        }
        // Biggest first, whatever it is. The long tail stays last.
        return shown.sorted { ($0.id == "rest" ? -1 : $0.cores) > ($1.id == "rest" ? -1 : $1.cores) }
    }

    private func note(_ group: MemoryGroup, _ share: ProcessorUse.Share) -> String {
        var parts: [String] = []
        if let started = group.started {
            let minutes = Int(Date().timeIntervalSince(started) / 60)
            if minutes < 5 { parts.append(minutes < 1 ? "Just booted" : "Booted \(minutes) min ago") }
        }
        if let leader = share.leader, leader != group.name { parts.append("mostly \(leader)") }
        // More threads than cores it got means it is queueing for the rest.
        if share.threads > 1 { parts.append("\(share.threads) busy threads") }
        if parts.isEmpty { parts.append(group.processCount == 1 ? "1 process" : "\(group.processCount) processes") }
        return parts.joined(separator: ", ")
    }

    private func slabs(_ use: ProcessorUse, _ rows: [Row]) -> [Slab] {
        func amount(_ cores: Double) -> UInt64 { UInt64(max(0, cores) * 1000) }
        var seen: [Layer: Int] = [:]
        let used = rows.map { row -> Slab in
            let index = seen[row.layer, default: 0]
            seen[row.layer] = index + 1
            return Slab(id: row.id, layer: row.layer, amount: amount(row.cores), shade: [1, 0.78, 0.6][index % 3])
        }
        return CoreSample.layout([Slab(id: "free", layer: .free, amount: amount(use.free))] + used, height: height, width: columnWidth)
    }
}

/// Jobs that scripts say are running or waiting. See `JobQueue`.
struct QueuePage: View {
    var queue: JobQueue
    var snapshot: Snapshot
    var now = Date()

    var body: some View {
        if queue.jobs.isEmpty {
            Text("No jobs are running or waiting.").foregroundStyle(Color.quiet).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    section("Running", queue.running, Layer.system.color)
                    section("Waiting", queue.waiting, Layer.agent.color).padding(.top, queue.running.isEmpty ? 0 : 14)
                }
            }
            .scrollIndicators(.never)
        }
    }

    @ViewBuilder private func section(_ title: String, _ jobs: [Job], _ color: Color) -> some View {
        if !jobs.isEmpty {
            let longest = max(60, queue.jobs.map { now.timeIntervalSince1970 - $0.since }.max() ?? 60)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.system(size: 15, weight: .semibold)).padding(.bottom, 8)
                ForEach(jobs, id: \.pid) { job in
                    let time = max(0, now.timeIntervalSince1970 - job.since)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(job.name).fontWeight(.medium).lineLimit(1)
                            if let detail = job.detail {
                                Text(detail).font(.system(size: 11)).foregroundStyle(Color.quiet).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer(minLength: 6)
                            Text(duration(time)).font(.system(size: 14, weight: .semibold).width(.condensed)).monospacedDigit()
                        }
                        // Every bar is on the same scale, so the longest wait stands out.
                        GeometryReader { proxy in
                            Rectangle().fill(color).frame(width: max(2, proxy.size.width * time / longest))
                        }
                        .frame(height: 4)
                        if let name = simulator(job) {
                            Text(name).font(.system(size: 11)).foregroundStyle(Color.quiet).lineLimit(1)
                        }
                    }
                    .padding(.vertical, 8)
                    .overlay(alignment: .top) { Rectangle().fill(Color.hairline).frame(height: 1) }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func simulator(_ job: Job) -> String? {
        guard let udid = job.simulator else { return nil }
        if let booted = snapshot.groups.first(where: { $0.simulatorUDID == udid }) { return booted.name }
        return Simulator.name(udid)
    }

    private func duration(_ seconds: Double) -> String {
        seconds < 60 ? "\(Int(seconds)) s" : seconds < 3600 ? "\(Int(seconds / 60)) min" : String(format: "%.1f h", seconds / 3600)
    }
}
