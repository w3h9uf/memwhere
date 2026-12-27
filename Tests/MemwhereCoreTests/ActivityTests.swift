import XCTest
@testable import MemwhereCore

final class ActivityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let udid = "11111111-2222-3333-4444-555555555555"

    private func ago(_ hours: Double) -> Date { now.addingTimeInterval(-hours * 3600) }

    private func simulator(started: Date, installed: Date?) -> MemoryGroup {
        let launchd = ProcessSample(pid: 20, path: "/x/launchd_sim", arguments: ["/u/CoreSimulator/Devices/\(udid)/data"], startTime: started)
        var evidence = ActivityEvidence.none
        evidence.simulator = { _ in installed }
        return Grouper(processes: [launchd], simulatorName: { _ in "Phone" }, evidence: evidence).groups()[0]
    }

    func testSimulatorUsesTheNewestTrace() {
        XCTAssertEqual(simulator(started: ago(50), installed: ago(10)).lastActive, ago(10))
        XCTAssertEqual(simulator(started: ago(5), installed: ago(10)).lastActive, ago(5))
    }

    func testTracesOnDiskAreNeverPresentedAsExact() {
        let group = simulator(started: ago(71), installed: nil)
        let log = ActivityLog(watchingSince: ago(1))
        XCTAssertEqual(log.status(group, now: now).text, "Idle up to 3 days")
    }

    func testWhatWeSawOurselvesIsExact() {
        let group = simulator(started: ago(71), installed: nil)
        var log = ActivityLog(watchingSince: ago(10))
        log.record([group.id], at: ago(2))
        XCTAssertEqual(log.status(group, now: now).text, "Idle 2 hours")
        log.record([group.id], at: now)
        XCTAssertEqual(log.status(group, now: now), .working)
    }

    func testRememberedFromBeforeARestartIsNotExact() {
        let group = simulator(started: ago(71), installed: nil)
        let log = ActivityLog(lastSeen: [group.id: ago(2)], watchingSince: ago(1))
        XCTAssertEqual(log.status(group, now: now), .idle(7200, isExact: false))
    }

    func testClaudeCodeUsesItsTranscript() {
        var evidence = ActivityEvidence.none
        evidence.claudeCode = { $0 == "/work/site" ? self.ago(1) : nil }
        let agent = ProcessSample(pid: 5, path: "/bin/claude", workingDirectory: "/work/site", startTime: ago(9))
        XCTAssertEqual(Grouper(processes: [agent], evidence: evidence).groups()[0].lastActive, ago(1))
        XCTAssertEqual(ActivityEvidence.transcriptFolder("/work/my_site.v2"), "-work-my-site-v2")
    }

    func testWhatSimulatorsShareHasNoStatus() {
        let shared = Grouper(processes: [ProcessSample(pid: 9, path: "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/x")]).groups()
        var log = ActivityLog()
        for group in shared where group.kind == .simulator {
            log.record([group.id])
            XCTAssertEqual(log.status(group), .unknown)
        }
        XCTAssertTrue(shared.contains { $0.kind == .simulator })
    }

    func testNoTraceIsUnknown() {
        let app = Grouper(processes: [ProcessSample(pid: 7, path: "/Applications/A.app/A")], evidence: .none).groups()[0]
        XCTAssertEqual(ActivityLog().status(app), .unknown)
    }

    func testWorkingGroupsIncludeNewChildrenAndReusedPIDs() {
        let members: [Int32: String] = [10: "busy", 20: "idle", 30: "reused"]
        let before = CPUTimes(seconds: [10: 100, 20: 50, 30: 900], uptime: 1000)
        let after = CPUTimes(seconds: [10: 100, 11: 30, 20: 50.5, 30: 1], parents: [11: 10], uptime: 1060)
        XCTAssertEqual(after.workingGroups(since: before, members: members), ["busy"])
    }

    func testMembersUseTheSameIDsAsGroups() {
        let grouper = Grouper(processes: [ProcessSample(pid: 5, path: "/bin/claude", workingDirectory: "/work/site"),
                                          ProcessSample(pid: 6, parentPID: 5, path: "/opt/node")])
        XCTAssertEqual(Set(grouper.members().values), Set(grouper.groups().map(\.id)))
    }
}
