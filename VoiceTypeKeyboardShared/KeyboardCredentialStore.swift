import Foundation
import Security

/// What the keyboard needs to transcribe on its own, without the app holding
/// the microphone for it.
struct KeyboardCredential: Codable, Equatable, Sendable {
    let token: String
    let userID: String
}

/// The app's session, copied into a Keychain item both the app and the
/// keyboard can read. The App Group identifier doubles as the Keychain access
/// group, so no extra entitlement is needed. The app writes it on sign-in and
/// removes it on sign-out; the keyboard only reads, through `current()`.
enum KeyboardCredentialStore {
    private static let service = "com.kyleqi.voicetype.keyboard-session"
    private static let account = "credential"

    private static func query(_ accessGroup: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: accessGroup
        ]
    }

    static func load(accessGroup: String = AppConstants.appGroup) -> KeyboardCredential? {
        var query = query(accessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let credential = try? JSONDecoder().decode(KeyboardCredential.self, from: data),
              !credential.token.isEmpty, !credential.userID.isEmpty else { return nil }
        return credential
    }

    @discardableResult
    static func save(_ credential: KeyboardCredential, accessGroup: String = AppConstants.appGroup) -> Bool {
        guard let data = try? JSONEncoder().encode(credential) else { return false }
        let query = query(accessGroup)
        // The keyboard can be asked to dictate while the phone is locked again
        // after its first unlock, the same as the app's own token. It stays on
        // this device: a backup restored elsewhere does not carry the session.
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
        }
        return status == errSecSuccess
    }

    static func clear(accessGroup: String = AppConstants.appGroup) {
        SecItemDelete(query(accessGroup) as CFDictionary)
    }

    // The Keychain can refuse a write or a delete, for instance while the
    // device is locked after a restart. A refused delete would leave the
    // keyboard dictating on an account the app has signed out of, and a refused
    // write would leave it on the previous one. So the app also names the
    // account the session belongs to in the shared defaults, which do not fail
    // that way, and the keyboard uses the session only while the two agree.
    private static let ownerKey = "keyboardSessionOwner"

    static var owner: String? {
        get { UserDefaults(suiteName: AppConstants.appGroup)?.string(forKey: ownerKey) }
        set {
            guard let defaults = UserDefaults(suiteName: AppConstants.appGroup) else { return }
            if let newValue, !newValue.isEmpty { defaults.set(newValue, forKey: ownerKey) }
            else { defaults.removeObject(forKey: ownerKey) }
            defaults.synchronize()
        }
    }

    /// The session the keyboard may use now.
    static func current() -> KeyboardCredential? {
        guard let owner, let credential = load(), credential.userID == owner else { return nil }
        return credential
    }

    /// Gives the keyboard the app's session. The app does this on every
    /// profile refresh, while the keyboard may be waiting for a paid result
    /// that it only keeps if `current()` still names the same account. So for
    /// the account that already owns the session, `current()` never goes nil
    /// here, not even when the Keychain refuses the write: the session it
    /// already has is that account's own.
    static func share(
        _ credential: KeyboardCredential,
        stored: () -> KeyboardCredential? = { KeyboardCredentialStore.load() },
        save: (KeyboardCredential) -> Bool = { KeyboardCredentialStore.save($0) }
    ) {
        if owner == credential.userID {
            if stored() != credential { _ = save(credential) }
            return
        }
        // Another account, or none: unusable until its own session is stored.
        owner = nil
        if save(credential) { owner = credential.userID } else { clear() }
    }

    /// Takes the session away from the keyboard. From the first line on,
    /// `current()` is nil, whatever the Keychain does.
    static func withdraw() {
        owner = nil
        clear()
    }
}
