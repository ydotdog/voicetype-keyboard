"""Rules that used to be sentences in AGENTS.md.

Each check names the rule it replaces in its failure message, so the message is
the instruction. They read source text; behaviour is tested in backend/tests.
"""
import ast
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BACKEND = sorted((ROOT / "backend").glob("*.py"))
LOG_METHODS = {"debug", "info", "warning", "error", "exception", "critical", "log"}
# A log record may carry IDs, counts, codes and class names. These names hold
# what people said, what signs them in, or what a provider answered.
PRIVATE = re.compile(
    r"(^|_)(text|transcript|audio|token|jwt|jws|secret|password|authorization|cookie|"
    r"api_key|body|content|prompt|keywords?|vocabulary|detail|message|payload)(_|$)")


# A length, a count, a code or a yes/no about one of those is not the thing itself.
MEASURE = re.compile(r"(_seconds|_ms|_bytes|_count|_length|_id|_ids|_micros|_code|_type|_status|_revoked|_at)$|^(has|is|no|was)_")


def names_in(node: ast.AST) -> list:
    """Names whose value reaches the log. A yes/no or a size derived from a
    value does not carry the value, so those branches are not followed."""
    if isinstance(node, ast.Compare) or (isinstance(node, ast.UnaryOp) and isinstance(node.op, ast.Not)):
        return []
    if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id in {"bool", "len", "int", "round"}:
        return []
    own = [node.id] if isinstance(node, ast.Name) else [node.attr] if isinstance(node, ast.Attribute) else []
    return own + [name for child in ast.iter_child_nodes(node) for name in names_in(child)]


def log_calls(tree: ast.AST):
    for node in ast.walk(tree):
        if (isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute)
                and node.func.attr in LOG_METHODS
                and isinstance(node.func.value, ast.Name) and node.func.value.id in {"logger", "logging", "log"}):
            yield node


def log_violations(source: str, name: str = "<source>") -> list:
    found = []
    tree = ast.parse(source)
    for node in ast.walk(tree):
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Name) and node.func.id == "print":
            found.append(f"{name}:{node.lineno} print() bypasses the log formatter")
    for call in log_calls(tree):
        where = f"{name}:{call.lineno}"
        event = call.args[0] if call.args else None
        fixed = (ast.Constant, ast.Name, ast.IfExp)
        if not isinstance(event, fixed) or any(
                not isinstance(part, (ast.Constant, ast.Name, ast.IfExp, ast.Load, ast.Compare, ast.cmpop, ast.expr_context))
                for part in ast.walk(event) if not isinstance(part, (ast.BoolOp, ast.boolop, ast.UnaryOp, ast.unaryop))):
            found.append(f"{where} the event name must be a fixed word, not built from data")
        if len(call.args) > 1:
            found.append(f"{where} pass values in extra={{...}}, not as message arguments")
        for keyword in call.keywords:
            if keyword.arg != "extra" or not isinstance(keyword.value, ast.Dict):
                continue
            for key, value in zip(keyword.value.keys, keyword.value.values):
                label = key.value if isinstance(key, ast.Constant) else ""
                private = [n for n in [str(label), *names_in(value)] if PRIVATE.search(n) and not MEASURE.search(n)]
                # str(exc) and exc.args quote whatever the other side sent.
                quoted = [n for n in ast.walk(value) if isinstance(n, ast.Call) and isinstance(n.func, ast.Name)
                          and n.func.id in {"str", "repr"}]
                if private or quoted:
                    found.append(f"{where} extra[{label!r}] may carry {private or 'the text of an error'}")
    return found


def test_logs_carry_no_transcripts_audio_tokens_or_provider_answers():
    """Never log transcripts, audio, tokens or a provider's error body."""
    violations = [v for module in BACKEND for v in log_violations(module.read_text(), module.name)]
    assert not violations, violations


