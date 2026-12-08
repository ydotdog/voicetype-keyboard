# Release checklist

What a person still has to do or see before VoiceType is submitted. Anything a
test can prove is in the test suites, not here. Tick an item only for the exact
build being submitted; earlier builds prove nothing about this one.

## On a physical iPhone (and once on iPad)

- [ ] Add the keyboard, allow the microphone and Full Access, dictate into a
  third-party app: text appears in the field the clip started in. The app is
  never opened while dictating.
- [ ] Live: text appears while speaking, the final text replaces the draft, a
  silent or discarded clip takes the draft back, a clip that fails after its
  audio was charged keeps the text already typed and is saved in History, and
  the ledger shows one Live charge. Switch field mid-clip: nothing is typed in
  the new field and the text is in History. Watch memory in the keyboard with
  Live running.
- [ ] Microphone denied then allowed, Full Access off, secure text fields, apps
  that do not allow custom keyboards: each shows what to do next.
- [ ] A phone call, Siri, a Bluetooth route change and locking the phone during
  a clip; rapid start/stop; dismissing the keyboard mid-clip (the clip is
  finished and lands in History).
- [ ] Lose the connection mid-transcription: the recording is in History, retry
  charges once. Sign out, switch account: the previous account's recordings,
  history and balance are gone from the app and the keyboard.
- [ ] Low Data Mode: the keyboard uploads instead of using Live.
- [ ] Real Apple sign-in, account deletion, sign in again: no second welcome
  credit, the deleted session is rejected.
- [ ] All three sandbox packs; cancelled and pending purchases; relaunch during
  a purchase.
- [ ] Refund and reversal in sandbox: only the unspent share is taken back, the
  balance never goes below zero, a reversal restores it. Delete an account that
  bought a pack, request a refund: the server still answers Apple.
- [ ] Charging: a silent clip is charged and says "No speech detected — audio
  still charged"; a cancelled Live clip is charged for the seconds sent; a Live
  clip that falls back to upload is charged once, the dearer of the Live audio
  and the upload: the ledger shows the Live seconds and then an upload line for
  only the difference, which can be zero, so together they add up to that one
  price, not to two full charges; a provider failure is not charged.
- [ ] Restart the server during a Live clip: the audio sent appears in the
  ledger as "Live transcription (interrupted)" and the container stops within
  seconds with exit code 0.

## Server

- [ ] Deploy the backend from this tree (see OPERATIONS) and confirm
  `/health/ready` is all true.
- [ ] Set `APP_STORE_SERVER_ISSUER_ID`, `APP_STORE_SERVER_KEY_ID` and the key
  (In-App Purchase key "VoiceType Server", created 2026-12-05, Key ID in the file name under
  `~/.appstoreconnect/private_keys/`). Without it Apple decides refunds without
  knowing how much of a pack was used.
- [ ] Request an Apple TEST notification and see it arrive.
- [ ] Set `STOREKIT_SANDBOX_CREDIT_USERS=*` and `STOREKIT_SANDBOX_CREDIT_ALL_UNTIL`
  to a date about two weeks out before submitting, so App Review's purchases
  add credit; `/health/ready` shows the date. It ends by itself on that date;
  set the list back to the owner's account ID once the build is approved. Then
  check a sandbox purchase from an unlisted account says "Test purchase
  completed. Test purchases don't add credit."
- [ ] Keep `STOREKIT_ACCEPTED_ENVIRONMENTS=SANDBOX,PRODUCTION` after launch;
  TestFlight and App Review always use the sandbox.
- [ ] Publish the privacy and support pages rebuilt from `docs/PRIVACY_POLICY.md`
  and `docs/SUPPORT.md` before submitting; they disclose Live and the
  provider's 30-day retention.
- [ ] There is no alert for provider errors, provider balance or failed refund
  notifications. Decide whether to launch without one.

## App Store Connect

- [ ] The Account Holder accepts the updated Paid Applications Schedule
  (Business); purchases cannot be reviewed without it.
- [ ] Pricing and Availability: every country or region except China mainland,
  for the app and the three credit packs.
- [ ] Upload the build, wait for processing, attach it to the version. Read the
  version, build and purchase states from App Store Connect itself.
- [ ] Add the Small, Medium and Large packs to the same first submission.
- [ ] Upload the screenshots in `docs/app-store-screenshots/`; re-render with
  `scripts/render_store_screenshots.sh` if the pictured screens changed.
- [ ] Paste `docs/APP_REVIEW_NOTES_SUBMISSION.txt`. It must describe this build:
  iOS 26, recording inside the keyboard, no background audio. It discloses that
  the keyboard records through a web view, which Apple may question. No demo
  video is attached (owner's decision, 2026-12-05).
- [ ] Review the submission, submit, keep manual release.
