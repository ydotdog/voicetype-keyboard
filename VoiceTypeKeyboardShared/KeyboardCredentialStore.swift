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
/// removes it on sign-out; the keyboard only reads.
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
        // after its first unlock, the same as the app's own token.
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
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
}
