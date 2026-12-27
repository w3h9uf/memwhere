import Darwin
import Foundation

/// A model file mapped into a process, and how much of it is in RAM.
public struct MappedModelFile: Hashable {
    public var path: String
    public var device: UInt64
    public var inode: UInt64
    public var residentBytes: UInt64

    public init(path: String, device: UInt64, inode: UInt64, residentBytes: UInt64) {
        self.path = path
        self.device = device
        self.inode = inode
        self.residentBytes = residentBytes
    }
}

public struct ProcessSample {
    public var pid: Int32
    public var parentPID: Int32
    /// The process macOS holds responsible for this one (Safari for its web content helpers).
    public var responsiblePID: Int32
    public var path: String
    public var arguments: [String]
    public var workingDirectory: String?
    /// What Activity Monitor calls "Memory". Excludes clean file-backed pages, so excludes mapped weights.
    public var footprint: UInt64
    /// Bytes of this process held by the compressor or swap, at their uncompressed size.
    public var compressed: UInt64
    public var mappedModels: [MappedModelFile]
    public var startTime: Date?

    public init(pid: Int32, parentPID: Int32 = 1, responsiblePID: Int32? = nil, path: String,
                arguments: [String] = [], workingDirectory: String? = nil,
                footprint: UInt64 = 0, compressed: UInt64 = 0, mappedModels: [MappedModelFile] = [],
                startTime: Date? = nil) {
        self.pid = pid
        self.parentPID = parentPID
        self.responsiblePID = responsiblePID ?? pid
        self.path = path
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.footprint = footprint
        self.compressed = compressed
        self.mappedModels = mappedModels
        self.startTime = startTime
    }

    /// `compressed` can exceed `footprint` (it also counts shared pages), so this is an estimate.
    public var inRAM: UInt64 { footprint > compressed ? footprint - compressed : 0 }
    public var executable: String { (path as NSString).lastPathComponent }
}

public enum ProcessSampler {
    /// Files smaller than this are never treated as model weights.
    public static let minimumModelBytes: UInt64 = 100 << 20

    public static func sampleAll() -> [ProcessSample] {
        let top = TopReader.read()
        let own = getpid()
        return listPIDs().compactMap { pid in
            guard pid > 0, pid != own else { return nil }
            return sample(pid: pid, top: top[pid])
        }
    }

