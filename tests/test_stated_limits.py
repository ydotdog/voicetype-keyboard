"""Numbers and wiring that used to be stated only in prose.

Each value here is something a person was told (a price, a time limit, a
default) or something two files must agree on. Changing one means changing it
here on purpose.
"""
import ast
import json
import re
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]


def text(path: str) -> str:
    return (ROOT / path).read_text()


def python_constants(path: str) -> dict:
    """Module-level NAME = <literal or arithmetic on literals/earlier names>."""
    values: dict = {}
    for node in ast.parse(text(path)).body:
        if not (isinstance(node, ast.Assign) and len(node.targets) == 1 and isinstance(node.targets[0], ast.Name)):
            continue
        try:
            values[node.targets[0].id] = eval(compile(ast.Expression(node.value), path, "eval"), {"__builtins__": {}}, dict(values))
        except Exception:
            continue
    return values


def env_default(path: str, name: str) -> str:
    match = re.search(rf'os\.getenv\("{name}",\s*(?:str\()?([^)]+?)\)?\)', text(path))
    assert match, name
    return match.group(1).strip().strip('"')


def swift_number(path: str, declaration: str) -> float:
    match = re.search(rf"{re.escape(declaration)}[^=\n]*=\s*([0-9_.]+(?:\s*\*\s*[0-9_.]+)*)", text(path))
    assert match, declaration
    result = 1.0
    for factor in match.group(1).split("*"):
        result *= float(factor.replace("_", ""))
    return result


def test_clip_limits_the_user_is_told_about():
    assert swift_number("Shared/RecordingSessionPolicy.swift", "maximumClipDuration") == 600
    assert swift_number("VoiceTypeKeyboardShared/KeyboardClipInbox.swift", "static let shortestClip") == 0.3
    assert "minimumDuration: TimeInterval = KeyboardClipInbox.shortestClip" in text(
        "VoiceTypeKeyboard/KeyboardLocalDictation.swift")
    assert swift_number("VoiceTypeKeyboard/KeyboardLocalDictation.swift", "var fallbackPatience") == 40
    assert swift_number("VoiceTypeKeyboard/KeyboardViewController.swift", "var holdToTalkThreshold") == 0.4
    assert "maximumDuration: TimeInterval = RecordingSessionPolicy.maximumClipDuration" in text(
        "VoiceTypeKeyboard/KeyboardLocalDictation.swift")
    # The recording page lets go of the microphone when the keyboard goes quiet.
    assert "Date.now() - lastPing > 3500" in text("VoiceTypeKeyboard/KeyboardVoiceCapture.swift")
    backend = python_constants("backend/main.py")
    live = python_constants("backend/realtime.py")
    assert backend["MAX_AUDIO_SECONDS"] == live["MAX_AUDIO_SECONDS"] == 600


def test_app_and_server_speak_the_same_live_protocol():
    live = python_constants("backend/realtime.py")
    app = text("VoiceType/Services/LiveTranscription.swift")
    assert f'static let name = "{live["PROTOCOL"]}"' in app
    assert swift_number("VoiceType/Services/LiveTranscription.swift", "static let sampleRate") == live["SAMPLE_RATE"] == 24_000
    frame = swift_number("VoiceType/Services/LiveTranscription.swift", "static let frameBytes")
    assert frame == live["BYTES_PER_SECOND"] / 10 == 4_800
    assert frame <= live["MAX_FRAME_BYTES"]


def test_live_session_limits():
    live = python_constants("backend/realtime.py")
    assert {name: live[name] for name in (
        "MAX_FRAME_BYTES", "INGEST_RATE", "INGEST_BURST_SECONDS", "MAX_PENDING_SECONDS", "START_TIMEOUT_SECONDS",
        "UPSTREAM_READY_TIMEOUT_SECONDS", "IDLE_TIMEOUT_SECONDS", "SESSION_TIMEOUT_SECONDS", "COMMIT_TIMEOUT_SECONDS",
    )} == {
        "MAX_FRAME_BYTES": 32 * 1024, "INGEST_RATE": 1.5, "INGEST_BURST_SECONDS": 15, "MAX_PENDING_SECONDS": 20,
        "START_TIMEOUT_SECONDS": 10, "UPSTREAM_READY_TIMEOUT_SECONDS": 10, "IDLE_TIMEOUT_SECONDS": 15,
        "SESSION_TIMEOUT_SECONDS": 660, "COMMIT_TIMEOUT_SECONDS": 30,
    }
    assert set(live["REALTIME_MODELS"]) == set(python_constants("backend/main.py")["REALTIME_PRICING"])


