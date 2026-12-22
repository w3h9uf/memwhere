import CryptoKit
import Foundation

public enum ModelFileError: Error, Equatable {
    case notAModel
    case malformed(String)
}

struct Tensor: Equatable {
    var name: String
    var type: String
    var shape: [UInt64]
    /// Byte position in the file, not relative to the data section.
    var fileOffset: UInt64
}

/// The header of one GGUF or safetensors file. Weights are never read except for a few samples when comparing.
struct ModelFile {
    var path: String
    var tensors: [Tensor]
    var integers: [String: UInt64] = [:]
    var integerArrays: [String: [UInt64]] = [:]
    var architecture: String?

    init(path: String) throws {
        self.path = path
        let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped)
        tensors = []
        try data.withUnsafeBytes { bytes in
            if bytes.starts(with: Data("GGUF".utf8)) {
                try readGGUF(bytes)
            } else {
                try readSafetensors(bytes)
            }
        }
    }

    // MARK: GGUF

    private struct Reader {
        let bytes: UnsafeRawBufferPointer
        var offset = 0

        mutating func read<T: FixedWidthInteger>(_: T.Type) throws -> T {
            let size = MemoryLayout<T>.size
            guard bytes.count - offset >= size else { throw ModelFileError.malformed("truncated header") }
            defer { offset += size }
            return T(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: T.self))
        }

        mutating func skip(_ count: UInt64) throws {
            guard count <= UInt64(bytes.count - offset) else { throw ModelFileError.malformed("truncated header") }
            offset += Int(count)
        }

        mutating func string() throws -> String {
            let length = try read(UInt64.self)
            let start = offset
            try skip(length)
            return String(decoding: bytes[start..<offset], as: UTF8.self)
        }

        /// Reads an integer value, or skips a value of any other type and returns nil.
        mutating func integer(type: UInt32) throws -> UInt64? {
            switch type {
            case 0: return UInt64(try read(UInt8.self))
            case 1: return UInt64(clamping: try read(Int8.self))
            case 2: return UInt64(try read(UInt16.self))
            case 3: return UInt64(clamping: try read(Int16.self))
            case 4: return UInt64(try read(UInt32.self))
            case 5: return UInt64(clamping: try read(Int32.self))
            case 10: return try read(UInt64.self)
            case 11: return UInt64(clamping: try read(Int64.self))
            case 7: try skip(1)
            case 6: try skip(4)
            case 12: try skip(8)
            case 8: try skip(try read(UInt64.self))
            default: throw ModelFileError.malformed("unknown value type \(type)")
            }
            return nil
        }
    }

    private mutating func readGGUF(_ bytes: UnsafeRawBufferPointer) throws {
        var reader = Reader(bytes: bytes, offset: 4)
        guard try reader.read(UInt32.self) >= 2 else { throw ModelFileError.malformed("GGUF version 1 is not supported") }
        let tensorCount = try reader.read(UInt64.self)
        let valueCount = try reader.read(UInt64.self)

        for _ in 0..<valueCount {
            let key = try reader.string()
            let type = try reader.read(UInt32.self)
            if type == 9 {
                let elementType = try reader.read(UInt32.self)
                let count = try reader.read(UInt64.self)
                var values: [UInt64] = []
                for _ in 0..<count {
                    // Vocabularies have hundreds of thousands of entries; only small arrays are interesting.
                    if let value = try reader.integer(type: elementType), values.count < 4096 { values.append(value) }
                }
                if count <= 4096, !values.isEmpty { integerArrays[key] = values }
            } else if key == "general.architecture", type == 8 {
                architecture = try reader.string()
            } else if let value = try reader.integer(type: type) {
                integers[key] = value
            }
        }

        for _ in 0..<tensorCount {
            let name = try reader.string()
            let dimensions = try reader.read(UInt32.self)
            guard dimensions <= 8 else { throw ModelFileError.malformed("tensor with \(dimensions) dimensions") }
            let shape = try (0..<dimensions).map { _ in try reader.read(UInt64.self) }
            let type = try reader.read(UInt32.self)
            tensors.append(Tensor(name: name, type: "\(type)", shape: shape, fileOffset: try reader.read(UInt64.self)))
        }
        let alignment = max(1, integers["general.alignment"] ?? 32)
        let dataStart = (UInt64(reader.offset) + alignment - 1) / alignment * alignment
        for index in tensors.indices { tensors[index].fileOffset &+= dataStart }
    }

    // MARK: safetensors

    private mutating func readSafetensors(_ bytes: UnsafeRawBufferPointer) throws {
        guard bytes.count > 8 else { throw ModelFileError.notAModel }
        let length = UInt64(littleEndian: bytes.loadUnaligned(as: UInt64.self))
        guard length > 1, length <= UInt64(min(bytes.count - 8, 100 << 20)), bytes[8] == UInt8(ascii: "{") else {
            throw ModelFileError.notAModel
        }
        let header = Data(bytes[8..<(8 + Int(length))])
        guard let object = try? JSONSerialization.jsonObject(with: header) as? [String: Any] else {
            throw ModelFileError.malformed("safetensors header is not JSON")
        }
        for (name, value) in object where name != "__metadata__" {
            guard let entry = value as? [String: Any], let type = entry["dtype"] as? String,
                  let shape = entry["shape"] as? [NSNumber], let offsets = entry["data_offsets"] as? [NSNumber],
                  let start = offsets.first else { throw ModelFileError.malformed("bad tensor entry \(name)") }
            tensors.append(Tensor(name: name, type: type, shape: shape.map(\.uint64Value),
                                  fileOffset: 8 &+ length &+ start.uint64Value))
        }
    }

    // MARK: Derived

    /// Bytes of attention cache per token of context at 16-bit precision. An upper bound for models
    /// with sliding-window or recurrent layers.
    var cacheBytesPerToken: UInt64? {
        guard let architecture, let layers = integers["\(architecture).block_count"] else { return nil }
        let heads = integers["\(architecture).attention.head_count"]
        let embedding = integers["\(architecture).embedding_length"]
        let headSize = heads.flatMap { heads in heads > 0 ? embedding.map { $0 / heads } : nil }
        guard let keySize = integers["\(architecture).attention.key_length"] ?? headSize,
              let valueSize = integers["\(architecture).attention.value_length"] ?? headSize else { return nil }
        let cacheHeads: UInt64
        if let perLayer = integerArrays["\(architecture).attention.head_count_kv"] {
            cacheHeads = perLayer.reduce(0, &+)
        } else {
            guard let perLayer = integers["\(architecture).attention.head_count_kv"] ?? heads else { return nil }
            cacheHeads = perLayer &* layers
        }
        // Multi-head latent attention caches one compressed vector per token instead of keys and values.
        let isLatent = integers["\(architecture).attention.key_length_mla"] != nil
        return cacheHeads &* (isLatent ? keySize : keySize &+ valueSize) &* 2
    }
}

