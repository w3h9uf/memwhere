import CoreServices
import Darwin
import Foundation

public enum ActivityStatus: Equatable {
    case working
    /// `isExact` is false when all we have is a sign of earlier use: it may have been used since.
    case idle(TimeInterval, isExact: Bool)
    case unknown

    public var text: String {
        switch self {
        case .working: return "Working now"
        case .idle(let seconds, let isExact): return (isExact ? "Idle " : "Idle up to ") + Self.duration(seconds)
        case .unknown: return "Last use unknown"
        }
    }

    static func duration(_ seconds: TimeInterval) -> String {
        // Rounded up, so that "up to" stays true.
        func count(_ unit: Double, _ name: String) -> String {
            let value = Int((seconds / unit).rounded(.up))
            return "\(value) \(name)\(value == 1 ? "" : "s")"
        }
        if seconds <= 60 * 60 { return "\(max(1, Int((seconds / 60).rounded(.up)))) min" }
        if seconds <= 48 * 3600 { return count(3600, "hour") }
        return count(86400, "day")
    }
}

/// Remembers when each group was last seen working.
public struct ActivityLog {
    public private(set) var lastSeen: [String: Date]
    public let watchingSince: Date
    /// Just over the time between two looks, so a busy group doesn't flicker to idle.
    static let recent: TimeInterval = 90

    public init(lastSeen: [String: Date] = [:], watchingSince: Date = Date()) {
        self.lastSeen = lastSeen
        self.watchingSince = watchingSince
    }

    public mutating func record(_ ids: some Sequence<String>, at date: Date = Date()) {
        for id in ids { lastSeen[id] = date }
    }

    public mutating func forget(before date: Date) {
        lastSeen = lastSeen.filter { $0.value >= date }
    }

    public func lastActive(_ group: MemoryGroup) -> Date? {
        [lastSeen[group.id], group.lastActive].compactMap { $0 }.max()
    }

    public func status(_ group: MemoryGroup, now: Date = Date()) -> ActivityStatus {
        // What all simulators share is busy whenever any of them is, which says nothing useful.
        if group.kind == .simulator, group.detail == nil { return .unknown }
        guard let last = lastActive(group) else { return .unknown }
        let idle = max(0, now.timeIntervalSince(last))
        if let seen = lastSeen[group.id], now.timeIntervalSince(seen) <= Self.recent { return .working }
        return .idle(idle, isExact: last >= watchingSince)
    }
}

/// CPU time used so far by every process we can read. Takes milliseconds.
public struct CPUTimes {
    var seconds: [Int32: Double]
    var parents: [Int32: Int32] = [:]
    var uptime: TimeInterval
    /// Threads running or waiting for a core.
    var threads: [Int32: Int] = [:]
    var ticks: ProcessorTicks?

    /// Share of one core. Idle simulators stay under 2%, ones in use are above 20%.
    static let workingShare = 0.05

    private static let secondsPerTick: Double = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(timebase.numer) / Double(timebase.denom) / 1e9
    }()

    public static func read() -> CPUTimes {
        var result = CPUTimes(seconds: [:], uptime: ProcessInfo.processInfo.systemUptime, ticks: .read())
        for pid in ProcessSampler.listPIDs() where pid > 0 {
            var usage = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            guard status == 0 else { continue }
            result.seconds[pid] = Double(usage.ri_user_time + usage.ri_system_time) * secondsPerTick
            var info = proc_bsdshortinfo()
            let size = Int32(MemoryLayout<proc_bsdshortinfo>.stride)
            if proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size {
                result.parents[pid] = Int32(bitPattern: info.pbsi_ppid)
            }
            var task = proc_taskinfo()
            let taskSize = Int32(MemoryLayout<proc_taskinfo>.stride)
            if proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, taskSize) == taskSize, task.pti_numrunning > 0 {
                result.threads[pid] = Int(task.pti_numrunning)
            }
        }
        return result
    }

    /// Groups that worked since `earlier`. Processes started since then belong to their nearest known parent.
    public func workingGroups(since earlier: CPUTimes, members: [Int32: String]) -> Set<String> {
        let elapsed = uptime - earlier.uptime
        guard elapsed > 0 else { return [] }
        var used: [String: Double] = [:]
        for pid in seconds.keys {
            guard let group = group(of: pid, members: members) else { continue }
            used[group, default: 0] += self.used(by: pid, since: earlier)
        }
        return Set(used.filter { $0.value / elapsed >= Self.workingShare }.keys)
    }

    func used(by pid: Int32, since earlier: CPUTimes) -> Double {
        let total = seconds[pid] ?? 0, before = earlier.seconds[pid] ?? 0
        // A smaller number means the PID was reused by a new process.
        return total >= before ? total - before : total
    }

    func group(of pid: Int32, members: [Int32: String]) -> String? {
        var current = pid
        for _ in 0..<64 {
            if let group = members[current] { return group }
            guard let parent = parents[current], parent > 1 else { return nil }
            current = parent
        }
        return nil
    }
}

/// Traces of earlier use that macOS and the tools themselves leave on disk.
struct ActivityEvidence {
    var simulator: (_ udid: String) -> Date?
    var claudeCode: (_ directory: String) -> Date?
    var app: (_ bundle: String) -> Date?

    static let none = ActivityEvidence(simulator: { _ in nil }, claudeCode: { _ in nil }, app: { _ in nil })

    static let onDisk = ActivityEvidence(
        simulator: { udid in
            // Installing an app creates a new folder. Other files change by themselves in the background.
            newest(in: NSHomeDirectory() + "/Library/Developer/CoreSimulator/Devices/\(udid)/data/Containers/Bundle/Application") { _ in true }
        },
        claudeCode: { directory in
            let root = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"] ?? NSHomeDirectory() + "/.claude"
            return newest(in: root + "/projects/" + transcriptFolder(directory)) { $0.hasSuffix(".jsonl") }
        },
        app: { bundle in
            guard let item = MDItemCreate(nil, bundle as CFString) else { return nil }
            return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
        }
    )

    /// Claude Code names a project's folder after its path, with everything but ASCII letters and digits as "-".
    static func transcriptFolder(_ directory: String) -> String {
        String(directory.utf16.map { unit in
            let scalar = Unicode.Scalar(unit)
            guard let scalar, scalar.isASCII, scalar.properties.isAlphabetic || (48...57).contains(scalar.value) else { return "-" }
            return Character(scalar)
        })
    }

    private static func newest(in folder: String, where matches: (String) -> Bool) -> Date? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { return nil }
        return names.filter(matches).compactMap { name in
            (try? FileManager.default.attributesOfItem(atPath: folder + "/" + name))?[.modificationDate] as? Date
        }.max()
    }
}
