import AppKit
import Foundation
import Network

// Attention view: browser automation hits a bot check, the extension POSTs to
// 127.0.0.1:5931, the owner gets a Pushover push and opens
// /client?view=attention on the phone, which streams only the challenge area
// (or the Brave window) and maps touch back. A person solves it. Nothing here
// solves or bypasses a check.

enum AttentionSource: String {
    case gcCsvHelper = "gc-csv-helper"
    case resellTrackerExtension = "resell-tracker-extension"
}

struct AttentionRequest: Equatable {
    let source: AttentionSource
    let host: String
    /// The challenge area in global screen points, when the extension gave a usable one.
    let rect: CGRect?

    /// A hostname only: no scheme, path, port or credentials can get through.
    static func validHost(_ s: String) -> Bool {
        guard (1...253).contains(s.utf8.count), let first = s.first, first != ".", first != "-" else { return false }
        return s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
    }

    static func parse(_ body: Data) -> AttentionRequest? {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let source = (obj["source"] as? String).flatMap(AttentionSource.init(rawValue:)),
              let host = (obj["host"] as? String)?.lowercased(), validHost(host) else { return nil }
        var rect: CGRect?
        if let r = obj["rect"] as? [String: Any],
           let x = (r["x"] as? NSNumber)?.doubleValue, let y = (r["y"] as? NSNumber)?.doubleValue,
           let w = (r["w"] as? NSNumber)?.doubleValue, let h = (r["h"] as? NSNumber)?.doubleValue,
           [x, y, w, h].allSatisfy({ $0.isFinite }), w > 0, h > 0 {
            rect = CGRect(x: x, y: y, width: w, height: h)
        }
        return AttentionRequest(source: source, host: host, rect: rect)
    }

    static func parseClear(_ body: Data) -> AttentionSource? {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return (obj["source"] as? String).flatMap(AttentionSource.init(rawValue:))
    }
}

/// One push per host per interval.
struct AttentionThrottle {
    static let interval: TimeInterval = 120
    private var last: [String: Date] = [:]

    mutating func allow(_ host: String, now: Date = Date()) -> Bool {
        last = last.filter { now.timeIntervalSince($0.value) < Self.interval }
        if last[host] != nil { return false }
        last[host] = now
        return true
    }
}

enum AttentionCrop {
    static let padding: CGFloat = 40

    /// The challenge area plus padding, clipped to the window, in window-local
    /// points. nil when it does not overlap the window (the caller then streams
    /// the whole window).
    static func local(rect: CGRect, window: CGRect, padding: CGFloat = AttentionCrop.padding) -> CGRect? {
        let clipped = rect.insetBy(dx: -padding, dy: -padding).intersection(window)
        guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1 else { return nil }
        return clipped.offsetBy(dx: -window.minX, dy: -window.minY)
    }

    /// A window-local crop back in global screen points, for the window where it is now.
    static func global(_ crop: CGRect, in window: CGRect) -> CGRect {
        crop.offsetBy(dx: window.minX, dy: window.minY)
    }

    /// Capture size: 2x the crop in points, rounded up to even numbers for the encoder.
    static func pixelSize(_ crop: CGRect, scale: CGFloat = 2) -> (width: Int, height: Int) {
        func even(_ v: CGFloat) -> Int { (max(Int((v * scale).rounded(.up)), 2) + 1) & ~1 }
        return (even(crop.width), even(crop.height))
    }
}

final class AttentionService {
    static let shared = AttentionService()
    static let port: UInt16 = 5931
    /// The local stream server for the recorded window. The web bridge for display
    /// C dials it while a check is pending, because the tunnel already routes /ws/c.
    static let streamPort: UInt16 = 5921
    static let lifetime: TimeInterval = 600

    /// The WebSocket subprotocol only the attention view asks for on /ws/c.
    static let subprotocol = "clamshell-attention"
    /// How long the phone waits for Brave's window to come back after the check was reported.
    static let windowWait: TimeInterval = 5

    private struct Pending {
        let id = UUID()
        let source: AttentionSource
        let host: String
        let rect: CGRect?
        var windowMissing = false
    }

    private let queue = DispatchQueue(label: "clamshell.attention")
    private var listener: NWListener?
    private var throttle = AttentionThrottle()
    private var pending: Pending?
    private var streamServer: StreamServer?

