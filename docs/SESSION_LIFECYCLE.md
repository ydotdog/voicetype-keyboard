# Recording behavior

VoiceType requires iOS 26. The keyboard records each clip itself. The app keeps no
microphone open in the background: there is no session window, no session length
setting, no Live Activity and no Dynamic Island presentation. Those were removed
on 2026-12-04 together with the app-to-keyboard recording bridge.

## A clip

- Pressing the keyboard's microphone starts a clip. Letting go after 0.4 seconds
  or more finishes it (hold to talk); a shorter tap leaves it recording until the
  next tap.
- The microphone is open only during a clip. It is released as soon as the clip
  ends, the keyboard is dismissed, or the page that captures it stops hearing
  from the keyboard for 3.5 seconds. Nothing records between clips.
- Every clip has a 10-minute limit. A clip under 0.3 seconds is dropped without
  being sent.
- A clip still recording when the keyboard is dismissed is finished and
  transcribed to History rather than typed.
- The transcript is typed only into the text field the clip was started in, and
  only while the keyboard still has Full Access.

## When the keyboard cannot record

The keyboard records only with Full Access, a microphone permission granted in
VoiceType, and a signed-in session. Without the permission or the session its
microphone key is a Link into VoiceType, where Home shows the microphone state
and asks for the permission. Without Full Access the keyboard shows how to turn
it on. Opening VoiceType never starts a recording.

A capture that fails to start ends that clip with a notice; the microphone key
stays and the next press tries again.

## Recording feedback

During a clip the keyboard draws a waveform from the levels of the audio it is
capturing. Levels never leave the keyboard process. A stalled capture, finishing
a clip, loss of Full Access and disappearance reset the waveform. Reduce Motion
disables interpolation. Accessible labels explain each action.

## Failed recordings and History

Every unfinished or failed transcription has its own account-bound local audio
and metadata, keyed by the original request ID. Existing single-recording storage
migrates without changing that ID or the captured segment's offset. New recordings
can start while older failures remain in History, and a new success removes only
its own checkpoint.

History offers Retry and Delete per failed recording. One History retry runs at a
time, independently of a clip the keyboard is recording. Retry success is saved only to
History. The keyboard types only the transcript of a clip it recorded in the
current text field, so a retry cannot insert an older clip anywhere. The original request ID is
reused so a lost response can be recovered without duplicate charging.

Same-account authentication expiry hides and preserves pending recordings for
reauthentication. Explicit sign-out, deletion or switching accounts removes the
appropriate audio. Late results are ignored after cancellation or an account change.
Audio must have a durable checkpoint before upload; if storage prevents saving,
VoiceType keeps the source while the app remains open and reports the storage error.

## Verification scope

Executable tests drive the real keyboard controller with a fake microphone:
starting, finishing, hold to talk, short and silent clips, capture failure and
retry, loss of Full Access or of the text field before the result, dismissal
during a clip, and History retry, ownership and sign-out for saved clips.

These tests do not establish that WebKit capture works inside the extension on
every physical iPhone, nor behavior through phone-call interruptions or
Bluetooth route changes. Release validation must exercise those on a device.
