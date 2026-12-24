import CryptoKit
import Foundation
import Security

// Setting up phone approval (PROTOCOL.md "Approval from a phone"): the Pushover
// application token and user key, the web address and the switch. Used by the
// menu bar window and by PHONE_APPROVAL_SETUP from a client. No AppKit in here,
// so it can be tested.
//
// The two secrets go to the Keychain and nowhere else: not the preferences, the
// log, the diagnostics or an error message. Nothing here prints them.

protocol SecretStore: SecretReader {
    func save(_ value: String, service: String, account: String) -> Bool
}

/// The Keychain calls made here, so most tests never touch a real keychain.
protocol KeychainCalls {
    /// What was found, or nil.
    func copy(_ query: [String: Any]) -> Any?
    func add(_ item: [String: Any]) -> OSStatus
    func delete(_ query: [String: Any]) -> OSStatus
}

struct SystemKeychainCalls: KeychainCalls {
    func copy(_ query: [String: Any]) -> Any? {
        var out: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess ? out : nil
    }
    func add(_ item: [String: Any]) -> OSStatus { SecItemAdd(item as CFDictionary, nil) }
    /// SecItemDelete refuses an item that a program of another name made, such
    /// as `security`. The older call has no such check.
    func delete(_ query: [String: Any]) -> OSStatus {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecInvalidOwnerEdit,
              let item = copy(query.merging([kSecReturnRef as String: true]) { $1 }) else { return status }
        return SecKeychainItemDelete(item as! SecKeychainItem)
    }
}

/// The two Keychain items. macOS lets only the build that made an item read
/// its password without asking, and every update is another build. So a secret
/// saved here is not in the password: it is in the item's generic attribute,
/// which any build may read, encrypted under the integrity key, which updates
/// already carry over (`TrustBridge`). An item made with
/// `security add-generic-password` has it in the password; that read may ask.
struct KeychainSecretStore: SecretStore {
    var calls: KeychainCalls = SystemKeychainCalls()
    /// The integrity key; `true` when it is for a save, which may make a missing one.
    var integrityKey: (Bool) -> SymmetricKey? = { HostAuth.shared.integrityKey(forWrite: $0) }
    /// Neither saving nor asking what is there may wait on a dialog.
    let bounded = BoundedRead()

