import Foundation

public enum GroupKind: String, Codable, CaseIterable {
    case model, simulator, agent, app, system
}

public struct MemoryGroup: Codable, Equatable {
    public var kind: GroupKind
    public var name: String
    /// Extra context: the engine for a model, the UDID for a simulator.
    public var detail: String?
    public var processCount: Int
    /// Model files in RAM through mmap. No process footprint includes these.
    public var mappedWeights: UInt64
    public var footprint: UInt64
    /// Memory held by the compressor or swap, at its original size.
    public var compressed: UInt64
    public var uncompressedInRAM: UInt64
    /// Estimated RAM in use: uncompressed memory plus this group's share of the compressor.
    public var ram: UInt64 = 0
    /// Files this group's processes have mapped. Used to match running models to models on disk.
    public var modelFiles: [String]
    /// Used at least this recently, going by traces on disk. It may have been used since.
    public var lastActive: Date?
    /// Used a noticeable amount of CPU while the snapshot was taken.
    public var isWorking: Bool?
    /// When a simulator was booted. The first minutes are by far the busiest.
    public var started: Date?

    /// Stays the same between snapshots.
    public var id: String { "\(kind.rawValue)/\(detail ?? "")/\(name)" }
}

public struct Snapshot: Codable {
    public var system: SystemMemory
    public var groups: [MemoryGroup]
    /// Which group each process is in.
    public private(set) var members: [Int32: String] = [:]

    private enum CodingKeys: String, CodingKey { case system, groups }

    public init(system: SystemMemory, groups: [MemoryGroup]) {
        self.system = system
        // macOS doesn't say how well each process compressed, so everyone gets the average ratio.
        let contents = max(system.compressorContents, groups.reduce(0) { $0 + $1.compressed })
        let ratio = contents > 0 ? min(1, Double(system.compressor) / Double(contents)) : 0
        self.groups = groups.map { group in
            var group = group
            group.ram = group.uncompressedInRAM + UInt64(Double(group.compressed) * ratio)
            return group
        }.sorted { $0.ram == $1.ram ? $0.name < $1.name : $0.ram > $1.ram }
    }

    public static func capture(modelNames: [String: String] = [:]) -> Snapshot? {
        let before = CPUTimes.read()
        let processes = ProcessSampler.sampleAll() // Takes a second or more, long enough to see who is working.
        guard let system = SystemMemory.read() else { return nil }
        let grouper = Grouper(processes: processes, modelNames: modelNames, evidence: .onDisk)
        var snapshot = Snapshot(system: system, groups: grouper.groups())
        snapshot.members = grouper.members()
        let working = CPUTimes.read().workingGroups(since: before, members: snapshot.members)
        for index in snapshot.groups.indices where snapshot.groups[index].kind != .system {
            snapshot.groups[index].isWorking = working.contains(snapshot.groups[index].id)
        }
        return snapshot
    }

    public func ram(_ kind: GroupKind) -> UInt64 {
        groups.filter { $0.kind == kind }.reduce(0) { $0 + $1.ram }
    }

    /// RAM no process accounts for: the kernel, shared libraries and cached files.
    /// Zero if the per-process estimates already add up to more than the total.
    public var unattributed: UInt64 {
        let known = groups.reduce(0) { $0 + $1.ram } + system.free
        return system.total > known ? system.total - known : 0
    }
}

public enum Simulator {
    public static func name(_ udid: String) -> String? { Grouper.simulatorNameOnDisk(udid) }
}

struct Grouper {
    let byPID: [Int32: ProcessSample]
    let modelNames: [String: String]
    let simulatorName: (String) -> String?
    let evidence: ActivityEvidence

    init(processes: [ProcessSample], modelNames: [String: String] = [:],
         simulatorName: @escaping (String) -> String? = Grouper.simulatorNameOnDisk,
         evidence: ActivityEvidence = .none) {
        byPID = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        self.modelNames = modelNames
        self.simulatorName = simulatorName
        self.evidence = evidence
    }

    private struct Key: Hashable { var kind: GroupKind; var id: String }

