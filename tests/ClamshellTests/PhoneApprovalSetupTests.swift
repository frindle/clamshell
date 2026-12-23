import XCTest
import CryptoKit
import Security
@testable import Clamshell

/// Setting up phone approval (PROTOCOL.md "Approval from a phone"): what is
/// accepted, who may send PHONE_APPROVAL_SETUP, the Keychain update-or-add,
/// and that the status never carries a secret. No real keychain: the
/// Keychain calls and the store are fakes. The keys are made up.
final class PhoneApprovalSetupTests: XCTestCase {
    private typealias Change = PhoneApprovalSetup.Change
    private let appToken = "FakeAppToken" + String(repeating: "0", count: 18)
    private let userKey = "FakeUserKey" + String(repeating: "1", count: 19)
    private let address = "https://mac.example.com"

    private var dir: URL!
    private var store: DeviceTrustStore!
    private var suites: [String] = []

    override func setUp() {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clamshell-tests-\(UUID().uuidString)", isDirectory: true)
        store = DeviceTrustStore(directory: dir, watch: false)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        for name in suites { UserDefaults.standard.removePersistentDomain(forName: name) }
    }

    private func defaults(_ values: [String: Any] = [:]) -> UserDefaults {
        let name = "clamshell-tests-\(UUID().uuidString)"
        suites.append(name)
        let d = UserDefaults(suiteName: name)!
        for (k, v) in values { d.set(v, forKey: k) }
        return d
    }

    private func json(_ s: String) -> Data { Data(s.utf8) }

    private func newDevice() -> String {
        let key = P256.Signing.PrivateKey().publicKey.x963Representation
        _ = store.ask(publicKey: key, name: "Pad", address: "test", hasOpenConnection: { _ in false })
        return DeviceIdentity.id(ofPublicKey: key)
    }