    static func item(service: String, account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    /// A saved secret counts only while this host can still decrypt it.
    func has(service: String, account: String) -> Bool {
        guard let box = sealed(service: service, account: account) else { return false }
        return box.isEmpty || open(box, service: service, account: account) != nil
    }

    func secret(service: String, account: String) -> String? {
        guard let box = sealed(service: service, account: account) else { return nil }
        if !box.isEmpty { return open(box, service: service, account: account) }
        var query = Self.item(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        guard let data = calls.copy(query) as? Data, let text = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Replaces the item, whoever made it. Changing it in place would need the
    /// access that only the build that made it has.
    func save(_ value: String, service: String, account: String) -> Bool {
        guard let key = integrityKey(true), let box = try? AES.GCM.seal(
            Data(value.utf8), using: Self.key(key), authenticating: Self.label(service, account)).combined else {
            clog("PHONE: the Keychain item \(account) was not saved (the device protection key cannot be used)")
            return false
        }
        let item = Self.item(service: service, account: account)
        do {
            _ = try bounded.run(timeout: KeychainIntegrityKeyStore.quietReadTimeout) { [calls] in
                let removed = calls.delete(item)
                guard removed == errSecSuccess || removed == errSecItemNotFound else { throw KeychainStatusError(status: removed) }
                let added = calls.add(item.merging([kSecAttrGeneric as String: box, kSecValueData as String: Data()]) { $1 })
                guard added == errSecSuccess else { throw KeychainStatusError(status: added) }
                return nil
            }
            return true
        } catch {
            clog("PHONE: the Keychain item \(account) was not saved (\(error))")
            return false
        }
    }

    /// The encrypted secret, empty for an item that has it in the password,
    /// nil for no item. Attributes only, which macOS never asks about.
    private func sealed(service: String, account: String) -> Data? {
        var query = Self.item(service: service, account: account)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return try? bounded.run(timeout: KeychainIntegrityKeyStore.quietReadTimeout) { [calls, query] in
            guard let found = calls.copy(query) as? [String: Any] else { return nil }
            return found[kSecAttrGeneric as String] as? Data ?? Data()
        }
    }

    private func open(_ box: Data, service: String, account: String) -> String? {
        guard let key = integrityKey(false), let sealed = try? AES.GCM.SealedBox(combined: box),
              let data = try? AES.GCM.open(sealed, using: Self.key(key), authenticating: Self.label(service, account))
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Not the integrity key itself, which signs the device list.
    private static func key(_ integrityKey: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: integrityKey, info: Data("clamshell.phone-approval.v1".utf8), outputByteCount: 32)
    }

    /// Ties a secret to its item, so one cannot be passed off as the other.
    private static func label(_ service: String, _ account: String) -> Data { Data("\(service)\n\(account)".utf8) }
}

enum PhoneApprovalSetup {
    static let version = 1
    static let maxPayloadBytes = 1024
    /// Pushover application tokens and user keys are 30 letters and digits.
    static let keyLength = 30

    static func isWellFormedKey(_ text: String) -> Bool {
        text.count == keyLength && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// One save. A nil field keeps what is stored; `enable` only ever turns the switch on.
    struct Change: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
        var appToken: String?
        var userKey: String?
        var baseURL: String?
        var enable = false

        /// Names what changes, never a value.
        var description: String {
            let saved = [(appToken, "application token"), (userKey, "user key"), (baseURL, "web address")]
                .compactMap { $0.0 == nil ? nil : $0.1 }
            return (saved.isEmpty ? "nothing saved" : saved.joined(separator: ", ") + " saved")
                + (enable ? ", switched on" : "")
        }
        var debugDescription: String { description }
    }

    /// Why a setup is refused. Never contains what was typed.
    enum Problem: Error, Equatable, CustomStringConvertible {
        case notServed, notEncrypted, notOffered, notTrusted, tooLarge, malformed, badAppToken, badUserKey, badAddress

        var description: String {
            switch self {
            case .notServed: return "this listener does not take it"
            case .notEncrypted: return "it did not come inside the encrypted session"
            case .notOffered: return "the device did not set capability bit 10"
            case .notTrusted: return "the device is not on the trusted list"
            case .tooLarge: return "the message is too large"
            case .malformed: return "the message is malformed"
            case .badAppToken: return "The application token must be 30 letters and digits."
            case .badUserKey: return "The user key must be 30 letters and digits."
            case .badAddress: return "The web address must be https://host or https://host:port, with nothing after it."
            }
        }

        /// Whether the sender may set this up at all, so that it is told of the refusal.
        var isAnswered: Bool {
            switch self {
            case .notServed, .notEncrypted, .notOffered, .notTrusted: return false
            case .tooLarge, .malformed, .badAppToken, .badUserKey, .badAddress: return true
            }
        }
    }

    /// Checks what was typed. A field that is empty after trimming keeps what is stored.
    static func change(appToken: String, userKey: String, baseURL: String,
                       enable: Bool = false) -> Result<Change, Problem> {
        func given(_ text: String) -> String? {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        }
        let token = given(appToken), user = given(userKey), base = given(baseURL)
        if let token, !isWellFormedKey(token) { return .failure(.badAppToken) }
        if let user, !isWellFormedKey(user) { return .failure(.badUserKey) }
        var origin: String?
        if let base {
            // A browser's Origin header has the ASCII (punycode) form of a host name.
            guard base.allSatisfy(\.isASCII), let o = PhoneApprovalConfig.origin(base) else { return .failure(.badAddress) }
            origin = o
        }
        return .success(Change(appToken: token, userKey: user, baseURL: origin, enable: enable))
    }

    /// PHONE_APPROVAL_SETUP: UTF-8 JSON `{"v":1,"appToken","userKey","baseURL","enable"}`,
    /// every field but `v` optional.
    static func decode(_ payload: Data) -> Result<Change, Problem> {
        guard payload.count <= maxPayloadBytes else { return .failure(.tooLarge) }
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              object["v"] as? Int == version else { return .failure(.malformed) }
        var text: [String: String] = [:]
        for key in ["appToken", "userKey", "baseURL"] {
            guard let value = object[key] else { continue }
            guard let s = value as? String else { return .failure(.malformed) }
            text[key] = s
        }
        guard let enable = (object["enable"] ?? false) as? Bool else { return .failure(.malformed) }
        return change(appToken: text["appToken"] ?? "", userKey: text["userKey"] ?? "",
                      baseURL: text["baseURL"] ?? "", enable: enable)
    }

    /// Why a client may not set this up, or nil. It decides where approval
    /// links go, so it takes what approving a device takes: the encrypted
    /// session of a device on the trusted list now. `trusted` is asked last
    /// (it reads the device list).
    static func refusal(serving: Bool, phase: StreamLink.Phase, capabilities: StreamCapabilities?,
                        trusted: () -> Bool) -> Problem? {
        if !serving { return .notServed }
        if phase != .accepted { return .notEncrypted }
        if !(capabilities?.contains(.phoneApprovalSetup) ?? false) { return .notOffered }
        if !trusted() { return .notTrusted }
        return nil
    }

    static func accept(_ payload: Data, serving: Bool, phase: StreamLink.Phase, capabilities: StreamCapabilities?,
                       trusted: () -> Bool) -> Result<Change, Problem> {
        if let problem = refusal(serving: serving, phase: phase, capabilities: capabilities, trusted: trusted) {
            return .failure(problem)
        }
        return decode(payload)
    }

    /// The secrets to the Keychain, then the address and the switch to the
    /// preferences. False as soon as a secret is not saved; nothing after it changes.
    @discardableResult
    static func apply(_ change: Change, defaults: UserDefaults = .standard,
                      secrets: SecretStore = KeychainSecretStore()) -> Bool {
        let service = PhoneApprovalConfig.service(defaults)
        if let token = change.appToken,
           !secrets.save(token, service: service, account: PhoneApprovalConfig.appTokenAccount) { return false }
        if let user = change.userKey,
           !secrets.save(user, service: service, account: PhoneApprovalConfig.userKeyAccount) { return false }
        if let base = change.baseURL { defaults.set(base, forKey: PhoneApprovalConfig.baseURLKey) }
        if change.enable { defaults.set(true, forKey: PhoneApprovalConfig.enabledKey) }
        return true
    }

    /// What became of a setup. `notSaved` may have saved one of the two keys.
    enum Outcome: String { case saved, notSaved, refused }

    /// PHONE_APPROVAL_STATUS: UTF-8 JSON
    /// `{"appTokenSaved":bool,"baseURL":string,"enabled":bool,"userKeySaved":bool}`,
    /// and `"result"` when it answers a setup.
    /// Whether each secret is there, never what it is.
    static func status(result: Outcome? = nil, defaults: UserDefaults = .standard, secrets: SecretReader = KeychainSecretStore()) -> Data {
        let service = PhoneApprovalConfig.service(defaults)
        var object: [String: Any] = [
            "enabled": PhoneApprovalConfig.isEnabled(defaults),
            "appTokenSaved": secrets.has(service: service, account: PhoneApprovalConfig.appTokenAccount),
            "userKeySaved": secrets.has(service: service, account: PhoneApprovalConfig.userKeyAccount),
            "baseURL": PhoneApprovalConfig.origin(defaults.string(forKey: PhoneApprovalConfig.baseURLKey) ?? "") ?? "",
        ]
        object["result"] = result?.rawValue
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }
}
