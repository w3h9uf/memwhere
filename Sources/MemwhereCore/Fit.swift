import Foundation

public enum Fit: Equatable {
    case loaded
    case fits
    /// Doesn't fit in what's available now.
    case short(by: UInt64)
    case exceedsGPULimit

    public var label: String {
        switch self {
        case .loaded: return "loaded"
        case .fits: return "fits"
        case .short: return "short"
        case .exceedsGPULimit: return "exceeds_gpu_limit"
        }
    }
}

extension Snapshot {
    /// Left alone so that loading a model doesn't push everything else into swap.
    public var reserve: UInt64 { system.total / 20 }

    /// RAM that would come back by stopping things that are safe to restart: simulators and running models.
    /// Upper bounds: weights the GPU isn't using already count as available.
    public var stoppable: [MemoryGroup] {
        groups.filter { (($0.kind == .simulator && $0.detail != nil) || $0.kind == .model) && $0.ram >= 256 << 20 }
    }

    public func fit(_ model: DiskModel, context: Int) -> Fit {
        let files = Set(model.files.map(ModelStore.resolve))
        if groups.contains(where: { $0.kind == .model && $0.modelFiles.contains { files.contains(ModelStore.resolve($0)) } }) {
            return .loaded
        }
        let needed = model.memoryNeeded(context: context)
        if needed > system.gpuLimit { return .exceedsGPULimit }
        let room = system.available > reserve ? system.available - reserve : 0
        return needed <= room ? .fits : .short(by: needed - room)
    }
}
