import XCTest
@testable import MemwhereCore

private let mb: UInt64 = 1 << 20
private let gb: UInt64 = 1 << 30
private let udid = "11111111-2222-3333-4444-555555555555"

final class GrouperTests: XCTestCase {
    private func groups(_ processes: [ProcessSample], names: [String: String] = [:]) -> [MemoryGroup] {
        Grouper(processes: processes, modelNames: names, simulatorName: { $0 == udid ? "Test Phone" : nil }).groups()
    }

    private func weights(_ resident: UInt64, path: String = "/models/tiny.gguf", inode: UInt64 = 7) -> MappedModelFile {
        MappedModelFile(path: path, device: 1, inode: inode, residentBytes: resident)
    }

    func testMappedWeightsAreCountedEvenThoughTheFootprintOmitsThem() throws {
        let server = ProcessSample(pid: 10, path: "/opt/llama-server", footprint: 559 * mb, mappedModels: [weights(30 * gb)])
        let model = try XCTUnwrap(groups([server]).first)
        XCTAssertEqual(model.kind, .model)
        XCTAssertEqual(model.name, "tiny")
        XCTAssertEqual(model.mappedWeights, 30 * gb)
        XCTAssertEqual(model.uncompressedInRAM, 30 * gb + 559 * mb)
    }

    func testTwoServersSharingAFileCountItOnce() {
        let result = groups([
            ProcessSample(pid: 10, path: "/opt/llama-server", mappedModels: [weights(3 * gb)]),
            ProcessSample(pid: 11, path: "/opt/llama-server", mappedModels: [weights(5 * gb)]),
        ])
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result.reduce(0) { $0 + $1.uncompressedInRAM }, 5 * gb)
    }

    func testOllamaBlobGetsItsName() {
        let blob = "/x/blobs/sha256-abc"
        let runner = ProcessSample(pid: 10, path: "/opt/ollama", arguments: ["ollama", "runner", "--model", blob],
                                   mappedModels: [weights(gb, path: blob)])
        let result = groups([runner], names: [blob: "qwen3:8b"])
        XCTAssertEqual(result.first?.name, "qwen3:8b")
        XCTAssertEqual(result.first?.detail, "Ollama, pid 10")
    }

    func testMLXServerIsAModelButOtherPythonIsNot() {
        let mlx = ProcessSample(pid: 10, path: "/usr/local/bin/python3.12",
                                arguments: ["python3", "-m", "mlx_lm.server", "--model", "org/name"], footprint: 4 * gb)
        let other = ProcessSample(pid: 11, path: "/usr/local/bin/python3.12",
                                  arguments: ["python3", "train.py", "a", "b", "--note", "mlx"], footprint: 4 * gb)
        let result = groups([mlx, other])
        XCTAssertEqual(result.first { $0.kind == .model }?.name, "name")
        XCTAssertEqual(result.filter { $0.kind == .model }.count, 1)
    }

    func testSimulatorProcessesAreGroupedByDevice() {
        let launchd = ProcessSample(pid: 20, path: "/x/launchd_sim",
                                    arguments: ["launchd_sim", "/u/Library/Developer/CoreSimulator/Devices/\(udid)/data/x.plist"])
        let result = groups([
            launchd,
            ProcessSample(pid: 21, parentPID: 20, path: "/r/SpringBoard.app/SpringBoard", footprint: gb),
            ProcessSample(pid: 22, parentPID: 21, path: "/r/News.app/News", footprint: gb),
        ])
        XCTAssertEqual(result.map(\.name), ["Test Phone"])
        XCTAssertEqual(result.first?.processCount, 3)
        XCTAssertEqual(result.first?.detail, udid)
    }

    func testAgentOwnsItsChildrenAndOrphans() {
        let result = groups([
            ProcessSample(pid: 30, path: "/bin/claude", workingDirectory: "/work/site"),
            ProcessSample(pid: 31, parentPID: 30, path: "/bin/zsh"),
            ProcessSample(pid: 32, parentPID: 31, path: "/opt/node", arguments: ["node", "server.js"]),
            ProcessSample(pid: 33, parentPID: 1, responsiblePID: 30, path: "/opt/node", arguments: ["node", "left-behind.js"]),
        ])
        XCTAssertEqual(result.map(\.name), ["Claude Code: site"])
        XCTAssertEqual(result.first?.processCount, 4)
    }

    func testWorktreeBelongsToItsProject() {
        XCTAssertEqual(Grouper.projectName("/work/site/.claude/worktrees/brave-fox"), "site")
    }

    func testHelpersJoinTheResponsibleApp() {
        let result = groups([
            ProcessSample(pid: 40, path: "/System/Volumes/Preboot/App/System/Applications/Safari.app/Contents/MacOS/Safari", footprint: gb),
            ProcessSample(pid: 41, responsiblePID: 40, path: "/System/Library/Frameworks/WebKit.framework/x/com.apple.WebKit.WebContent", footprint: gb),
        ])
        XCTAssertEqual(result.map(\.name), ["Safari"])
        XCTAssertEqual(result.first?.kind, .app)
    }

    func testAParentLoopDoesNotHang() {
        XCTAssertEqual(groups([ProcessSample(pid: 50, parentPID: 51, path: "/a"), ProcessSample(pid: 51, parentPID: 50, path: "/b")]).count, 2)
    }

    // MARK: Accounting

    func testCompressorIsSharedOutAndEverythingAddsUpToTheTotal() throws {
        let processes = [
            ProcessSample(pid: 60, path: "/Applications/A.app/A", footprint: 10 * gb, compressed: 8 * gb),
            ProcessSample(pid: 61, path: "/Applications/B.app/B", footprint: 3 * gb),
        ]
        let system = SystemMemory(total: 32 * gb, free: 5 * gb, fileBacked: 4 * gb, compressor: 4 * gb,
                                  compressorContents: 16 * gb, gpuLimit: 24 * gb)
        let snapshot = Snapshot(system: system, groups: groups(processes))
        XCTAssertEqual(snapshot.groups.first { $0.name == "A" }?.ram, 4 * gb) // 2 uncompressed + 8 at 4:1
        XCTAssertEqual(snapshot.ram(.app) + snapshot.unattributed + system.free, system.total)
    }

    func testFit() {
        func disk(_ bytes: UInt64, file: String = "/models/a.gguf") -> DiskModel {
            DiskModel(name: "a", source: "Files", files: [file], bytes: bytes, cacheBytesPerToken: 0, missingShards: 0, duplicateGroup: nil)
        }
        let system = SystemMemory(total: 100 * gb, free: 20 * gb, fileBacked: 15 * gb, gpuLimit: 75 * gb)
        let server = ProcessSample(pid: 10, path: "/opt/llama-server", mappedModels: [weights(gb, path: "/models/loaded.gguf")])
        let snapshot = Snapshot(system: system, groups: groups([server]))
        // 35 available, minus a 5 reserve, minus half a GB of working space.
        XCTAssertEqual(snapshot.fit(disk(29 * gb), context: 1), .fits)
        XCTAssertEqual(snapshot.fit(disk(40 * gb), context: 1), .short(by: 10 * gb + 512 * mb))
        XCTAssertEqual(snapshot.fit(disk(80 * gb), context: 1), .exceedsGPULimit)
        XCTAssertEqual(snapshot.fit(disk(80 * gb, file: "/models/loaded.gguf"), context: 1), .loaded)
    }
}
