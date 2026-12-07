import Foundation

enum KeyboardPresenceStore {
    private static let fullAccessSeenAtKey = "keyboardFullAccessSeenAt"

    static let changedNotification = "com.kyleqi.voicetype.keyboardPresenceChanged"

    static func fullAccessSeenAt(defaults: UserDefaults? = shared()) -> Date? {
        guard let seconds = defaults?.object(forKey: fullAccessSeenAtKey) as? Double else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    static func recordFullAccess(at date: Date = Date(), defaults: UserDefaults? = shared()) {
        guard let defaults else { return }
        defaults.set(date.timeIntervalSince1970, forKey: fullAccessSeenAtKey)
        notifyChanged()
    }

    static func clear(defaults: UserDefaults? = shared()) {
        defaults?.removeObject(forKey: fullAccessSeenAtKey)
    }

    static func notifyChanged() {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(changedNotification as CFString),
            nil, nil, true
        )
    }

    private static func shared() -> UserDefaults? {
        UserDefaults(suiteName: AppConstants.appGroup)
    }
}

final class KeyboardPresenceObserver: @unchecked Sendable {
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let this = Unmanaged<KeyboardPresenceObserver>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async { [weak this] in this?.onChange() }
            },
            KeyboardPresenceStore.changedNotification as CFString,
            nil,
            .deliverImmediately
        )
    }

    deinit {
        CFNotificationCenterRemoveEveryObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque()
        )
    }
}
