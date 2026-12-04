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
    @discardableResult func synchronize() -> Bool { true }
}

@main struct SharedStoreChecks {
    static func main() throws {
        let now = Date()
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
