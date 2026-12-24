import XCTest
import CryptoKit
import Security
@testable import Clamshell

/// Setting up phone approval (PROTOCOL.md "Approval from a phone"): what is
/// accepted, who may send PHONE_APPROVAL_SETUP, how the Keychain items are
/// kept, and that the status never carries a secret. The Keychain calls and
/// the store are fakes, except in one test that runs on CI only. The keys are
/// made up.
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
        // As a browser spells it in its Origin header, which the approve page is checked against.
        for typed in [address + ":443", address + ":443/", address + ":"] {
            XCTAssertEqual((try? PhoneApprovalSetup.change(appToken: "", userKey: "", baseURL: typed).get())?.baseURL,
                           address, typed)
        }

        func problem(_ token: String = "", _ user: String = "", _ base: String = "") -> PhoneApprovalSetup.Problem? {
            if case .failure(let p) = PhoneApprovalSetup.change(appToken: token, userKey: user, baseURL: base) { return p }
            return nil
        }
        XCTAssertEqual(problem("short"), .badAppToken)
        XCTAssertEqual(problem(appToken, "short"), .badUserKey)
        for bad in ["http://mac.example.com", "https://mac.example.com/approve", "https://mac.example.com?x=1",
                    "https://mac.example.com#x", "https://someone:pw@mac.example.com", "https://someone@mac.example.com",
                    "https://", "mac.example.com", "ftp://mac.example.com", "https://m\u{e4}c.example.com"] {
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

    /// A keychain in memory that counts the reads macOS may ask about.
    private final class FakeCalls: KeychainCalls {
        var items: [String: [String: Any]] = [:]
        var deleteStatus: OSStatus = errSecSuccess
        var addStatus: OSStatus = errSecSuccess
        var passwordReads = 0

        private func name(_ query: [String: Any]) -> String {
            XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String)
            return "\(query[kSecAttrService as String] ?? "")/\(query[kSecAttrAccount as String] ?? "")"
        }
        func copy(_ query: [String: Any]) -> Any? {
            guard let item = items[name(query)] else { return nil }
            if query[kSecReturnData as String] != nil {
                passwordReads += 1
                return item[kSecValueData as String]
            }
            return item.filter { $0.key != kSecValueData as String }
        }
        func add(_ item: [String: Any]) -> OSStatus {
            guard addStatus == errSecSuccess else { return addStatus }
            guard items[name(item)] == nil else { return errSecDuplicateItem }
            items[name(item)] = item
            return errSecSuccess
        }
        func delete(_ query: [String: Any]) -> OSStatus {
            guard deleteStatus == errSecSuccess else { return deleteStatus }
            return items.removeValue(forKey: name(query)) == nil ? errSecItemNotFound : errSecSuccess
        }
    }

    private let integrityKey = SymmetricKey(size: .bits256)
    private let account = "pushover-app-token"

    private func keychain(_ calls: KeychainCalls, key: SymmetricKey?) -> KeychainSecretStore {
        KeychainSecretStore(calls: calls, integrityKey: { _ in key })
    }

    /// An item made with `security add-generic-password`.
    private func made(outside secret: String) -> [String: Any] {
        KeychainSecretStore.item(service: "svc", account: account)
            .merging([kSecValueData as String: Data((secret + "\n").utf8)]) { $1 }
    }

    /// After an update another build reads the item, and macOS would ask about its password.
    func testASavedKeyIsReadWithoutThePasswordMacOSAsksAbout() {
        let calls = FakeCalls()
        XCTAssertTrue(keychain(calls, key: integrityKey).save(appToken, service: "svc", account: account))
        let updated = keychain(calls, key: integrityKey)
        XCTAssertTrue(updated.has(service: "svc", account: account))
        XCTAssertEqual(updated.secret(service: "svc", account: account), appToken)
        XCTAssertEqual(calls.passwordReads, 0)
        XCTAssertFalse(updated.has(service: "svc", account: "pushover-user-key"))
        XCTAssertNil(updated.secret(service: "svc", account: "pushover-user-key"))
    }

    /// Any program may read what is not the password.
    func testASavedKeyIsNowhereInTheItemInTheClear() throws {
        let calls = FakeCalls()
        XCTAssertTrue(keychain(calls, key: integrityKey).save(appToken, service: "svc", account: account))
        let item = try XCTUnwrap(calls.items["svc/\(account)"])
        for (name, value) in item {
            let bytes = value as? Data ?? Data("\(value)".utf8)
            XCTAssertNil(bytes.range(of: Data(appToken.utf8)), name)
        }
        XCTAssertEqual(item[kSecValueData as String] as? Data, Data())
    }

    func testASavedKeyOpensOnlyWithThisHostsKeyAndInItsOwnItem() {
        let calls = FakeCalls()
        XCTAssertTrue(keychain(calls, key: integrityKey).save(appToken, service: "svc", account: account))
        // The integrity key was reset, or cannot be read: not saved, rather than a push that fails.
        for key in [SymmetricKey(size: .bits256), nil] {
            XCTAssertFalse(keychain(calls, key: key).has(service: "svc", account: account))
            XCTAssertNil(keychain(calls, key: key).secret(service: "svc", account: account))
        }
        calls.items["svc/pushover-user-key"] = calls.items["svc/\(account)"]
        XCTAssertNil(keychain(calls, key: integrityKey).secret(service: "svc", account: "pushover-user-key"))
    }

    func testAnItemMadeOnTheCommandLineIsReadAndThenReplaced() {
        let calls = FakeCalls()
        calls.items["svc/\(account)"] = made(outside: appToken)
        let secrets = keychain(calls, key: integrityKey)
        XCTAssertTrue(secrets.has(service: "svc", account: account))
        XCTAssertEqual(calls.passwordReads, 0, "whether it is there is asked without reading it")
        XCTAssertEqual(secrets.secret(service: "svc", account: account), appToken)
        XCTAssertEqual(calls.passwordReads, 1)
        XCTAssertTrue(secrets.save(userKey, service: "svc", account: account))
        XCTAssertEqual(secrets.secret(service: "svc", account: account), userKey)
        XCTAssertEqual(calls.passwordReads, 1)
        XCTAssertEqual(calls.items.count, 1)
    }

    func testASaveThatFailsSaysSo() {
        let calls = FakeCalls()
        calls.items["svc/\(account)"] = made(outside: appToken)
        XCTAssertFalse(keychain(calls, key: nil).save(userKey, service: "svc", account: account))
        calls.deleteStatus = errSecInteractionNotAllowed
        XCTAssertFalse(keychain(calls, key: integrityKey).save(userKey, service: "svc", account: account))
        XCTAssertEqual(keychain(calls, key: integrityKey).secret(service: "svc", account: account), appToken,
                       "what was there stays")
        calls.deleteStatus = errSecSuccess
        calls.addStatus = errSecInteractionNotAllowed
        XCTAssertFalse(keychain(calls, key: integrityKey).save(userKey, service: "svc", account: account))
    }

    /// The real login keychain, on CI only. `security` is another program, as
    /// an updated Clamshell is to macOS: its item is replaced and what is saved
    /// can be read by it, with nobody there to answer a dialog.
    func testARealItemIsReplacedAndReadByAnotherProgramWithoutAsking() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CI"] == "true", "uses the login keychain; CI only")
        let service = "clamshell-tests-\(UUID().uuidString)"
        func security(_ command: String, _ more: [String] = []) throws -> (status: Int32, output: String) {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
            process.arguments = [command, "-s", service, "-a", account] + more
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) { if process.isRunning { process.terminate() } }
            let output = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: output, as: UTF8.self))
        }
        defer { _ = try? security("delete-generic-password") }
        XCTAssertEqual(try security("add-generic-password", ["-w", appToken]).status, 0)

        let secrets = keychain(SystemKeychainCalls(), key: integrityKey)
        XCTAssertTrue(secrets.has(service: service, account: account))
        for value in [userKey, appToken] { // over the other program's item, then over our own
            // Without the save, the read below would wait for an answer to a dialog.
            guard secrets.save(value, service: service, account: account) else { return XCTFail("not saved") }
            XCTAssertEqual(secrets.secret(service: service, account: account), value)
        }
        let seen = try security("find-generic-password")
        XCTAssertEqual(seen.status, 0)
        XCTAssertNotNil(seen.output.range(of: #""gena"<blob>=0x[0-9A-F]{80}"#, options: .regularExpression),
                        "another program can read the encrypted attribute")
        XCTAssertFalse(seen.output.contains(appToken))
        XCTAssertEqual(try security("delete-generic-password").status, 0)
        XCTAssertFalse(secrets.has(service: service, account: account))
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

    /// A key that is there does not say the new one was stored, so the answer to a setup does.
    func testTheAnswerToASetupSaysWhatBecameOfIt() {
        let secrets = FakeStore()
        secrets.items = ["clamshell-phone-approval/pushover-app-token": appToken,
                         "clamshell-phone-approval/pushover-user-key": userKey]
        for (result, text) in [(PhoneApprovalSetup.Outcome.saved, "saved"), (.notSaved, "notSaved"), (.refused, "refused")] {
            let status = PhoneApprovalSetup.status(result: result, defaults: defaults(), secrets: secrets)
            XCTAssertEqual(String(decoding: status, as: UTF8.self),
                           #"{"appTokenSaved":true,"baseURL":"","enabled":false,"result":"\#(text)","userKeySaved":true}"#)
        }
        for problem in [PhoneApprovalSetup.Problem.notServed, .notEncrypted, .notOffered, .notTrusted] {
            XCTAssertFalse(problem.isAnswered, "\(problem)")
        }
        for problem in [PhoneApprovalSetup.Problem.tooLarge, .malformed, .badAppToken, .badUserKey, .badAddress] {
            XCTAssertTrue(problem.isAnswered, "\(problem)")
        }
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
