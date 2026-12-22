import Darwin
import Foundation
import Metal

public struct SystemMemory: Codable, Equatable {
    public var total: UInt64
    public var free: UInt64
    public var fileBacked: UInt64
    public var purgeable: UInt64
    public var wired: UInt64
    /// RAM the compressor occupies.
    public var compressor: UInt64
    /// What the compressor's contents, in RAM or swap, would take up uncompressed.
    public var compressorContents: UInt64
    public var swapUsed: UInt64
    /// The most memory Metal recommends for the GPU to use at once.
    public var gpuLimit: UInt64
    public var pressure: String

    public init(total: UInt64, free: UInt64, fileBacked: UInt64, purgeable: UInt64 = 0, wired: UInt64 = 0,
                compressor: UInt64 = 0, compressorContents: UInt64 = 0, swapUsed: UInt64 = 0, gpuLimit: UInt64, pressure: String = "normal") {
        self.total = total
        self.free = free
        self.fileBacked = fileBacked
        self.purgeable = purgeable
        self.wired = wired
        self.compressor = compressor
        self.compressorContents = compressorContents
        self.swapUsed = swapUsed
        self.gpuLimit = gpuLimit
        self.pressure = pressure
    }

    /// What macOS can hand out without compressing or swapping anything.
    public var available: UInt64 { min(total, free + fileBacked + purgeable) }

    public static func read() -> SystemMemory? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let page = UInt64(vm_page_size)

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.stride
        sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0)
        var level: Int32 = 1
        var levelSize = MemoryLayout<Int32>.stride
        sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &levelSize, nil, 0)

        let total = ProcessInfo.processInfo.physicalMemory
        // free_count includes speculative pages, which are also counted as file-backed.
        let free = UInt64(stats.free_count) - min(UInt64(stats.free_count), UInt64(stats.speculative_count))
        return SystemMemory(
            total: total,
            free: free * page,
            fileBacked: UInt64(stats.external_page_count) * page,
            purgeable: UInt64(stats.purgeable_count) * page,
            wired: UInt64(stats.wire_count) * page,
            compressor: UInt64(stats.compressor_page_count) * page,
            compressorContents: UInt64(stats.total_uncompressed_pages_in_compressor) * page,
            swapUsed: swap.xsu_used,
            gpuLimit: MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize ?? total * 3 / 4,
            pressure: [2: "warning", 4: "critical"][level] ?? "normal"
        )
    }
}
