import XCTest
@testable import Clamshell

final class DisplayShapePlanTests: XCTestCase {
    private func preset(_ w: UInt32, _ h: UInt32, scale: UInt32 = 2) -> DisplayPreset {
        DisplayPreset(name: "test", pointsWide: w, pointsHigh: h, scale: scale)
    }
    private func mode(_ w: Int, _ h: Int, px: Int, py: Int) -> ReportedMode {
        ReportedMode(width: w, height: h, pixelWidth: px, pixelHeight: py)
    }
    /// What macOS runs for a request: a browser window of 1467x663 gives the
    /// 733x331 @2x preset, whose 1466x662 mode lands as 1466x662 points on 2932x1324 pixels.
    private let macDefault = ReportedMode(width: 1600, height: 1200, pixelWidth: 3200, pixelHeight: 2400)

    func testExpectedModeIsTheLoggedOne() {
        XCTAssertEqual(DisplayShapePlan.expected(for: preset(733, 331)), mode(1466, 662, px: 2932, py: 1324))
        XCTAssertEqual(DisplayShapePlan.expected(for: preset(1366, 1024)), mode(2732, 2048, px: 5464, py: 4096))
        XCTAssertEqual(DisplayShapePlan.expected(for: preset(1920, 1080, scale: 1)), mode(1920, 1080, px: 1920, py: 1080))
    }

    func testRightShapeIsKept() {
        for (w, h) in [(733, 331), (745, 341), (762, 365), (764, 414), (765, 382)] {
            let p = preset(UInt32(w), UInt32(h))
            let want = DisplayShapePlan.expected(for: p)
            XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: want, modes: [want], lastCheck: true, mayRecreate: true), .keep)
        }
    }

    func testFirstTimeSizeThatFellBackTo1600x1200() {
        for (w, h) in [(686, 337), (745, 455), (816, 455), (851, 417), (776, 260)] {
            let p = preset(UInt32(w), UInt32(h))
            let want = DisplayShapePlan.expected(for: p)
            // No such mode offered yet: wait, then re-create on the last check.
            XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: macDefault, modes: [macDefault], lastCheck: false, mayRecreate: true), .wait)
            XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: macDefault, modes: [macDefault], lastCheck: true, mayRecreate: true), .recreate)
            // Offered: switch to it (its index in the list).
            XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: macDefault, modes: [macDefault, want], lastCheck: false, mayRecreate: true), .switchTo(1))
        }
    }

    func testNeverRecreatesTwiceForOneSize() {
        let p = preset(816, 455)
        XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: macDefault, modes: [], lastCheck: true, mayRecreate: false), .wait)
        XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: nil, modes: [], lastCheck: true, mayRecreate: false), .wait)
    }

    func testLastCheckRecreatesEvenWhenTheModeIsOfferedButNeverTook() {
        let p = preset(816, 455)
        let want = DisplayShapePlan.expected(for: p)
        XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: macDefault, modes: [want], lastCheck: true, mayRecreate: true), .recreate)
    }

    func testNoCurrentModeWaitsThenRecreates() {
        let p = preset(733, 331)
        XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: nil, modes: [], lastCheck: false, mayRecreate: true), .wait)
        XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: nil, modes: [], lastCheck: true, mayRecreate: true), .recreate)
    }

    func testRightPointSizeWithLowResBackingSwitchesOrStays() {
        let p = preset(733, 331)
        let want = DisplayShapePlan.expected(for: p)
        let lowRes = mode(1466, 662, px: 1466, py: 662)
        XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: lowRes, modes: [lowRes, want], lastCheck: true, mayRecreate: true), .switchTo(1))
        // Nothing denser on offer: not worth tearing the display down for.
        XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: lowRes, modes: [lowRes], lastCheck: true, mayRecreate: true), .keep)
    }
}
