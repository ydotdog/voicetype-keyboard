# VoiceType Privacy Policy

_Last updated: 2026-12-07_

VoiceType is provided by Apeonwheels Inc. ("we"). The app turns your speech into text. This policy explains what
we collect, why, who processes it, and how you can delete it.

Public URL: https://apeonwheels.com/voicetype/privacy/

## Summary

- The microphone is on only while you dictate. Nothing is recorded between clips.
- **We do not keep your audio.** Our server passes each clip to an AI transcription
  provider and discards it. How long a provider keeps what it receives is set by
  that provider's own policy, described under "AI transcription providers".
- What you type on the VoiceType keyboard goes straight into the text field. It is
  never stored or sent.
- We do **not** track you across other apps or websites, show ads, or sell your data.
- You can delete your account in the app at any time (Settings → Delete account).

## What we collect and why

| Data | Why | Linked to you | Kept by us |
| --- | --- | --- | --- |
| Apple account identifier and email (from Sign in with Apple) | Create and sign in to your account | Yes | Until you delete your account |
| Name (only if you choose to share it at sign-in) | Identify your account | Yes | Until you delete your account |
| Audio you record | Turn your speech into text | Yes, in transit | Not kept. Our server holds a clip only while it is being transcribed. A clip that could not be transcribed stays on your device until you retry or delete it |
| Language choices, transcription model, and up to 50 recent vocabulary words sent with a clip | Improve recognition of the words you use | Yes, in transit | Not kept on our server. Saved on your device |
| Transcribed text | Return it to you, and return the same result without a second charge if your device retries | Yes | Until you delete your account. History in the app is stored on your device |
| Clip length, model, cost, and credit balance records | Charge the right amount and show your balance | Yes | Until you delete your account |
| Purchase records (App Store transaction data) | Verify credit purchases, prevent duplicate grants, handle refunds | Yes | Until you delete your account. For packs bought in the 90 days before deletion, the App Store transaction identifier, pack size, and unused amount are kept for 90 days more, without your account |
| Operational logs: account and transaction identifiers, event times, clip length, cost. No audio, transcript text, or email | Operate, secure, and troubleshoot the service | Yes, when identifiers are present | Until logs rotate or are deleted |
| Keyed hash of your Apple account identifier and the time of the welcome-credit grant | Stop the welcome credit from being claimed again after account deletion | Pseudonymous | Kept after account deletion while the welcome-credit program operates |

We never ask for your Apple password. Sign in with Apple lets you hide your email
with Apple's private relay; we support that.

## How dictation works

You allow the microphone once in VoiceType. After that the VoiceType keyboard
records a clip itself, inside the app you are typing in. It records only from the
moment you press its microphone to the moment the clip ends: when you tap to
finish, let go after holding, dismiss the keyboard, or reach the 10-minute clip
limit. Nothing is recorded between clips, and the microphone is not kept open in
the background.

The clip is sent over an encrypted connection to our server, which forwards it to
an AI transcription provider solely to produce the text. The text comes back to
the keyboard, which inserts it into the text field where you started the clip. If
you move to a different text field during the clip, the finished text is not
typed into the new field; it is saved in History in the app instead.

You choose how a clip becomes text in Settings → Transcription mode & model:

- **After recording** and **Streaming** upload the clip after it finishes.
- **Live** streams the clip's audio while you speak, so text appears before you
  finish. Audio that Live has already sent is processed and charged however the
  clip ends, including when you cancel it. If Live cannot finish a clip, for
  example because the connection drops, the recording is also uploaded so you
  still get your text. Live uses about 3 MB of
  data per minute and is not used in Low Data Mode.

A clip that could not be transcribed is saved in VoiceType's private storage on
your device and appears in History, where you can retry or delete it. It is
removed after it is transcribed, when you delete it, when you sign out, or when
you delete your account.

## AI transcription providers

VoiceType does not run its own speech recognition. Your clip, your language
choices, and your vocabulary hints are sent to an AI provider to be transcribed.

**We do not keep your audio.** What a provider does with the data it receives,
including how long it keeps it, is governed by that provider's own policy, not by
us. We use providers' paid API services, and we choose providers whose terms say
that API data is not used to train their models by default.

Current provider:

