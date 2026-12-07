# VoiceType

iOS 26 dictation keyboard (SwiftUI app + UIKit keyboard extension) and the FastAPI
service that transcribes and bills. Limits, prices, defaults and wire formats live
in code and are pinned by tests; this file holds only what a test cannot check.

## Check your work

    backend/.venv/bin/python -m pytest -q backend/tests tests
    xcodegen generate   # only after adding or removing files
    xcodebuild test -project VoiceType.xcodeproj -scheme VoiceType -destination 'platform=iOS Simulator,name=iPhone 17 Pro'

A fix is not done until its failure path has a test that fails without it: the
caller going away mid-request, the same request arriving twice, storage refusing
a write, the account changing while work is in flight.

## Code carries no comments

Write no comments in code: no `#`, `//`, `///`, `/* */` or `<!-- -->` in
Swift, Objective-C, Python, shell, YAML, HTML, CSS or JavaScript. Python
docstrings may stay. `tests/test_no_comments.py` checks every tracked file.

## Rules no test enforces

- People pay for what they use and nothing else. Audio the provider processed is
  charged, once. The only free credit is the one-time welcome credit.
- A retry reuses the clip's request ID. The server, not the app, decides whether
  a clip was already transcribed or charged.
- Never log transcripts, audio, tokens or a provider's error body.
- One account's audio, text, credit or session must never reach another account,
  including across sign-out and account switch on the same device.
- The service runs as one process: Live sessions and rate limits are held in
  memory. Do not add workers or instances without moving them out first.
- Wording shown to users is English. The app is not offered in China mainland.
- Deploying, publishing a page, uploading a build and committing are the
  owner's call. Privacy policy, support page, store text and review notes in
  `docs/` are what users and Apple read: when behaviour they describe changes,
  change them in the same piece of work.
