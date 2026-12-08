"""Refund lifecycle tests after signature verification, plus fail-closed webhook checks."""

from concurrent.futures import ThreadPoolExecutor

import pytest
from fastapi import HTTPException
from fastapi.testclient import TestClient

from test_billing import auth, fake_jws, load_main, load_production_main
from test_reliability import transcribe


def purchase_payload(main, user, transaction_id="refund-tx"):
    return {
        "productId": "com.kyleqi.voicetype.credits.small", "transactionId": transaction_id,
        "bundleId": main.APPLE_BUNDLE_ID, "environment": "LocalTesting",
        "appAccountToken": user["payload"]["user"]["id"], "type": "Consumable", "quantity": 1,
    }


def deliver_purchase(client, user, payload):
    return client.post("/v1/billing/storekit/transactions", headers=user["headers"],
        json={"signed_transaction": fake_jws(payload)})


def verified_event(main, monkeypatch, payload, *, kind="REFUND", signed_date=1000, notification_id=None):
    transaction = {**payload}
    if kind == "REFUND":
        transaction["revocationDate"] = signed_date
    event = {
        "notification_id": notification_id or f"event-{kind}-{signed_date}",
        "notification_type": kind, "signed_date": signed_date,
        "environment": "LocalTesting", "signed_transaction": fake_jws(transaction),
    }
    monkeypatch.setattr(main, "verify_storekit_notification", lambda signed: event)
    return event


def notify(client):
    return client.post("/v1/billing/storekit/notifications", json={"signedPayload": "verified-by-test-seam"})


def balance(client, user):
    return client.get("/v1/me", headers=user["headers"]).json()["balance"]["balance_usd_micros"]


