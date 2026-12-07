"""Behavioral regression coverage for account, purchase and transcription failures."""

import asyncio
import io
from datetime import datetime, timedelta, timezone

import httpx
import pytest
from fastapi import HTTPException, UploadFile
from fastapi.testclient import TestClient

from test_billing import auth, fake_jws, load_main, load_production_main


def fund(client, user, amount=1_000_000):
    response = client.post(
        "/v1/billing/dev-credit", headers=user["headers"],
        json={"amount_usd_micros": amount},
    )
    assert response.status_code == 200, response.text


def transcribe(client, user, audio=b"fake audio"):
    return client.post(
        "/v1/transcriptions", headers=user["headers"],
        data={"audio_seconds": "1"}, files={"file": ("clip.m4a", audio, "audio/m4a")},
    )


def test_random_authorization_headers_cannot_bypass_signin_limit(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    main.AUTH_RATE_LIMIT_PER_WINDOW = 1
    with TestClient(main.app) as client:
        first = client.post("/v1/auth/apple", headers={"Authorization": "Bearer random-1"}, json={"identity_token": "dev:alice"})
        second = client.post("/v1/auth/apple", headers={"Authorization": "Bearer random-2"}, json={"identity_token": "dev:bob"})
    assert first.status_code == 200
    assert second.status_code == 429


def test_new_session_token_uses_same_account_rate_limit(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    main.BILLING_RATE_LIMIT_PER_WINDOW = 1
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = main.decode_session_token(user["payload"]["token"])
        payload["jti"] = "another-login"
        another_token = main.jwt.encode(payload, main.JWT_SECRET, algorithm="HS256")
        first = client.get("/v1/billing/products", headers=user["headers"])
        second = client.get("/v1/billing/products", headers={"Authorization": f"Bearer {another_token}"})
    assert first.status_code == 200
    assert second.status_code == 429


def test_session_without_expiration_is_rejected(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = main.decode_session_token(user["payload"]["token"])
        payload.pop("exp")
        token = main.jwt.encode(payload, main.JWT_SECRET, algorithm="HS256")
        response = client.get("/v1/me", headers={"Authorization": f"Bearer {token}"})
    assert response.status_code == 401


@pytest.mark.parametrize("changes", [
    {"revocationDate": 123456789}, {"quantity": 2}, {"type": "Auto-Renewable Subscription"},
])
def test_unusable_storekit_transaction_does_not_grant_credit(tmp_path, monkeypatch, changes):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        transaction = {
            "productId": "com.kyleqi.voicetype.credits.small", "transactionId": "tx-rejected",
            "bundleId": main.APPLE_BUNDLE_ID, "appAccountToken": user["payload"]["user"]["id"],
            **changes,
        }
        response = client.post("/v1/billing/storekit/transactions", headers=user["headers"], json={"signed_transaction": fake_jws(transaction)})
        balance = client.get("/v1/me", headers=user["headers"])
    assert response.status_code == 400
    assert balance.json()["balance"]["balance_usd_micros"] == 0


def test_strict_storekit_never_trusts_unsigned_local_transaction(tmp_path, monkeypatch):
    main = load_production_main(tmp_path, monkeypatch)
    main.APPLE_STOREKIT_ENVIRONMENT = "XCODE"
    main.STOREKIT_ACCEPTED_ENVIRONMENTS = "XCODE,LOCAL_TESTING,PRODUCTION,SANDBOX"
    forged = fake_jws({"environment": "Xcode", "bundleId": main.APPLE_BUNDLE_ID, "transactionId": "fake"})
    with pytest.raises(HTTPException) as error:
        main.verify_storekit_payload(forged)
    assert error.value.status_code == 401


def test_invalid_storekit_environment_configuration_fails_closed(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    main.STOREKIT_ACCEPTED_ENVIRONMENTS = "PRODCUTION"
    with pytest.raises(HTTPException) as error:
        main.ensure_storekit_environment_allowed("Production")
    assert error.value.status_code == 403


def test_non_object_storekit_payload_is_a_bad_request(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with pytest.raises(HTTPException) as error:
        main.decode_unverified_storekit_payload(fake_jws(["not", "a", "transaction"]))
    assert error.value.status_code == 400


@pytest.mark.parametrize("provider_payload", [
    None, {"text": []}, {"text": "ok", "usage": [1]},
    {"text": "ok", "usage": {"input_tokens": -5}},
    {"text": "ok", "usage": {"input_tokens": "broken"}},
])
def test_bad_provider_results_release_credit_and_do_not_charge(tmp_path, monkeypatch, provider_payload):
    main = load_main(tmp_path, monkeypatch)
    async def provider(*args, **kwargs):
        return provider_payload
    monkeypatch.setattr(main, "transcribe_audio", provider)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        fund(client, user)
        response = transcribe(client, user)
        balance = client.get("/v1/me", headers=user["headers"])
    assert response.status_code == 502, response.text
    # Only a silent clip carries a code; the app keeps these clips for retry.
    assert "code" not in response.json()
    assert balance.json()["balance"]["balance_usd_micros"] == 1_000_000
    with main.db() as conn:
        assert conn.execute("SELECT COUNT(*) FROM credit_reservations").fetchone()[0] == 0
        assert conn.execute("SELECT COUNT(*) FROM transcriptions").fetchone()[0] == 0


@pytest.mark.parametrize("text", ["", " \n "])
def test_silent_clip_reports_no_speech_instead_of_an_outage(tmp_path, monkeypatch, text):
    main = load_main(tmp_path, monkeypatch)
    async def provider(*args, **kwargs):
        return {"text": text}
    monkeypatch.setattr(main, "transcribe_audio", provider)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        fund(client, user)
        response = client.post(
            "/v1/transcriptions", headers={**user["headers"], "Idempotency-Key": "silent-clip"},
            data={"audio_seconds": "1"}, files={"file": ("clip.m4a", b"fake audio", "audio/m4a")},
        )
        balance = client.get("/v1/me", headers=user["headers"])
    assert response.status_code == 422, response.text
    assert response.json() == {"detail": "No speech was detected in this recording. The audio was still processed and charged.", "code": "no_speech"}
    # The provider processed the audio, so the clip is charged once and saved.
    charged = 1_000_000 - balance.json()["balance"]["balance_usd_micros"]
    assert charged > 0
    with main.db() as conn:
        assert conn.execute("SELECT COUNT(*) FROM credit_reservations").fetchone()[0] == 0
        assert [tuple(row) for row in conn.execute("SELECT transcript, cost_usd_micros FROM transcriptions")] == [("", charged)]
    # A retry of the same clip is answered the same way and is not charged again.
    with TestClient(main.app) as client:
        again = client.post(
            "/v1/transcriptions", headers={**user["headers"], "Idempotency-Key": "silent-clip"},
            data={"audio_seconds": "1"}, files={"file": ("clip.m4a", b"fake audio", "audio/m4a")},
        )
        after = client.get("/v1/me", headers=user["headers"])
    assert (again.status_code, again.json()["code"]) == (422, "no_speech")
    assert 1_000_000 - after.json()["balance"]["balance_usd_micros"] == charged
    with main.db() as conn:
        assert conn.execute("SELECT COUNT(*) FROM transcriptions").fetchone()[0] == 1


def test_other_unprocessable_requests_are_not_reported_as_silence(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    async def provider(*args, **kwargs):
        raise AssertionError("invalid settings must not reach the provider")
    monkeypatch.setattr(main, "transcribe_audio", provider)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        fund(client, user)
        response = client.post(
            "/v1/transcriptions", headers=user["headers"],
            data={"audio_seconds": "1", "preferred_languages": '["invalid"]'},
            files={"file": ("clip.m4a", b"fake audio", "audio/m4a")},
        )
    assert response.status_code == 422, response.text
    assert "code" not in response.json()


def test_provider_timeout_releases_credit_and_returns_retryable_error(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    async def provider(*args, **kwargs):
        raise httpx.ReadTimeout("provider stalled")
    monkeypatch.setattr(main, "transcribe_audio", provider)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        fund(client, user)
        response = transcribe(client, user)
        balance = client.get("/v1/me", headers=user["headers"])
    assert response.status_code == 502
    assert balance.json()["balance"]["balance_usd_micros"] == 1_000_000


def test_expired_hold_cannot_spend_funds_reserved_by_another_request(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    async def provider(*args, **kwargs):
        with main.db() as conn:
            uid = conn.execute("SELECT id FROM users").fetchone()[0]
            expired = (datetime.now(timezone.utc) - timedelta(hours=2)).isoformat()
            conn.execute("UPDATE credit_reservations SET created_at = ?", (expired,))
            main.reserve_credit(conn, user_id=uid, amount_usd_micros=20_000, kind="another_request")
        return {"text": "ok", "usage": {"input_tokens": 1_000, "output_tokens": 100}}
    monkeypatch.setattr(main, "transcribe_audio", provider)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        fund(client, user, 20_000)
        response = transcribe(client, user)
    assert response.status_code == 200, response.text
    assert response.json()["charge"]["cost_usd_micros"] == 0
    assert response.json()["balance"]["balance_usd_micros"] == 0
    with main.db() as conn:
        assert main.ledger_balance_for_user(conn, user["payload"]["user"]["id"]) == 20_000
        assert conn.execute("SELECT COUNT(*) FROM credit_reservations").fetchone()[0] == 1


def test_transcription_cancellation_releases_credit(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    async def provider(*args, **kwargs):
        raise asyncio.CancelledError()
    monkeypatch.setattr(main, "transcribe_audio", provider)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        fund(client, user)
        with main.db() as conn:
            account = dict(conn.execute("SELECT * FROM users").fetchone())
        file = UploadFile(filename="clip.m4a", file=io.BytesIO(b"fake audio"))
        with pytest.raises(asyncio.CancelledError):
            asyncio.run(main.create_transcription(user=account, file=file, audio_seconds=1))
        balance = client.get("/v1/me", headers=user["headers"])
    assert balance.json()["balance"]["balance_usd_micros"] == 1_000_000


def test_account_deleted_during_transcription_returns_unauthorized(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    async def provider(*args, **kwargs):
        with main.db() as conn:
            conn.execute("DELETE FROM users")
        return {"text": "ok"}
    monkeypatch.setattr(main, "transcribe_audio", provider)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        fund(client, user)
        response = transcribe(client, user)
    assert response.status_code == 401


def test_oversized_audio_never_reaches_provider(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    main.MAX_AUDIO_BYTES = 8
    async def provider(*args, **kwargs):
        pytest.fail("Oversized audio reached the provider")
    monkeypatch.setattr(main, "transcribe_audio", provider)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        response = transcribe(client, user, audio=b"x" * 9)
        early_response = transcribe(client, user, audio=b"x" * 70000)
    assert response.status_code == 413
    assert early_response.status_code == 413


def test_failed_apple_revocation_preserves_account_for_retry(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    attempts = []
    def revoke(token):
        attempts.append(token)
        return len(attempts) > 1
    monkeypatch.setattr(main, "revoke_apple_token", revoke)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        fund(client, user)
        with main.db() as conn:
            conn.execute("UPDATE users SET apple_refresh_token = ?", ("refresh-alice",))
        failed = client.delete("/v1/account", headers=user["headers"])
        still_present = client.get("/v1/me", headers=user["headers"])
        succeeded = client.delete("/v1/account", headers=user["headers"])
        removed = client.get("/v1/me", headers=user["headers"])
    assert failed.status_code == 503
    assert still_present.json()["balance"]["balance_usd_micros"] == 1_000_000
    assert succeeded.status_code == 200
    assert succeeded.json()["apple_token_revoked"] is True
    assert removed.status_code == 401
    assert attempts == ["refresh-alice", "refresh-alice"]


@pytest.mark.parametrize("code_user, expected_status", [("alice", 200), ("bob", 401)])
def test_apple_code_exchange_is_bound_to_identity_user(tmp_path, monkeypatch, code_user, expected_status):
    main = load_main(tmp_path, monkeypatch)
    monkeypatch.setattr(main, "apple_signin_configured", lambda: True)
    monkeypatch.setattr(main, "generate_apple_client_secret", lambda: "test-secret")
    monkeypatch.setattr(main.httpx, "post", lambda *a, **kw: httpx.Response(200, json={"id_token": f"dev:{code_user}", "refresh_token": "refresh-token"}))
    with TestClient(main.app) as client:
        response = client.post("/v1/auth/apple", json={"identity_token": "dev:alice", "authorization_code": "code"})
    assert response.status_code == expected_status, response.text
    with main.db() as conn:
        rows = conn.execute("SELECT apple_refresh_token FROM users").fetchall()
        if expected_status == 200:
            assert rows[0][0] == "refresh-token"
        else:
            assert not rows


def test_apple_exchange_failure_does_not_create_unrevocable_account(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    monkeypatch.setattr(main, "apple_signin_configured", lambda: True)
    monkeypatch.setattr(main, "generate_apple_client_secret", lambda: "test-secret")
    monkeypatch.setattr(main.httpx, "post", lambda *a, **kw: httpx.Response(503, text="unavailable"))
    with TestClient(main.app) as client:
        response = client.post("/v1/auth/apple", json={"identity_token": "dev:alice", "authorization_code": "code"})
    assert response.status_code == 503
    with main.db() as conn:
        assert conn.execute("SELECT COUNT(*) FROM users").fetchone()[0] == 0


def transcribe_key(client, user, key, audio=b"fake audio"):
    return client.post(
        "/v1/transcriptions", headers={**user["headers"], "Idempotency-Key": key},
        data={"audio_seconds": "1"}, files={"file": ("clip.m4a", audio, "audio/m4a")},
    )


def test_completed_transcription_retry_survives_restart_and_charges_once(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    # Token usage accounting needs a token-priced model.
    monkeypatch.setattr(main, "OPENAI_TRANSCRIBE_MODEL", "gpt-4o-mini-transcribe")
    calls = []
    async def provider(*args, **kwargs):
        calls.append(True)
        return {"text": "saved words", "usage": {"input_tokens": 1_000, "output_tokens": 100}}
    monkeypatch.setattr(main, "transcribe_audio", provider)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        fund(client, user)
        first = transcribe_key(client, user, "stable-clip")
    # A new application lifespan uses the persisted result, even when the last
    # response never made it back to the phone before it restarted.
    with TestClient(main.app) as client:
        fund(client, user, 500_000)
        retry = transcribe_key(client, user, "stable-clip")
    assert first.status_code == retry.status_code == 200
    assert retry.json()["id"] == first.json()["id"]
    assert retry.json()["transcript"] == "saved words"
    assert retry.json()["charge"] == first.json()["charge"]
    assert retry.json()["balance"]["balance_usd_micros"] == 1_500_000 - 3_001
    assert len(calls) == 1
    with main.db() as conn:
        assert conn.execute("SELECT COUNT(*) FROM credit_ledger WHERE kind = 'transcription'").fetchone()[0] == 1


def test_request_key_cannot_represent_different_recording(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    calls = []
    async def provider(*args, **kwargs):
        calls.append(True)
        return {"text": "saved words"}
    monkeypatch.setattr(main, "transcribe_audio", provider)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        fund(client, user)
        first = transcribe_key(client, user, "stable-clip")
        different = transcribe_key(client, user, "stable-clip", audio=b"another recording")
    assert first.status_code == 200
    assert different.status_code == 409
    assert len(calls) == 1


def test_failed_transcription_can_retry_with_original_request_key(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    calls = []
    async def provider(*args, **kwargs):
        calls.append(True)
        if len(calls) == 1:
            raise httpx.ReadTimeout("interrupted")
        return {"text": "retry worked"}
    monkeypatch.setattr(main, "transcribe_audio", provider)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        fund(client, user)
        first = transcribe_key(client, user, "stable-clip")
        second = transcribe_key(client, user, "stable-clip")
        replay = transcribe_key(client, user, "stable-clip")
    assert first.status_code == 502
    assert second.status_code == replay.status_code == 200
    assert second.json()["id"] == replay.json()["id"]
    assert len(calls) == 2
    with main.db() as conn:
        assert conn.execute("SELECT COUNT(*) FROM credit_ledger WHERE kind = 'transcription'").fetchone()[0] == 1


def test_same_request_key_is_independent_between_users(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    async def provider(*args, **kwargs):
        return {"text": "words"}
    monkeypatch.setattr(main, "transcribe_audio", provider)
    with TestClient(main.app) as client:
        alice, bob = auth(client, "alice"), auth(client, "bob")
        fund(client, alice)
        fund(client, bob)
        first = transcribe_key(client, alice, "same-key")
        second = transcribe_key(client, bob, "same-key")
    assert first.status_code == second.status_code == 200
    assert first.json()["id"] != second.json()["id"]


def test_concurrent_retry_does_not_start_second_provider_request(tmp_path, monkeypatch):
    from concurrent.futures import ThreadPoolExecutor
    from threading import Event

    main = load_main(tmp_path, monkeypatch)
    entered, release = Event(), Event()
    calls = []
    async def provider(*args, **kwargs):
        calls.append(True)
        entered.set()
        while not release.is_set():
            await asyncio.sleep(0.01)
        return {"text": "completed once"}
    monkeypatch.setattr(main, "transcribe_audio", provider)
    with TestClient(main.app) as client, ThreadPoolExecutor(max_workers=1) as pool:
        user = auth(client, "alice")
        fund(client, user)
        first = pool.submit(transcribe_key, client, user, "stable-clip")
        try:
            assert entered.wait(timeout=5)
            retry = transcribe_key(client, user, "stable-clip")
            assert retry.status_code == 409
            assert 1 <= int(retry.headers["Retry-After"]) <= main.TRANSCRIPTION_PROCESSING_LEASE_SECONDS
            assert len(calls) == 1
        finally:
            release.set()
        completed = first.result(timeout=5)
        replay = transcribe_key(client, user, "stable-clip")
    assert completed.status_code == replay.status_code == 200
    assert replay.json()["id"] == completed.json()["id"]
    assert len(calls) == 1


def test_recovered_stale_attempt_prevents_old_worker_from_debiting(tmp_path, monkeypatch):
    from concurrent.futures import ThreadPoolExecutor
    from threading import Event

    main = load_main(tmp_path, monkeypatch)
    entered, release = Event(), Event()
    calls = []
    async def provider(*args, **kwargs):
        calls.append(True)
        if len(calls) == 1:
            entered.set()
            while not release.is_set():
                await asyncio.sleep(0.01)
            return {"text": "old result"}
        return {"text": "new result"}
    monkeypatch.setattr(main, "transcribe_audio", provider)
    with TestClient(main.app) as client, ThreadPoolExecutor(max_workers=1) as pool:
        user = auth(client, "alice")
        fund(client, user)
        old_worker = pool.submit(transcribe_key, client, user, "stable-clip")
        try:
            assert entered.wait(timeout=5)
            with main.db() as conn:
                expired = (datetime.now(timezone.utc) - timedelta(hours=2)).isoformat()
                conn.execute("UPDATE transcription_requests SET updated_at = ?", (expired,))
                conn.execute("UPDATE credit_reservations SET created_at = ?", (expired,))
            recovered = transcribe_key(client, user, "stable-clip")
            assert recovered.status_code == 200, recovered.text
        finally:
            release.set()
        original = old_worker.result(timeout=5)
        replay = transcribe_key(client, user, "stable-clip")
    assert original.status_code == 409
    assert replay.json()["transcript"] == "new result"
    assert replay.json()["id"] == recovered.json()["id"]
    with main.db() as conn:
        assert conn.execute("SELECT COUNT(*) FROM credit_ledger WHERE kind = 'transcription'").fetchone()[0] == 1
        assert conn.execute("SELECT COUNT(*) FROM credit_reservations").fetchone()[0] == 0


@pytest.mark.parametrize("mode, allow_unsigned", [("strcit", False), ("development", False), ("strict", True)])
def test_storekit_misconfiguration_never_accepts_unsigned_transactions(tmp_path, monkeypatch, mode, allow_unsigned):
    main = load_main(tmp_path, monkeypatch)
    main.STOREKIT_VERIFICATION_MODE = mode
    main.ALLOW_UNVERIFIED_STOREKIT_JWS = allow_unsigned
    with pytest.raises(HTTPException) as error:
        main.verify_storekit_payload(fake_jws({"transactionId": "forged"}))
    assert error.value.status_code == 500


def test_configured_apple_signin_requires_code_for_new_account(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    monkeypatch.setattr(main, "apple_signin_configured", lambda: True)
    with TestClient(main.app) as client:
        response = client.post("/v1/auth/apple", json={"identity_token": "dev:alice"})
    assert response.status_code == 400
    assert "sign in with Apple again" in response.json()["detail"]
    with main.db() as conn:
        assert conn.execute("SELECT COUNT(*) FROM users").fetchone()[0] == 0
        assert conn.execute("SELECT COUNT(*) FROM credit_ledger").fetchone()[0] == 0


def test_configured_apple_signin_requires_code_for_existing_account_without_grant(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        original = auth(client, "alice")
        monkeypatch.setattr(main, "apple_signin_configured", lambda: True)
        response = client.post("/v1/auth/apple", json={"identity_token": "dev:alice"})
        existing = client.get("/v1/me", headers=original["headers"])
    assert response.status_code == 400
    assert existing.status_code == 200
    assert existing.json()["user"]["id"] == original["payload"]["user"]["id"]


def test_existing_apple_grant_allows_signin_without_new_code(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        original = auth(client, "alice")
        with main.db() as conn:
            conn.execute("UPDATE users SET apple_refresh_token = ?", ("previously-exchanged-grant",))
        monkeypatch.setattr(main, "apple_signin_configured", lambda: True)
        response = client.post("/v1/auth/apple", json={"identity_token": "dev:alice"})
    assert response.status_code == 200, response.text
    assert response.json()["user"]["id"] == original["payload"]["user"]["id"]
    with main.db() as conn:
        assert conn.execute("SELECT apple_refresh_token FROM users").fetchone()[0] == "previously-exchanged-grant"


def test_silent_upload_is_charged_through_the_real_provider_path(tmp_path, monkeypatch):
    """The provider answers with empty text and still bills the audio. Nothing
    here replaces transcribe_audio, so the whole path from provider reply to
    ledger is covered."""
    import httpx
    from test_billing import auth, load_main
    main = load_main(tmp_path, monkeypatch)

    async def ten_seconds(audio):
        return 10.0
    monkeypatch.setattr(main, "measure_audio_duration", ten_seconds)
    monkeypatch.setattr(main, "require_openai_key", lambda: None)
    calls = []

    def respond(request):
        calls.append(request.url.path)
        return httpx.Response(200, json={"text": "  ", "usage": {"type": "duration", "seconds": 10}})
    original = httpx.AsyncClient
    monkeypatch.setattr(main.httpx, "AsyncClient", lambda **kw: original(transport=httpx.MockTransport(respond), **kw))

    def balance(client, user):
        return client.get("/v1/me", headers=user["headers"]).json()["balance"]["balance_usd_micros"]

    with TestClient(main.app) as client:
        user = auth(client, "silent-uploader")
        fund(client, user)
        before = balance(client, user)
        post = lambda: client.post("/v1/transcriptions", headers={**user["headers"], "Idempotency-Key": "silent-1"},
                                   data={"audio_seconds": "10"}, files={"file": ("c.m4a", b"fake", "audio/m4a")})
        first = post()
        assert first.status_code == 422 and first.json()["code"] == "no_speech"
        charged = before - balance(client, user)
        assert charged == main.calculate_cost(model=first.headers.get("x-model") or main.service_default_model(),
                                              audio_seconds=10.0, transcript="", input_tokens=None, output_tokens=None)[0]
        assert charged > 0
        # The app's retry of the same clip neither calls the provider nor charges again.
        again = post()
        assert again.status_code == 422 and again.json()["code"] == "no_speech"
        assert before - balance(client, user) == charged and len(calls) == 1


def test_upload_waiting_for_the_database_does_not_stop_other_requests(tmp_path, monkeypatch):
    import threading
    import time

    main = load_main(tmp_path, monkeypatch)
    async def provider(*args, **kwargs):
        return {"text": "ok"}
    monkeypatch.setattr(main, "transcribe_audio", provider)
    entered, gate = threading.Event(), threading.Event()
    with TestClient(main.app) as client:
        alice = auth(client, "alice")
        fund(client, alice)
        lock_user = main.lock_user

        def held_lock(conn, user_id):
            # Another transaction holds this user's row: the upload has to wait.
            if not gate.is_set():
                entered.set()
                gate.wait(10)
            lock_user(conn, user_id)

        monkeypatch.setattr(main, "lock_user", held_lock)
        results = []
        upload = threading.Thread(target=lambda: results.append(transcribe(client, alice)))
        upload.start()
        try:
            assert entered.wait(5)
            started = time.monotonic()
            # Every request is dispatched by the event loop, which the wait must leave free.
            assert client.get("/health").status_code == 200
            assert time.monotonic() - started < 3
        finally:
            gate.set()
            upload.join(15)
    assert [result.status_code for result in results] == [200]


def test_a_logged_failure_names_the_error_without_quoting_it(tmp_path, monkeypatch):
    """A database or provider error can quote a transcript or a token in its
    message. Neither log format writes the message."""
    main = load_main(tmp_path, monkeypatch)
    import logging
    import sys

    def fail():
        try:
            raise ValueError("Failing row contains (zebra transcript)")
        except ValueError as cause:
            raise RuntimeError("Bearer zebra-token") from cause

    try:
        fail()
    except RuntimeError:
        record = logging.LogRecord("voicetype.api", logging.ERROR, __file__, 1, "request_failed", (), sys.exc_info())
    for formatter in (main.JsonExtraFormatter(), main.MessageFreeFormatter("%(levelname)s %(message)s")):
        line = formatter.format(record)
        record.exc_text = None
        assert "zebra" not in line
        assert "RuntimeError" in line and "ValueError" in line and "in fail" in line
    monkeypatch.setenv("LOG_FORMAT", "text")
    main.configure_logging()
    assert all(isinstance(handler.formatter, main.MessageFreeFormatter) for handler in logging.getLogger().handlers)


def test_account_answers_are_never_cached(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        alice = auth(client, "alice")
        assert client.get("/v1/me", headers=alice["headers"]).headers["cache-control"] == "no-store"
        assert client.get("/v1/me").headers["cache-control"] == "no-store"


def test_a_retry_of_a_finished_clip_is_answered_without_decoding_it_again(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    calls, decodes = [], []
    async def provider(*args, **kwargs):
        calls.append(True)
        return {"text": "saved words"}
    measure = main.measure_audio_duration
    async def counted(audio):
        decodes.append(True)
        return await measure(audio)
    monkeypatch.setattr(main, "transcribe_audio", provider)
    monkeypatch.setattr(main, "measure_audio_duration", counted)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        fund(client, user)
        first = transcribe_key(client, user, "clip-1")
        again = transcribe_key(client, user, "clip-1")
        # Different audio under the same key is still refused, after decoding.
        other = transcribe_key(client, user, "clip-1", audio=b"other audio")
    assert first.status_code == again.status_code == 200
    assert again.json() == first.json()
    assert other.status_code == 409
    assert (len(calls), len(decodes)) == (1, 2)


def test_provider_calls_share_one_connection_pool_while_the_service_runs(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    seen = []

    async def two_calls():
        for _ in range(2):
            async with main.provider_http() as client:
                seen.append(client)

    with TestClient(main.app) as client:
        client.portal.call(two_calls)
        shared = seen[0]
        assert seen[1] is shared and not shared.is_closed
    # Closed with the service; a call outside it gets a client of its own.
    assert shared.is_closed
    asyncio.run(two_calls())
    assert seen[2] is not shared and seen[2].is_closed


def test_record_charge_retry_after_commit_is_idempotent_and_skips_redundant_release(tmp_path, monkeypatch):
    """If the DB connection drops after record_charge() commits, retrying must
    find the saved transcription instead of failing with UniqueViolation, and
    finally must not open a redundant release() transaction after a charge."""
    from contextlib import contextmanager
    main = load_main(tmp_path, monkeypatch)
    async def provider(*args, **kwargs):
        return {"text": "paid once"}
    monkeypatch.setattr(main, "transcribe_audio", provider)
    real_sleep = asyncio.sleep
    monkeypatch.setattr(main.asyncio, "sleep", lambda _: real_sleep(0))

    real_db = main.db
    commits = 0
    post_charge_db_calls = 0
    charged_once = False

    @contextmanager
    def flaky_db():
        nonlocal commits, post_charge_db_calls, charged_once
        with real_db() as conn:
            yield conn
            # Detect record_charge commit (a transcription row exists in this txn).
            has_transcription = conn.execute("SELECT COUNT(*) FROM transcriptions").fetchone()[0] > 0
        if has_transcription and not charged_once:
            charged_once = True
            commits += 1
            # Simulate a lost commit acknowledgement after SQLite already committed.
            raise RuntimeError("connection dropped after commit")
        elif charged_once:
            post_charge_db_calls += 1

    with TestClient(main.app) as client:
        user = auth(client, "alice")
        fund(client, user)
        monkeypatch.setattr(main, "db", flaky_db)
        response = transcribe(client, user)
    assert response.status_code == 200, response.text
    assert response.json()["transcript"] == "paid once"
    assert commits == 1
    # Only the single retry transaction ran after commit; no extra release() call.
    assert post_charge_db_calls == 1
    with real_db() as conn:
        assert conn.execute("SELECT COUNT(*) FROM transcriptions").fetchone()[0] == 1


def test_off_event_loop_preserves_active_provider_across_rotation(tmp_path, monkeypatch):
    """Rotating provider config mid-transcription must not change the
    provider_account_id recorded by the in-flight request."""
    from provider_admin import ProviderSettings
    main = load_main(tmp_path, monkeypatch)
    current = [ProviderSettings(model="gpt-4o-mini-transcribe", account_id="acct-before", api_key="k1")]
    monkeypatch.setattr(main.provider_store, "current", lambda: current[0])

    async def rotating_provider(*args, **kwargs):
        current[0] = ProviderSettings(model="gpt-4o-mini-transcribe", account_id="acct-after", api_key="k2")
        return {"text": "captured under old account"}

    monkeypatch.setattr(main, "transcribe_audio", rotating_provider)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        fund(client, user)
        response = transcribe(client, user)
    assert response.status_code == 200, response.text
    with main.db() as conn:
        account_id = conn.execute("SELECT provider_account_id FROM transcriptions").fetchone()[0]
    assert account_id == "acct-before"


def test_streaming_worker_buffers_audio_before_upload_file_closes(tmp_path, monkeypatch):
    """Closing the FastAPI UploadFile after create_transcription hands off a
    streamed request must not fail the detached worker."""
    main = load_main(tmp_path, monkeypatch)
    file = UploadFile(file=io.BytesIO(b"streamed clip bytes"), filename="clip.m4a")

    async def check():
        buffered = main._BufferedUpload(await file.read(main.MAX_AUDIO_BYTES + 1), file.filename, file.content_type)
        await file.close()
        assert await buffered.read() == b"streamed clip bytes"
        assert buffered.filename == "clip.m4a"

    asyncio.run(check())


def test_unnamed_session_sign_out_cutoff_never_moves_backward(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        uid = user["payload"]["user"]["id"]
        now = int(datetime.now(timezone.utc).timestamp())
        older = main.jwt.encode({"iss": main.JWT_ISSUER, "sub": uid, "iat": now - 200, "exp": now + 3600},
                                main.JWT_SECRET, algorithm="HS256")
        newer = main.jwt.encode({"iss": main.JWT_ISSUER, "sub": uid, "iat": now - 100, "exp": now + 3600},
                                main.JWT_SECRET, algorithm="HS256")
        assert client.post("/v1/auth/sign-out", headers={"Authorization": f"Bearer {newer}"}).status_code == 200
        # Simulate a concurrent sign-out of the older token that already passed auth.
        with main.db() as conn:
            main.execute(conn,
                         "UPDATE users SET unnamed_sessions_ended_at = "
                         "CASE WHEN unnamed_sessions_ended_at IS NULL OR unnamed_sessions_ended_at < ? "
                         "THEN ? ELSE unnamed_sessions_ended_at END WHERE id = ?",
                         (now - 200, now - 200, uid))
            cutoff = conn.execute("SELECT unnamed_sessions_ended_at FROM users WHERE id = ?", (uid,)).fetchone()[0]
        assert cutoff == now - 100
        assert client.get("/v1/me", headers={"Authorization": f"Bearer {newer}"}).status_code == 401
        assert client.get("/v1/me", headers={"Authorization": f"Bearer {older}"}).status_code == 401
