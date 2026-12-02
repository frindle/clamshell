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
}