def test_refund_and_reversal_are_idempotent_and_ordered(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        assert deliver_purchase(client, user, payload).status_code == 200
        verified_event(main, monkeypatch, payload)
        assert notify(client).status_code == 200
        assert notify(client).json()["already_processed"]
        assert balance(client, user) == 0
        verified_event(main, monkeypatch, payload, kind="REFUND_REVERSED", signed_date=2000)
        assert notify(client).status_code == 200
        assert notify(client).json()["already_processed"]
        assert balance(client, user) == 990_000
        verified_event(main, monkeypatch, payload, signed_date=1500)
        assert notify(client).json()["ignored"]
        assert balance(client, user) == 990_000
        verified_event(main, monkeypatch, payload, signed_date=3000)
        assert notify(client).status_code == 200
        assert balance(client, user) == 0
        with main.db() as conn:
            assert conn.execute("SELECT COUNT(*) FROM credit_ledger WHERE kind = 'storekit_refund'").fetchone()[0] == 2


def spend(main, user, amount, source_id="test-spend"):
    with main.db() as conn:
        main.insert_ledger(conn, user_id=user["payload"]["user"]["id"], amount_usd_micros=-amount,
            kind="transcription", description="previous consumption", source_id=source_id)


def test_refund_of_a_used_pack_takes_what_is_left_and_never_goes_below_zero(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        deliver_purchase(client, user, payload)
        spend(main, user, 100_000)
        verified_event(main, monkeypatch, payload)
        assert notify(client).status_code == 200
        assert balance(client, user) == 0
        with main.db() as conn:
            assert main.ledger_balance_for_user(conn, user["payload"]["user"]["id"]) == 0
        assert transcribe(client, user).status_code == 402
        verified_event(main, monkeypatch, payload, kind="REFUND_REVERSED", signed_date=2000)
        assert notify(client).status_code == 200
        assert balance(client, user) == 890_000


def test_prorated_refund_takes_back_only_the_refunded_share(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        deliver_purchase(client, user, payload)
        spend(main, user, 297_000)
        verified_event(main, monkeypatch, {**payload, "revocationType": "REFUND_PRORATED", "revocationPercentage": 70_000})
        assert notify(client).status_code == 200
        assert balance(client, user) == 0
        with main.db() as conn:
            row = conn.execute("SELECT amount_usd_micros FROM credit_ledger WHERE kind = 'storekit_refund'").fetchone()
            assert row[0] == -693_000


def test_consumption_request_reports_usage_and_holds_the_unused_credit(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    sent = []
    monkeypatch.setattr(main, "send_refund_consumption", lambda tx, env, answer: sent.append((tx, answer)) or True)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        deliver_purchase(client, user, payload)
        spend(main, user, 297_000)
        verified_event(main, monkeypatch, payload, kind="CONSUMPTION_REQUEST")
        assert notify(client).json() == {"ok": True, "answered": True}
        assert sent == [("refund-tx", {"consumption_percentage": 30_000, "refund_preference": "GRANT_PRORATED", "unused_usd_micros": 693_000})]
        assert balance(client, user) == 0
        assert notify(client).json()["already_processed"]
        assert len(sent) == 1
        verified_event(main, monkeypatch, payload, kind="REFUND_DECLINED", signed_date=2000)
        assert notify(client).status_code == 200
        assert balance(client, user) == 693_000
        verified_event(main, monkeypatch, payload, kind="CONSUMPTION_REQUEST", signed_date=3000)
        notify(client)
        verified_event(main, monkeypatch, {**payload, "revocationType": "REFUND_PRORATED", "revocationPercentage": 70_000}, signed_date=4000)
        assert notify(client).status_code == 200
        assert balance(client, user) == 0
        with main.db() as conn:
            assert conn.execute("SELECT COUNT(*) FROM storekit_refund_holds").fetchone()[0] == 0
            assert main.ledger_balance_for_user(conn, user["payload"]["user"]["id"]) == 0


def test_consumption_answer_asks_apple_to_decline_a_spent_pack_and_grant_an_unused_one():
    import main
    assert main.refund_consumption_answer(990_000, 0)["refund_preference"] == "DECLINE"
    assert main.refund_consumption_answer(990_000, -5)["consumption_percentage"] == 100_000
    assert main.refund_consumption_answer(990_000, 2_000_000) == {
        "consumption_percentage": 0, "refund_preference": "GRANT_FULL", "unused_usd_micros": 990_000}


def test_failed_consumption_answer_is_retried_by_apple(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    def fail(*args):
        raise RuntimeError("apple unavailable")
    monkeypatch.setattr(main, "send_refund_consumption", fail)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        deliver_purchase(client, user, payload)
        verified_event(main, monkeypatch, payload, kind="CONSUMPTION_REQUEST")
        assert notify(client).status_code == 503
        monkeypatch.setattr(main, "send_refund_consumption", lambda *args: False)
        assert notify(client).json() == {"ok": True, "answered": False}
        assert balance(client, user) == 0


def test_sandbox_purchase_adds_credit_only_for_listed_accounts(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        tester, owner = auth(client, "tester"), auth(client, "owner")
        before = balance(client, tester)
        sandbox = {**purchase_payload(main, tester, "sandbox-1"), "environment": "Sandbox"}
        response = deliver_purchase(client, tester, sandbox)
        assert response.status_code == 200
        assert response.json()["granted_usd_micros"] == 0 and not response.json()["already_processed"]
        assert balance(client, tester) == before
        assert deliver_purchase(client, tester, sandbox).json()["already_processed"]
        verified_event(main, monkeypatch, sandbox)
        main_event_env = {"environment": "Sandbox"}
        monkeypatch.setattr(main, "verify_storekit_notification", lambda signed, e=main.verify_storekit_notification(""): {**e, **main_event_env})
        assert notify(client).status_code == 200
        assert balance(client, tester) == before
        monkeypatch.setattr(main, "STOREKIT_SANDBOX_CREDIT_USERS", f"someone-else, {owner['payload']['user']['id'].upper()}")
        owned = {**purchase_payload(main, owner, "sandbox-2"), "environment": "Sandbox"}
        assert deliver_purchase(client, owner, owned).json()["granted_usd_micros"] == 990_000
        assert deliver_purchase(client, tester, {**sandbox, "transactionId": "sandbox-3"}).json()["granted_usd_micros"] == 0
        production = {**purchase_payload(main, tester, "production-1"), "environment": "Production"}
        assert deliver_purchase(client, tester, production).json()["granted_usd_micros"] == 990_000


def test_refund_uses_original_grant_even_if_catalog_credit_changes(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        deliver_purchase(client, user, payload)
        monkeypatch.setattr(main, "product_catalog", lambda: [])
        verified_event(main, monkeypatch, payload)
        assert notify(client).status_code == 200
        assert balance(client, user) == 0


def test_refund_before_client_delivery_blocks_old_signed_purchase(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        verified_event(main, monkeypatch, payload)
        assert notify(client).status_code == 200
        assert balance(client, user) == 0
        assert deliver_purchase(client, user, payload).status_code == 400
        with main.db() as conn:
            assert conn.execute("SELECT COUNT(*) FROM credit_ledger").fetchone()[0] == 0


def test_reversal_before_client_delivery_allows_exactly_one_first_grant(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        verified_event(main, monkeypatch, payload)
        notify(client)
        verified_event(main, monkeypatch, payload, kind="REFUND_REVERSED", signed_date=2000)
        assert notify(client).status_code == 200
        assert balance(client, user) == 0
        assert deliver_purchase(client, user, payload).status_code == 200
        assert deliver_purchase(client, user, payload).json()["already_processed"]
        assert balance(client, user) == 990_000


def test_reversal_arriving_before_older_refund_does_not_add_credit(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        deliver_purchase(client, user, payload)
        verified_event(main, monkeypatch, payload, kind="REFUND_REVERSED", signed_date=2000)
        assert notify(client).status_code == 200
        assert balance(client, user) == 990_000
        verified_event(main, monkeypatch, payload)
        assert notify(client).json()["ignored"]
        assert balance(client, user) == 990_000


def test_concurrent_duplicate_refund_debits_once(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        deliver_purchase(client, user, payload)
        verified_event(main, monkeypatch, payload)
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(lambda _: notify(client), range(2)))
        assert all(result.status_code == 200 for result in results)
        assert balance(client, user) == 0
        with main.db() as conn:
            assert conn.execute("SELECT COUNT(*) FROM credit_ledger WHERE kind = 'storekit_refund'").fetchone()[0] == 1


def test_deleted_or_unknown_account_notifications_never_create_credit(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        deliver_purchase(client, user, payload)
        verified_event(main, monkeypatch, payload)
        notify(client)
        assert client.delete("/v1/account", headers=user["headers"]).status_code == 200
        verified_event(main, monkeypatch, payload, kind="REFUND_REVERSED", signed_date=2000)
        assert notify(client).json()["ignored"]
        with main.db() as conn:
            for table in ("credit_ledger", "storekit_transactions", "storekit_refund_states", "storekit_notification_events"):
                assert conn.execute(f"SELECT COUNT(*) FROM {table}").fetchone()[0] == 0


def test_wrong_account_signed_refund_cannot_change_purchase_owner(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        alice, bob = auth(client, "alice"), auth(client, "bob")
        payload = purchase_payload(main, alice)
        deliver_purchase(client, alice, payload)
        payload["appAccountToken"] = bob["payload"]["user"]["id"]
        verified_event(main, monkeypatch, payload)
        assert notify(client).status_code == 400
        assert balance(client, alice) == 990_000
        assert balance(client, bob) == 0


def test_refund_ledger_failure_rolls_back_state_and_allows_retry(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app, raise_server_exceptions=False) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        deliver_purchase(client, user, payload)
        verified_event(main, monkeypatch, payload)
        original = main.insert_ledger
        def fail(*args, **kwargs):
            raise RuntimeError("injected accounting failure")
        monkeypatch.setattr(main, "insert_ledger", fail)
        assert notify(client).status_code == 500
        assert balance(client, user) == 990_000
        with main.db() as conn:
            assert conn.execute("SELECT COUNT(*) FROM storekit_refund_states").fetchone()[0] == 0
        monkeypatch.setattr(main, "insert_ledger", original)
        assert notify(client).status_code == 200
        assert balance(client, user) == 0


def test_webhook_has_no_unsigned_development_path(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        response = client.post("/v1/billing/storekit/notifications", json={"signedPayload": fake_jws({"notificationType": "REFUND"})})
    assert response.status_code == 503


def test_strict_webhook_rejects_unsigned_notification(tmp_path, monkeypatch):
    main = load_production_main(tmp_path, monkeypatch)
    with pytest.raises(HTTPException) as error:
        main.verify_storekit_notification(fake_jws({"notificationType": "REFUND", "version": "2.0"}))
    assert error.value.status_code == 401


def test_signed_notification_and_nested_transaction_are_both_verified(tmp_path, monkeypatch):
    import base64
    import time
    from datetime import datetime, timedelta, timezone
    import jwt
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec
    from cryptography.x509.oid import NameOID, ObjectIdentifier
    from appstoreserverlibrary.signed_data_verifier import _ChainVerifier

    main = load_production_main(tmp_path, monkeypatch)
    main.STOREKIT_ACCEPTED_ENVIRONMENTS = "PRODUCTION"
    keys = [ec.generate_private_key(ec.SECP256R1()) for _ in range(3)]
    names = [x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, label)]) for label in ("QA Root", "QA Intermediate", "QA Signing")]
    now = datetime.now(timezone.utc)
    certificates = []
    for index in range(3):
        issuer = max(0, index - 1)
        certificate = (x509.CertificateBuilder().subject_name(names[index]).issuer_name(names[issuer])
            .public_key(keys[index].public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(now - timedelta(days=1)).not_valid_after(now + timedelta(days=1))
            .add_extension(x509.SubjectKeyIdentifier.from_public_key(keys[index].public_key()), critical=False)
            .add_extension(x509.AuthorityKeyIdentifier.from_issuer_public_key(keys[issuer].public_key()), critical=False)
            .add_extension(x509.BasicConstraints(ca=index < 2, path_length=None), critical=True)
            .add_extension(x509.KeyUsage(digital_signature=True, content_commitment=False,
                key_encipherment=False, data_encipherment=False, key_agreement=False,
                key_cert_sign=index < 2, crl_sign=index < 2, encipher_only=False, decipher_only=False), critical=True))
        if index:
            oid = "1.2.840.113635.100.6.2.1" if index == 1 else "1.2.840.113635.100.6.11.1"
            certificate = certificate.add_extension(x509.UnrecognizedExtension(ObjectIdentifier(oid), b"\x05\x00"), critical=False)
        certificates.append(certificate.sign(keys[issuer], hashes.SHA256()))
    ders = [certificate.public_bytes(serialization.Encoding.DER) for certificate in certificates]
    monkeypatch.setattr(main, "load_apple_root_certificates", lambda: [ders[0]])
    ocsp_checks = []
    monkeypatch.setattr(_ChainVerifier, "check_ocsp_status", lambda *args: ocsp_checks.append(True))
    headers = {"x5c": [base64.b64encode(der).decode() for der in reversed(ders)]}
    def signed(payload):
        return jwt.encode(payload, keys[2], algorithm="ES256", headers=headers)
    with TestClient(main.app) as client:
        account = main.upsert_apple_user({"sub": "qa-signed-apple-user"}, main.AppleAuthRequest(identity_token="unused"))
        user = {"payload": {"user": {"id": account["id"]}}, "headers": {"Authorization": f"Bearer {main.create_token(account)}"}}
        transaction = {**purchase_payload(main, user), "environment": "Production", "signedDate": int(time.time() * 1000)}
        purchase = client.post("/v1/billing/storekit/transactions", headers=user["headers"], json={"signed_transaction": signed(transaction)})
        assert purchase.status_code == 200, purchase.text
        transaction["revocationDate"] = transaction["signedDate"]
        notification = {"notificationType": "REFUND", "notificationUUID": "qa-real-signature", "version": "2.0", "signedDate": transaction["signedDate"],
            "data": {"environment": "Production", "bundleId": main.APPLE_BUNDLE_ID, "appAppleId": int(main.APPLE_APP_APPLE_ID), "signedTransactionInfo": signed(transaction)}}
        accepted = client.post("/v1/billing/storekit/notifications", json={"signedPayload": signed(notification)})
        assert accepted.status_code == 200, accepted.text
        assert balance(client, user) == 0
        notification["data"]["signedTransactionInfo"] = fake_jws(transaction)
        rejected_inner = client.post("/v1/billing/storekit/notifications", json={"signedPayload": signed(notification)})
        assert rejected_inner.status_code == 401
        rejected_outer = client.post("/v1/billing/storekit/notifications", json={"signedPayload": fake_jws(notification)})
        assert rejected_outer.status_code == 401
    assert ocsp_checks


def test_refund_requested_after_account_deletion_still_reports_what_was_used(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    sent = []
    monkeypatch.setattr(main, "send_refund_consumption", lambda tx, env, answer: sent.append((tx, answer)) or True)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        older, newer = purchase_payload(main, user, "pack-1"), purchase_payload(main, user, "pack-2")
        deliver_purchase(client, user, older)
        deliver_purchase(client, user, newer)
        spend(main, user, 1_287_000)
        assert client.delete("/v1/account", headers=user["headers"]).status_code == 200
        with main.db() as conn:
            assert conn.execute("SELECT COUNT(*) FROM storekit_transactions").fetchone()[0] == 0
            assert [tuple(row) for row in conn.execute(
                "SELECT transaction_id, grant_usd_micros, unused_usd_micros FROM storekit_deleted_purchases "
                "ORDER BY transaction_id")] == [("pack-1", 990_000, 0), ("pack-2", 990_000, 693_000)]
        verified_event(main, monkeypatch, older, kind="CONSUMPTION_REQUEST")
        assert notify(client).json() == {"ok": True, "answered": True}
        verified_event(main, monkeypatch, newer, kind="CONSUMPTION_REQUEST", signed_date=2000)
        assert notify(client).json() == {"ok": True, "answered": True}
    assert sent == [
        ("pack-1", {"consumption_percentage": 100_000, "refund_preference": "DECLINE", "unused_usd_micros": 0}),
        ("pack-2", {"consumption_percentage": 30_000, "refund_preference": "GRANT_PRORATED", "unused_usd_micros": 693_000}),
    ]
    with main.db() as conn:
        conn.execute("UPDATE storekit_deleted_purchases SET created_at = '2020-01-01T00:00:00+00:00'")
    with TestClient(main.app):
        with main.db() as conn:
            assert conn.execute("SELECT COUNT(*) FROM storekit_deleted_purchases").fetchone()[0] == 0


def hold_credit(main, user, amount, used=0, kind="realtime"):
    with main.db() as conn:
        conn.execute(
            "INSERT INTO credit_reservations (id, user_id, amount_usd_micros, kind, created_at, used_usd_micros) "
            "VALUES (?, ?, ?, ?, ?, ?)",
            (f"hold-{amount}", user["payload"]["user"]["id"], amount, kind, main.utc_now(), used))


def test_consumption_request_counts_a_transcription_in_progress_as_used(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    sent = []
    monkeypatch.setattr(main, "send_refund_consumption", lambda tx, env, answer: sent.append(answer) or True)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        deliver_purchase(client, user, payload)
        hold_credit(main, user, 297_000)
        verified_event(main, monkeypatch, payload, kind="CONSUMPTION_REQUEST")
        assert notify(client).json() == {"ok": True, "answered": True}
        assert balance(client, user) == 0
    assert sent == [{"consumption_percentage": 30_000, "refund_preference": "GRANT_PRORATED", "unused_usd_micros": 693_000}]


def test_account_deleted_during_a_live_clip_counts_the_audio_already_sent(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        deliver_purchase(client, user, purchase_payload(main, user))
        hold_credit(main, user, 500_000, used=297_000)
        assert client.delete("/v1/account", headers=user["headers"]).status_code == 200
        with main.db() as conn:
            assert conn.execute("SELECT unused_usd_micros FROM storekit_deleted_purchases").fetchone()[0] == 693_000


def test_apple_notifications_have_their_own_rate_limit():
    import main
    assert main.rate_limit_for_path("/v1/billing/storekit/notifications") == main.STOREKIT_NOTIFICATION_RATE_LIMIT_PER_WINDOW
    assert main.rate_limit_for_path("/v1/billing/storekit/transactions") == main.BILLING_RATE_LIMIT_PER_WINDOW
    assert main.STOREKIT_NOTIFICATION_RATE_LIMIT_PER_WINDOW > main.BILLING_RATE_LIMIT_PER_WINDOW


def test_account_deleted_during_an_upload_counts_the_credit_it_holds(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        deliver_purchase(client, user, purchase_payload(main, user))
        hold_credit(main, user, 297_000, kind="transcription")
        assert client.delete("/v1/account", headers=user["headers"]).status_code == 200
        with main.db() as conn:
            assert conn.execute("SELECT unused_usd_micros FROM storekit_deleted_purchases").fetchone()[0] == 693_000


def test_a_live_clip_already_settled_is_not_counted_twice_when_the_account_is_deleted(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        deliver_purchase(client, user, purchase_payload(main, user))
        spend(main, user, 297_000)
        relay = type("Relay", (), {"forwarded_seconds": 600.0, "text": type("Text", (), {"usage_seconds": 600.0})()})()
        main._realtime_sessions["settled"] = {"user_id": user["payload"]["user"]["id"], "reservation_id": "gone",
                                              "model": next(iter(main.REALTIME_PRICING)), "relay": relay}
        try:
            assert client.delete("/v1/account", headers=user["headers"]).status_code == 200
        finally:
            main._realtime_sessions.pop("settled", None)
        with main.db() as conn:
            assert conn.execute("SELECT unused_usd_micros FROM storekit_deleted_purchases").fetchone()[0] == 693_000


def test_sandbox_credit_for_everyone_ends_by_itself(tmp_path, monkeypatch):
    from datetime import date, timedelta
    main = load_main(tmp_path, monkeypatch)
    today = date.today()
    with TestClient(main.app) as client:
        tester = auth(client, "tester")
        sandbox = lambda n: {**purchase_payload(main, tester, f"sandbox-{n}"), "environment": "Sandbox"}
        monkeypatch.setattr(main, "STOREKIT_SANDBOX_CREDIT_USERS", "*")
        monkeypatch.setattr(main, "STOREKIT_SANDBOX_CREDIT_ALL_UNTIL", "")
        assert deliver_purchase(client, tester, sandbox(1)).json()["granted_usd_micros"] == 0
        monkeypatch.setattr(main, "STOREKIT_SANDBOX_CREDIT_ALL_UNTIL", (today + timedelta(days=7)).isoformat())
        assert deliver_purchase(client, tester, sandbox(2)).json()["granted_usd_micros"] == 990_000
        assert client.get("/health/ready").json()["checks"]["sandbox_credit_for_everyone_until"] == (
            today + timedelta(days=7)).isoformat()
        monkeypatch.setattr(main, "STOREKIT_SANDBOX_CREDIT_ALL_UNTIL", (today - timedelta(days=1)).isoformat())
        assert deliver_purchase(client, tester, sandbox(3)).json()["granted_usd_micros"] == 0
        assert client.get("/health/ready").json()["checks"]["sandbox_credit_for_everyone_until"] is None


def test_account_deletion_does_not_reassign_refund_held_credit_to_another_pack(tmp_path, monkeypatch):
    """A pack with an active CONSUMPTION_REQUEST hold keeps its reserved credit
    when the account is deleted, so a newer spent pack cannot also report 100% unused."""
    main = load_main(tmp_path, monkeypatch)
    sent = []
    monkeypatch.setattr(main, "send_refund_consumption", lambda tx, env, answer: sent.append((tx, answer)) or True)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        tx_a = purchase_payload(main, user, "tx-pack-a")
        deliver_purchase(client, user, tx_a)
        verified_event(main, monkeypatch, tx_a, kind="CONSUMPTION_REQUEST", notification_id="cr-a", signed_date=1000)
        assert notify(client).status_code == 200
        tx_b = purchase_payload(main, user, "tx-pack-b")
        deliver_purchase(client, user, tx_b)
        spend(main, user, 990_000)
        assert balance(client, user) == 0
        assert client.delete("/v1/account", headers=user["headers"]).status_code == 200
        sent.clear()
        verified_event(main, monkeypatch, tx_b, kind="CONSUMPTION_REQUEST", notification_id="cr-b", signed_date=2000)
        assert notify(client).status_code == 200
        assert sent == [("tx-pack-b", {"consumption_percentage": 100_000, "refund_preference": "DECLINE", "unused_usd_micros": 0})]
        sent.clear()
        verified_event(main, monkeypatch, tx_a, kind="CONSUMPTION_REQUEST", notification_id="cr-a-retry", signed_date=2100)
        assert notify(client).status_code == 200
        assert sent == [("tx-pack-a", {"consumption_percentage": 0, "refund_preference": "GRANT_FULL", "unused_usd_micros": 990_000})]


def test_stale_consumption_request_after_refund_declined_does_not_freeze_credit(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    sent = []
    monkeypatch.setattr(main, "send_refund_consumption", lambda tx, env, answer: sent.append((tx, answer)) or True)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        tx = purchase_payload(main, user, "tx-declined")
        deliver_purchase(client, user, tx)
        verified_event(main, monkeypatch, tx, kind="REFUND_DECLINED", notification_id="declined-1", signed_date=2000)
        assert notify(client).status_code == 200
        verified_event(main, monkeypatch, tx, kind="CONSUMPTION_REQUEST", notification_id="stale-cr-1", signed_date=1000)
        assert notify(client).status_code == 200
        assert sent == []
        assert balance(client, user) == 990_000
        with main.db() as conn:
            assert conn.execute("SELECT COUNT(*) FROM storekit_refund_holds").fetchone()[0] == 0


def test_expired_reservation_is_not_counted_as_used_on_account_deletion(tmp_path, monkeypatch):
    from datetime import datetime, timedelta, timezone
    main = load_main(tmp_path, monkeypatch)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        deliver_purchase(client, user, purchase_payload(main, user))
        expired_at = (datetime.now(timezone.utc) - timedelta(seconds=main.CREDIT_RESERVATION_TTL_SECONDS + 60)).isoformat()
        with main.db() as conn:
            main.execute(conn, "INSERT INTO credit_reservations (id, user_id, amount_usd_micros, kind, created_at) "
                         "VALUES (?, ?, ?, 'transcription', ?)",
                         ("expired-hold", user["payload"]["user"]["id"], 500_000, expired_at))
        assert client.delete("/v1/account", headers=user["headers"]).status_code == 200
        with main.db() as conn:
            assert conn.execute("SELECT unused_usd_micros FROM storekit_deleted_purchases").fetchone()[0] == 990_000


def test_retryable_storekit_verification_failure_returns_503(tmp_path, monkeypatch):
    main = load_production_main(tmp_path, monkeypatch)
    main.STOREKIT_ACCEPTED_ENVIRONMENTS = "PRODUCTION,SANDBOX"
    monkeypatch.setattr(main, "load_apple_root_certificates", lambda: [b"fake-root-cert"])
    retryable = main.VerificationException(main.VerificationStatus.RETRYABLE_VERIFICATION_FAILURE)
    wrong_env = main.VerificationException(main.VerificationStatus.INVALID_ENVIRONMENT)

    class FakeVerifier:
        def __init__(self, certs, online, env, bundle, app_id):
            self.env = env
        def verify_and_decode_signed_transaction(self, jws):
            raise retryable if self.env == main.Environment.PRODUCTION else wrong_env
        def verify_and_decode_notification(self, jws):
            raise retryable if self.env == main.Environment.PRODUCTION else wrong_env

    monkeypatch.setattr(main, "SignedDataVerifier", FakeVerifier)
    with pytest.raises(main.HTTPException) as tx_err:
        main.verify_storekit_payload(fake_jws({"environment": "Production"}))
    assert tx_err.value.status_code == 503
    with pytest.raises(main.HTTPException) as notif_err:
        main.verify_storekit_notification(fake_jws({"notificationType": "REFUND"}))
    assert notif_err.value.status_code == 503


def ledger_rows(main, user):
    with main.db() as conn:
        return sorted((row[0], row[1]) for row in conn.execute(
            "SELECT kind, amount_usd_micros FROM credit_ledger WHERE user_id = ?", (user["payload"]["user"]["id"],)))


def test_refund_during_a_live_clip_leaves_the_audio_sent_to_be_charged_once(tmp_path, monkeypatch):
    """Whether the refund or the settlement of the interrupted clip comes first,
    the audio already sent is charged once and the refund takes only the rest."""
    for refund_first in (True, False):
        (tmp_path / str(refund_first)).mkdir()
        main = load_main(tmp_path / str(refund_first), monkeypatch)
        with TestClient(main.app) as client:
            user = auth(client, "alice")
            payload = purchase_payload(main, user)
            deliver_purchase(client, user, payload)
            hold_credit(main, user, 500_000, used=297_000)
            verified_event(main, monkeypatch, payload)
            if refund_first:
                assert notify(client).status_code == 200
        with TestClient(main.app) as client:
            if not refund_first:
                assert notify(client).status_code == 200
            assert balance(client, user) == 0
        assert ledger_rows(main, user) == [
            ("storekit_purchase", 990_000), ("storekit_refund", -693_000), ("transcription", -297_000)]
        with main.db() as conn:
            assert main.ledger_balance_for_user(conn, user["payload"]["user"]["id"]) == 0


def test_refund_during_a_live_clip_keeps_the_audio_sent_since_the_last_meter_save(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    model = next(iter(main.REALTIME_PRICING))
    relay = type("Relay", (), {"forwarded_seconds": 600.0, "text": type("Text", (), {"usage_seconds": 600.0})()})()
    sent = main.realtime_cost(model, 600.0, minimum=False)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        deliver_purchase(client, user, payload)
        hold_credit(main, user, 500_000, used=1)
        main._realtime_sessions["live"] = {"user_id": user["payload"]["user"]["id"], "reservation_id": "hold-500000",
                                           "model": model, "relay": relay}
        try:
            verified_event(main, monkeypatch, payload)
            assert notify(client).status_code == 200
        finally:
            main._realtime_sessions.pop("live", None)
        with main.db() as conn:
            assert main.ledger_balance_for_user(conn, user["payload"]["user"]["id"]) == sent


def refund_holds(main):
    with main.db() as conn:
        return conn.execute("SELECT transaction_id, amount_usd_micros FROM storekit_refund_holds").fetchall()


@pytest.mark.parametrize("stale_kind", ["REFUND_DECLINED", "REFUND_REVERSED", "REFUND"])
def test_stale_refund_decision_does_not_release_credit_held_for_a_newer_refund_request(tmp_path, monkeypatch, stale_kind):
    """A decline, refund or reversal signed before the current consumption request
    is acknowledged but leaves that request's hold in place."""
    main = load_main(tmp_path, monkeypatch)
    monkeypatch.setattr(main, "send_refund_consumption", lambda tx, env, answer: True)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        deliver_purchase(client, user, payload)
        verified_event(main, monkeypatch, payload, kind="CONSUMPTION_REQUEST", signed_date=3000)
        assert notify(client).json() == {"ok": True, "answered": True}
        assert balance(client, user) == 0
        verified_event(main, monkeypatch, payload, kind=stale_kind, signed_date=2000)
        assert notify(client).status_code == 200
        assert balance(client, user) == 0
        assert len(refund_holds(main)) == 1
        verified_event(main, monkeypatch, payload, kind="REFUND_DECLINED", signed_date=4000)
        assert notify(client).status_code == 200
        assert refund_holds(main) == []


def test_refund_decline_signed_after_the_request_releases_its_hold(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    monkeypatch.setattr(main, "send_refund_consumption", lambda tx, env, answer: True)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        deliver_purchase(client, user, payload)
        verified_event(main, monkeypatch, payload, kind="CONSUMPTION_REQUEST", signed_date=3000)
        notify(client)
        assert balance(client, user) == 0
        verified_event(main, monkeypatch, payload, kind="REFUND_DECLINED", signed_date=3000)
        assert notify(client).status_code == 200
        assert balance(client, user) == 990_000
        assert refund_holds(main) == []


def test_older_consumption_request_arriving_late_does_not_replace_a_newer_hold(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    sent = []
    monkeypatch.setattr(main, "send_refund_consumption", lambda tx, env, answer: sent.append(answer) or True)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        deliver_purchase(client, user, payload)
        verified_event(main, monkeypatch, payload, kind="CONSUMPTION_REQUEST", signed_date=3000)
        notify(client)
        verified_event(main, monkeypatch, payload, kind="CONSUMPTION_REQUEST", signed_date=1000)
        assert notify(client).status_code == 200
        verified_event(main, monkeypatch, payload, kind="REFUND_DECLINED", signed_date=2000)
        assert notify(client).status_code == 200
        assert balance(client, user) == 0
        assert len(refund_holds(main)) == 1


def test_refund_hold_saved_before_holds_had_a_signed_date_is_kept_and_migrated(tmp_path, monkeypatch):
    main = load_main(tmp_path, monkeypatch)
    monkeypatch.setattr(main, "send_refund_consumption", lambda tx, env, answer: True)
    with TestClient(main.app) as client:
        user = auth(client, "alice")
        payload = purchase_payload(main, user)
        deliver_purchase(client, user, payload)
        with main.db() as conn:
            conn.execute("DROP TABLE storekit_refund_holds")
            conn.execute("CREATE TABLE storekit_refund_holds (transaction_id TEXT PRIMARY KEY, "
                         "user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE, "
                         "amount_usd_micros BIGINT NOT NULL, created_at TEXT NOT NULL)")
            conn.execute("INSERT INTO storekit_refund_holds VALUES (?, ?, ?, ?)",
                         ("refund-tx", user["payload"]["user"]["id"], 990_000, main.utc_now()))
    with TestClient(main.app) as client:
        main.init_db()
        with main.db() as conn:
            assert [tuple(r) for r in conn.execute("SELECT amount_usd_micros, signed_date FROM storekit_refund_holds")] == [
                (990_000, None)]
        assert balance(client, user) == 0
        verified_event(main, monkeypatch, payload, kind="REFUND_DECLINED", signed_date=1000)
        assert notify(client).status_code == 200
        assert balance(client, user) == 990_000
        assert refund_holds(main) == []
        verified_event(main, monkeypatch, payload, kind="CONSUMPTION_REQUEST", signed_date=2000)
        assert notify(client).json() == {"ok": True, "answered": True}
        with main.db() as conn:
            assert [tuple(r) for r in conn.execute("SELECT amount_usd_micros, signed_date FROM storekit_refund_holds")] == [
                (990_000, 2000)]
        assert balance(client, user) == 0
