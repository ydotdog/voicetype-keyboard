# App Review Notes

The reviewer-facing text is in [APP_REVIEW_NOTES_SUBMISSION.txt](APP_REVIEW_NOTES_SUBMISSION.txt).
It was rewritten on 2026-12-04 for the working tree, which requires iOS 26, records
inside the keyboard only, and no longer has background audio, the **Turn on
keyboard mic** session, a session length or a Live Activity. It does not describe
any build already in TestFlight. Company website links use the VoiceType section
of `apeonwheels.com`.

## Source-checked review flow

1. Sign in with Apple and confirm enough credit for a short transcription.
2. On Home, allow the microphone.
3. Add the VoiceType keyboard in system Settings and enable Allow Full Access.
4. In an editable Apple Note, select VoiceType, tap its microphone, speak, and
   tap the waveform to finish. Keep the same text field open until the
   transcription is inserted. The app is never opened during dictation.
5. Return to VoiceType and check History.

Recorded clips, selected languages and vocabulary hints are sent through
VoiceType's server to OpenAI. Settings → Transcription mode & model (and Home)
offers After recording, Streaming (default) and Live, and the keyboard follows
it. With Live on, the keyboard streams the active clip's audio over WebSocket
through VoiceType's server to OpenAI's Realtime API while the user speaks;
nothing is recorded or sent between clips, and Live falls back to uploading the
clip with the Upload model if needed. Full Access is needed for the shared
sign-in session and settings and for sending the clip. Text typed in the host
app is not uploaded by the keyboard.

Two things are unverified: in-keyboard capture (including Live WebSocket
streaming and memory headroom alongside the hidden web view) has not been
confirmed on a physical iPhone with this working tree, and App Review's position
on a keyboard recording through a web view is unknown. The app no longer
declares the audio background mode, so guideline 2.5.4 no longer applies.

## Evidence and release checks — not reviewer-facing copy

- [ ] Verify the exact build selected in App Store Connect, including its physical
  in-keyboard recording and text insertion. The source baseline alone does
  not prove a particular installed build works.
- [ ] Record the required demonstration using the exact submission build. Include
  allowing the microphone in VoiceType, Notes in the foreground, clip recording
  and inserted text. Record device model, OS, app version and build.
  Add a verified attachment or accessible link, then replace the pending paragraph
  in the submission text. No demonstration file has been supplied for this draft.
- [ ] Repeat the flow on iPad, the device family involved in the previous review.
- [ ] Verify current welcome credit and review access on the deployed backend.
  Do not promise a grant value or purchase-free testing based on source defaults.
- [ ] Confirm the consumable products, their review screenshots and their
  association with the app submission in App Store Connect. Verify sandbox
  purchase, delivery and account-specific reconciliation separately.
- [ ] Confirm the company privacy and support pages are deployed and accessible
  before saving their URLs in App Store Connect.
- [ ] Verify Live transcription inside the keyboard on a physical device
  (including memory headroom with WebKit capture and WebSocket together), and
  republish the company privacy page from `docs/PRIVACY_POLICY.md` before
  submitting, since it discloses Live and OpenAI's up-to-30-day Realtime
  retention.

Preparing metadata and attachments does not constitute App Review submission.