    func groups() -> [MemoryGroup] {
        var result: [Key: MemoryGroup] = [:]
        var countedFiles: [String: UInt64] = [:]

        for process in byPID.values.sorted(by: { $0.pid < $1.pid }) {
            let (key, name, detail) = classify(process)
            var group = result[key] ?? MemoryGroup(kind: key.kind, name: name, detail: detail, processCount: 0,
                                                   mappedWeights: 0, footprint: 0, compressed: 0, uncompressedInRAM: 0, modelFiles: [])
            // Two servers sharing a model file share the same physical pages: count them once.
            for file in process.mappedModels {
                let id = "\(file.device):\(file.inode)"
                let already = countedFiles[id] ?? 0
                if file.residentBytes > already {
                    group.mappedWeights += file.residentBytes - already
                    group.uncompressedInRAM += file.residentBytes - already
                    countedFiles[id] = file.residentBytes
                }
                if !group.modelFiles.contains(file.path) { group.modelFiles.append(file.path) }
            }
            if let used = lastActive(process, in: group) { group.lastActive = max(used, group.lastActive ?? used) }
            if group.kind == .simulator, process.executable == "launchd_sim" { group.started = process.startTime }
            group.processCount += 1
            group.footprint += process.footprint
            group.compressed += process.compressed
            group.uncompressedInRAM += process.inRAM
            result[key] = group
        }
        return Array(result.values)
    }

    func members() -> [Int32: String] {
        byPID.mapValues { process in
            let (key, name, detail) = classify(process)
            return "\(key.kind.rawValue)/\(detail ?? "")/\(name)"
        }
    }

    /// Only the processes that stand for the whole group say anything about when a person last used it.
    private func lastActive(_ process: ProcessSample, in group: MemoryGroup) -> Date? {
        switch group.kind {
        case .model:
            return process.startTime
        case .simulator:
            guard process.executable == "launchd_sim", let udid = group.detail else { return nil }
            return [process.startTime, evidence.simulator(udid)].compactMap { $0 }.max()
        case .agent:
            guard let agent = Self.agentName(process) else { return nil }
            let transcript = agent == "Claude Code" ? process.workingDirectory.flatMap(evidence.claudeCode) : nil
            return [process.startTime, transcript].compactMap { $0 }.max()
        case .app:
            guard process.responsiblePID == process.pid, let end = process.path.range(of: ".app/") else { return nil }
            return evidence.app(String(process.path[..<end.lowerBound]) + ".app")
        case .system:
            return nil
        }
    }

    private func classify(_ process: ProcessSample) -> (Key, String, String?) {
        if let model = Self.runningModel(process, names: modelNames) {
            return (Key(kind: .model, id: "\(process.pid)"), model.name, "\(model.engine), pid \(process.pid)")
        }
        let ancestors = ancestry(of: process)
        if let launchd = ancestors.first(where: { $0.executable == "launchd_sim" }), let udid = Self.udid(in: launchd.arguments) {
            return (Key(kind: .simulator, id: udid), simulatorName(udid) ?? "Simulator", udid)
        }
        let owner = byPID[process.responsiblePID] ?? process
        if owner.path.contains("CoreSimulator") || process.path.contains("CoreSimulator") {
            return (Key(kind: .simulator, id: ""), "Shared by all simulators", nil)
        }
        // The outermost agent owns everything it started, including nested agents. Background jobs
        // that outlived their parent are still traced to the agent through the responsible process.
        if let agent = ancestors.last(where: { Self.agentName($0) != nil }) ?? (Self.agentName(owner) != nil ? owner : nil),
           let name = Self.agentName(agent) {
            let project = agent.workingDirectory.map(Self.projectName)
            let title = project == nil || project == "/" ? name : "\(name): \(project!)"
            return (Key(kind: .agent, id: title), title, nil)
        }
        if let app = Self.appName(owner.path) ?? Self.appName(process.path) {
            return (Key(kind: .app, id: app), app, nil)
        }
        if Self.isSystemPath(owner.path) {
            return (Key(kind: .system, id: owner.executable), owner.executable, nil)
        }
        return (Key(kind: .app, id: owner.executable), owner.executable, nil)
    }

    private func ancestry(of process: ProcessSample) -> [ProcessSample] {
        var chain: [ProcessSample] = []
        var seen: Set<Int32> = []
        var current: ProcessSample? = process
        while let next = current, next.pid > 1, seen.insert(next.pid).inserted {
            chain.append(next)
            current = byPID[next.parentPID]
        }
        return chain
    }