    private func valid() -> Data {
        json(#"{"v":1,"appToken":"\#(appToken)","userKey":"\#(userKey)","baseURL":"\#(address)"}"#)
    }

    private func accept(_ payload: Data, serving: Bool = true, phase: StreamLink.Phase = .accepted,
                        capabilities: StreamCapabilities? = [.phoneApprovalSetup],
                        trusted: @escaping () -> Bool = { true }) -> Result<Change, PhoneApprovalSetup.Problem> {
        PhoneApprovalSetup.accept(payload, serving: serving, phase: phase, capabilities: capabilities, trusted: trusted)
    }

    // MARK: wire

    func testWireValuesArePinned() {
        XCTAssertEqual(StreamMessageType.phoneApprovalSetup.rawValue, 0x5D)
        XCTAssertEqual(StreamMessageType.phoneApprovalStatus.rawValue, 0x5E)
        XCTAssertEqual(StreamCapabilities.phoneApprovalSetup.rawValue, 1 << 10)
        XCTAssertEqual(PhoneApprovalSetup.maxPayloadBytes, 1024)
    }

    // MARK: what is accepted

    func testKeysAreThirtyLettersAndDigits() {
        XCTAssertEqual(appToken.count, 30)
        XCTAssertTrue(PhoneApprovalSetup.isWellFormedKey(appToken))
        XCTAssertTrue(PhoneApprovalSetup.isWellFormedKey(String(repeating: "7", count: 30)))
        XCTAssertFalse(PhoneApprovalSetup.isWellFormedKey(String(appToken.dropLast())))
        XCTAssertFalse(PhoneApprovalSetup.isWellFormedKey(appToken + "0"))
        XCTAssertFalse(PhoneApprovalSetup.isWellFormedKey(String(appToken.dropLast()) + "-"))
        XCTAssertFalse(PhoneApprovalSetup.isWellFormedKey(String(appToken.dropLast()) + " "))
        XCTAssertFalse(PhoneApprovalSetup.isWellFormedKey(String(appToken.dropLast()) + "é"))
        XCTAssertFalse(PhoneApprovalSetup.isWellFormedKey(String(appToken.dropLast()) + "٣"))
        XCTAssertFalse(PhoneApprovalSetup.isWellFormedKey(""))
    }

    func testChangeChecksWhatWasTyped() {
        let full = try? PhoneApprovalSetup.change(appToken: " \(appToken)\n", userKey: userKey,
                                                  baseURL: address + "/", enable: true).get()
        XCTAssertEqual(full, Change(appToken: appToken, userKey: userKey, baseURL: address, enable: true))
        // Empty keeps what is stored.
        XCTAssertEqual(try? PhoneApprovalSetup.change(appToken: "", userKey: "  ", baseURL: "").get(), Change())
        XCTAssertEqual((try? PhoneApprovalSetup.change(appToken: "", userKey: "", baseURL: address + ":8443").get())?.baseURL,
                       address + ":8443")

        func problem(_ token: String = "", _ user: String = "", _ base: String = "") -> PhoneApprovalSetup.Problem? {
            if case .failure(let p) = PhoneApprovalSetup.change(appToken: token, userKey: user, baseURL: base) { return p }
            return nil
        }
        XCTAssertEqual(problem("short"), .badAppToken)
        XCTAssertEqual(problem(appToken, "short"), .badUserKey)
        for bad in ["http://mac.example.com", "https://mac.example.com/approve", "https://mac.example.com?x=1",
                    "https://mac.example.com#x", "https://someone:pw@mac.example.com", "https://someone@mac.example.com",
                    "https://", "mac.example.com", "ftp://mac.example.com"] {
            XCTAssertEqual(problem(appToken, userKey, bad), .badAddress, bad)
        }
    }

    func testDecodeTakesOnlyTheDocumentedShape() {
        XCTAssertEqual(try? PhoneApprovalSetup.decode(valid()).get(),
                       Change(appToken: appToken, userKey: userKey, baseURL: address))
        XCTAssertEqual(try? PhoneApprovalSetup.decode(json(#"{"v":1,"enable":true}"#)).get(), Change(enable: true))
        XCTAssertEqual(try? PhoneApprovalSetup.decode(json(#"{"v":1}"#)).get(), Change())

        func problem(_ payload: Data) -> PhoneApprovalSetup.Problem? {
            if case .failure(let p) = PhoneApprovalSetup.decode(payload) { return p }
            return nil
        }
        for bad in ["not json", "[1]", "{}", #"{"v":2}"#, #"{"v":"1"}"#, #"{"v":1,"appToken":5}"#,
                    #"{"v":1,"userKey":null}"#, #"{"v":1,"baseURL":["x"]}"#, #"{"v":1,"enable":"yes"}"#] {
            XCTAssertEqual(problem(json(bad)), .malformed, bad)
        }
        XCTAssertEqual(problem(Data(count: PhoneApprovalSetup.maxPayloadBytes + 1)), .tooLarge)
        let padded = #"{"v":1,"pad":""# + String(repeating: " ", count: PhoneApprovalSetup.maxPayloadBytes) + #""}"#
        XCTAssertEqual(problem(json(padded)), .tooLarge)
        XCTAssertEqual(problem(json(#"{"v":1,"appToken":"short"}"#)), .badAppToken)
        XCTAssertEqual(problem(json(#"{"v":1,"userKey":"\#(userKey)-"}"#)), .badUserKey)
        XCTAssertEqual(problem(json(#"{"v":1,"baseURL":"http://mac.example.com"}"#)), .badAddress)
        XCTAssertEqual(problem(json(#"{"v":1,"baseURL":"https://mac.example.com/x"}"#)), .badAddress)
    }

    // MARK: who may send it

    func testOnlyAnEncryptedSessionOfATrustedDeviceOnTheMacListener() {
        let waiting = newDevice()
        let approved = newDevice()
        XCTAssertNotNil(store.decide(id: approved, .approve, by: "host", onlyIfWaiting: true))
        let denied = newDevice()
        XCTAssertNotNil(store.decide(id: denied, .deny, by: "host", onlyIfWaiting: true))
        let trustedNow: (String) -> () -> Bool = { id in { self.store.isTrustedNow(id) } }

        XCTAssertNoThrow(try accept(valid(), trusted: trustedNow(approved)).get())
        XCTAssertEqual(accept(valid(), trusted: trustedNow(waiting)), .failure(.notTrusted))
        XCTAssertEqual(accept(valid(), trusted: trustedNow(denied)), .failure(.notTrusted))
        XCTAssertEqual(accept(valid(), trusted: trustedNow("not-on-the-list")), .failure(.notTrusted))
        // The login-window agent, a window listener or another display.
        XCTAssertEqual(accept(valid(), serving: false), .failure(.notServed))
        // Approval off (in the clear) or not let in yet: the device list is not even asked.
        for phase in [StreamLink.Phase.open, .pending, .awaitingResponse, .closed] {
            XCTAssertEqual(accept(valid(), phase: phase, trusted: { XCTFail("asked"); return true }),
                           .failure(.notEncrypted))
        }
        XCTAssertEqual(accept(valid(), capabilities: nil), .failure(.notOffered))
        XCTAssertEqual(accept(valid(), capabilities: [.deviceApproval, .restart]), .failure(.notOffered))
        // Refused before the payload is looked at.
        XCTAssertEqual(accept(json("not json"), trusted: trustedNow(waiting)), .failure(.notTrusted))
        // Allowed, then the payload decides.
        XCTAssertEqual(accept(json("not json"), trusted: trustedNow(approved)), .failure(.malformed))
        XCTAssertEqual(accept(Data(count: 2000), trusted: trustedNow(approved)), .failure(.tooLarge))
        XCTAssertEqual(accept(json(#"{"v":1,"userKey":"bad"}"#), trusted: trustedNow(approved)), .failure(.badUserKey))
        XCTAssertEqual(accept(json(#"{"v":1,"baseURL":"https://mac.example.com/x"}"#), trusted: trustedNow(approved)),
                       .failure(.badAddress))
    }

    /// Revoked by another process a moment ago: the list on disk decides, not
    /// this process's copy of it.
    func testADeviceRevokedElsewhereIsRefused() {
        let id = newDevice()
        XCTAssertNotNil(store.decide(id: id, .approve, by: "host", onlyIfWaiting: true))
        XCTAssertTrue(store.isTrustedNow(id))
        let other = DeviceTrustStore(directory: dir, watch: false)
        XCTAssertNotNil(other.revoke(id: id, by: "cli"))
        XCTAssertTrue(store.isTrusted(id), "this copy has not heard of it")
        XCTAssertFalse(store.isTrustedNow(id))
        XCTAssertEqual(accept(valid(), trusted: { self.store.isTrustedNow(id) }), .failure(.notTrusted))
    }

    // MARK: Keychain

    private final class FakeCalls: KeychainCalls {
        var updateStatus: OSStatus = errSecSuccess
        var addStatus: OSStatus = errSecSuccess
        var updates: [(query: [String: Any], changes: [String: Any])] = []
        var adds: [[String: Any]] = []
        func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus {
            updates.append((query: query, changes: changes)); return updateStatus
        }
        func add(_ item: [String: Any]) -> OSStatus { adds.append(item); return addStatus }
    }

    /// The item the reader looks up: generic password, service, account.
    private func assertIsTheItem(_ query: [String: Any], service: String, account: String,
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String, file: file, line: line)
        XCTAssertEqual(query[kSecAttrService as String] as? String, service, file: file, line: line)
        XCTAssertEqual(query[kSecAttrAccount as String] as? String, account, file: file, line: line)
        let reader = KeychainSecretReader.item(service: service, account: account)
        XCTAssertEqual(Set(query.keys.filter { $0 != kSecValueData as String }), Set(reader.keys), file: file, line: line)
    }

    func testSaveUpdatesTheItemTheReaderReads() {
        let calls = FakeCalls()
        XCTAssertTrue(KeychainSecretStore(calls: calls).save(appToken, service: "svc", account: "pushover-app-token"))
        XCTAssertEqual(calls.updates.count, 1)
        XCTAssertTrue(calls.adds.isEmpty)
        assertIsTheItem(calls.updates[0].query, service: "svc", account: "pushover-app-token")
        XCTAssertNil(calls.updates[0].query[kSecValueData as String], "the lookup carries no secret")
        XCTAssertEqual(calls.updates[0].changes as NSDictionary, [kSecValueData as String: Data(appToken.utf8)] as NSDictionary)
    }

    func testSaveAddsTheItemWhenThereIsNone() {
        let calls = FakeCalls()
        calls.updateStatus = errSecItemNotFound
        XCTAssertTrue(KeychainSecretStore(calls: calls).save(userKey, service: "svc", account: "pushover-user-key"))
        XCTAssertEqual(calls.adds.count, 1)
        assertIsTheItem(calls.adds[0], service: "svc", account: "pushover-user-key")
        XCTAssertEqual(calls.adds[0][kSecValueData as String] as? Data, Data(userKey.utf8))

        calls.addStatus = errSecDuplicateItem
        XCTAssertFalse(KeychainSecretStore(calls: calls).save(userKey, service: "svc", account: "pushover-user-key"))
    }

    func testSaveFailsWithoutAddingWhenTheUpdateIsRefused() {
        let calls = FakeCalls()
        calls.updateStatus = errSecAuthFailed
        XCTAssertFalse(KeychainSecretStore(calls: calls).save(appToken, service: "svc", account: "pushover-app-token"))
        XCTAssertTrue(calls.adds.isEmpty)
    }

    // MARK: applying a change

    private final class FakeStore: SecretStore {
        var items: [String: String] = [:]
        var saveWorks = true
        var saves: [String] = []
        var reads = 0
        func secret(service: String, account: String) -> String? { reads += 1; return items["\(service)/\(account)"] }
        func has(service: String, account: String) -> Bool { items["\(service)/\(account)"] != nil }
        func save(_ value: String, service: String, account: String) -> Bool {
            saves.append("\(service)/\(account)")
            guard saveWorks else { return false }
            items["\(service)/\(account)"] = value
            return true
        }
    }

    /// Every value in the preferences domain, as text.
    private func everything(in d: UserDefaults) -> String {
        d.dictionaryRepresentation().values.map { String(describing: $0) }.joined(separator: "\n")
    }

    func testApplyPutsTheSecretsInTheStoreOnly() {
        let d = defaults(), secrets = FakeStore()
        let change = Change(appToken: appToken, userKey: userKey, baseURL: address, enable: true)
        XCTAssertTrue(PhoneApprovalSetup.apply(change, defaults: d, secrets: secrets))
        XCTAssertEqual(secrets.items, ["clamshell-phone-approval/pushover-app-token": appToken,
                                       "clamshell-phone-approval/pushover-user-key": userKey])
        XCTAssertEqual(d.string(forKey: PhoneApprovalConfig.baseURLKey), address)
        XCTAssertTrue(PhoneApprovalConfig.isEnabled(d))
        let prefs = everything(in: d)
        XCTAssertFalse(prefs.contains(appToken))
        XCTAssertFalse(prefs.contains(userKey))
        // What the push reads back is what was saved.
        let config = PhoneApprovalConfig.load(defaults: d, secrets: secrets)
        XCTAssertEqual(config?.appToken, appToken)
        XCTAssertEqual(config?.userKey, userKey)
        XCTAssertEqual(config?.baseURL, address)
    }

    func testApplyKeepsWhatIsNotGivenAndUsesTheConfiguredService() {
        let d = defaults([PhoneApprovalConfig.serviceKey: "svc", PhoneApprovalConfig.baseURLKey: address])
        let secrets = FakeStore()
        secrets.items = ["svc/pushover-app-token": appToken]
        XCTAssertTrue(PhoneApprovalSetup.apply(Change(userKey: userKey), defaults: d, secrets: secrets))
        XCTAssertEqual(secrets.saves, ["svc/pushover-user-key"])
        XCTAssertEqual(secrets.items["svc/pushover-app-token"], appToken)
        XCTAssertEqual(d.string(forKey: PhoneApprovalConfig.baseURLKey), address)
        XCTAssertFalse(PhoneApprovalConfig.isEnabled(d), "only `enable` turns it on")
    }

    func testApplyStopsAtTheFirstSecretNotSaved() {
        let d = defaults(), secrets = FakeStore()
        secrets.saveWorks = false
        let change = Change(appToken: appToken, userKey: userKey, baseURL: address, enable: true)
        XCTAssertFalse(PhoneApprovalSetup.apply(change, defaults: d, secrets: secrets))
        XCTAssertEqual(secrets.saves, ["clamshell-phone-approval/pushover-app-token"])
        XCTAssertNil(d.string(forKey: PhoneApprovalConfig.baseURLKey))
        XCTAssertFalse(PhoneApprovalConfig.isEnabled(d))
    }

    // MARK: what is said back

    func testStatusSaysWhatIsSetAndNeverASecret() throws {
        let d = defaults([PhoneApprovalConfig.enabledKey: true, PhoneApprovalConfig.baseURLKey: address + "/"])
        let secrets = FakeStore()
        secrets.items = ["clamshell-phone-approval/pushover-app-token": appToken]
        let status = PhoneApprovalSetup.status(defaults: d, secrets: secrets)
        XCTAssertEqual(String(decoding: status, as: UTF8.self),
                       #"{"appTokenSaved":true,"baseURL":"https://mac.example.com","enabled":true,"userKeySaved":false}"#)
        XCTAssertEqual(secrets.reads, 0, "whether a key is saved is asked without reading it")

        secrets.items["clamshell-phone-approval/pushover-user-key"] = userKey
        let both = PhoneApprovalSetup.status(defaults: d, secrets: secrets)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: both) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["enabled", "appTokenSaved", "userKeySaved", "baseURL"])
        XCTAssertEqual(object["userKeySaved"] as? Bool, true)
        let text = String(decoding: both, as: UTF8.self)
        XCTAssertFalse(text.contains(appToken))
        XCTAssertFalse(text.contains(userKey))
        XCTAssertFalse(text.contains("FakeApp"))
        XCTAssertFalse(text.contains("FakeUser"))

        // Nothing set, or an address that would not be used.
        let none = PhoneApprovalSetup.status(defaults: defaults([PhoneApprovalConfig.baseURLKey: "http://mac.example.com"]),
                                             secrets: FakeStore())
        XCTAssertEqual(String(decoding: none, as: UTF8.self),
                       #"{"appTokenSaved":false,"baseURL":"","enabled":false,"userKeySaved":false}"#)
    }

    func testNothingPrintsTheKeys() {
        let change = Change(appToken: appToken, userKey: userKey, baseURL: address, enable: true)
        let result: Result<Change, PhoneApprovalSetup.Problem> = .success(change)
        for text in [change.description, change.debugDescription, "\(change)", String(describing: change),
                     String(reflecting: change), "\(result)", String(reflecting: result)] {
            XCTAssertFalse(text.contains("FakeApp"))
            XCTAssertFalse(text.contains("FakeUser"))
        }
        XCTAssertEqual(change.description, "application token, user key, web address saved, switched on")
        XCTAssertEqual(Change().description, "nothing saved")
    }
}
