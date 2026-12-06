"""Execute the Foundation-only shared transcript store with isolated in-memory defaults."""

from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

import pytest


ROOT = Path(__file__).resolve().parents[1]


@pytest.mark.skipif(sys.platform != "darwin" or not shutil.which("xcrun"), reason="requires Apple Swift SDK")
def test_shared_transcript_history() -> None:
    # Shadow UserDefaults to exercise production encoding and history logic
    # without accessing the user's actual app group or preferences.
    harness = r'''
import Foundation

enum AppConstants { static let appGroup = "test.voicetype.recording" }

final class UserDefaults {
    private static var values: [String: Any] = [:]
    init?(suiteName: String) {}
    func data(forKey key: String) -> Data? { Self.values[key] as? Data }
    func string(forKey key: String) -> String? { Self.values[key] as? String }
    func set(_ value: Any?, forKey key: String) { Self.values[key] = value }
    func removeObject(forKey key: String) { Self.values.removeValue(forKey: key) }
    func dictionaryRepresentation() -> [String: Any] { Self.values }
    static func snapshot() -> [String: Any] { values }
    static func replace(with other: [String: Any]) { values = other }
    static func merge(_ other: [String: Any]) { values.merge(other) { _, new in new } }
    @discardableResult func synchronize() -> Bool { true }
}

@main struct SharedStoreChecks {
    static func main() throws {
        let now = Date()
        SharedTranscriptStore.use(owner: "a")
        for index in 0..<105 {
            SharedTranscriptStore.latest = TranscriptSnapshot(
                id: "\(index)", text: "你好 \(index)", createdAt: now, chargeText: nil
            )
        }
        assert(SharedTranscriptStore.history.count == 100)
        assert(SharedTranscriptStore.latest.text == "你好 104")
        assert(SharedTranscriptStore.history.last?.id == "5")
        SharedTranscriptStore.latest = TranscriptSnapshot(id: "104", text: "Updated", createdAt: now, chargeText: nil)
        assert(SharedTranscriptStore.history.count == 100)
        assert(SharedTranscriptStore.history.first?.text == "Updated")
        // Taking one result back leaves the others.
        SharedTranscriptStore.remove(id: "104", for: "a")
        assert(SharedTranscriptStore.latest == .empty)
        assert(SharedTranscriptStore.history.count == 99)
        assert(SharedTranscriptStore.history.first?.id == "103")
        SharedTranscriptStore.remove(id: "missing", for: "a")
        assert(SharedTranscriptStore.history.count == 99)
        // A result written for an account the app has left is never among
        // what the app reads, even if nothing takes it back.
        SharedTranscriptStore.use(owner: "b")
        assert(SharedTranscriptStore.history.isEmpty)
        SharedTranscriptStore.publish(
            TranscriptSnapshot(id: "late", text: "from a", createdAt: now, chargeText: nil), for: "a"
        )
        assert(SharedTranscriptStore.latest == .empty)
        assert(SharedTranscriptStore.history.isEmpty)
        // Going back to the first account does not bring its history back.
        SharedTranscriptStore.use(owner: "b")
        SharedTranscriptStore.use(owner: "a")
        assert(SharedTranscriptStore.history.isEmpty)
        SharedTranscriptStore.latest = TranscriptSnapshot(id: "x", text: "kept", createdAt: now, chargeText: nil)
        // The app and the keyboard each add a result without seeing the
        // other's: both are kept. Each write touches only its own key.
        let before = UserDefaults.snapshot()
        SharedTranscriptStore.publish(
            TranscriptSnapshot(id: "keyboard", text: "typed", createdAt: now, chargeText: nil), for: "a")
        let keyboardWrote = UserDefaults.snapshot().filter { before[$0.key] == nil }
        UserDefaults.replace(with: before)
        SharedTranscriptStore.appendHistory(TranscriptSnapshot(id: "retry", text: "retried", createdAt: now, chargeText: nil))
        UserDefaults.merge(keyboardWrote.filter { !$0.key.hasPrefix("latestTranscript") })
        assert(Set(SharedTranscriptStore.history.map(\.id)) == ["x", "retry", "keyboard"])
        // A correction changes one result in place.
        SharedTranscriptStore.update(TranscriptSnapshot(id: "x", text: "fixed", createdAt: now, chargeText: nil))
        assert(SharedTranscriptStore.history.first { $0.id == "x" }?.text == "fixed")
        assert(SharedTranscriptStore.history.count == 3)
        // A list written by an earlier version is read, then moved, and never lost.
        SharedTranscriptStore.clear()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let old = [TranscriptSnapshot(id: "o2", text: "newer", createdAt: now, chargeText: nil),
                   TranscriptSnapshot(id: "o1", text: "older", createdAt: now, chargeText: nil)]
        UserDefaults(suiteName: "x")!.set(try encoder.encode(old), forKey: "transcriptHistory.a")
        assert(SharedTranscriptStore.history.map(\.id) == ["o2", "o1"])
        SharedTranscriptStore.use(owner: "a")
        assert(SharedTranscriptStore.history.map(\.id) == ["o2", "o1"])
        SharedTranscriptStore.latest = TranscriptSnapshot(id: "n", text: "new", createdAt: now, chargeText: nil)
        assert(SharedTranscriptStore.history.map(\.id) == ["n", "o2", "o1"])
        SharedTranscriptStore.clear()
        assert(SharedTranscriptStore.latest == .empty)
        assert(SharedTranscriptStore.history.isEmpty)
    }
}
'''
    with tempfile.TemporaryDirectory(prefix="voicetype-shared-tests-") as temporary:
        directory = Path(temporary)
        source = directory / "Checks.swift"
        source.write_text(harness)
        executable = directory / "checks"
        subprocess.run(
            [
                "xcrun", "swiftc", "-module-cache-path", str(directory / "module-cache"),
                str(ROOT / "Shared/SharedTranscriptStore.swift"),
                str(source), "-o", str(executable),
            ],
            check=True, capture_output=True, text=True,
        )
        subprocess.run([str(executable)], check=True, capture_output=True, text=True)
