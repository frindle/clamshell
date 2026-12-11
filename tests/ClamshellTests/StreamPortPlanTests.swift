import XCTest
@testable import Clamshell

final class StreamPortPlanTests: XCTestCase {
    func testNoClientsKeepsTheOldOrder() {
        let p = StreamFleet.portPlan(ids: [1, 29], watching: [:])
        XCTAssertEqual(p.order, [1, 29])
        XCTAssertEqual(p.kept, [])
    }

    // The login case: the primary port's client watches virtual display 29
    // when the physical display 1 wakes (ids [1, 29]), then 1 is mirrored
    // away (ids [29]). The client's server survives both.
    func testCollapseFlapKeepsThePrimaryClient() {
        let woke = StreamFleet.portPlan(ids: [1, 29], watching: [0: 29])
        XCTAssertEqual(woke.order, [29, 1])
        XCTAssertEqual(woke.kept, [0])
        let mirrored = StreamFleet.portPlan(ids: [29], watching: [0: 29])
        XCTAssertEqual(mirrored.order, [29])
        XCTAssertEqual(mirrored.kept, [0])
    }

    func testAGoneDisplayIsNotKept() {
        let p = StreamFleet.portPlan(ids: [1], watching: [0: 29])
        XCTAssertEqual(p.order, [1])
        XCTAssertEqual(p.kept, [])
    }

    func testAPortThatNoLongerExistsIsNotKept() {
        let p = StreamFleet.portPlan(ids: [29], watching: [1: 29])
        XCTAssertEqual(p.order, [29])
        XCTAssertEqual(p.kept, [])
    }

    func testTwoClientsOnOneDisplayKeepOnlyTheFirst() {
        let p = StreamFleet.portPlan(ids: [1, 2], watching: [0: 2, 1: 2])
        XCTAssertEqual(p.order, [2, 1])
        XCTAssertEqual(p.kept, [0])
    }

    func testTwoClientsSwappedKeepBoth() {
        let p = StreamFleet.portPlan(ids: [1, 2], watching: [0: 2, 1: 1])
        XCTAssertEqual(p.order, [2, 1])
        XCTAssertEqual(p.kept, [0, 1])
    }
}
