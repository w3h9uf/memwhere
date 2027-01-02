import Darwin
import Foundation

/// How busy the whole processor has been since startup, in ticks summed over every core.
public struct ProcessorTicks: Equatable {
    public var busy: UInt64
    public var total: UInt64

    public init(busy: UInt64, total: UInt64) {
        self.busy = busy
        self.total = total
    }

    public static func read() -> ProcessorTicks? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count) }
        }
        guard status == KERN_SUCCESS else { return nil }
        let (user, system, idle, nice) = info.cpu_ticks
        let busy = UInt64(user) + UInt64(system) + UInt64(nice)
        return ProcessorTicks(busy: busy, total: busy + UInt64(idle))
    }

    /// 0 to 1. Nil if the counters wrapped around or no time has passed.
    public func share(since earlier: ProcessorTicks) -> Double? {
        guard total > earlier.total, busy >= earlier.busy else { return nil }
        return min(1, Double(busy - earlier.busy) / Double(total - earlier.total))
    }
}

/// What each group did with the processor between two looks.
public struct ProcessorUse {
    public struct Share: Equatable {
        /// 1 is one core kept fully busy.
        public var cores: Double
        /// Threads running or waiting for a core at the second look.
        public var threads: Int
        /// The process that used the most, when a group is a mix of many.
        public var leader: String?

        public init(cores: Double, threads: Int, leader: String? = nil) {
            self.cores = cores
            self.threads = threads
            self.leader = leader
        }
    }

    public var coreCount: Int
    /// Cores in use by everything, including what we can't attribute.
    public var busy: Double
    public var shares: [String: Share]

    public init(coreCount: Int, busy: Double, shares: [String: Share]) {
        self.coreCount = coreCount
        self.busy = busy
        self.shares = shares
    }

    public var free: Double { max(0, Double(coreCount) - busy) }
    public var threads: Int { shares.values.reduce(0) { $0 + $1.threads } }
    /// The kernel, other users' processes (most of macOS), and processes that came and went between looks.
    public var unattributed: Double { max(0, busy - shares.values.reduce(0) { $0 + $1.cores }) }
    /// With less than this left, work starts to queue for a core.
    public var isFull: Bool { free < Double(coreCount) * 0.1 }

    /// "Everything is slow" has two usual causes, and they need different fixes.
    public func verdict(pressure: String) -> String {
        switch (isFull, pressure != "normal") {
        case (true, true): return "Processor full, memory tight"
        case (true, false): return "The processor is the bottleneck"
        case (false, true): return "Memory is the bottleneck"
        case (false, false): return "Nothing is holding things up"
        }
    }
}

extension CPUTimes {
    public func processorUse(since earlier: CPUTimes, members: [Int32: String], coreCount: Int = ProcessInfo.processInfo.processorCount,
                             name: (Int32) -> String? = CPUTimes.processName) -> ProcessorUse? {
        let elapsed = uptime - earlier.uptime
        guard elapsed > 0, let ticks, let before = earlier.ticks, let busy = ticks.share(since: before) else { return nil }
        var shares: [String: ProcessorUse.Share] = [:]
        var leaders: [String: (pid: Int32, cores: Double)] = [:]
        for pid in seconds.keys {
            guard let group = group(of: pid, members: members) else { continue }
            let cores = used(by: pid, since: earlier) / elapsed
            var share = shares[group] ?? ProcessorUse.Share(cores: 0, threads: 0)
            share.cores += cores
            share.threads += threads[pid] ?? 0
            shares[group] = share
            if cores > leaders[group]?.cores ?? 0 { leaders[group] = (pid, cores) }
        }
        for (group, leader) in leaders where leader.cores >= 0.1 && leader.cores >= shares[group]!.cores * 0.4 {
            shares[group]!.leader = name(leader.pid)
        }
        return ProcessorUse(coreCount: coreCount, busy: busy * Double(coreCount), shares: shares)
    }

    public static func processName(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        return proc_name(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : nil
    }
}
