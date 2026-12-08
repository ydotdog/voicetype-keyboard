"""The Postgres release check turns on test switches, so it must also allow them on Postgres."""
import importlib.util
import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("verify_postgres_release", ROOT / "scripts" / "verify_postgres_release.py")
release = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = release
spec.loader.exec_module(release)


def startup_guard():
    source = (ROOT / "backend" / "main.py").read_text()
    guard = re.search(r'os\.getenv\("(\w+)", ""\)\.lower\(\) != "true":\n(.*?)Refusing to start', source, re.S)
    assert guard, "the Postgres test-switch guard moved; update this test"
    return guard.group(1), re.findall(r'\("(\w+)", \w+\)', guard.group(2))


def test_the_backend_would_start_with_the_switches_the_check_turns_on(monkeypatch):
    allow, switches = startup_guard()
    assert switches
    for name in [allow, *switches]:
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setattr(os, "environ", dict(os.environ))

    release.configure_qa_process("postgresql://qa@127.0.0.1/voicetype_release_qa_test")

    turned_on = [name for name in switches if os.environ.get(name, "").lower() == "true"]
    assert turned_on
    assert os.environ.get(allow, "").lower() == "true"
