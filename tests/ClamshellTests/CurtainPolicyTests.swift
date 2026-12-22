import XCTest
@testable import Clamshell

/// The curtain's pure decisions: which screens, which input, when up.
final class CurtainPolicyTests: XCTestCase {
    func testCoversPhysicalScreensAndSkipsVirtual() {
        let all = ["panel", "virtual", "external"]
        XCTAssertEqual(CurtainPolicy.coveredScreens(all, isVirtual: { $0 == "virtual" }), ["panel", "external"])
    }

    func testCoversTheVirtualScreenWhenItIsTheOnlyOne() {
        XCTAssertEqual(CurtainPolicy.coveredScreens(["virtual"], isVirtual: { $0 == "virtual" }), ["virtual"])
    }

    func testInjectedInputIsNotLocal() {
        XCTAssertFalse(CurtainPolicy.isLocalInput(userData: InputInjector.injectedTag))
        XCTAssertTrue(CurtainPolicy.isLocalInput(userData: 0))
    }

    func testLocalLoweringKeepsItDown() {
        XCTAssertTrue(CurtainPolicy.shouldBeUp(enabled: true, sessions: 1, loweredLocally: false))
        XCTAssertFalse(CurtainPolicy.shouldBeUp(enabled: true, sessions: 1, loweredLocally: true))
        XCTAssertFalse(CurtainPolicy.shouldBeUp(enabled: true, sessions: 0, loweredLocally: false))
        XCTAssertFalse(CurtainPolicy.shouldBeUp(enabled: false, sessions: 2, loweredLocally: false))
    }

    func testStraysAreCurtainLevelWindowsNotInTheCurrentCurtain() {
        // (number, level): 1 and 2 are the current curtain, 3 is a leftover, 4 is an ordinary window.
        let all = [(1, 9), (2, 9), (3, 9), (4, 0)]
        let strays = CurtainPolicy.strays(all, level: { $0.1 }, number: { $0.0 }, curtainLevel: 9, current: [1, 2])
        XCTAssertEqual(strays.map { $0.0 }, [3])
        let down = CurtainPolicy.strays(all, level: { $0.1 }, number: { $0.0 }, curtainLevel: 9, current: [])
        XCTAssertEqual(down.map { $0.0 }, [1, 2, 3])
    }

    func testOrphanNumbersAreOwnCurtainLevelWindowsNotCurrent() {
        func w(_ pid: Int, _ layer: Int, _ n: Int) -> [String: Any] {
            [kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowLayer as String: NSNumber(value: layer),
             kCGWindowNumber as String: NSNumber(value: n)]
        }
        let info = [w(5, 9, 1), w(5, 9, 2), w(6, 9, 3), w(5, 0, 4), ["junk": 1]]
        XCTAssertEqual(CurtainPolicy.orphanNumbers(info, pid: 5, curtainLevel: 9, current: [1]), [2])
        XCTAssertEqual(CurtainPolicy.orphanNumbers(info, pid: 5, curtainLevel: 9, current: []), [1, 2])
    }

    func testOrphanActionRestartsOnlyIdleAndNotTooOften() {
        let now = Date()
        XCTAssertEqual(CurtainPolicy.orphanAction(orphans: 0, sessions: 0, lastRestart: nil, now: now), .none)
        XCTAssertEqual(CurtainPolicy.orphanAction(orphans: 1, sessions: 1, lastRestart: nil, now: now), .streaming)
        XCTAssertEqual(CurtainPolicy.orphanAction(orphans: 1, sessions: 0, lastRestart: nil, now: now), .restart)
        XCTAssertEqual(CurtainPolicy.orphanAction(orphans: 1, sessions: 0, lastRestart: now.addingTimeInterval(-60), now: now), .guarded)
        XCTAssertEqual(CurtainPolicy.orphanAction(orphans: 1, sessions: 0, lastRestart: now.addingTimeInterval(-601), now: now), .restart)
        XCTAssertEqual(CurtainPolicy.orphanAction(orphans: 1, sessions: 0, lastRestart: now.addingTimeInterval(60), now: now), .restart)
    }
}
