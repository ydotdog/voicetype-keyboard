import Foundation
import Security

struct KeyboardCredential: Codable, Equatable, Sendable {
    let token: String
    let userID: String
}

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

    static func current() -> KeyboardCredential? {
        guard let owner, let credential = load(), credential.userID == owner else { return nil }
        return credential
    }

    static func share(
        _ credential: KeyboardCredential,
        stored: () -> KeyboardCredential? = { KeyboardCredentialStore.load() },
        save: (KeyboardCredential) -> Bool = { KeyboardCredentialStore.save($0) }
    ) {
        if owner == credential.userID {
            if stored() != credential { _ = save(credential) }
            return
        }
        owner = nil
        if save(credential) { owner = credential.userID } else { clear() }
    }

    static func withdraw() {
        owner = nil
        clear()
    }
}
