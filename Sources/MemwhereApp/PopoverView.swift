import MemwhereCore
import SwiftUI

struct PopoverView: View {
    enum Page { case memory, processor, queue, fit }

    @ObservedObject var store: Store
    @State var page = Page.memory
    @State var zoomed: Layer?

    static let width: CGFloat = 400
    static let contentHeight: CGFloat = 392

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                switch page {
                case .processor: processorHeader
                case .queue: queueHeader
                default: header
                }
            }
            .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 16)
            Group {
                if let snapshot = store.snapshot {
                    switch page {
                    case .memory: MemoryPage(store: store, snapshot: snapshot, zoomed: $zoomed)
                    case .processor: ProcessorPage(store: store, snapshot: snapshot)
                    case .queue: QueuePage(queue: store.queue, snapshot: snapshot)
                    case .fit: FitPage(store: store, snapshot: snapshot) { page = .memory; zoomed = .simulator }
                    }
                } else {
                    Text("Looking at every process…").foregroundStyle(Color.quiet).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(height: Self.contentHeight)
            .padding(.horizontal, 20)
            footer.padding(.horizontal, 20).padding(.vertical, 14)
        }
        .font(.system(size: 13))
        .foregroundStyle(Color.ink)
        .frame(width: Self.width)
        .background(Color.surface)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Text(store.snapshot.map { String(format: "%.0f", Double($0.room) / Double(1 << 30)) } ?? "–")
                .font(.system(size: 52, weight: .bold).width(.compressed)).monospacedDigit()
                .contentTransition(.numericText())
            VStack(alignment: .leading, spacing: 1) {
                Text("GB of room for a model").font(.system(size: 14, weight: .semibold))
                if let system = store.system {
                    Text("\(percent(system.used, of: system.total)) of \(size(system.total)) in use, \(size(system.available)) available")
                        .foregroundStyle(Color.quiet).monospacedDigit()
                    Text("Pressure \(system.pressure), \(size(system.swapUsed)) in swap").foregroundStyle(Color.quiet).monospacedDigit()
                }
            }
            Spacer()
        }
        .accessibilityElement(children: .combine)
    }

    private func headline(_ number: String, _ title: String, alert: Bool = false, _ lines: [String]) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(number).font(.system(size: 52, weight: .bold).width(.compressed)).monospacedDigit().contentTransition(.numericText())
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 14, weight: .semibold))
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    Text(line).fontWeight(alert && index == 0 ? .semibold : .regular).monospacedDigit()
                        .foregroundStyle(alert && index == 0 ? Layer.model.color : Color.quiet)
                }
            }
            Spacer()
        }
        .accessibilityElement(children: .combine)
    }

    private var processorHeader: some View {
        let use = store.processor, pressure = store.system?.pressure ?? "normal"
        return headline(use.map { String(format: "%.0f", $0.free) } ?? "–", "of \(ProcessInfo.processInfo.processorCount) cores free",
                        alert: use?.isFull == true || pressure != "normal", [
            use.map { $0.verdict(pressure: pressure) } ?? " ",
            use.map { "\($0.threads) threads want a core right now" } ?? " ",
        ])
    }

    private var queueHeader: some View {
        let queue = store.queue, longest = queue.waiting.first.map { Date().timeIntervalSince1970 - $0.since }
        return headline("\(queue.waiting.count)", queue.waiting.count == 1 ? "job waiting" : "jobs waiting", [
            queue.slots.map { "\(queue.running.count) of \($0) slots in use" } ?? "\(queue.running.count) running",
            longest.map { "Longest wait \(max(1, Int($0 / 60))) min" } ?? "Nothing is held up",
        ])
    }

    private var footer: some View {
        HStack(spacing: 18) {
            tab("In memory", .memory)
            tab("Processor", .processor)
            if !store.queue.jobs.isEmpty || page == .queue { tab("Queue", .queue) }
            tab("What fits", .fit)
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }.buttonStyle(.plain).foregroundStyle(Color.quiet)
        }
    }

    private func tab(_ title: String, _ target: Page) -> some View {
        Button {
            page = target
            zoomed = nil
        } label: {
            Text(title).fontWeight(page == target ? .semibold : .regular)
                .foregroundStyle(page == target ? Color.ink : Color.quiet)
                .padding(.vertical, 4)
                .overlay(alignment: .bottom) { if page == target { Rectangle().fill(Color.ink).frame(height: 2) } }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(page == target ? .isSelected : [])
    }
}