def test_prices_and_defaults_the_operator_relies_on():
    backend = python_constants("backend/main.py")
    assert backend["REALTIME_PRICING"] == {"gpt-live-transcribe": 17_000, "gpt-transcribe": 4_500}
    assert [(p["id"].rsplit(".", 1)[-1], p["credit_usd_micros"]) for p in backend["DEFAULT_PRODUCTS"]] == [
        ("small", 990_000), ("medium", 4_990_000), ("large", 19_990_000)]
    catalog = json.loads(text("StoreKit/Products.storekit"))["products"]
    assert {p["productID"] for p in catalog} == {p["id"] for p in backend["DEFAULT_PRODUCTS"]}
    defaults = {name: env_default("backend/main.py", name) for name in (
        "STOREKIT_VERIFICATION_MODE", "ALLOW_UNVERIFIED_STOREKIT_JWS", "REQUIRE_STOREKIT_APP_ACCOUNT_TOKEN",
        "APPLE_COMMISSION_BPS", "SIGNUP_GRANT_USD_MICROS", "MIN_TRANSCRIPTION_RESERVATION_USD_MICROS",
        "TRANSCRIPTION_PROCESSING_LEASE_SECONDS", "REALTIME_TRANSCRIPTION_ENABLED", "REALTIME_TRANSCRIPTION_MODEL",
        "MAX_CONCURRENT_REALTIME_SESSIONS", "REALTIME_RATE_LIMIT_PER_WINDOW",
    )}
    assert defaults == {
        "STOREKIT_VERIFICATION_MODE": "strict", "ALLOW_UNVERIFIED_STOREKIT_JWS": "",
        "REQUIRE_STOREKIT_APP_ACCOUNT_TOKEN": "true", "APPLE_COMMISSION_BPS": "3000",
        "SIGNUP_GRANT_USD_MICROS": "100000", "MIN_TRANSCRIPTION_RESERVATION_USD_MICROS": "20000",
        "TRANSCRIPTION_PROCESSING_LEASE_SECONDS": "300", "REALTIME_TRANSCRIPTION_ENABLED": "true",
        "REALTIME_TRANSCRIPTION_MODEL": "gpt-live-transcribe", "MAX_CONCURRENT_REALTIME_SESSIONS": "8",
        "REALTIME_RATE_LIMIT_PER_WINDOW": "30",
    }
    assert backend["TRANSCRIPTION_STREAM_KEEPALIVE_SECONDS"] == 15
    assert backend["TRANSCRIPTION_STREAM_SHUTDOWN_GRACE_SECONDS"] == 5


def test_every_setting_the_server_reads_is_in_the_example_file():
    read = set()
    for module in sorted((ROOT / "backend").glob("*.py")):
        read |= set(re.findall(r'os\.(?:getenv|environ\.get)\(\s*"([A-Z0-9_]+)"', module.read_text()))
        read |= set(re.findall(r'os\.environ\[\s*"([A-Z0-9_]+)"', module.read_text()))
    listed = set(re.findall(r"^#?\s*([A-Z0-9_]+)=", text("backend/.env.example"), re.M))
    assert sorted(read - listed) == []


