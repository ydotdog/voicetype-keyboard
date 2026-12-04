import Foundation

enum SharedAccountStore {
    private static let balanceTextKey = "accountBalanceText"

    static var balanceText: String {
        get {
            UserDefaults(suiteName: AppConstants.appGroup)?.string(forKey: balanceTextKey) ?? ""
        }
        set {
            guard let defaults = UserDefaults(suiteName: AppConstants.appGroup) else { return }
            if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                defaults.removeObject(forKey: balanceTextKey)
            } else {
                defaults.set(newValue, forKey: balanceTextKey)
            }
            defaults.synchronize()
        }
    }
}
