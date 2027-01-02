import MemwhereCore
import SwiftUI

@MainActor
final class Store: ObservableObject {
    @Published var system: SystemMemory?
    @Published var snapshot: Snapshot?
    @Published var models: [DiskModel]?
    @Published var stopping: Set<String> = []
    @Published var problem: String?
    @Published var processor: ProcessorUse?
    @Published var queue = JobQueue(jobs: [])

    @Published private(set) var log: ActivityLog

    private let isDemo: Bool
    private var lastTimes: CPUTimes?
    private var processorTimes: CPUTimes?
    private var lastTicks: ProcessorTicks?
    /// Share of all cores in use over the last few seconds, 0 to 1.
    private(set) var processorShare: Double?
    private var isCapturing = false
    private var isScanning = false

    init(isDemo: Bool = false) {
        self.isDemo = isDemo
        let saved = isDemo ? [:] : UserDefaults.standard.dictionary(forKey: "lastSeen") as? [String: Date] ?? [:]
        log = ActivityLog(lastSeen: saved)
        log.forget(before: Date().addingTimeInterval(-60 * 86400))
        if isDemo {
            snapshot = Demo.snapshot
            models = Demo.models
            system = snapshot?.system
            log.record(Demo.working)
            processor = Demo.processor
            queue = Demo.queue
        }
    }

    /// Cheap: only reads CPU times, and matches them to the groups of the last full look.
    func watchActivity() {
        guard !isDemo, let snapshot else { return }
        let times = CPUTimes.read()
        if let lastTimes {
            let named = Set(snapshot.groups.filter { $0.kind != .system }.map(\.id))
            record(times.workingGroups(since: lastTimes, members: snapshot.members).intersection(named))
        }
        lastTimes = times
    }

    /// Cheap enough for every few seconds, but only while someone is looking.
    func watchProcessor() {
        guard !isDemo else { return }
        queue = JobQueue.read()
        guard let snapshot else { return }
        let times = CPUTimes.read()
        if let processorTimes, let use = times.processorUse(since: processorTimes, members: snapshot.members) {
            withAnimation(.snappy) { processor = use }
        }
        processorTimes = times
    }

    func stopWatchingProcessor() {
        processorTimes = nil
        if !isDemo { processor = nil }
    }

    func noteFrontmost(_ pid: pid_t) {
        guard !isDemo, let id = snapshot?.members[pid], id.hasPrefix("app/") else { return }
        record([id])
    }

    private func record(_ ids: Set<String>) {
        log.record(ids)
        // Models are identified by process, so they mean nothing after a restart.
        UserDefaults.standard.set(log.lastSeen.filter { !$0.key.hasPrefix("model/") }, forKey: "lastSeen")
    }

    /// Cheap enough to run all day for the menu bar number.
    func refreshSystem() {
        guard !isDemo else { return }
        system = SystemMemory.read()
        let ticks = ProcessorTicks.read()
        if let ticks, let lastTicks { processorShare = ticks.share(since: lastTicks) }
        lastTicks = ticks
    }

    /// Looks at every process, which takes a few seconds, so only runs while the popover is open.
    func refresh() async {
        guard !isDemo, !isCapturing else { return }
        isCapturing = true
        let result = await Task.detached(priority: .userInitiated) {
            Snapshot.capture(modelNames: ModelStore().ollamaNames())
        }.value
        isCapturing = false
        if let result {
            withAnimation(.snappy) { snapshot = result }
            system = result.system
            record(Set(result.groups.filter { $0.isWorking == true }.map(\.id)))
        }
    }

    func scanModels() async {
        guard !isDemo, !isScanning else { return }
        isScanning = true
        models = await Task.detached(priority: .userInitiated) { ModelStore().models() }.value
        isScanning = false
    }

    func shutDown(_ group: MemoryGroup) async {
        guard !isDemo, let udid = group.simulatorUDID else { return }
        stopping.insert(udid)
        problem = nil
        let succeeded = await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = ["simctl", "shutdown", udid]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }.value
        if !succeeded { problem = "\(group.name) didn't shut down. Try it from Simulator." }
        await refresh()
        stopping.remove(udid)
    }
}

/// Made-up data for screenshots, so nobody's project names end up in one.
enum Demo {
    static let working = ["simulator/3F2504E0-4F89-41D3-9A0C-0305E82C3301/iPhone 18 Pro", "agent//Claude Code: my-website",
                          "app//Safari", "model/llama-server, pid 4242/glm-4.7-flash:q8_0"]
    static let hoursIdle: [String: Double] = ["Store screenshots": 71, "iPhone 16e": 5, "Codex: api-server": 26,
                                              "Google Chrome": 3, "Docker": 200, "Xcode": 0.4]

