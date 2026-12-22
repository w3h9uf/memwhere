import XCTest
@testable import MemwhereCore

final class ParsingTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    private func write(_ data: Data, _ name: String) throws -> String {
        let url = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url.path
    }

    // MARK: Building tiny model files

    private func integer<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    private func string(_ value: String) -> Data { integer(UInt64(value.utf8.count)) + Data(value.utf8) }
    private func number(_ key: String, _ value: UInt32) -> Data { string(key) + integer(UInt32(4)) + integer(value) }

    private func gguf(values: [Data], tensors: [(name: String, fill: UInt8)]) -> Data {
        let tensorBytes = 65536
        var data = Data("GGUF".utf8) + integer(UInt32(3)) + integer(UInt64(tensors.count)) + integer(UInt64(values.count))
        values.forEach { data += $0 }
        for (index, tensor) in tensors.enumerated() {
            data += string(tensor.name) + integer(UInt32(1)) + integer(UInt64(tensorBytes)) + integer(UInt32(24))
            data += integer(UInt64(index * tensorBytes))
        }
        data += Data(count: (32 - data.count % 32) % 32)
        tensors.forEach { data += Data(repeating: $0.fill, count: tensorBytes) }
        return data
    }

    private func architecture(_ name: String) -> Data { string("general.architecture") + integer(UInt32(8)) + string(name) }

    // MARK: GGUF

    func testLatentAttentionCacheMatchesLlamaServer() throws {
        // GLM-4.7-Flash: llama-server reports a 423.00 MiB cache at 8192 tokens.
        let path = try write(gguf(values: [
            architecture("deepseek2"),
            string("tokenizer.ggml.tokens") + integer(UInt32(9)) + integer(UInt32(8)) + integer(UInt64(2)) + string("a") + string("b"),
            number("deepseek2.block_count", 47), number("deepseek2.attention.head_count", 20),
            number("deepseek2.attention.head_count_kv", 1), number("deepseek2.attention.key_length", 576),
            number("deepseek2.attention.value_length", 512), number("deepseek2.attention.key_length_mla", 256),
        ], tensors: []), "a.gguf")
        XCTAssertEqual(try ModelFile(path: path).cacheBytesPerToken! * 8192, 423 << 20)
    }

    func testOrdinaryAttentionDerivesHeadSize() throws {
        let path = try write(gguf(values: [
            architecture("llama"), number("llama.block_count", 32), number("llama.embedding_length", 4096),
            number("llama.attention.head_count", 32), number("llama.attention.head_count_kv", 8),
        ], tensors: []), "a.gguf")
        XCTAssertEqual(try ModelFile(path: path).cacheBytesPerToken, 32 * 8 * (128 + 128) * 2)
    }

    func testEveryTruncationThrowsInsteadOfCrashing() throws {
        let whole = gguf(values: [architecture("llama"), number("llama.block_count", 1)], tensors: [("t", 1)])
        let headerSize = whole.count - 65536
        for length in stride(from: 0, to: headerSize - 32, by: 1) {
            let path = try write(whole.prefix(length), "cut.gguf")
            XCTAssertThrowsError(try ModelFile(path: path), "\(length) bytes")
        }
    }

    func testAbsurdLengthsThrow() throws {
        let path = try write(Data("GGUF".utf8) + integer(UInt32(3)) + integer(UInt64.max) + integer(UInt64.max) + integer(UInt64.max), "bad.gguf")
        XCTAssertThrowsError(try ModelFile(path: path))
    }

    // MARK: Duplicates

    func testFingerprintIgnoresPackagingButNotWeights() throws {
        let merged = try write(gguf(values: [architecture("llama")], tensors: [("a", 1), ("b", 2)]), "merged.gguf")
        let first = try write(gguf(values: [], tensors: [("a", 1)]), "s-00001-of-00002.gguf")
        let second = try write(gguf(values: [number("x", 1)], tensors: [("b", 2)]), "s-00002-of-00002.gguf")
        let different = try write(gguf(values: [architecture("llama")], tensors: [("a", 1), ("b", 3)]), "other.gguf")
        func fingerprint(_ paths: String...) throws -> String { try WeightFingerprint.compute(paths.map(ModelFile.init)) }
        XCTAssertEqual(try fingerprint(merged), try fingerprint(first, second))
        XCTAssertNotEqual(try fingerprint(merged), try fingerprint(different))
    }

    // MARK: safetensors

    func testSafetensorsWithConfig() throws {
        let header = Data(#"{"__metadata__":{"format":"pt"},"w":{"dtype":"F16","shape":[2,2],"data_offsets":[0,8]}}"#.utf8)
        let path = try write(integer(UInt64(header.count)) + header + Data(count: 8), "my-model/model.safetensors")
        _ = try write(Data(#"{"text_config":{"num_hidden_layers":2,"num_attention_heads":4,"num_key_value_heads":2,"hidden_size":64}}"#.utf8), "my-model/config.json")
        XCTAssertEqual(try ModelFile(path: path).tensors, [Tensor(name: "w", type: "F16", shape: [2, 2], fileOffset: UInt64(8 + header.count))])
        XCTAssertEqual(ModelStore.configCacheBytesPerToken(nextTo: path), 2 * 2 * 16 * 4)
        XCTAssertEqual(ModelStore.displayName(forFile: path), "my-model")
        XCTAssertThrowsError(try ModelFile(path: write(Data("not a model at all".utf8), "x.safetensors")))
    }

    // MARK: Names and system output

    func testNames() {
        XCTAssertEqual(ModelStore.ollamaName("registry.ollama.ai/library/qwen3/8b"), "qwen3:8b")
        XCTAssertEqual(ModelStore.ollamaName("registry.ollama.ai/someone/thing/latest"), "someone/thing:latest")
        XCTAssertEqual(ModelStore.displayName(forFile: "/h/hub/models--org--name/snapshots/x/model-00001-of-00002.safetensors"), "org/name")
        XCTAssertEqual(ModelStore.displayName(forFile: "/m/Big-Q4-00001-of-00003.gguf"), "Big-Q4")
        XCTAssertEqual(ModelStore.shardGroup("/m/Big-00001-of-00003.gguf"), ModelStore.shardGroup("/m/Big-00002-of-00003.gguf"))
    }

    func testTopOutput() {
        let rows = TopReader.parse("""
        PhysMem: 100G used (11G wired, 22G compressor), 7G unused.

        PID    MEM   CMPRS
        1929   2530M 3664M
        419*   1G+   0B
        7      512K- 16K
        """)
        XCTAssertEqual(rows, [1929: .init(memory: 2530 << 20, compressed: 3664 << 20), 419: .init(memory: 1 << 30, compressed: 0),
                              7: .init(memory: 512 << 10, compressed: 16 << 10)])
    }

    func testArgumentsStopBeforeTheEnvironment() {
        let buffer = integer(Int32(2)) + Data("/bin/x\0\0\0x\0--flag\0SECRET=1\0".utf8)
        XCTAssertEqual(ProcessSampler.parseArguments(Array(buffer)), ["x", "--flag"])
    }

    func testThisMac() throws {
        let snapshot = try XCTUnwrap(Snapshot.capture())
        XCTAssertGreaterThan(snapshot.groups.count, 5)
        XCTAssertGreaterThan(snapshot.system.gpuLimit, 0)
        XCTAssertLessThan(snapshot.system.available, snapshot.system.total)
    }
}
