"""Uncommitted work that changes behaviour must also change a test.

In a trial of 18 independent fixes, 8 of the 9 that needed a new test shipped
without one although the written rule asked for it. A clean checkout passes.
"""

import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
SWIFT_SOURCES = ("VoiceType/", "VoiceTypeKeyboard/", "VoiceTypeKeyboardShared/", "Shared/")
SWIFT_TESTS = ("VoiceTypeTests/", "VoiceTypeKeyboardTests/", "VoiceTypeUITests/")


def changed_files() -> list:
    def git(*args: str) -> list:
        done = subprocess.run(["git", *args], cwd=ROOT, capture_output=True, text=True)
        if done.returncode != 0:
            pytest.skip("not a git checkout")
        return done.stdout.splitlines()

    top = git("rev-parse", "--show-toplevel")
    if not top or Path(top[0]).resolve() != ROOT:
        pytest.skip("not the root of a git checkout")
    return git("diff", "--name-only", "HEAD") + git("ls-files", "--others", "--exclude-standard")


def test_a_backend_change_comes_with_a_test() -> None:
    changed = changed_files()
    source = [f for f in changed if f.startswith("backend/") and f.endswith(".py") and "/tests/" not in f]
    tests = [f for f in changed if f.startswith(("backend/tests/", "tests/")) and f.endswith(".py")]
    assert not source or tests, f"{source} changed without a test that fails without the change"


def test_an_app_change_comes_with_a_test() -> None:
    changed = changed_files()
    source = [f for f in changed if f.startswith(SWIFT_SOURCES) and f.endswith(".swift")]
    tests = [f for f in changed if f.startswith(SWIFT_TESTS) and f.endswith(".swift")]
    assert not source or tests, f"{source} changed without a test that fails without the change"
