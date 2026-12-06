import UIKit

/// A transcript copied from History is one account's text. Once that account
/// signs out, or another signs in, it is taken off the pasteboard again,
/// unless something else has been copied since.
enum TranscriptPasteboard {
    private static let copiedKey = "transcriptPasteboardChangeCount"

    static func copy(_ text: String, pasteboard: UIPasteboard = .general, defaults: UserDefaults = .standard) {
        pasteboard.string = text
        defaults.set(pasteboard.changeCount, forKey: copiedKey)
    }

    static func clearCopiedTranscript(pasteboard: UIPasteboard = .general, defaults: UserDefaults = .standard) {
        guard let copied = defaults.object(forKey: copiedKey) as? Int else { return }
        defaults.removeObject(forKey: copiedKey)
        if pasteboard.changeCount == copied { pasteboard.items = [] }
    }
}