// MARK: In memory

struct MemoryPage: View {
    @ObservedObject var store: Store
    var snapshot: Snapshot
    @Binding var zoomed: Layer?
    @State private var hovered: String?
    @State private var longestIdleFirst = false

    private let columnWidth: CGFloat = 72
    private let gutter: CGFloat = 34
    private let height = PopoverView.contentHeight

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            CoreSample(slabs: slabs, highlighted: hovered).frame(width: columnWidth, height: height, alignment: .topLeading)
            if let zoomed {
                detail(zoomed).padding(.leading, 18)
            } else {
                connectors.frame(width: gutter, height: height)
                overview
            }
        }
    }

    private var layers: [Layer] { Layer.allCases.filter { snapshot.bytes($0) > 0 } }

    private var slabs: [Slab] {
        let raw: [Slab]
        if let zoomed {
            raw = ordered(zoomed).enumerated().map { index, group in
                Slab(id: group.id, layer: zoomed, amount: group.ram, shade: [1, 0.78, 0.6][index % 3])
            }
        } else {
            raw = layers.map { Slab(id: $0.title, layer: $0, amount: snapshot.bytes($0)) }
        }
        return CoreSample.layout(raw, height: height, width: columnWidth)
    }

    private var rowHeight: CGFloat { height / CGFloat(max(1, layers.count)) }

    /// Slabs are to scale and rows are not, so a line ties each slab to its row.
    private var connectors: some View {
        Canvas { context, canvas in
            for (index, slab) in slabs.enumerated() {
                let end = CGPoint(x: canvas.width - 6, y: (CGFloat(index) + 0.5) * rowHeight)
                var path = Path()
                path.move(to: CGPoint(x: 4, y: slab.frame.midY))
                path.addCurve(to: end, control1: CGPoint(x: canvas.width * 0.55, y: slab.frame.midY),
                              control2: CGPoint(x: canvas.width * 0.4, y: end.y))
                let isHovered = hovered == slab.id
                context.stroke(path, with: .color(isHovered ? .ink : .hairline), lineWidth: isHovered ? 1.5 : 1)
            }
        }
        .accessibilityHidden(true)
    }

    private var overview: some View {
        VStack(spacing: 0) {
            ForEach(layers, id: \.self) { layer in
                let groups = snapshot.groups(layer)
                Button { withAnimation(.snappy) { hovered = nil; zoomed = layer } } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(layer.title).fontWeight(.semibold)
                            if let subtitle = layer == .simulator ? simulatorSubtitle(groups) : subtitle(groups) {
                                Text(subtitle).font(.system(size: 11)).foregroundStyle(Color.quiet).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        Spacer(minLength: 4)
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(size(snapshot.bytes(layer))).font(.system(size: 17, weight: .semibold).width(.condensed))
                            Text(percent(snapshot.bytes(layer), of: snapshot.system.total)).font(.system(size: 11)).foregroundStyle(Color.quiet)
                        }
                        .monospacedDigit()
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(Color.quiet)
                            .opacity(groups.isEmpty ? 0 : 1)
                    }
                    .frame(height: rowHeight).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .allowsHitTesting(!groups.isEmpty)
                .onHover { hovered = $0 ? layer.title : nil }
            }
        }
    }

    private func ordered(_ layer: Layer) -> [MemoryGroup] {
        let groups = snapshot.foldedGroups(layer)
        guard longestIdleFirst, layer != .system else { return groups }
        // Unknown goes last: not knowing is no reason to suggest shutting something down.
        return groups.sorted { (store.log.lastActive($0) ?? .distantFuture) < (store.log.lastActive($1) ?? .distantFuture) }
    }

    private func simulatorSubtitle(_ groups: [MemoryGroup]) -> String {
        let devices = groups.filter { $0.simulatorUDID != nil }
        return "\(devices.count) booted, \(devices.filter { store.log.status($0) == .working }.count) working now"
    }

    private func subtitle(_ groups: [MemoryGroup]) -> String? {
        guard let first = groups.first else { return nil }
        return groups.count == 1 ? first.name : "\(first.name) and \(groups.count - 1) more"
    }

    private func detail(_ layer: Layer) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.snappy) { hovered = nil; zoomed = nil } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left").font(.system(size: 10, weight: .bold))
                    Text(layer.title).font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Text(size(snapshot.bytes(layer))).font(.system(size: 17, weight: .semibold).width(.condensed)).monospacedDigit()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).padding(.bottom, 8)
            .accessibilityLabel("Back to everything")
            if layer != .system, snapshot.groups(layer).count > 1 {
                Button(longestIdleFirst ? "Longest idle first" : "Largest first") {
                    withAnimation(.snappy) { longestIdleFirst.toggle() }
                }
                .buttonStyle(.plain).font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.quiet)
                .padding(.bottom, 8).help("Change the order")
            }
            if let problem = store.problem {
                Text(problem).font(.system(size: 11)).foregroundStyle(Layer.model.color).padding(.bottom, 6)
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(ordered(layer), id: \.id) { group in
                        GroupRow(group: group, status: store.log.status(group), total: snapshot.system.total, isStopping: store.stopping.contains(group.detail ?? "")) {
                            Task { await store.shutDown(group) }
                        }
                        .onHover { hovered = $0 ? group.id : nil }
                    }
                }
            }
            .scrollIndicators(.never)
        }
        .frame(height: height, alignment: .top)
    }
}