    static let processor = ProcessorUse(coreCount: 18, busy: 17.3, shares: [
        "simulator/3F2504E0-4F89-41D3-9A0C-0305E82C3303/iPhone 16e": .init(cores: 5.1, threads: 129),
        "agent//Codex: api-server": .init(cores: 3.2, threads: 4, leader: "cargo"),
        "simulator/3F2504E0-4F89-41D3-9A0C-0305E82C3301/iPhone 18 Pro": .init(cores: 2.4, threads: 9, leader: "MyWebsite"),
        "agent//Claude Code: my-website": .init(cores: 1.3, threads: 3, leader: "node"),
        "app//Google Chrome": .init(cores: 0.6, threads: 2), "app//Docker": .init(cores: 0.3, threads: 1),
        "app//Safari": .init(cores: 0.03, threads: 0),
    ])

    static let queue: JobQueue = {
        let now = Date().timeIntervalSince1970
        func job(_ pid: Int32, _ name: String, _ detail: String, _ simulator: String, _ state: Job.State, _ seconds: Double) -> Job {
            Job(pid: pid, name: name, detail: detail, simulator: "3F2504E0-4F89-41D3-9A0C-0305E82C330" + simulator, state: state, since: now - seconds, slots: 3)
        }
        return JobQueue(jobs: [
            job(1, "my-website", "testCheckout", "1", .running, 95), job(2, "recipes", "testImport", "3", .running, 40),
            job(3, "recipes", "testSharing", "3", .waiting, 410), job(4, "my-website", "testSignIn", "1", .waiting, 180),
            job(5, "screenshots", "make-shots.sh", "2", .waiting, 65),
        ])
    }()

    static let snapshot: Snapshot = {
        let gb = Double(1 << 30)
        func group(_ kind: String, _ name: String, _ detail: String?, _ ram: Double, weights: Double = 0,
                   footprint: Double? = nil, compressed: Double = 0, count: Int = 1) -> [String: Any] {
            var value: [String: Any] = [
                "kind": kind, "name": name, "processCount": count, "mappedWeights": UInt64(weights * gb),
                "footprint": UInt64((footprint ?? ram) * gb), "compressed": UInt64(compressed * gb),
                "uncompressedInRAM": UInt64((ram - compressed * 0.4) * gb), "ram": UInt64(ram * gb), "modelFiles": [String](),
            ]
            value["detail"] = detail
            if name == "iPhone 16e" { value["started"] = Date().addingTimeInterval(-80).timeIntervalSinceReferenceDate }
            value["lastActive"] = hoursIdle[name].map { Date().addingTimeInterval(-$0 * 3600).timeIntervalSinceReferenceDate }
            return value
        }
        let system: [String: Any] = [
            "total": UInt64(128 * gb), "free": UInt64(21 * gb), "fileBacked": UInt64(17 * gb), "purgeable": UInt64(gb),
            "wired": UInt64(40 * gb), "compressor": UInt64(9 * gb), "compressorContents": UInt64(22.5 * gb),
            "swapUsed": UInt64(1.8 * gb), "gpuLimit": UInt64(107.5 * gb), "pressure": "normal",
        ]
        let groups = [
            group("model", "glm-4.7-flash:q8_0", "llama-server, pid 4242", 30.2, weights: 29.65, footprint: 0.55),
            group("simulator", "iPhone 18 Pro", "3F2504E0-4F89-41D3-9A0C-0305E82C3301", 9.3, compressed: 7.3, count: 302),
            group("simulator", "Store screenshots", "3F2504E0-4F89-41D3-9A0C-0305E82C3302", 6.8, compressed: 9.1, count: 320),
            group("simulator", "iPhone 16e", "3F2504E0-4F89-41D3-9A0C-0305E82C3303", 4.1, compressed: 2.4, count: 283),
            group("simulator", "Shared by all simulators", nil, 2.2, count: 41),
            group("agent", "Claude Code: my-website", nil, 3.1, compressed: 1.2, count: 59),
            group("agent", "Codex: api-server", nil, 1.4, count: 12),
            group("app", "Safari", nil, 5.2, compressed: 1.5, count: 30),
            group("app", "Google Chrome", nil, 3.4, compressed: 0.9, count: 42),
            group("app", "Docker", nil, 2.6, count: 12),
            group("app", "Xcode", nil, 2.1, count: 9),
            group("system", "WindowServer", nil, 2.1), group("system", "mds_stores", nil, 1.2),
        ]
        return decode(["system": system, "groups": groups])
    }()

    static let models: [DiskModel] = {
        let gb = Double(1 << 30)
        return decode([("Qwen3-235B-A22B-Q4", 132.4, 0), ("GLM-4.5-Air-Q5_K_M", 77.8, 1), ("glm-4.5-air:q5_k_m", 77.8, 1),
                       ("gpt-oss:20b", 12.8, 0), ("qwen3.5:9b-q8_0", 10.0, 0), ("gemma3:4b", 3.1, 0)].map { name, size, duplicate in
            var value: [String: Any] = ["name": name, "source": "Files", "files": ["/models/\(name)"],
                                        "bytes": UInt64(size * gb), "cacheBytesPerToken": 100_000, "missingShards": 0]
            if duplicate > 0 { value["duplicateGroup"] = duplicate }
            return value
        })
    }()

    private static func decode<T: Decodable>(_ value: Any) -> T {
        try! JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: value))
    }
}