def test_the_log_check_catches_what_it_is_for():
    bad = [
        'logger.info(f"done {user}")',
        'logger.info("done %s", user)',
        'logger.error("provider_error", extra={"body": response.text})',
        'logger.error("provider_error", extra={"error": str(exc)})',
        'logger.info("done", extra={"result": transcript})',
        'logger.info("signed_in", extra={"session": session_token})',
        'logger.info("done", extra={"seconds": audio_seconds, "words": payload["text"]})',
        'print("done")',
    ]
    assert all(log_violations(line) for line in bad), [line for line in bad if not log_violations(line)]
    good = [
        'logger.info("done", extra={"user_id": user["id"], "seconds": seconds})',
        'logger.warning("failed", extra={"error": exc.__class__.__name__, "status_code": response.status_code})',
        'logger.info("charged", extra={"audio_seconds": audio_seconds, "apple_token_revoked": revoked, "no_speech": not text})',
        'logger.info("answered" if sent else "not_configured", extra={"transaction_id": transaction_id})',
    ]
    assert not [v for line in good for v in log_violations(line)]


def test_the_service_runs_as_one_process():
    """Live sessions, rate limits and admin sign-ins are held in memory, so a
    second worker or instance would not see them. Move them out before adding one."""
    def text(path: str) -> str:
        return (ROOT / path).read_text()

    dockerfile, compose = text("backend/Dockerfile"), text("deploy/gcp-vm/docker-compose.yml")
    command = re.search(r"^CMD (.+)$", dockerfile, re.M).group(1)
    assert "uvicorn main:app" in command and "--workers" not in command and "gunicorn" not in command
    assert not re.search(r"^\s*(replicas|scale)\s*:", compose, re.M)
    assert len(re.findall(r"^  backend\w*:$", compose, re.M)) == 1
    # uvicorn reads this variable as --workers.
    for path in ("backend/Dockerfile", "deploy/gcp-vm/docker-compose.yml", "backend/.env.example"):
        assert "WEB_CONCURRENCY" not in text(path), path
    assert "gunicorn" not in text("backend/requirements.txt")


# Wording shown to users is English. What may be written in another script:
# the names of the languages a person can pick, and the sample sentence the
# onboarding demo types in Chinese.
OTHER_SCRIPT = re.compile(r"[Ѐ-ӿ֐-ۿऀ-๿぀-ヿ㐀-鿿가-힯]")
OTHER_SCRIPT_ALLOWED = {
    "VoiceType/Services/DictationPreferences.swift": r'^\s*case \.\w+: "[^"]+"$',
    "VoiceType/Views/OnboardingStage.swift": r"^\s*Line\(tokens: ",
}


def swift_strings_in_other_scripts() -> list:
    found = []
    for folder in ("VoiceType", "VoiceTypeKeyboard", "VoiceTypeKeyboardShared", "Shared"):
        for path in sorted((ROOT / folder).rglob("*.swift")):
            name = path.relative_to(ROOT).as_posix()
            allowed = OTHER_SCRIPT_ALLOWED.get(name)
            for number, line in enumerate(path.read_text().splitlines(), 1):
                code = re.sub(r"//.*$", "", line)
                literals = re.findall(r'"((?:[^"\\]|\\.)*)"', code)
                if any(OTHER_SCRIPT.search(s) for s in literals) and not (allowed and re.search(allowed, code)):
                    found.append(f"{name}:{number}")
    return found


def test_the_app_and_keyboard_speak_english():
    assert swift_strings_in_other_scripts() == []


def test_the_commands_in_agents_md_are_the_ones_ci_runs():
    agents = (ROOT / "AGENTS.md").read_text()
    pytest_command = "backend/.venv/bin/python -m pytest -q backend/tests tests"
    assert pytest_command in agents
    assert pytest_command in (ROOT / ".github/workflows/backend-tests.yml").read_text()
    scheme = re.search(r"xcodebuild test -project (\S+) -scheme (\S+)", agents)
    assert scheme and (ROOT / scheme.group(1)).exists()
    assert re.search(rf"^  {re.escape(scheme.group(2))}:$", (ROOT / "project.yml").read_text(), re.M)