struct GroupRow: View {
    var group: MemoryGroup
    var status: ActivityStatus
    var total: UInt64
    var isStopping: Bool
    var shutDown: () -> Void
    @State private var isConfirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(group.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                Text(percent(group.ram, of: total)).font(.system(size: 11)).foregroundStyle(Color.quiet).monospacedDigit()
                Text(size(group.ram)).font(.system(size: 14, weight: .semibold).width(.condensed)).monospacedDigit()
            }
            HStack {
                (activity + Text(note).foregroundColor(.quiet)).font(.system(size: 11)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                if group.simulatorUDID != nil { stopButton }
            }
            .help(group.compressed > 0 ? "\(group.processCount) processes, \(size(group.compressed)) compressed" : "\(group.processCount) processes")
        }
        .padding(.vertical, 9)
        .overlay(alignment: .top) { Rectangle().fill(Color.hairline).frame(height: 1) }
        .contentShape(Rectangle())
    }

    private var activity: Text {
        if status == .unknown { return Text("") }
        let color = status == .working ? Layer.system.color : Color.quiet
        return Text(status.text).foregroundColor(color).fontWeight(status == .working ? .semibold : .regular)
            + Text(note.isEmpty ? "" : group.kind == .model ? ". " : ", ").foregroundColor(.quiet)
    }

    private var note: String {
        if group.mappedWeights > 0 {
            return "\(size(group.mappedWeights)) of weights. Activity Monitor shows only \(size(group.footprint))."
        }
        if group.kind == .model { return group.detail ?? "" }
        let processes = group.processCount == 1 ? "1 process" : "\(group.processCount) processes"
        if status == .unknown { return processes }
        if group.simulatorUDID != nil { return "" }
        return group.compressed >= 100 << 20 ? "\(size(group.compressed)) compressed" : processes
    }

    private var stopButton: some View {
        // Unsaved state in the simulator is lost, so it takes a second click.
        Button(isStopping ? "Shutting down…" : isConfirming ? "Confirm" : "Shut down") {
            if isConfirming { shutDown() }
            isConfirming.toggle()
        }
        .buttonStyle(.plain).font(.system(size: 11, weight: .semibold))
        .foregroundStyle(isConfirming ? Layer.model.color : Layer.simulator.color)
        .disabled(isStopping)
        .onHover { if !$0 { isConfirming = false } }
    }
}

