import Foundation

/// What the keyboard tells the app about itself. The app cannot ask iOS
/// whether its keyboard has Full Access, so the keyboard records the moment
/// it comes on screen with Full Access, and the app reads that.
///
/// Without Full Access the keyboard cannot write to the shared container, so
/// nothing is recorded and the app keeps seeing "not confirmed".
enum KeyboardPresenceStore {
    private static let fullAccessSeenAtKey = "keyboardFullAccessSeenAt"

    /// Posted across processes whenever the keyboard records something the
    /// app may be waiting for: Full Access seen, or a transcript published.
    static let changedNotification = "com.kyleqi.voicetype.keyboardPresenceChanged"

    /// When the keyboard was last on screen with Full Access.
    static func fullAccessSeenAt(defaults: UserDefaults? = shared()) -> Date? {
        guard let seconds = defaults?.object(forKey: fullAccessSeenAtKey) as? Double else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    /// Called by the keyboard when it is on screen with Full Access.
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

/// Calls back on the main queue each time the keyboard posts
/// `KeyboardPresenceStore.changedNotification`. Stops when released.
///
/// Its one stored value never changes and is only ever called on the main
/// queue, which is what makes handing it across threads safe.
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
