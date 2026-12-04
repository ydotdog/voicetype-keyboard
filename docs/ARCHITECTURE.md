# Architecture

## Flow

1. The iOS app signs the user in with Apple and sends the Apple identity token to the backend.
2. The backend verifies the Apple token, creates or updates a `users` row, and issues a JWT.
3. The user buys a consumable StoreKit credit pack.
4. The app purchases with `Product.PurchaseOption.appAccountToken`, using the backend user UUID.
5. The backend verifies the StoreKit signed transaction, checks the product, checks the bundle id, checks `appAccountToken`, and writes a credit ledger entry.
6. The user allows the microphone once in the containing app. The app copies the sign-in session into an App Group Keychain item for the keyboard.
7. In another app, the user presses the VoiceType keyboard's microphone to start a clip and taps again, or lets go after holding, to finish it. The keyboard records the clip itself; the app is not running and nothing records between clips.
8. The keyboard sends the clip to `/v1/transcriptions` (or, in Live mode, streams 24 kHz PCM over WebSocket to `/v1/realtime/transcriptions` while writing the local AAC clip as a fallback).
9. The backend checks the user's balance, calls OpenAI, calculates the model cost, writes the transcription row, and writes a debit ledger entry.
10. The keyboard inserts the transcript into the active text field and stores it in the App Group for History. A clip whose upload failed, or that iOS interrupted, is adopted by the app into History, where it can be retried or deleted.

## User Accounting

The backend can use one OpenAI provider account/API key for all users. That does not mean usage is mixed.

User separation is enforced by:

- `users.id` as the account boundary.
- `credit_ledger.user_id` on every credit and debit.
- StoreKit `appAccountToken` matching `users.id`.
- Idempotent `credit_ledger.source_id` values, such as `storekit:<transaction_id>` and `transcription:<transcription_id>`.
- Re-checking balance inside a database transaction before writing transcription debits.
- Row-level user locks in Postgres during purchase and debit writes.

`OPENAI_PROVIDER_ACCOUNT_ID` is stored on each transcription. If the business later moves to multiple OpenAI accounts or regional providers, historical cost attribution still has a provider account label.

## Credit Policy

Credits do not expire. Credits are integer units, currently scaled as `1 USD = 1,000,000 credits`. The existing ledger column names retain `usd_micros` for compatibility, but API payloads expose credit-unit fields and user-facing UI displays credits. The ledger model records balance as the sum of immutable entries rather than a mutable number on the user row, so audits and refunds are straightforward.

Transcription debits start from raw OpenAI model cost and apply `COST_MARKUP_BPS`. The production default assumes the standard App Store commission and a 20% target profit margin:

```text
retail multiplier = 1.20 / (1 - 0.30) = 1.7142857
COST_MARKUP_BPS = 7143
```

If the Apple developer account is approved for the App Store Small Business Program, the 15% commission version is:

```text
retail multiplier = 1.20 / (1 - 0.15) = 1.4117647
COST_MARKUP_BPS = 4118
```

Actual proceeds can vary by storefront because Apple may account for taxes, foreign exchange, and local price equalization before remitting developer proceeds. Treat the markup as the default operating target, then reconcile it against App Store financial reports after launch.

Recommended ledger entry types:

- `storekit_purchase`: consumable credit purchase.
- `transcription`: model usage debit.
- `dev_credit`: local development only.
- Future: `refund`, `manual_adjustment`, `promo_credit`.

## StoreKit Security

Production defaults are strict:

- `STOREKIT_VERIFICATION_MODE=strict`
- `ALLOW_UNVERIFIED_STOREKIT_JWS=false`
- `REQUIRE_STOREKIT_APP_ACCOUNT_TOKEN=true`

The backend uses Apple's App Store Server Library to verify transaction signatures. Local unverified decoding exists only for StoreKit/Xcode development when explicitly enabled.

## Scaling

The API is stateless apart from Postgres, so the first scale step is horizontal API workers behind a load balancer.

The design does not need to be rewritten for higher user volume:

- JWT auth avoids server-side session storage.
- Postgres holds users, transactions, transcriptions, and ledger entries.
- Transaction ids and ledger source ids are unique, making retries safe.
- Balance checks happen in database transactions.
- Retail credit balances remain per-user even though the backend may use one shared OpenAI provider account.
- API workers can scale independently.
- Audio is streamed to OpenAI and not stored by default, reducing storage pressure and privacy exposure.

Scale-up path:

1. Run Postgres with automated backups and point-in-time recovery.
2. Run 2+ backend instances with `DATABASE_POOL_MAX_SIZE` sized to database capacity.
3. Move rate limiting to Redis, Caddy, or the load balancer before running multiple API workers. The built-in limiter is intentionally in-process for the single-VM v1 deployment.
4. Put the backend behind HTTPS with request size limits matching `MAX_AUDIO_BYTES`.
5. Add metrics for auth errors, purchase grants, transcription costs, 402 insufficient-credit responses, OpenAI latency, and StoreKit verification failures.
6. Add a background queue only if uploads or OpenAI latency require async job handling. The current synchronous path is simpler for v1.
7. Add read replicas or ledger partitioning only after Postgres write volume proves it is needed.

## Keyboard Constraints

VoiceType requires iOS 26. The keyboard records by itself, so dictating does not switch apps. A keyboard extension still cannot open the microphone through `AVAudioSession`; `KeyboardWebVoiceCapture` instead hosts a near-invisible `WKWebView` whose page calls `getUserMedia`, and WebKit captures under the microphone permission already granted to VoiceType. The page posts mono 16-bit PCM to `KeyboardClipWriter`, which writes an AAC clip; `KeyboardLocalDictation` sends it with the shared `BackendClient`, using the session the app copies into an App Group Keychain item (`KeyboardCredentialStore`), and the keyboard inserts the transcript itself. In Live mode, `KeyboardLocalDictation` also opens a `LiveTranscriptionSession` WebSocket and feeds `LivePCMConverter` (24 kHz mono s16le in 100 ms / 4,800-byte frames) while writing the local AAC clip in parallel; partials are typed straight into the text field and replaced by the final transcript (or removed on failure, no speech, or discard), and any Live failure falls back to uploading the AAC clip with the Upload model, the same request ID, and 40 s patience. Pressing the mic starts a clip: letting go after 0.4 seconds or more finishes it (hold to talk), a shorter tap leaves it recording until the next tap. The clip sits in `KeyboardClipInbox` until its transcript arrives; if the upload fails or iOS ends the keyboard, the app adopts it into History, where Retry reuses the request ID. Mode and model follow Settings.

This relies on WebKit behaviour Apple does not document for keyboards. The keyboard records only with Full Access, a granted microphone permission and a signed-in session. Without one of them its microphone key is a Link into VoiceType, where the user signs in and allows the microphone. A capture that fails to start ends that clip with a notice and can be tried again. There is no other recording path: the app has no background audio mode, no recording bridge to the keyboard, no Live Activity and no session length.
