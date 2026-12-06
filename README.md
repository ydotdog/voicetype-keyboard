# VoiceType

A pay-as-you-go dictation keyboard for iOS 26: press the keyboard's microphone
in any text field, speak, and the text is typed. No subscription; people buy
credit packs and pay for the audio they transcribe.

- `VoiceType/` — the app: sign-in, microphone permission, credit packs, History, settings.
- `VoiceTypeKeyboard/` — the keyboard extension; it records each clip itself.
- `VoiceTypeKeyboardShared/`, `Shared/` — code and App Group state both use.
- `backend/` — FastAPI service: Apple sign-in, purchase verification, credit ledger, transcription.
- `deploy/gcp-vm/` — how the service runs in production. `website/` — the public pages.
- `tests/`, `backend/tests/`, `VoiceTypeTests/`, `VoiceTypeKeyboardTests/` — the checks.

## Run it

    cd backend && python3 -m venv .venv && .venv/bin/pip install -r requirements-dev.txt
    cp .env.example .env && .venv/bin/uvicorn main:app --reload

    xcodegen generate && open VoiceType.xcodeproj    # scheme: VoiceType

How to check a change, and the rules to keep, are in [AGENTS.md](AGENTS.md).

