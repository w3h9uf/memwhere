import Darwin
import Foundation

/// A job that a script says is running or waiting its turn, such as a UI test run sharing a few simulators.
///
/// Any tool can take part: write one JSON file per job to `JobQueue.folder`, rewrite it when the job starts,
/// and remove it at the end. Files whose process is gone are ignored.
public struct Job: Codable, Equatable {
    public enum State: String, Codable { case waiting, running }

    public var pid: Int32
    /// Who it is for, usually a project.
    public var name: String
    /// What it is doing.
    public var detail: String?
    /// The simulator it uses or wants.
    public var simulator: String?
    public var state: State
    /// When it began waiting or running, in seconds since 1970.
    public var since: Double
    /// How many may run at once.
    public var slots: Int?

    public init(pid: Int32, name: String, detail: String? = nil, simulator: String? = nil, state: State, since: Double, slots: Int? = nil) {
        self.pid = pid
        self.name = name
        self.detail = detail
        self.simulator = simulator
        self.state = state
        self.since = since
        self.slots = slots
    }
}

public struct JobQueue: Equatable {
    /// Running jobs first, then whoever has waited longest.
    public var jobs: [Job]

    public init(jobs: [Job]) {
        self.jobs = jobs.sorted {
            $0.state == $1.state ? ($0.since, $0.pid) < ($1.since, $1.pid) : $0.state == .running
        }
    }

    public var running: [Job] { jobs.filter { $0.state == .running } }
    public var waiting: [Job] { jobs.filter { $0.state == .waiting } }
    public var slots: Int? { jobs.compactMap(\.slots).max() }

    public static var folder: String {
        ProcessInfo.processInfo.environment["MEMWHERE_QUEUE"] ?? NSHomeDirectory() + "/Library/Application Support/Memwhere/Queue"
    }

    public static func read(from folder: String = JobQueue.folder, isAlive: (Int32) -> Bool = JobQueue.isAlive) -> JobQueue {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        let jobs = names.filter { $0.hasSuffix(".json") }.compactMap { name -> Job? in
            guard let data = FileManager.default.contents(atPath: folder + "/" + name), data.count < 64 << 10 else { return nil }
            return try? JSONDecoder().decode(Job.self, from: data)
        }
        return JobQueue(jobs: jobs.filter { isAlive($0.pid) })
    }

    public static func isAlive(_ pid: Int32) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }
}