    func start() {
        queue.async { [self] in
            guard listener == nil else { return }
            do {
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                // Loopback only. The tunnel's cloudflared also connects from localhost,
                // so this port is simply never put behind it.
                params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: Self.port)!)
                let l = try NWListener(using: params)
                l.newConnectionHandler = { [weak self] conn in
                    conn.start(queue: self?.queue ?? .global())
                    self?.receive(conn, buffer: Data())
                }
                l.start(queue: queue)
                listener = l
                clog("attention: listening on 127.0.0.1:\(Self.port)")
            } catch {
                clog("attention: could not listen on 127.0.0.1:\(Self.port): \(error)")
            }
        }
    }

    func stop() {
        queue.async { [self] in
            listener?.cancel()
            listener = nil
            clearPending()
        }
    }

    // MARK: state

    func stateJSON() -> Data {
        let (isPending, host, streamable) = queue.sync { (pending != nil, pending?.host ?? "", pending.map { !$0.windowMissing } ?? false) }
        let obj: [String: Any] = ["pending": isPending, "host": host, "streamable": streamable]
        return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }

    private func clearPending() { // on queue
        pending = nil
        if let s = streamServer {
            streamServer = nil
            DispatchQueue.main.async { s.stop() }
        }
    }

    /// Called when the phone connects. The window is looked up now and not when the check was
    /// reported: the run's window may still be minimized then, so for up to `windowWait` seconds
    /// it is looked up again. `done` gets the local stream port, or nil.
    func prepareStream(_ done: @escaping (UInt16?) -> Void) {
        queue.async { [self] in
            guard let p = pending else { done(nil); return }
            if streamServer != nil { done(Self.streamPort); return }
            attempt(p.id, deadline: Date().addingTimeInterval(Self.windowWait), done)
        }
    }

    private func attempt(_ id: UUID, deadline: Date, _ done: @escaping (UInt16?) -> Void) { // on queue
        guard let p = pending, p.id == id else { done(nil); return }
        if streamServer != nil { done(Self.streamPort); return }
        guard let window = Self.frontBraveWindow() else {
            if Date() < deadline {
                queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.attempt(id, deadline: deadline, done) }
            } else {
                pending?.windowMissing = true
                clog("attention: no Brave window found for \(p.host)")
                done(nil)
            }
            return
        }
        let crop = p.rect.flatMap { AttentionCrop.local(rect: $0, window: window.frame) }
        let server = StreamServer(source: .window(window.id), port: Self.streamPort, isPrimary: false,
                                  loopbackOnly: true, windowCrop: crop)
        streamServer = server
        DispatchQueue.main.async {
            do {
                try server.start()
                // Clicks land on whatever is on top, so Brave must be.
                NSRunningApplication.runningApplications(withBundleIdentifier: "com.brave.Browser").first?.activate()
            } catch { clog("attention: stream failed to start: \(error)") }
            self.queue.async { done(Self.streamPort) }
        }
    }

    private func record(_ req: AttentionRequest) { // on queue
        clearPending()
        let p = Pending(source: req.source, host: req.host, rect: req.rect)
        pending = p
        queue.asyncAfter(deadline: .now() + Self.lifetime) { [weak self] in
            if self?.pending?.id == p.id { self?.clearPending() }
        }
        guard throttle.allow(req.host) else { return }
        guard let config = PhoneApprovalConfig.load() else {
            clog("attention: push not sent, phone approval is not set up")
            return
        }
        URLSessionPushoverTransport().post(form: PushoverMessage.attentionForm(config: config, host: req.host)) { ok in
            clog("attention: push for \(req.host) \(ok ? "sent" : "failed")")
        }
    }

    /// The frontmost Brave Browser window: the window list is front to back.
    static func frontBraveWindow() -> (id: UInt32, frame: CGRect)? {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list {
            guard w[kCGWindowOwnerName as String] as? String == "Brave Browser",
                  w[kCGWindowLayer as String] as? Int == 0,
                  let dict = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let frame = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  frame.width >= 100, frame.height >= 100,
                  let number = w[kCGWindowNumber as String] as? Int else { continue }
            return (UInt32(number), frame)
        }
        return nil
    }

    // MARK: HTTP

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, error in
            guard let self, error == nil, let data else { conn.cancel(); return }
            var buf = buffer
            buf.append(data)
            guard let end = buf.range(of: Data("\r\n\r\n".utf8)) else {
                if buf.count < 16384 { self.receive(conn, buffer: buf) } else { conn.cancel() }
                return
            }
            let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
            let length = WebServer.headerFields(in: head).first { $0.name.lowercased() == "content-length" }
                .flatMap { Int($0.value) } ?? 0
            if let bad = Self.status(forContentLength: length) { self.reply(conn, bad); return }
            let body = buf[end.upperBound...]
            if body.count < length { self.receive(conn, buffer: buf); return }
            self.reply(conn, self.handle(head: head, body: Data(body.prefix(length))))
        }
    }

    /// nil when a body of this length is acceptable.
    static func status(forContentLength n: Int) -> String? {
        (0...4096).contains(n) ? nil : (n < 0 ? "400 Bad Request" : "413 Payload Too Large")
    }

    /// The status line for a request. Pure of the socket so a test can call it.
    func handle(head: String, body: Data) -> String {
        let line = head.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0] == "POST" else { return "405 Method Not Allowed" }
        // Only the extension's own requests to this exact address: a web page that rebinds a
        // hostname to 127.0.0.1 would send another Host or no chrome-extension Origin.
        let fields = WebServer.headerFields(in: head)
        let hostHeader = fields.first { $0.name.lowercased() == "host" }?.value
        let origin = fields.first { $0.name.lowercased() == "origin" }?.value ?? ""
        guard hostHeader == "127.0.0.1:\(Self.port)", origin.hasPrefix("chrome-extension://") else { return "403 Forbidden" }
        // A web page can send a cross-site POST only as a "simple" request; requiring JSON
        // makes the browser ask first, and nothing here answers that.
        let type = WebServer.headerFields(in: head).first { $0.name.lowercased() == "content-type" }?.value.lowercased() ?? ""
        guard type.hasPrefix("application/json") else { return "415 Unsupported Media Type" }
        switch parts[1] {
        case "/attention":
            guard let req = AttentionRequest.parse(body) else { return "400 Bad Request" }
            record(req)
            return "202 Accepted"
        case "/attention/clear":
            guard let source = AttentionRequest.parseClear(body) else { return "400 Bad Request" }
            if pending?.source == source { clearPending() }
            return "204 No Content"
        default:
            return "404 Not Found"
        }
    }

    private func reply(_ conn: NWConnection, _ status: String) {
        let head = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in conn.cancel() })
    }
}