    static func listPIDs() -> [Int32] {
        var pids = [Int32](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 512)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size))
        return count > 0 ? Array(pids.prefix(Int(count))) : []
    }

    static func sample(pid: Int32, top: TopReader.Row?) -> ProcessSample? {
        // KERN_PROC works for every user's processes; proc_pidinfo only for our own.
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }

        var pathBuffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let hasPath = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count)) > 0
        let path = hasPath ? String(cString: pathBuffer) : withUnsafeBytes(of: info.kp_proc.p_comm) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }

        var usage = rusage_info_v4()
        let readable = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        } == 0

        var process = ProcessSample(
            pid: pid,
            parentPID: info.kp_eproc.e_ppid,
            responsiblePID: responsiblePID(of: pid),
            path: path,
            footprint: readable ? usage.ri_phys_footprint : (top?.memory ?? 0),
            compressed: top?.compressed ?? 0,
            startTime: Date(timeIntervalSince1970: Double(info.kp_proc.p_un.__p_starttime.tv_sec))
        )
        guard readable else { return process }
        process.arguments = arguments(of: pid)
        process.workingDirectory = workingDirectory(of: pid)
        // Counting resident pages is slow, so only look where weights could be hiding:
        // mapped weights are in the resident size.
        if usage.ri_resident_size >= minimumModelBytes, !path.hasPrefix("/System/"), !path.contains("/CoreSimulator/") {
            process.mappedModels = mappedModels(of: pid)
        }
        return process
    }

    private typealias ResponsibleFunction = @convention(c) (pid_t) -> pid_t
    private static let responsibleFunction: ResponsibleFunction? = {
        // Private, but long-lived: Stats and others use it too. Without it, helpers are listed on their own.
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: ResponsibleFunction.self)
    }()

    static func responsiblePID(of pid: Int32) -> Int32 {
        guard let result = responsibleFunction?(pid), result > 0 else { return pid }
        return result
    }

    static func workingDirectory(of pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { cString($0) }
        return path.isEmpty ? nil : path
    }

    static func arguments(of pid: Int32) -> [String] {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return [] }
        return parseArguments(Array(buffer.prefix(size)))
    }

    /// Layout: argc, executable path, NUL padding, then argc NUL-terminated strings (then the environment, never read).
    static func parseArguments(_ buffer: [UInt8]) -> [String] {
        guard buffer.count > 4 else { return [] }
        let argc = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        var index = 4
        while index < buffer.count, buffer[index] != 0 { index += 1 }
        while index < buffer.count, buffer[index] == 0 { index += 1 }
        var result: [String] = []
        while result.count < argc, index < buffer.count {
            let end = buffer[index...].firstIndex(of: 0) ?? buffer.count
            result.append(String(decoding: buffer[index..<end], as: UTF8.self))
            index = end + 1
        }
        return result
    }

    static func mappedModels(of pid: Int32) -> [MappedModelFile] {
        struct Key: Hashable { var device: UInt64; var inode: UInt64 }
        var found: [Key: MappedModelFile] = [:]
        var sizes: [Key: UInt64] = [:]
        var rejected: Set<Key> = []
        var region = proc_regionwithpathinfo()
        let size = Int32(MemoryLayout<proc_regionwithpathinfo>.stride)
        var address: UInt64 = 0

        while proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &region, size) == size {
            let next = region.prp_prinfo.pri_address &+ region.prp_prinfo.pri_size
            defer { address = next }
            guard next > address else { break }
            let stat = region.prp_vip.vip_vi.vi_stat
            guard stat.vst_size >= Int64(minimumModelBytes) else { continue }
            let key = Key(device: UInt64(stat.vst_dev), inode: stat.vst_ino)
            guard !rejected.contains(key) else { continue }
            let resident = UInt64(region.prp_prinfo.pri_pages_resident) * UInt64(vm_page_size)
            if found[key] == nil {
                let path = withUnsafeBytes(of: region.prp_vip.vip_path) { cString($0) }
                guard isModelFile(path) else { rejected.insert(key); continue }
                found[key] = MappedModelFile(path: path, device: key.device, inode: key.inode, residentBytes: 0)
                sizes[key] = UInt64(stat.vst_size)
            }
            found[key]!.residentBytes += resident
        }
        // A file can be mapped twice in one process; it still only occupies its own size.
        return found.map { key, file in
            var file = file
            file.residentBytes = min(file.residentBytes, sizes[key]!)
            return file
        }.sorted { $0.path < $1.path }
    }

    static func isModelFile(_ path: String) -> Bool {
        let fileExtension = (path as NSString).pathExtension.lowercased()
        if ["gguf", "safetensors", "ggml"].contains(fileExtension) { return true }
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 4)) == Data("GGUF".utf8)
    }

    private static func cString(_ bytes: UnsafeRawBufferPointer) -> String {
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}

/// `top` may read every process, including other users'. We may not, so it fills those gaps
/// and provides the per-process compressed size, which has no unprivileged API.
public enum TopReader {
    public struct Row: Equatable {
        public var memory: UInt64
        public var compressed: UInt64
    }

    static func read() -> [Int32: Row] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/top")
        process.arguments = ["-l", "1", "-stats", "pid,mem,cmprs"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return [:] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return parse(String(decoding: data, as: UTF8.self))
    }

    static func parse(_ output: String) -> [Int32: Row] {
        var rows: [Int32: Row] = [:]
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: " ")
            guard fields.count == 3, let pid = Int32(fields[0].filter(\.isNumber)),
                  let memory = bytes(fields[1]), let compressed = bytes(fields[2]) else { continue }
            rows[pid] = Row(memory: memory, compressed: compressed)
        }
        return rows
    }

    static func bytes(_ text: Substring) -> UInt64? {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "+-"))
        guard let unit = trimmed.last, let shift = ["B": 0, "K": 10, "M": 20, "G": 30, "T": 40][unit],
              let value = Double(trimmed.dropLast()), value >= 0 else { return nil }
        return UInt64(value * Double(UInt64(1) << UInt64(shift)))
    }
}
