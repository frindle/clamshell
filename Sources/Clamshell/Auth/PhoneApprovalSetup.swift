import Foundation
import Security

// Setting up phone approval (PROTOCOL.md "Approval from a phone"): the Pushover
// application token and user key, the web address and the switch. Used by the
// menu bar window and by PHONE_APPROVAL_SETUP from a client. No AppKit in here,
// so it can be tested.
//
// The two secrets go to the Keychain and nowhere else: not the preferences, the
// log, the diagnostics or an error message. Nothing here prints them.

/// Where the secrets are written: the same items `KeychainSecretReader` reads.
protocol SecretStore: SecretReader {
    func save(_ value: String, service: String, account: String) -> Bool
}

/// The two Keychain calls a save makes, so tests never touch a real keychain.
protocol KeychainCalls {
    func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus
    func add(_ item: [String: Any]) -> OSStatus
}

struct SystemKeychainCalls: KeychainCalls {
    func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, changes as CFDictionary)
    }
    func add(_ item: [String: Any]) -> OSStatus { SecItemAdd(item as CFDictionary, nil) }
}

/// Updates the item, or adds it when there is none. An item Clamshell adds
/// lets Clamshell read it, so sending a push asks nothing.
struct KeychainSecretStore: SecretStore {
    var calls: KeychainCalls = SystemKeychainCalls()
    var reader: SecretReader = KeychainSecretReader()

    func secret(service: String, account: String) -> String? { reader.secret(service: service, account: account) }
    func has(service: String, account: String) -> Bool { reader.has(service: service, account: account) }

    func save(_ value: String, service: String, account: String) -> Bool {
        let item = KeychainSecretReader.item(service: service, account: account)
        let data: [String: Any] = [kSecValueData as String: Data(value.utf8)]
        var status = calls.update(item, data)
        if status == errSecItemNotFound { status = calls.add(item.merging(data) { $1 }) }
        if status != errSecSuccess { clog("PHONE: the Keychain item \(account) was not saved (OSStatus \(status))") }
        return status == errSecSuccess
    }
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
            guard let o = PhoneApprovalConfig.origin(base) else { return .failure(.badAddress) }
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

    /// PHONE_APPROVAL_STATUS: UTF-8 JSON
    /// `{"appTokenSaved":bool,"baseURL":string,"enabled":bool,"userKeySaved":bool}`.
    /// Whether each secret is there, never what it is.
    static func status(defaults: UserDefaults = .standard, secrets: SecretReader = KeychainSecretReader()) -> Data {
        let service = PhoneApprovalConfig.service(defaults)
        let object: [String: Any] = [
            "enabled": PhoneApprovalConfig.isEnabled(defaults),
            "appTokenSaved": secrets.has(service: service, account: PhoneApprovalConfig.appTokenAccount),
            "userKeySaved": secrets.has(service: service, account: PhoneApprovalConfig.userKeyAccount),
            "baseURL": PhoneApprovalConfig.origin(defaults.string(forKey: PhoneApprovalConfig.baseURLKey) ?? "") ?? "",
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }
}