- **OpenAI** (United States). OpenAI's
  [API data policy](https://developers.openai.com/api/docs/guides/your-data)
  states, as of the date above:
  - **After recording** and **Streaming** use OpenAI's audio transcription API.
    OpenAI states that it does not retain data sent to this API for abuse
    monitoring.
  - **Live** uses OpenAI's Realtime API. OpenAI states that it may retain data
    sent through this API for up to 30 days for abuse monitoring, after which it
    is deleted.
  - OpenAI states that it does not use API data to train its models unless the
    customer opts in. We have not opted in.

We may add or change providers. Before your audio is sent to a new provider, we
will name it here and in the app. Each provider's retention follows that
provider's policy, and we will link to it in this section.

## Other third parties

- **Apple** — Sign in with Apple (authentication) and the App Store (purchases
  and refunds). If you ask Apple to refund a credit pack, Apple may ask us how
  much of it was used. We answer with the share of the pack that was used and
  whether the purchase was delivered, so that Apple can decide the refund. We
  send Apple no audio, transcripts, or other content.
- **Google Cloud** — hosts our server and account database in the United States.

We do not integrate advertising or analytics SDKs.

## Microphone and Full Access

- **Microphone:** the keyboard uses the microphone only while a clip you started
  is recording. Only those clips are sent for transcription.
- **Keyboard Full Access:** iOS requires Full Access before a keyboard can use
  the network or the microphone. VoiceType needs it to record your clip, send it
  for transcription, and read your sign-in session and dictation settings. With
  Full Access on, the VoiceType keyboard is a dictation keyboard with no letter
  keys. With Full Access off, it is a typing keyboard that has no network access
  and cannot dictate. Either way, VoiceType does not store or send what you type
  or the text already in a field. It reads the clipboard only when you tap Paste.

## Language preferences and personal vocabulary

Your language choices, transcription mode and model, and vocabulary are saved on
your device. You can add names and phrases, or save the spellings suggested when
you correct a transcript in History. When you save a fix for a misheard form, the
app remembers that form and replaces it in new transcripts on this device;
misheard forms are never sent to our server or a provider. We do not learn from
text you type in other apps. Up to 50 recent vocabulary words accompany each clip
as recognition hints; they are not stored on our server as a profile. You can
turn off suggestions, remove words, or clear the vocabulary in Settings.
Corrections you make in History are local edits.

## Storage on your device

History (up to the 100 most recent transcripts), your balance, and your dictation
settings are stored on your device in storage shared between the app and its
keyboard. Your sign-in session is stored in the device Keychain, shared only with
the VoiceType keyboard; your account ID and the email address shown in Settings
are kept in the app's own storage while you are signed in. Signing out or
deleting your account removes the session, History, and saved recordings from
the device. If your session expires by itself, History and saved recordings stay
on the device so that signing in to the same account brings them back; signing
in to a different account removes them. History and settings can be part of a backup of your device that you make with
Apple (iCloud or a computer). Saved recordings are kept out of backups, and
your sign-in session cannot be restored to another device.

## Data retention and deletion

Your account data is kept until you delete your account. To delete it:

1. Open VoiceType.
2. Go to **Settings → Delete account**.
3. Confirm.

This removes your user record, remaining credit, transcripts, and purchase
records from our service (except as described below), and revokes the app's Sign in with Apple grant.
Deletion cannot be undone and does not refund purchases; refunds are handled by
Apple. Restricted disaster-recovery backups may hold earlier copies until those
backups are replaced; they are not used to operate a deleted account. Operational
logs may contain account and transaction identifiers until they rotate.

If you bought a credit pack in the 90 days before deleting your account, we keep
that pack's App Store transaction identifier, its size, and how much of it was
unused, for 90 days after deletion. Apple may ask us how much of a pack was used
when a refund is requested, and this lets us answer. The record is not linked to
your account, Apple identifier, email, or any content, and is then deleted.

To stop the welcome credit from being claimed repeatedly, we keep a keyed hash of
your Apple account identifier and the grant time after deletion. It contains no
raw Apple identifier, email, name, or VoiceType account identifier, cannot
restore your account or content, and is not used for advertising or tracking.

## Purchases and refunds

Credit packs are bought through the App Store. We receive the transaction record,
not your payment details. Refunds are requested from and decided by Apple. Credit
is spent as you dictate, so we ask Apple to refund the part of a pack that has
not been used. While a refund request is open, the credit it covers cannot be
spent. When Apple refunds a pack, the refunded credit is removed from your
balance. Your balance never goes below zero, and we never charge a payment method
automatically. If Apple reverses a refund, the removed credit is restored.

## Security

We use encrypted connections between the app, our server, and transcription
providers. Access to account data and backups is restricted to authorized service
administration. Network services necessarily receive connection information such
as an IP address when you connect. No transmission or storage system can be
guaranteed completely secure.

## Children

VoiceType is not directed to children under 13 and does not knowingly collect
their data.

## Changes

We may update this policy. Material changes will be reflected by the "Last
updated" date above.

## Contact

Questions or requests: **kyleqi@apeonwheels.com**
