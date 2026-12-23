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
    /// The logs report the stream, which is in pixels: 1600x1200 pixels is 800x600 points at 2x.
    private let macDefault = ReportedMode(width: 800, height: 600, pixelWidth: 1600, pixelHeight: 1200)

    func testExpectedModeIsTheLoggedOne() {
        XCTAssertEqual(DisplayShapePlan.expected(for: preset(733, 331)), mode(1466, 662, px: 2932, py: 1324))
        XCTAssertEqual(DisplayShapePlan.expected(for: preset(1366, 1024)), mode(2732, 2048, px: 5464, py: 4096))
        XCTAssertEqual(DisplayShapePlan.expected(for: preset(1920, 1080, scale: 1)), mode(1920, 1080, px: 1920, py: 1080))
    }

    func testRightShapeIsKept() {
        for (w, h) in [(733, 331), (745, 341), (762, 365), (764, 414), (765, 382)] {
            let p = preset(UInt32(w), UInt32(h))
            let want = DisplayShapePlan.expected(for: p)
            XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: want, modes: [want], giveUp: true, mayRecreate: true), .keep)
        }
    }

    func testFirstTimeSizeThatFellBackTo1600x1200() {
        for (w, h) in [(686, 337), (745, 455), (816, 455), (851, 417), (776, 260)] {
            let p = preset(UInt32(w), UInt32(h))
            let want = DisplayShapePlan.expected(for: p)
            // No such mode offered yet: wait, then re-create on the last check.
            XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: macDefault, modes: [macDefault], giveUp: false, mayRecreate: true), .wait)
            XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: macDefault, modes: [macDefault], giveUp: true, mayRecreate: true), .recreate)
            // Offered: switch to it (its index in the list).
            XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: macDefault, modes: [macDefault, want], giveUp: false, mayRecreate: true), .switchTo(1))
        }
    }

    func testNeverRecreatesTwiceForOneSize() {
        let p = preset(816, 455)
        XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: macDefault, modes: [], giveUp: true, mayRecreate: false), .wait)
        XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: nil, modes: [], giveUp: true, mayRecreate: false), .wait)
    }

    func testLastCheckRecreatesEvenWhenTheModeIsOfferedButNeverTook() {
        let p = preset(816, 455)
        let want = DisplayShapePlan.expected(for: p)
        XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: macDefault, modes: [want], giveUp: true, mayRecreate: true), .recreate)
    }

    func testNoCurrentModeWaitsThenRecreates() {
        let p = preset(733, 331)
        XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: nil, modes: [], giveUp: false, mayRecreate: true), .wait)
        XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: nil, modes: [], giveUp: true, mayRecreate: true), .recreate)
    }

    func testRightPointSizeWithLowResBackingSwitchesOrStays() {
        let p = preset(733, 331)
        let want = DisplayShapePlan.expected(for: p)
        let lowRes = mode(1466, 662, px: 1466, py: 662)
        XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: lowRes, modes: [lowRes, want], giveUp: true, mayRecreate: true), .switchTo(1))
        // Nothing denser on offer: not worth tearing the display down for.
        XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: lowRes, modes: [lowRes], giveUp: true, mayRecreate: true), .keep)
    }

    func testSameShapeAtAnotherSizeIsNotTornDown() {
        // A 5120x1440 browser window that macOS runs smaller but with the same shape.
        let p = preset(5120, 1440)
        let smaller = mode(3840, 1080, px: 7680, py: 2160)
        XCTAssertEqual(DisplayShapePlan.decide(preset: p, current: smaller, modes: [smaller], giveUp: true, mayRecreate: true), .keep)
        // 1600x1200 for a 1467x663 window is a different shape.
        XCTAssertEqual(DisplayShapePlan.decide(preset: preset(733, 331), current: macDefault, modes: [macDefault], giveUp: true, mayRecreate: true), .recreate)
    }

    func testRecreateBudgetIsPerRequestedSizeAndNotClearedByAGoodReading() {
        var b = RecreateBudget()
        let a = preset(816, 455), other = preset(745, 341)
        XCTAssertTrue(b.mayRecreate(for: a))
        b.spend(for: a)
        // The re-created display is asked for the same size again, whatever it read in between.
        b.request(a)
        XCTAssertFalse(b.mayRecreate(for: a))
        // Another size gets its own, and coming back to the first one starts afresh.
        b.request(other)
        XCTAssertTrue(b.mayRecreate(for: other))
        XCTAssertTrue(b.mayRecreate(for: a))
    }

    func testRecreateDoesNotOverwriteTheLayoutOrTheNewerSize() {
        // restore() is idle at once, windows return 2 s later: no snapshot in between.
        XCTAssertFalse(RecreateFlow.shouldSnapshotLayout(restoreInFlight: true))
        XCTAssertTrue(RecreateFlow.shouldSnapshotLayout(restoreInFlight: false))
        // A reconnect that collapsed during the gap brought the newest size: don't re-apply the old one.
        XCTAssertTrue(RecreateFlow.shouldReapply(state: .idle))
        XCTAssertFalse(RecreateFlow.shouldReapply(state: .collapsing))
        XCTAssertFalse(RecreateFlow.shouldReapply(state: .collapsed))
    }
}
