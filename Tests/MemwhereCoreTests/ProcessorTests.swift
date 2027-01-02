import XCTest
@testable import MemwhereCore

final class ProcessorTests: XCTestCase {
    private func times(_ seconds: [Int32: Double], at uptime: Double, parents: [Int32: Int32] = [:],
                       threads: [Int32: Int] = [:], busy: UInt64, total: UInt64) -> CPUTimes {
        CPUTimes(seconds: seconds, parents: parents, uptime: uptime, threads: threads, ticks: ProcessorTicks(busy: busy, total: total))
    }

    func testCoresThreadsAndLeaderPerGroup() throws {
        let before = times([10: 100, 20: 5], at: 0, busy: 0, total: 0)
        let after = times([10: 101, 11: 6, 20: 5, 99: 50], at: 2, parents: [11: 10], threads: [10: 1, 11: 30, 99: 7], busy: 90, total: 100)
        let use = try XCTUnwrap(after.processorUse(since: before, members: [10: "sim", 20: "idle"], coreCount: 10, name: { "p\($0)" }))
        XCTAssertEqual(use.busy, 9, accuracy: 0.001)
        XCTAssertEqual(use.shares["sim"], ProcessorUse.Share(cores: 3.5, threads: 31, leader: "p11"))
        XCTAssertEqual(use.shares["idle"], ProcessorUse.Share(cores: 0, threads: 0))
        XCTAssertEqual(use.unattributed, 5.5, accuracy: 0.001)
        XCTAssertEqual(use.threads, 31)
    }

    func testNothingToCompareGivesNothing() {
        let same = times([1: 1], at: 5, busy: 10, total: 20)
        XCTAssertNil(same.processorUse(since: same, members: [:]))
        XCTAssertNil(ProcessorTicks(busy: 1, total: 2).share(since: ProcessorTicks(busy: 5, total: 9)))
    }

    func testVerdict() {
        let full = ProcessorUse(coreCount: 18, busy: 17.5, shares: [:]), calm = ProcessorUse(coreCount: 18, busy: 9, shares: [:])
        XCTAssertEqual(full.verdict(pressure: "normal"), "The processor is the bottleneck")
        XCTAssertEqual(full.verdict(pressure: "warning"), "Processor full, memory tight")
        XCTAssertEqual(calm.verdict(pressure: "critical"), "Memory is the bottleneck")
        XCTAssertEqual(calm.verdict(pressure: "normal"), "Nothing is holding things up")
    }

    func testReadsThisMac() throws {
        let before = CPUTimes.read()
        let end = Date().addingTimeInterval(0.4)
        while Date() < end {}
        let use = try XCTUnwrap(CPUTimes.read().processorUse(since: before, members: [getpid(): "me"]))
        XCTAssertGreaterThan(use.shares["me"]!.cores, 0.02)
        XCTAssertGreaterThanOrEqual(use.shares["me"]!.threads, 1)
        XCTAssertLessThanOrEqual(use.busy, Double(use.coreCount))
    }

    func testQueueOrderAndBadFiles() throws {
        let folder = NSTemporaryDirectory() + UUID().uuidString
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        func write(_ name: String, _ text: String) throws { try text.write(toFile: folder + "/" + name, atomically: true, encoding: .utf8) }
        try write("a.json", #"{"pid":1,"name":"late","state":"waiting","since":200,"slots":3}"#)
        try write("b.json", #"{"pid":2,"name":"early","state":"waiting","since":100}"#)
        try write("c.json", #"{"pid":3,"name":"busy","state":"running","since":300,"detail":"test"}"#)
        try write("d.json", #"{"pid":4,"name":"gone","state":"running","since":1}"#)
        try write("e.json", "not json")
        try write("f.tmp", "{}")
        let queue = JobQueue.read(from: folder, isAlive: { $0 != 4 })
        XCTAssertEqual(queue.jobs.map(\.name), ["busy", "early", "late"])
        XCTAssertEqual(queue.slots, 3)
        XCTAssertEqual(JobQueue.read(from: folder + "/none").jobs, [])
    }
}
