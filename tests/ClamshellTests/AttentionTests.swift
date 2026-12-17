import XCTest
@testable import Clamshell

final class AttentionTests: XCTestCase {
    private func body(_ json: String) -> Data { Data(json.utf8) }

    func testParsesASourceHostAndRect() {
        let r = AttentionRequest.parse(body(#"{"source":"gc-csv-helper","host":"Example.COM","rect":{"x":10,"y":20.5,"w":300,"h":80}}"#))
        XCTAssertEqual(r, AttentionRequest(source: .gcCsvHelper, host: "example.com", rect: CGRect(x: 10, y: 20.5, width: 300, height: 80)))
        let none = AttentionRequest.parse(body(#"{"source":"resell-tracker-extension","host":"a.b-c.net"}"#))
        XCTAssertEqual(none?.source, .resellTrackerExtension)
        XCTAssertNil(none?.rect)
    }

    func testRejectsBadRequestsAndAnythingThatIsNotAHostname() {
        XCTAssertNil(AttentionRequest.parse(body("nope")))
        XCTAssertNil(AttentionRequest.parse(body(#"{"source":"other","host":"a.com"}"#)))
        for host in ["https://a.com/x?y=1", "a.com/path", "a.com:8080", "user@a.com", "", ".a.com", "a com"] {
            XCTAssertNil(AttentionRequest.parse(body(#"{"source":"gc-csv-helper","host":"\#(host)"}"#)), host)
        }
    }

    func testAnUnusableRectIsDroppedNotRejected() {
        let r = AttentionRequest.parse(body(#"{"source":"gc-csv-helper","host":"a.com","rect":{"x":1,"y":2,"w":0,"h":5}}"#))
        XCTAssertNotNil(r)
        XCTAssertNil(r?.rect)
    }

    func testClearNeedsAKnownSource() {
        XCTAssertEqual(AttentionRequest.parseClear(body(#"{"source":"gc-csv-helper"}"#)), .gcCsvHelper)
        XCTAssertNil(AttentionRequest.parseClear(body(#"{"source":"x"}"#)))
    }

    func testOnePushPerHostPerTwoMinutes() {
        var t = AttentionThrottle()
        let t0 = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(t.allow("a.com", now: t0))
        XCTAssertFalse(t.allow("a.com", now: t0.addingTimeInterval(119)))
        XCTAssertTrue(t.allow("b.com", now: t0.addingTimeInterval(5)))
        XCTAssertTrue(t.allow("a.com", now: t0.addingTimeInterval(121)))
    }

    func testCropIsPaddedClippedAndWindowLocal() {
        let window = CGRect(x: 100, y: 50, width: 800, height: 600)
        // Inside: 40 points of padding all round, then moved to window-local coordinates.
        XCTAssertEqual(AttentionCrop.local(rect: CGRect(x: 300, y: 200, width: 200, height: 100), window: window),
                       CGRect(x: 160, y: 110, width: 280, height: 180))
        // Near the window's top-left corner the padding is clipped to the window.
        XCTAssertEqual(AttentionCrop.local(rect: CGRect(x: 110, y: 60, width: 50, height: 50), window: window),
                       CGRect(x: 0, y: 0, width: 100, height: 100))
        // Not on the window at all.
        XCTAssertNil(AttentionCrop.local(rect: CGRect(x: 2000, y: 2000, width: 50, height: 50), window: window))
    }

    func testTouchMapsBackToGlobalPointsEvenAfterTheWindowMoves() {
        let crop = CGRect(x: 160, y: 110, width: 280, height: 180)
        XCTAssertEqual(AttentionCrop.global(crop, in: CGRect(x: 100, y: 50, width: 800, height: 600)),
                       CGRect(x: 260, y: 160, width: 280, height: 180))
        XCTAssertEqual(AttentionCrop.global(crop, in: CGRect(x: 0, y: 0, width: 800, height: 600)).origin,
                       CGPoint(x: 160, y: 110))
    }

    func testCaptureSizeIsEvenAndTwiceThePoints() {
        let s = AttentionCrop.pixelSize(CGRect(x: 0, y: 0, width: 280.5, height: 180))
        XCTAssertEqual(s.width, 562)
        XCTAssertEqual(s.height, 360)
    }

    func testPushCarriesOnlyTheHostAndTheAttentionLink() {
        let c = PhoneApprovalConfig(baseURL: "https://clam.example.com", appToken: "t", userKey: "u")
        let f = PushoverMessage.attentionForm(config: c, host: "a.com")
        XCTAssertEqual(f["title"], "Bot check: a.com")
        XCTAssertEqual(f["url"], "https://clam.example.com/client?view=attention")
        XCTAssertEqual(f["priority"], "1")
        XCTAssertEqual(f["ttl"], "600")
    }

    private let good = "Host: 127.0.0.1:5931\r\nOrigin: chrome-extension://abc"

    func testRequestsMustBePostedAsJSON() {
        let s = AttentionService()
        let ok = #"{"source":"gc-csv-helper","host":"a.com"}"#
        XCTAssertEqual(s.handle(head: "POST /attention/clear HTTP/1.1\r\n\(good)\r\nContent-Type: application/json", body: Data(#"{"source":"gc-csv-helper"}"#.utf8)), "204 No Content")
        XCTAssertEqual(s.handle(head: "POST /attention HTTP/1.1\r\n\(good)\r\nContent-Type: text/plain", body: Data(ok.utf8)), "415 Unsupported Media Type")
        XCTAssertEqual(s.handle(head: "GET /attention HTTP/1.1", body: Data()), "405 Method Not Allowed")
        XCTAssertEqual(s.handle(head: "POST /attention HTTP/1.1\r\n\(good)\r\nContent-Type: application/json", body: Data("x".utf8)), "400 Bad Request")
    }

    func testRebindingAndWebPagesAreRefused() {
        let s = AttentionService()
        let json = "Content-Type: application/json"
        let body = Data(#"{"source":"gc-csv-helper"}"#.utf8)
        XCTAssertEqual(s.handle(head: "POST /attention/clear HTTP/1.1\r\nHost: evil.com:5931\r\nOrigin: chrome-extension://abc\r\n\(json)", body: body), "403 Forbidden")
        XCTAssertEqual(s.handle(head: "POST /attention/clear HTTP/1.1\r\nHost: 127.0.0.1:5931\r\nOrigin: https://evil.com\r\n\(json)", body: body), "403 Forbidden")
        XCTAssertEqual(s.handle(head: "POST /attention/clear HTTP/1.1\r\nHost: 127.0.0.1:5931\r\n\(json)", body: body), "403 Forbidden")
    }

    func testContentLengthIsBounded() {
        XCTAssertEqual(AttentionService.status(forContentLength: -1), "400 Bad Request")
        XCTAssertEqual(AttentionService.status(forContentLength: 5000), "413 Payload Too Large")
        XCTAssertNil(AttentionService.status(forContentLength: 0))
        XCTAssertNil(AttentionService.status(forContentLength: 4096))
    }
}