// MARK: What fits

struct FitPage: View {
    @ObservedObject var store: Store
    var snapshot: Snapshot
    var showSimulators: () -> Void
    private let context = 8192

    var body: some View {
        Group {
            if let models = store.models {
                if models.isEmpty {
                    Text("No GGUF or safetensors models found on this Mac.").foregroundStyle(Color.quiet)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    list(models)
                }
            } else {
                Text("Finding your models…").foregroundStyle(Color.quiet).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { await store.scanModels() }
    }

    private func list(_ models: [DiskModel]) -> some View {
        let scale = max(Double(snapshot.room), Double(models.map { $0.memoryNeeded(context: context) }.max() ?? 1))
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Rectangle().fill(Color.ink).frame(width: 2, height: 12)
                Text("marks the \(size(snapshot.room)) of room you have now")
            }
            .font(.system(size: 11)).foregroundStyle(Color.quiet)
            ScrollView {
                VStack(spacing: 16) {
                    ForEach(models.sorted { $0.bytes < $1.bytes }, id: \.files) { model in row(model, scale: scale) }
                }
            }
            .scrollIndicators(.never)
            let simulators = snapshot.stoppable.filter { $0.kind == .simulator }
            if !simulators.isEmpty {
                Button(action: showSimulators) {
                    HStack {
                        Text("Shut down simulators to free up to \(size(simulators.reduce(0) { $0 + $1.ram }))").fontWeight(.semibold)
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
                    }
                    .foregroundStyle(Layer.simulator.color).padding(.vertical, 6).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func row(_ model: DiskModel, scale: Double) -> some View {
        let needed = model.memoryNeeded(context: context)
        let fit = snapshot.fit(model, context: context)
        let works = fit == .fits || fit == .loaded
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(model.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                if model.duplicateGroup != nil {
                    Text("duplicate").font(.system(size: 11)).foregroundStyle(Color.quiet)
                }
                Spacer(minLength: 6)
                Text(verdict(model, fit)).font(.system(size: 12, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(works ? Layer.system.color : Color.quiet)
            }
            // The tick is the room available now, on the same scale as the bars.
            GeometryReader { proxy in
                let bar = proxy.size.width * Double(needed) / scale
                let room = proxy.size.width * Double(snapshot.room) / scale
                ZStack(alignment: .leading) {
                    Rectangle().fill(Color.hairline.opacity(0.5))
                    if bar > room {
                        Hatch().stroke(Color.quiet, lineWidth: 1).frame(width: bar).clipped()
                    }
                    Rectangle().fill(works ? Layer.system.color : Color.quiet).frame(width: min(bar, room))
                    Rectangle().fill(Color.ink).frame(width: 2, height: 16).offset(x: min(room, proxy.size.width - 2))
                }
            }
            .frame(height: 8)
        }
        .accessibilityElement(children: .combine)
    }

    private func verdict(_ model: DiskModel, _ fit: Fit) -> String {
        if model.missingShards > 0 { return "Incomplete download" }
        switch fit {
        case .loaded: return "Loaded"
        case .fits: return "Fits, needs \(size(model.memoryNeeded(context: context)))"
        case .short(let bytes): return "Short by \(size(bytes))"
        case .exceedsGPULimit: return "Too big for this Mac"
        }
    }
}