/// Identifies weights by content, however they are split into files and wherever they came from:
/// all tensor names, types and shapes, plus samples of the data. Reads a few hundred KB, not the whole model.
enum WeightFingerprint {
    static let samples = 32
    static let sampleBytes = 4096

    static func compute(_ files: [ModelFile]) throws -> String {
        let all = files.flatMap { file in file.tensors.map { (file.path, $0) } }.sorted { $0.1.name < $1.1.name }
        var hash = SHA256()
        for (_, tensor) in all {
            hash.update(data: Data("\(tensor.name)|\(tensor.type)|\(tensor.shape)\n".utf8))
        }
        // Big enough that every sample is inside the tensor at any quantization of 1 bit or more.
        let large = all.filter { $0.1.shape.reduce(1, &*) >= UInt64(sampleBytes * 8) }
        guard !large.isEmpty else { throw ModelFileError.malformed("no tensors large enough to compare") }
        let step = max(1, large.count / samples)
        for index in stride(from: 0, to: large.count, by: step) {
            let (path, tensor) = large[index]
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
            defer { try? handle.close() }
            try handle.seek(toOffset: tensor.fileOffset)
            guard let data = try handle.read(upToCount: sampleBytes), data.count == sampleBytes else {
                throw ModelFileError.malformed("truncated tensor data")
            }
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