    // MARK: Rules

    static func runningModel(_ process: ProcessSample, names: [String: String]) -> (name: String, engine: String)? {
        let engine = engineName(process)
        if let largest = process.mappedModels.max(by: { $0.residentBytes < $1.residentBytes }) {
            return (names[largest.path] ?? ModelStore.displayName(forFile: largest.path), engine ?? process.executable)
        }
        // MLX and friends copy weights into their own memory, so the footprint is already right;
        // all that's missing is which model it is.
        guard let engine, process.footprint >= 500 << 20 else { return nil }
        let argument = modelArgument(process.arguments, allowShortFlag: !process.executable.lowercased().hasPrefix("python"))
        return (argument.map { names[$0] ?? ModelStore.displayName(forFile: $0) } ?? "unknown model", engine)
    }

    static func engineName(_ process: ProcessSample) -> String? {
        let executable = process.executable.lowercased()
        if executable.hasPrefix("llama-") { return process.executable }
        if executable == "ollama" { return process.arguments.contains("runner") ? "Ollama" : nil }
        guard executable.hasPrefix("python") || executable.hasPrefix("mlx") || executable.hasPrefix("vllm") else { return nil }
        // The interpreter's own script or module, not any argument that happens to mention one.
        let program = ([process.executable] + process.arguments.dropFirst().prefix(3)).joined(separator: " ").lowercased()
        if program.contains("mlx") { return "MLX" }
        if program.contains("vllm") { return "vLLM" }
        return nil
    }

    static func modelArgument(_ arguments: [String], allowShortFlag: Bool) -> String? {
        for (index, argument) in arguments.enumerated() {
            if argument.hasPrefix("--model=") { return String(argument.dropFirst(8)) }
            if argument == "--model" || (allowShortFlag && argument == "-m"), index + 1 < arguments.count {
                return arguments[index + 1]
            }
        }
        return nil
    }

    static func agentName(_ process: ProcessSample) -> String? {
        if let name = ["claude": "Claude Code", "codex": "Codex", "gemini": "Gemini CLI", "opencode": "OpenCode",
                       "aider": "Aider"][process.executable] { return name }
        // Installed through npm, the executable is node and the script name is what identifies it.
        guard process.executable == "node", process.arguments.count > 1 else { return nil }
        let script = process.arguments[1]
        if script.contains("@anthropic-ai/claude-code") || script.hasSuffix("/bin/claude") { return "Claude Code" }
        if script.contains("@openai/codex") || script.hasSuffix("/bin/codex") { return "Codex" }
        if script.contains("@google/gemini-cli") || script.hasSuffix("/bin/gemini") { return "Gemini CLI" }
        return nil
    }

    static func projectName(_ directory: String) -> String {
        if directory == NSHomeDirectory() { return "~" }
        // .../project/.claude/worktrees/name is still "project" to a person.
        let root = directory.range(of: "/.claude/worktrees/").map { String(directory[..<$0.lowerBound]) } ?? directory
        let name = (root as NSString).lastPathComponent
        return name.isEmpty ? "/" : name
    }

    /// The outermost bundle: "Google Chrome" for its nested "Google Chrome Helper".
    static func appName(_ path: String) -> String? {
        guard let range = path.range(of: ".app/") else { return nil }
        return (String(path[..<range.lowerBound]) as NSString).lastPathComponent
    }

    static func isSystemPath(_ path: String) -> Bool {
        !path.hasPrefix("/") || ["/System/", "/usr/libexec/", "/usr/sbin/", "/usr/bin/", "/sbin/", "/bin/", "/Library/Apple/"]
            .contains { path.hasPrefix($0) }
    }

    static func udid(in arguments: [String]) -> String? {
        for argument in arguments {
            guard let range = argument.range(of: "/CoreSimulator/Devices/") else { continue }
            let candidate = String(argument[range.upperBound...].prefix(36))
            if UUID(uuidString: candidate) != nil { return candidate }
        }
        return nil
    }

    static func simulatorNameOnDisk(_ udid: String) -> String? {
        let plist = NSHomeDirectory() + "/Library/Developer/CoreSimulator/Devices/\(udid)/device.plist"
        return NSDictionary(contentsOfFile: plist)?["name"] as? String
    }
}