def test_the_image_ships_every_server_module_and_stops_cleanly():
    dockerfile = text("backend/Dockerfile")
    copied = set(re.findall(r"(\w+\.py)", " ".join(re.findall(r"^COPY (.+)$", dockerfile, re.M))))
    assert copied == {p.name for p in (ROOT / "backend").glob("*.py")}
    assert re.search(r"^COPY admin ", dockerfile, re.M)
    # Without exec the shell keeps PID 1 and uvicorn never sees SIGTERM.
    assert re.search(r'^CMD \["sh", "-c", "exec uvicorn ', dockerfile, re.M)
    pins = dict(re.findall(r"^websockets==(\d+)[\d.]*; python_version (>=|<)", text("backend/requirements.txt"), re.M))
    assert pins and all(int(major) >= 13 for major in pins)
    assert "uvicorn[standard]" in text("backend/requirements.txt")


def test_the_proxy_names_the_caller_and_logs_stay_bounded():
    compose = text("deploy/gcp-vm/docker-compose.yml")
    services = re.findall(r"^  (\w+):$", compose, re.M)
    assert {"postgres", "backend", "caddy"} <= set(services)
    assert compose.count('max-size: "10m"') == compose.count('max-file: "3"') == 3
    trusted = re.search(r"TRUSTED_PROXY_CIDRS: (\S+)", compose).group(1).split(",")
    assert trusted == ["127.0.0.1/32", "::1/128", "172.16.0.0/12"]
    for name in ("Caddyfile.http", "Caddyfile.https"):
        caddy = text(f"deploy/gcp-vm/{name}")
        # The server trusts these two headers from the proxy, so the proxy must
        # overwrite whatever the caller sent.
        assert "header_up X-Real-IP {remote_host}" in caddy
        assert "header_up X-Forwarded-For {remote_host}" in caddy


def test_requests_do_not_use_low_data_mode():
    for path in ("VoiceType/Services/BackendClient.swift", "VoiceType/Services/LiveTranscription.swift"):
        assert "allowsConstrainedNetworkAccess = false" in text(path)


@pytest.mark.parametrize("page", ["index.html", "privacy/index.html", "support/index.html"])
def test_public_pages_load_nothing_from_elsewhere(page):
    html = text(f"website/voicetype/{page}")
    assert not re.search(r"<script|<iframe|@font-face|@import", html, re.I)
    assert not re.search(r"""(?:src|srcset)\s*=\s*["']?(?:https?:)?//""", html, re.I)
    assert not re.search(r"""<link[^>]+href\s*=\s*["']?(?:https?:)?//(?![^"'>]*apeonwheels\.com)[^>]+rel\s*=\s*["']?stylesheet""", html, re.I)


def test_sessions_never_leave_the_device_in_a_backup() -> None:
    """The privacy policy says the sign-in session cannot be restored to another device."""
    swift = [p for d in ("VoiceType", "VoiceTypeKeyboard", "VoiceTypeKeyboardShared", "Shared")
             for p in (ROOT / d).rglob("*.swift")]
    classes = [m for p in swift for m in re.findall(r"kSecAttrAccessible[A-Za-z]+", p.read_text())]
    assert classes and all(c.endswith("ThisDeviceOnly") for c in classes), classes
    assert "sign-in session cannot be restored to another device" in " ".join((ROOT / "docs/PRIVACY_POLICY.md").read_text().split())


def test_every_file_a_document_points_to_exists() -> None:
    pages = [ROOT / "AGENTS.md", ROOT / "README.md", *(ROOT / "docs").glob("*.md"),
             *(ROOT / d / "README.md" for d in ("backend", "deploy/gcp-vm", "website"))]
    missing = []
    for page in filter(Path.exists, pages):
        text = page.read_text()
        links = re.findall(r"\]\((?!https?:|mailto:|file:|#)([^)#\s]+)", text)
        named = re.findall(r"`((?:docs|backend|tests|scripts|website|deploy)/[\w./-]+\.\w+)`", text)
        missing += [f"{page.relative_to(ROOT)} -> {link}" for link in links if not (page.parent / link).exists()]
        missing += [f"{page.relative_to(ROOT)} -> {name}" for name in named if not (ROOT / name).exists()]
        # A link into one person's disk opens for nobody else and goes stale unseen.
        missing += [f"{page.relative_to(ROOT)} -> {link}" for link in re.findall(r"\]\((file:[^)\s]+)", text)]
    assert not missing, missing
