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
}
