from __future__ import annotations
from dictation import multilingual_hints, parse_context, provider_hints, normalize_transcript
from provider_admin import (MULTILINGUAL_MODELS, ProviderConfigStore, ProviderSettings, active_provider,
                            install_admin, transcription_form)
import realtime

import base64
import asyncio
import contextvars
import hashlib
import hmac
import ipaddress
import json
import logging
import math
import os
import re
import signal
import sqlite3
import shutil
import tempfile
from threading import BoundedSemaphore
import time
import traceback
import uuid
from collections import deque
from contextlib import asynccontextmanager, contextmanager
from datetime import date, datetime, timedelta, timezone
from concurrent.futures import Future, ThreadPoolExecutor
from typing import Annotated, Any, AsyncIterator, Callable, Optional, TypeVar

import httpx
import jwt
from fastapi import Depends, FastAPI, File, Form, Header, HTTPException, Request, UploadFile, WebSocket
from fastapi.responses import HTMLResponse, JSONResponse, Response, StreamingResponse
from jwt import PyJWKClient
from pydantic import BaseModel, Field
from starlette.formparsers import MultiPartException

try:
    import psycopg
    from psycopg.rows import dict_row
    from psycopg_pool import ConnectionPool
except ImportError:  # Local lightweight development can still use SQLite.
    psycopg = None
    dict_row = None
    ConnectionPool = None

try:
    from appstoreserverlibrary.models.Environment import Environment
    from appstoreserverlibrary.signed_data_verifier import SignedDataVerifier, VerificationException, VerificationStatus
except ImportError:
    Environment = None
    SignedDataVerifier = None
    VerificationException = None
    VerificationStatus = None


OPENAI_API_KEY = os.getenv("OPENAI_API_KEY", "")
OPENAI_BASE_URL = os.getenv("OPENAI_BASE_URL", "https://api.openai.com").rstrip("/")
OPENAI_TRANSCRIBE_MODEL = os.getenv("OPENAI_TRANSCRIBE_MODEL", "gpt-transcribe")
OPENAI_PROVIDER_ACCOUNT_ID = os.getenv("OPENAI_PROVIDER_ACCOUNT_ID", "openai-primary")
SUPPORT_EMAIL = os.getenv("SUPPORT_EMAIL", "kyleqi@apeonwheels.com")

DATABASE_URL = os.getenv("DATABASE_URL", "")
DATABASE_PATH = os.getenv("DATABASE_PATH", "./voicetype.sqlite3")

JWT_SECRET = os.getenv("JWT_SECRET", "")
JWT_ISSUER = os.getenv("JWT_ISSUER", "voicetype")
JWT_TTL_DAYS = int(os.getenv("JWT_TTL_DAYS", "365"))

APPLE_ISSUER = "https://appleid.apple.com"
APPLE_JWKS_URL = "https://appleid.apple.com/auth/keys"
APPLE_CLIENT_ID = os.getenv("APPLE_CLIENT_ID", "com.kyleqi.voicetype")
APPLE_BUNDLE_ID = os.getenv("APPLE_BUNDLE_ID", APPLE_CLIENT_ID)
APPLE_APP_APPLE_ID = os.getenv("APPLE_APP_APPLE_ID", "")
APPLE_AUTH_DEV_BYPASS = os.getenv("APPLE_AUTH_DEV_BYPASS", "").lower() in {"1", "true", "yes"}

# Sign in with Apple server-to-server credentials. Used to exchange the
# authorization code for a refresh token at sign-in and to revoke that token
# when the user deletes their account (App Store Guideline 5.1.1(v)).
APPLE_TOKEN_URL = os.getenv("APPLE_TOKEN_URL", "https://appleid.apple.com/auth/token")
APPLE_REVOKE_URL = os.getenv("APPLE_REVOKE_URL", "https://appleid.apple.com/auth/revoke")
APPLE_SIGNIN_TEAM_ID = os.getenv("APPLE_SIGNIN_TEAM_ID", "")
APPLE_SIGNIN_KEY_ID = os.getenv("APPLE_SIGNIN_KEY_ID", "")
APPLE_SIGNIN_PRIVATE_KEY = os.getenv("APPLE_SIGNIN_PRIVATE_KEY", "")
APPLE_SIGNIN_PRIVATE_KEY_PATH = os.getenv("APPLE_SIGNIN_PRIVATE_KEY_PATH", "")
APPLE_SIGNIN_PRIVATE_KEY_B64 = os.getenv("APPLE_SIGNIN_PRIVATE_KEY_B64", "")

STOREKIT_VERIFICATION_MODE = os.getenv("STOREKIT_VERIFICATION_MODE", "strict").lower()
ALLOW_UNVERIFIED_STOREKIT_JWS = os.getenv("ALLOW_UNVERIFIED_STOREKIT_JWS", "").lower() in {"1", "true", "yes"}
REQUIRE_STOREKIT_APP_ACCOUNT_TOKEN = os.getenv("REQUIRE_STOREKIT_APP_ACCOUNT_TOKEN", "true").lower() in {"1", "true", "yes"}
ALLOW_DEV_CREDIT = os.getenv("ALLOW_DEV_CREDIT", "").lower() in {"1", "true", "yes"}
DEV_CREDIT_SHARED_SECRET = os.getenv("DEV_CREDIT_SHARED_SECRET", "")
APPLE_STOREKIT_ENVIRONMENT = os.getenv("APPLE_STOREKIT_ENVIRONMENT", "PRODUCTION").upper()
STOREKIT_ACCEPTED_ENVIRONMENTS = os.getenv("STOREKIT_ACCEPTED_ENVIRONMENTS", APPLE_STOREKIT_ENVIRONMENT)
# Sandbox purchases cost the buyer nothing (TestFlight, sandbox Apple IDs), so
# they add credit only for the accounts listed here: account (user) ids, comma
# separated. Emails are not accepted. "*" credits every sandbox purchase; empty credits none.
STOREKIT_SANDBOX_CREDIT_USERS = os.getenv("STOREKIT_SANDBOX_CREDIT_USERS", "")
# "*" in STOREKIT_SANDBOX_CREDIT_USERS lets every sandbox purchase add credit,
# for App Review. It ends by itself at this date (YYYY-MM-DD, UTC), so a
# setting nobody remembered to turn back cannot give free credit for good.
STOREKIT_SANDBOX_CREDIT_ALL_UNTIL = os.getenv("STOREKIT_SANDBOX_CREDIT_ALL_UNTIL", "")
# App Store Server API key (App Store Connect > Users and Access > Integrations >
# In-App Purchase). With it the server answers Apple's refund consumption
# requests, so a refund covers only the credit that has not been used.
APP_STORE_SERVER_ISSUER_ID = os.getenv("APP_STORE_SERVER_ISSUER_ID", "")
APP_STORE_SERVER_KEY_ID = os.getenv("APP_STORE_SERVER_KEY_ID", "")
APP_STORE_SERVER_PRIVATE_KEY = os.getenv("APP_STORE_SERVER_PRIVATE_KEY", "")
APP_STORE_SERVER_PRIVATE_KEY_B64 = os.getenv("APP_STORE_SERVER_PRIVATE_KEY_B64", "")
APP_STORE_SERVER_PRIVATE_KEY_PATH = os.getenv("APP_STORE_SERVER_PRIVATE_KEY_PATH", "")
# Credit under a refund request stays unspendable until Apple decides.
REFUND_HOLD_TTL_SECONDS = int(os.getenv("REFUND_HOLD_TTL_SECONDS", str(7 * 24 * 3600)))
# Apple accepts refund requests for 90 days. For that long after an account is
# deleted, the server can still tell Apple how much of each credit pack was used.
DELETED_PURCHASE_RETENTION_DAYS = 90
DEBIT_ATTEMPTS = 4
APPLE_ROOT_CERTIFICATE_PATHS = os.getenv("APPLE_ROOT_CERTIFICATE_PATHS", "")
APPLE_ROOT_CERTIFICATE_PEMS_B64 = os.getenv("APPLE_ROOT_CERTIFICATE_PEMS_B64", "")

FALLBACK_AUDIO_TOKENS_PER_SECOND = float(os.getenv("FALLBACK_AUDIO_TOKENS_PER_SECOND", "50"))
APPLE_COMMISSION_BPS = int(os.getenv("APPLE_COMMISSION_BPS", "3000"))
TARGET_PROFIT_MARGIN_BPS = int(os.getenv("TARGET_PROFIT_MARGIN_BPS", "2000"))
MAX_AUDIO_BYTES = int(os.getenv("MAX_AUDIO_BYTES", str(24 * 1024 * 1024)))

USD_MICROS = 1_000_000
CREDIT_UNITS_PER_USD = 1_000_000
DEV_CREDIT_MAX_USD_MICROS = int(os.getenv("DEV_CREDIT_MAX_USD_MICROS", str(20 * USD_MICROS)))

# One-time welcome credit granted the first time a user signs in. Gives App
# Review (and real first-run users) something to transcribe without a purchase.
SIGNUP_GRANT_ENABLED = os.getenv("SIGNUP_GRANT_ENABLED", "true").lower() in {"1", "true", "yes"}
SIGNUP_GRANT_USD_MICROS = int(os.getenv("SIGNUP_GRANT_USD_MICROS", "100000"))
SIGNUP_GRANT_HMAC_SECRET = os.getenv("SIGNUP_GRANT_HMAC_SECRET", "")


def default_cost_markup_bps() -> int:
    if APPLE_COMMISSION_BPS >= 10_000:
        raise RuntimeError("APPLE_COMMISSION_BPS must be less than 10000.")
    gross_multiplier_bps = math.ceil((10_000 + TARGET_PROFIT_MARGIN_BPS) * 10_000 / (10_000 - APPLE_COMMISSION_BPS))
    return max(0, gross_multiplier_bps - 10_000)


DEFAULT_COST_MARKUP_BPS = default_cost_markup_bps()
COST_MARKUP_BPS = int(os.getenv("COST_MARKUP_BPS", str(DEFAULT_COST_MARKUP_BPS)))
MIN_TRANSCRIPTION_RESERVATION_USD_MICROS = int(os.getenv("MIN_TRANSCRIPTION_RESERVATION_USD_MICROS", "20000"))
CREDIT_RESERVATION_TTL_SECONDS = int(os.getenv("CREDIT_RESERVATION_TTL_SECONDS", "1800"))
TRANSCRIPTION_PROCESSING_LEASE_SECONDS = max(180, int(os.getenv("TRANSCRIPTION_PROCESSING_LEASE_SECONDS", "300")))
MAX_AUDIO_SECONDS = 600
AUDIO_DECODE_TIMEOUT_SECONDS = 20
PROVIDER_REQUEST_TIMEOUT_SECONDS = 120
_transcription_slots = BoundedSemaphore(max(1, min(4, int(os.getenv("MAX_CONCURRENT_TRANSCRIPTIONS", "2")))))
# A streamed transcription runs in its own task. A client that disconnects
# cancels only the response, so a finished transcript is still saved and
# charged once. The set holds each task until it ends.
_transcription_stream_tasks: set[asyncio.Task] = set()
TRANSCRIPTION_STREAM_KEEPALIVE_SECONDS = 15
# Shutdown waits this long for streams whose clients left (Docker stops a
# container after 10 seconds), then cancels them, which charges nothing.
TRANSCRIPTION_STREAM_SHUTDOWN_GRACE_SECONDS = 5
# Live transcription: the app streams audio over a WebSocket while recording
# and sees text as it is spoken. People turn it on in the app; this switch and
# the optional user list let the owner limit it. A session holds a socket for
# the whole clip, so live sessions have their own limit, not the upload slots.
REALTIME_TRANSCRIPTION_ENABLED = os.getenv("REALTIME_TRANSCRIPTION_ENABLED", "true").lower() in {"1", "true", "yes"}
REALTIME_TRANSCRIPTION_MODEL = os.getenv("REALTIME_TRANSCRIPTION_MODEL", "gpt-live-transcribe").strip()
MAX_CONCURRENT_REALTIME_SESSIONS = max(1, min(32, int(os.getenv("MAX_CONCURRENT_REALTIME_SESSIONS", "8"))))
REALTIME_ALLOWED_USER_IDS = frozenset(
    user_id.strip() for user_id in os.getenv("REALTIME_ALLOWED_USER_IDS", "").split(",") if user_id.strip())
REALTIME_RATE_LIMIT_PER_WINDOW = int(os.getenv("REALTIME_RATE_LIMIT_PER_WINDOW", "30"))
# After the app ends a live clip, an upload of the same recording waits this
# long for the live result instead of transcribing it a second time.
REALTIME_COMMIT_GRACE_SECONDS = realtime.COMMIT_TIMEOUT_SECONDS + 5
# The credit hold always covers the audio sent so far plus this much more.
REALTIME_HOLD_AHEAD_SECONDS = 15
REALTIME_FINGERPRINT_VERSION = 3

RATE_LIMIT_ENABLED = os.getenv("RATE_LIMIT_ENABLED", "true").lower() in {"1", "true", "yes"}
RATE_LIMIT_WINDOW_SECONDS = int(os.getenv("RATE_LIMIT_WINDOW_SECONDS", "60"))
AUTH_RATE_LIMIT_PER_WINDOW = int(os.getenv("AUTH_RATE_LIMIT_PER_WINDOW", "20"))
TRANSCRIPTION_RATE_LIMIT_PER_WINDOW = int(os.getenv("TRANSCRIPTION_RATE_LIMIT_PER_WINDOW", "30"))
BILLING_RATE_LIMIT_PER_WINDOW = int(os.getenv("BILLING_RATE_LIMIT_PER_WINDOW", "60"))
STOREKIT_NOTIFICATION_RATE_LIMIT_PER_WINDOW = int(os.getenv("STOREKIT_NOTIFICATION_RATE_LIMIT_PER_WINDOW", "600"))
RATE_LIMIT_MAX_KEYS = int(os.getenv("RATE_LIMIT_MAX_KEYS", "20000"))
RATE_LIMIT_CLEANUP_INTERVAL_SECONDS = int(os.getenv("RATE_LIMIT_CLEANUP_INTERVAL_SECONDS", "60"))
TRUSTED_PROXY_CIDRS = os.getenv("TRUSTED_PROXY_CIDRS", "127.0.0.1/32,::1/128")

_STANDARD_LOG_RECORD_FIELDS = set(logging.makeLogRecord({}).__dict__.keys())


class MessageFreeFormatter(logging.Formatter):
    """Logs where an exception was raised and its type, never its message.

    A database or provider error can quote the row or the request it failed
    on, which may hold a transcript or a token."""

    def formatException(self, ei: Any) -> str:
        lines: list[str] = []
        error, seen = ei[1], set()
        while error is not None and id(error) not in seen:
            seen.add(id(error))
            lines.append(type(error).__name__)
            lines.extend(f"  {frame.filename}:{frame.lineno} in {frame.name}"
                         for frame in traceback.extract_tb(error.__traceback__))
            error = error.__cause__ or (None if error.__suppress_context__ else error.__context__)
        return "\n".join(lines)


class JsonExtraFormatter(MessageFreeFormatter):
    def format(self, record: logging.LogRecord) -> str:
        payload = {
            "timestamp": datetime.now(timezone.utc).isoformat(),
            "level": record.levelname,
            "logger": record.name,
            "message": record.getMessage(),
        }
        for key, value in record.__dict__.items():
            if key not in _STANDARD_LOG_RECORD_FIELDS and not key.startswith("_"):
                payload[key] = value
        if record.exc_info:
            payload["exception"] = self.formatException(record.exc_info)
        return json.dumps(payload, default=str, separators=(",", ":"))


def configure_logging() -> None:
    level = os.getenv("LOG_LEVEL", "INFO").upper()
    log_format = os.getenv("LOG_FORMAT", "json").lower()
    handler = logging.StreamHandler()
    if log_format == "json":
        handler.setFormatter(JsonExtraFormatter())
    else:
        handler.setFormatter(MessageFreeFormatter("%(asctime)s %(levelname)s %(name)s %(message)s"))
    root_logger = logging.getLogger()
    root_logger.handlers = [handler]
    root_logger.setLevel(level)


configure_logging()
logger = logging.getLogger("voicetype.api")
_rate_limit_hits: dict[str, deque[float]] = {}
_rate_limit_last_cleanup = 0.0
_IDENTIFIER_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
_trusted_proxy_networks = [
    ipaddress.ip_network(value.strip())
    for value in TRUSTED_PROXY_CIDRS.split(",")
    if value.strip()
]


DEFAULT_PRODUCTS = [
    {
        "id": "com.kyleqi.voicetype.credits.small",
        "display_name": "990,000 credits",
        "credit_usd_micros": 990_000,
        "subtitle": "$0.99 pack",
    },
    {
        "id": "com.kyleqi.voicetype.credits.medium",
        "display_name": "4,990,000 credits",
        "credit_usd_micros": 4_990_000,
        "subtitle": "$4.99 pack",
    },
    {
        "id": "com.kyleqi.voicetype.credits.large",
        "display_name": "19,990,000 credits",
        "credit_usd_micros": 19_990_000,
        "subtitle": "$19.99 pack",
    },
]


MODEL_PRICING = {
    "gpt-transcribe": {"basis": "audio_minutes", "per_minute_usd_micros": 4_500},
    "whisper-1": {"basis": "audio_minutes", "per_minute_usd_micros": 6_000},
    "gpt-4o-mini-transcribe": {
        "basis": "tokens",
        "input_per_million_usd_micros": 1_250_000,
        "output_per_million_usd_micros": 5_000_000,
    },
    "gpt-4o-transcribe": {
        "basis": "tokens",
        "input_per_million_usd_micros": 2_500_000,
        "output_per_million_usd_micros": 10_000_000,
    },
    "gpt-4o-transcribe-diarize": {
        "basis": "tokens",
        "input_per_million_usd_micros": 2_500_000,
        "output_per_million_usd_micros": 10_000_000,
    },
}

MODEL_NAMES = {
    "gpt-transcribe": "GPT Transcribe",
    "gpt-4o-mini-transcribe": "GPT-4o mini Transcribe",
    "gpt-4o-transcribe": "GPT-4o Transcribe",
    "whisper-1": "Whisper",
    "gpt-4o-transcribe-diarize": "GPT-4o Transcribe Diarize",
}
# OpenAI shuts these down on this date. A model someone chose in the app falls
# back to the service default from then on instead of failing every dictation.
MODEL_RETIREMENTS = {
    model: date(2027, 2, 26)
    for model in ("whisper-1", "gpt-4o-mini-transcribe", "gpt-4o-transcribe", "gpt-4o-transcribe-diarize")
}
# Models people can pick in the app, in display order. Token-priced models are
# billed on reported usage; OpenAI's published per-minute estimate is shown.
SELECTABLE_MODELS = {
    "gpt-transcribe": {"typical_per_minute_usd_micros": 4_500, "streaming": True},
    "gpt-4o-mini-transcribe": {"typical_per_minute_usd_micros": 3_000, "streaming": True},
    "gpt-4o-transcribe": {"typical_per_minute_usd_micros": 6_000, "streaming": True},
    "whisper-1": {"typical_per_minute_usd_micros": 6_000, "streaming": False},
}
RECOMMENDED_MODEL = "gpt-transcribe"
# Live transcription is billed per minute of audio sent to the provider. These
# stay out of MODEL_PRICING so uploads cannot select a live-only model.
REALTIME_PRICING = {"gpt-live-transcribe": 17_000, "gpt-transcribe": 4_500}
REALTIME_MODEL_NAMES = {"gpt-live-transcribe": "GPT Live Transcribe", "gpt-transcribe": "GPT Transcribe"}
if set(REALTIME_PRICING) != set(realtime.REALTIME_MODELS):
    raise RuntimeError("Every live transcription model needs a price.")


provider_store = ProviderConfigStore(
    os.getenv("PROVIDER_CONFIG_PATH", ""), os.getenv("PROVIDER_CONFIG_ENCRYPTION_KEY", ""),
    lambda: ProviderSettings(model=OPENAI_TRANSCRIBE_MODEL, account_id=OPENAI_PROVIDER_ACCOUNT_ID,
                             api_key=OPENAI_API_KEY, base_url=OPENAI_BASE_URL),
)


def request_provider() -> ProviderSettings:
    return active_provider.get() or provider_store.current()


_db_executor = ThreadPoolExecutor(max_workers=int(os.getenv("DATABASE_POOL_MAX_SIZE", "10")), thread_name_prefix="db")
_event_loop: Optional[asyncio.AbstractEventLoop] = None
Result = TypeVar("Result")


async def off_event_loop(work: Callable[[], Result]) -> Result:
    """Runs a database transaction on a worker thread.

    A transaction can wait for a pooled connection or for a row another request
    has locked. On the event loop that wait would stop every request and live
    session of the process. A cancelled caller still waits for the transaction,
    which commits or fails on its thread either way, so its cleanup knows what
    was written.
    """
    ctx = contextvars.copy_context()
    future = asyncio.get_running_loop().run_in_executor(_db_executor, ctx.run, work)
    try:
        return await asyncio.shield(future)
    except asyncio.CancelledError:
        await asyncio.wait([future])
        if not future.cancelled():
            future.exception()
        raise


def on_event_loop(work: Callable[[], None]) -> None:
    """Runs work that touches live sessions on the event loop, from any thread."""
    loop = _event_loop
    try:
        running = asyncio.get_running_loop()
    except RuntimeError:
        running = None
    if loop is None or running is loop or not loop.is_running():
        work()
    else:
        loop.call_soon_threadsafe(work)


def call_on_event_loop(work: Callable[[], Result]) -> Result:
    """Runs work on the event loop and waits for its result, from any thread."""
    loop = _event_loop
    try:
        running = asyncio.get_running_loop()
    except RuntimeError:
        running = None
    if loop is None or running is loop or not loop.is_running():
        return work()
    done: Future[Result] = Future()

    def run() -> None:
        try:
            done.set_result(work())
        except BaseException as exc:
            done.set_exception(exc)

    loop.call_soon_threadsafe(run)
    return done.result(timeout=5)


@asynccontextmanager
async def lifespan(_: FastAPI) -> Any:
    global _event_loop
    global _provider_http
    _event_loop = asyncio.get_running_loop()
    watch_for_server_stop()
    on_startup()
    _provider_http = new_provider_http()
    try:
        yield
    finally:
        await finish_transcription_streams()
        client, _provider_http = _provider_http, None
        if client is not None:
            await client.aclose()
        on_shutdown()


def new_provider_http() -> httpx.AsyncClient:
    return httpx.AsyncClient(timeout=httpx.Timeout(120.0), follow_redirects=False, trust_env=False)


# One connection pool to the provider for the whole process: building a client
# per request costs an SSL context on the event loop and a new TLS handshake.
_provider_http: Optional[httpx.AsyncClient] = None


@asynccontextmanager
async def provider_http() -> AsyncIterator[httpx.AsyncClient]:
    if _provider_http is not None:
        yield _provider_http
        return
    # Outside the running service, as in a one-off call, a client of its own.
    async with new_provider_http() as client:
        yield client


def request_body_limit(path: str) -> int:
    path = path.rstrip("/")
    if path == "/v1/transcriptions":
        return MAX_AUDIO_BYTES + 65536
    return {
        "/v1/auth/apple": 32768,
        "/v1/billing/storekit/transactions": 98304,
        "/v1/billing/storekit/notifications": 196608,
    }.get(path, 1048576)


def request_size_error(path: str) -> str:
    return "Audio upload is too large." if path.rstrip("/") == "/v1/transcriptions" else "Request body is too large."


class RequestBodyLimitMiddleware:
    """Bound bytes before JSON parsing or multipart spooling, independent of headers."""

    def __init__(self, app: Any) -> None:
        self.app = app

    async def __call__(self, scope: Any, receive: Any, send: Any) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return
        limit = request_body_limit(scope.get("path", ""))
        detail = request_size_error(scope.get("path", ""))
        received = 0
        exceeded = False
        replacement_sent = False

        async def limited_receive() -> Any:
            nonlocal received, exceeded
            message = await receive()
            if message["type"] == "http.request":
                received += len(message.get("body", b""))
                if received > limit:
                    exceeded = True
                    # Starlette closes all partially spooled files on this
                    # exception. A generic exception would bypass that cleanup.
                    raise MultiPartException(detail)
            return message

        async def too_large_response() -> None:
            nonlocal replacement_sent
            if not replacement_sent:
                replacement_sent = True
                await JSONResponse(status_code=413, content={"detail": detail})(scope, receive, send)

        async def limited_send(message: Any) -> None:
            if exceeded:
                # Request.form() converts multipart errors to HTTP 400. Preserve
                # the parser's cleanup while returning the correct upload status.
                await too_large_response()
            else:
                await send(message)

        try:
            await self.app(scope, limited_receive, limited_send)
        except Exception:
            if not exceeded:
                raise
            await too_large_response()


app = FastAPI(title="VoiceType API", version="0.3.0", lifespan=lifespan)
install_admin(app, provider_store, MODEL_PRICING, logger)
app.add_middleware(RequestBodyLimitMiddleware)
apple_jwks = PyJWKClient(APPLE_JWKS_URL)
pg_pool: Optional[Any] = None


# The published policy and support pages live on the public website. These
# pages are a short pointer to them, so there is one text to keep current.
PUBLIC_PRIVACY_URL = os.getenv("PUBLIC_PRIVACY_URL", "https://apeonwheels.com/voicetype/privacy/")
PUBLIC_SUPPORT_URL = os.getenv("PUBLIC_SUPPORT_URL", "https://apeonwheels.com/voicetype/support/")


def pointer_page_html(title: str, body: str) -> str:
    return f"""<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>{title}</title>
  <style>
    :root {{ color-scheme: light dark; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; line-height: 1.55; }}
    body {{ margin: 0; padding: 40px 20px; }}
    main {{ max-width: 760px; margin: 0 auto; }}
  </style>
</head>
<body>
<main>
  <h1>{title}</h1>
{body}
</main>
</body>
</html>"""


def privacy_policy_html() -> str:
    return pointer_page_html("VoiceType Privacy Policy", f"""  <p>The full policy is at <a href="{PUBLIC_PRIVACY_URL}">{PUBLIC_PRIVACY_URL}</a>.</p>
  <ul>
    <li>The microphone is on only while you dictate.</li>
    <li>We do not keep your audio. It is passed to an AI transcription provider, whose own policy sets how long it keeps it.</li>
    <li>We do not track you across other apps or websites.</li>
    <li>You can delete your account in VoiceType: Settings, then Delete account.</li>
  </ul>
  <p>Questions or requests: <a href="mailto:{SUPPORT_EMAIL}">{SUPPORT_EMAIL}</a></p>""")


def support_page_html() -> str:
    return pointer_page_html("VoiceType Support", f"""  <p>The setup guide and help are at <a href="{PUBLIC_SUPPORT_URL}">{PUBLIC_SUPPORT_URL}</a>.</p>
  <p>For help with VoiceType, billing, account deletion, or privacy, email
  <a href="mailto:{SUPPORT_EMAIL}">{SUPPORT_EMAIL}</a>.</p>
  <p>Read the <a href="/privacy">VoiceType Privacy Policy</a>.</p>""")


@app.middleware("http")
async def rate_limit_middleware(request: Request, call_next: Any) -> Any:
    content_length = request.headers.get("content-length")
    if content_length:
        try:
            request_size = int(content_length)
        except ValueError:
            return JSONResponse(status_code=400, content={"detail": "Invalid Content-Length."})
        if request_size < 0:
            return JSONResponse(status_code=400, content={"detail": "Invalid Content-Length."})
        if request_size > request_body_limit(request.url.path):
            return JSONResponse(status_code=413, content={"detail": request_size_error(request.url.path)})
    rate_limit = rate_limit_for_path(request.url.path)
    if RATE_LIMIT_ENABLED and rate_limit:
        allowed, retry_after = check_rate_limit(request, limit=rate_limit, window_seconds=RATE_LIMIT_WINDOW_SECONDS)
        if not allowed:
            logger.warning("rate_limit_exceeded", extra={"path": request.url.path, "retry_after": retry_after})
            return JSONResponse(
                status_code=429,
                content={"detail": "Too many requests. Try again shortly."},
                headers={"Retry-After": str(retry_after)},
            )

    started = time.monotonic()
    try:
        response = await call_next(request)
    except Exception:
        logger.exception("request_failed", extra={"path": request.url.path})
        raise

    if response.status_code >= 400 and request.url.path.startswith("/v1/"):
        logger.warning(
            "request_error_response",
            extra={
                "path": request.url.path,
                "status_code": response.status_code,
                "duration_ms": round((time.monotonic() - started) * 1000, 2),
            },
        )
    if request.url.path.startswith("/v1/"):
        # Every answer here is one account's. Nothing between the service and
        # the app, nor the app's own cache, may keep it for the next request,
        # which can be another account's on the same device.
        response.headers.setdefault("Cache-Control", "no-store")
    return response


class AppleAuthRequest(BaseModel):
    identity_token: str = Field(min_length=4, max_length=16384)
    authorization_code: Optional[str] = Field(default=None, max_length=4096)
    email: Optional[str] = Field(default=None, max_length=320)
    full_name: Optional[str] = Field(default=None, max_length=256)


class AuthUser(BaseModel):
    id: str
    email: Optional[str] = None


class BalancePayload(BaseModel):
    balance_usd_micros: int
    balance_credit_units: int
    formatted: str


class AuthResponse(BaseModel):
    token: str
    user: AuthUser
    balance: BalancePayload


class CreditProduct(BaseModel):
    id: str
    display_name: str
    credit_usd_micros: int
    credit_units: int
    subtitle: str


class StoreKitTransactionRequest(BaseModel):
    signed_transaction: str = Field(min_length=16, max_length=65536)


class StoreKitNotificationRequest(BaseModel):
    signedPayload: str = Field(min_length=16, max_length=131072)


class PurchaseCreditResponse(BaseModel):
    balance: BalancePayload
    granted_usd_micros: int
    granted_credit_units: int
    already_processed: bool


class DevCreditRequest(BaseModel):
    amount_usd_micros: int = Field(gt=0, le=100 * USD_MICROS)


class ChargePayload(BaseModel):
    cost_usd_micros: int
    cost_credit_units: int
    formatted: str
    pricing_basis: str


class TranscriptionResponse(BaseModel):
    id: str
    transcript: str
    model: str
    charge: ChargePayload
    balance: BalancePayload


class TranscriptionModel(BaseModel):
    id: str
    name: str
    recommended: bool
    streaming: bool
    retires_on: Optional[str]
    pricing_basis: str
    credit_units_per_minute: int
    formatted_per_minute: str


class RealtimeTranscriptionModel(BaseModel):
    id: str
    name: str
    recommended: bool
    # True for models that only transcribe live audio, not uploaded recordings.
    live_only: bool
    # "while_speaking" or "after_pauses".
    text_timing: str
    retires_on: Optional[str]
    pricing_basis: str
    credit_units_per_minute: int
    formatted_per_minute: str


class RealtimeTranscriptionCatalog(BaseModel):
    available: bool
    default_model: str
    models: list[RealtimeTranscriptionModel]


class TranscriptionModelsResponse(BaseModel):
    default_model: str
    default_model_name: str
    models: list[TranscriptionModel]
    # Absent from older servers; apps then offer only uploads.
    realtime: Optional[RealtimeTranscriptionCatalog] = None


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat()


def credit_units_from_usd_micros(micros: int) -> int:
    return math.ceil(micros * CREDIT_UNITS_PER_USD / USD_MICROS)


def format_credits(micros: int) -> str:
    return f"{credit_units_from_usd_micros(micros):,} credits"


def is_postgres() -> bool:
    return DATABASE_URL.startswith(("postgres://", "postgresql://"))


def product_catalog() -> list[dict[str, Any]]:
    raw = os.getenv("CREDIT_PRODUCTS_JSON", "")
    if raw:
        parsed = json.loads(raw)
        if not isinstance(parsed, list):
            raise RuntimeError("CREDIT_PRODUCTS_JSON must be a JSON list.")
        return parsed
    return DEFAULT_PRODUCTS


def product_payload(product: dict[str, Any]) -> dict[str, Any]:
    credit = int(product["credit_usd_micros"])
    return {**product, "credit_units": credit_units_from_usd_micros(credit)}


def product_by_id(product_id: str) -> dict[str, Any]:
    for product in product_catalog():
        if product["id"] == product_id:
            return product
    raise HTTPException(status_code=400, detail=f"Unknown product id: {product_id}")


def sql(query: str) -> str:
    return query.replace("?", "%s") if is_postgres() else query


def quote_identifier(identifier: str) -> str:
    if not _IDENTIFIER_RE.match(identifier):
        raise RuntimeError(f"Unsafe SQL identifier: {identifier}")
    return f'"{identifier}"'


def row_to_dict(row: Any) -> dict[str, Any]:
    return dict(row) if row is not None else {}


def execute(conn: Any, query: str, params: tuple[Any, ...] = ()) -> Any:
    return conn.execute(sql(query), params)


def is_unique_violation(exc: BaseException) -> bool:
    if isinstance(exc, sqlite3.IntegrityError):
        return "UNIQUE constraint failed" in str(exc)
    if psycopg is not None and isinstance(exc, psycopg.errors.UniqueViolation):
        return True
    return False


def rate_limit_for_path(path: str) -> Optional[int]:
    if path in ("/v1/auth/apple", "/v1/account"):
        return AUTH_RATE_LIMIT_PER_WINDOW
    if path == "/v1/transcriptions":
        return TRANSCRIPTION_RATE_LIMIT_PER_WINDOW
    if path == "/v1/billing/storekit/notifications":
        # Apple sends every customer's notifications from a few addresses.
        return STOREKIT_NOTIFICATION_RATE_LIMIT_PER_WINDOW
    if path.startswith("/v1/billing/"):
        return BILLING_RATE_LIMIT_PER_WINDOW
    return None


def rate_limit_identity(request: Request) -> str:
    # Sign-in is always limited by IP. Unverified or freshly rotated bearer
    # strings must not create a new bucket for each request.
    authorization = request.headers.get("authorization", "")
    if request.url.path != "/v1/auth/apple" and authorization.startswith("Bearer ") and JWT_SECRET:
        try:
            payload = decode_session_token(authorization.removeprefix("Bearer ").strip())
            return f"user:{payload['sub']}"
        except jwt.PyJWTError:
            pass
    return f"ip:{client_ip_for_rate_limit(request)}"


def client_ip_for_rate_limit(request: Request) -> str:
    remote_host = request.client.host if request.client else "unknown"
    if not is_trusted_proxy(remote_host):
        return remote_host

    real_ip = normalized_ip(request.headers.get("x-real-ip", ""))
    if real_ip:
        return real_ip

    forwarded_for = request.headers.get("x-forwarded-for", "")
    forwarded_ips = [normalized_ip(value) for value in forwarded_for.split(",")]
    forwarded_ips = [value for value in forwarded_ips if value]
    if forwarded_ips:
        return forwarded_ips[-1]
    return remote_host


def normalized_ip(value: str) -> Optional[str]:
    candidate = value.strip()
    if not candidate:
        return None
    try:
        return str(ipaddress.ip_address(candidate))
    except ValueError:
        return None


def is_trusted_proxy(host: str) -> bool:
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        return False
    return any(address in network for network in _trusted_proxy_networks)


def cleanup_rate_limit_hits(now: float, window_seconds: int) -> None:
    for key, hits in list(_rate_limit_hits.items()):
        while hits and now - hits[0] >= window_seconds:
            hits.popleft()
        if not hits:
            del _rate_limit_hits[key]

    if len(_rate_limit_hits) > RATE_LIMIT_MAX_KEYS:
        overflow = len(_rate_limit_hits) - RATE_LIMIT_MAX_KEYS
        oldest_keys = sorted(_rate_limit_hits, key=lambda key: _rate_limit_hits[key][-1] if _rate_limit_hits[key] else 0)[:overflow]
        for key in oldest_keys:
            _rate_limit_hits.pop(key, None)


def check_rate_limit(request: Request, *, limit: int, window_seconds: int) -> tuple[bool, int]:
    global _rate_limit_last_cleanup
    now = time.monotonic()
    if now - _rate_limit_last_cleanup >= RATE_LIMIT_CLEANUP_INTERVAL_SECONDS:
        cleanup_rate_limit_hits(now, window_seconds)
        _rate_limit_last_cleanup = now

    key = f"{request.url.path}:{rate_limit_identity(request)}"
    hits = _rate_limit_hits.setdefault(key, deque())
    while hits and now - hits[0] >= window_seconds:
        hits.popleft()
    if len(hits) >= limit:
        retry_after = max(1, math.ceil(window_seconds - (now - hits[0])))
        return False, retry_after
    hits.append(now)
    return True, 0


def column_exists(conn: Any, table: str, column: str) -> bool:
    if is_postgres():
        row = execute(
            conn,
            """
            SELECT 1
            FROM information_schema.columns
            WHERE table_name = ? AND column_name = ?
            LIMIT 1
            """,
            (table, column),
        ).fetchone()
        return row is not None

    rows = conn.execute(f"PRAGMA table_info({quote_identifier(table)})").fetchall()
    return any(row_to_dict(row).get("name") == column for row in rows)


def add_column_if_missing(conn: Any, table: str, column: str, definition: str) -> None:
    if not column_exists(conn, table, column):
        conn.execute(
            f"ALTER TABLE {quote_identifier(table)} "
            f"ADD COLUMN {quote_identifier(column)} {safe_column_definition(definition)}"
        )


def safe_column_definition(definition: str) -> str:
    if any(marker in definition for marker in (";", "--", "/*", "*/")):
        raise RuntimeError("Unsafe SQL column definition.")
    return definition


def ensure_schema_migrations(conn: Any) -> None:
    # Keeps existing local/dev databases usable as the ledger schema evolves.
    add_column_if_missing(conn, "users", "updated_at", "TEXT")
    execute(conn, "UPDATE users SET updated_at = created_at WHERE updated_at IS NULL")
    add_column_if_missing(conn, "users", "apple_refresh_token", "TEXT")
    # Sessions signed out before their expiry. A device that could not remove
    # its copy of the token, or was reinstalled, cannot bring one back.
    add_column_if_missing(conn, "users", "unnamed_sessions_ended_at", "BIGINT")
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS ended_sessions (
            jti TEXT PRIMARY KEY,
            user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
            expires_at BIGINT NOT NULL
        )
        """
    )

    add_column_if_missing(conn, "credit_ledger", "source_id", "TEXT")
    add_column_if_missing(conn, "credit_reservations", "used_usd_micros", "BIGINT NOT NULL DEFAULT 0")
    # The recording a live hold is for, so a restart can settle it against
    # what the same recording was already charged.
    add_column_if_missing(conn, "credit_reservations", "request_key", "TEXT")
    # Every charge for one recording, whichever way it reached the service: a
    # live session, its upload, a retry. A recording is paid for once.
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS recording_charges (
            user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
            request_key TEXT NOT NULL,
            source_id TEXT NOT NULL,
            amount_usd_micros BIGINT NOT NULL,
            PRIMARY KEY (user_id, source_id)
        )
        """
    )
    conn.execute("CREATE INDEX IF NOT EXISTS recording_charges_by_key ON recording_charges (user_id, request_key)")
    # What Apple is told about a deleted account's recent credit packs if a
    # refund is requested after the deletion. It names no account.
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS storekit_deleted_purchases (
            transaction_id TEXT PRIMARY KEY,
            grant_usd_micros BIGINT NOT NULL,
            unused_usd_micros BIGINT NOT NULL,
            created_at TEXT NOT NULL
        )
        """
    )
    add_column_if_missing(conn, "storekit_transactions", "environment", "TEXT")
    add_column_if_missing(conn, "storekit_transactions", "original_transaction_id", "TEXT")
    add_column_if_missing(conn, "storekit_transactions", "app_account_token", "TEXT")

    add_column_if_missing(conn, "transcriptions", "provider_account_id", "TEXT NOT NULL DEFAULT 'openai-primary'")
    add_column_if_missing(conn, "transcriptions", "input_tokens", "BIGINT")
    add_column_if_missing(conn, "transcriptions", "output_tokens", "BIGINT")
    add_column_if_missing(conn, "transcriptions", "pricing_basis", "TEXT NOT NULL DEFAULT 'duration_estimate'")

    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS transcription_requests (
            user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
            request_key TEXT NOT NULL,
            fingerprint TEXT NOT NULL,
            attempt_id TEXT NOT NULL,
            transcription_id TEXT REFERENCES transcriptions(id) ON DELETE CASCADE,
            updated_at TEXT NOT NULL,
            PRIMARY KEY (user_id, request_key)
        )
        """
    )
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS signup_grant_claims (
            identity_hash TEXT PRIMARY KEY,
            granted_at TEXT NOT NULL
        )
        """
    )
    add_column_if_missing(conn, "transcription_requests", "fingerprint_version", "INTEGER NOT NULL DEFAULT 1")
    add_column_if_missing(conn, "transcription_requests", "selected_model", "TEXT")
    add_column_if_missing(conn, "transcription_requests", "realtime_committed_at", "TEXT")
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS storekit_refund_states (
            transaction_id TEXT PRIMARY KEY,
            user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
            product_id TEXT NOT NULL,
            is_refunded INTEGER NOT NULL,
            signed_date BIGINT NOT NULL
        )
        """
    )
    add_column_if_missing(conn, "storekit_refund_states", "refunded_usd_micros", "BIGINT")
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS storekit_refund_holds (
            transaction_id TEXT PRIMARY KEY,
            user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
            amount_usd_micros BIGINT NOT NULL,
            created_at TEXT NOT NULL
        )
        """
    )
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS storekit_notification_events (
            notification_id TEXT PRIMARY KEY,
            user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
            transaction_id TEXT NOT NULL,
            notification_type TEXT NOT NULL,
            signed_date BIGINT NOT NULL,
            created_at TEXT NOT NULL
        )
        """
    )
    # Backfill before deletion can remove the old ledger. Only the keyed hash
    # and grant time survive deletion; this table has no account foreign key.
    if SIGNUP_GRANT_HMAC_SECRET or APPLE_AUTH_DEV_BYPASS:
        rows = execute(conn, "SELECT u.apple_sub, MIN(l.created_at) AS granted_at "
                       "FROM users u JOIN credit_ledger l ON l.user_id = u.id "
                       "WHERE l.kind = 'signup_grant' GROUP BY u.apple_sub").fetchall()
        for row in rows:
            item = row_to_dict(row)
            execute(conn, "INSERT INTO signup_grant_claims (identity_hash, granted_at) VALUES (?, ?) "
                    "ON CONFLICT (identity_hash) DO NOTHING",
                    (signup_grant_identity_hash(item["apple_sub"]), item["granted_at"]))

    conn.execute("CREATE INDEX IF NOT EXISTS credit_ledger_user_created_idx ON credit_ledger(user_id, created_at DESC)")
    conn.execute("CREATE INDEX IF NOT EXISTS credit_reservations_user_created_idx ON credit_reservations(user_id, created_at)")
    conn.execute("CREATE INDEX IF NOT EXISTS transcriptions_user_created_idx ON transcriptions(user_id, created_at DESC)")
    conn.execute("CREATE UNIQUE INDEX IF NOT EXISTS credit_ledger_source_id_unique_idx ON credit_ledger(source_id) WHERE source_id IS NOT NULL")


@contextmanager
def db() -> Any:
    if is_postgres():
        if pg_pool is None:
            raise HTTPException(status_code=500, detail="Postgres pool is not initialized.")
        with pg_pool.connection() as conn:
            with conn.transaction():
                yield conn
        return

    conn = sqlite3.connect(DATABASE_PATH)
    conn.row_factory = sqlite3.Row
    try:
        conn.execute("PRAGMA foreign_keys = ON")
        conn.execute("BEGIN IMMEDIATE")
        yield conn
        conn.commit()
    except Exception:
        if conn.in_transaction:
            conn.rollback()
        raise
    finally:
        conn.close()


def init_db() -> None:
    if is_postgres():
        with db() as conn:
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS users (
                    id TEXT PRIMARY KEY,
                    apple_sub TEXT NOT NULL UNIQUE,
                    email TEXT,
                    full_name TEXT,
                    apple_refresh_token TEXT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                )
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS credit_ledger (
                    id TEXT PRIMARY KEY,
                    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    amount_usd_micros BIGINT NOT NULL,
                    kind TEXT NOT NULL,
                    description TEXT NOT NULL,
                    source_id TEXT UNIQUE,
                    created_at TEXT NOT NULL
                )
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS credit_reservations (
                    id TEXT PRIMARY KEY,
                    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    amount_usd_micros BIGINT NOT NULL,
                    kind TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    used_usd_micros BIGINT NOT NULL DEFAULT 0
                )
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS storekit_transactions (
                    transaction_id TEXT PRIMARY KEY,
                    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    product_id TEXT NOT NULL,
                    signed_transaction TEXT NOT NULL,
                    environment TEXT,
                    original_transaction_id TEXT,
                    app_account_token TEXT,
                    created_at TEXT NOT NULL
                )
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS transcriptions (
                    id TEXT PRIMARY KEY,
                    user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                    provider_account_id TEXT NOT NULL,
                    model TEXT NOT NULL,
                    audio_seconds DOUBLE PRECISION NOT NULL,
                    transcript TEXT NOT NULL,
                    input_tokens BIGINT,
                    output_tokens BIGINT,
                    cost_usd_micros BIGINT NOT NULL,
                    pricing_basis TEXT NOT NULL,
                    created_at TEXT NOT NULL
                )
                """
            )
            ensure_schema_migrations(conn)
        return

    with db() as conn:
        conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS users (
                id TEXT PRIMARY KEY,
                apple_sub TEXT NOT NULL UNIQUE,
                email TEXT,
                full_name TEXT,
                apple_refresh_token TEXT,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS credit_ledger (
                id TEXT PRIMARY KEY,
                user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                amount_usd_micros INTEGER NOT NULL,
                kind TEXT NOT NULL,
                description TEXT NOT NULL,
                source_id TEXT UNIQUE,
                created_at TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS credit_reservations (
                id TEXT PRIMARY KEY,
                user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                amount_usd_micros INTEGER NOT NULL,
                kind TEXT NOT NULL,
                created_at TEXT NOT NULL,
                used_usd_micros INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS storekit_transactions (
                transaction_id TEXT PRIMARY KEY,
                user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                product_id TEXT NOT NULL,
                signed_transaction TEXT NOT NULL,
                environment TEXT,
                original_transaction_id TEXT,
                app_account_token TEXT,
                created_at TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS transcriptions (
                id TEXT PRIMARY KEY,
                user_id TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                provider_account_id TEXT NOT NULL DEFAULT 'openai-primary',
                model TEXT NOT NULL,
                audio_seconds REAL NOT NULL,
                transcript TEXT NOT NULL,
                input_tokens INTEGER,
                output_tokens INTEGER,
                cost_usd_micros INTEGER NOT NULL,
                pricing_basis TEXT NOT NULL,
                created_at TEXT NOT NULL
            );
            """
        )
        ensure_schema_migrations(conn)


def on_startup() -> None:
    global pg_pool
    if is_postgres():
        if ConnectionPool is None:
            raise RuntimeError("psycopg[binary,pool] is required when DATABASE_URL is Postgres.")
        pg_pool = ConnectionPool(
            DATABASE_URL,
            kwargs={"row_factory": dict_row},
            min_size=1,
            max_size=int(os.getenv("DATABASE_POOL_MAX_SIZE", "10")),
        )
    if is_postgres() and os.getenv("ALLOW_TEST_SWITCHES_ON_POSTGRES", "").lower() != "true":
        unsafe = [name for name, on in (("ALLOW_DEV_CREDIT", ALLOW_DEV_CREDIT), ("APPLE_AUTH_DEV_BYPASS", APPLE_AUTH_DEV_BYPASS),
                                        ("ALLOW_UNVERIFIED_STOREKIT_JWS", ALLOW_UNVERIFIED_STOREKIT_JWS)) if on]
        if unsafe:
            # Each of these hands out credit or accounts without Apple. Never on the real database.
            raise RuntimeError(f"Refusing to start: {', '.join(unsafe)} must be off when DATABASE_URL is Postgres.")
    init_db()
    with db() as conn:
        settle_interrupted_realtime_sessions(conn)
        clear_expired_credit_reservations(conn)
        execute(conn, "DELETE FROM ended_sessions WHERE expires_at < ?", (int(time.time()),))
        execute(conn, "DELETE FROM storekit_deleted_purchases WHERE created_at < ?",
                ((datetime.now(timezone.utc) - timedelta(days=DELETED_PURCHASE_RETENTION_DAYS)).isoformat(),))
    logger.info(
        "startup_complete",
        extra={
            "database": "postgres" if is_postgres() else "sqlite-local",
            "rate_limit_enabled": RATE_LIMIT_ENABLED,
            "reservation_ttl_seconds": CREDIT_RESERVATION_TTL_SECONDS,
        },
    )


def settle_interrupted_realtime_sessions(conn: Any) -> None:
    """Live sessions end with the process. One the last process left behind is
    charged for the audio it had saved as sent, then its hold and unfinished
    request key are released; the app uploads the recording instead."""
    for row in execute(conn, "SELECT id, user_id, used_usd_micros, request_key FROM credit_reservations "
                       "WHERE kind = 'realtime'").fetchall():
        hold = row_to_dict(row)
        if not int(hold["used_usd_micros"] or 0):
            continue
        owed = max(0, int(hold["used_usd_micros"]) - charged_for_recording(conn, hold["user_id"], hold["request_key"]))
        charged = min(owed, max(0, ledger_balance_for_user(conn, hold["user_id"])))
        if charged:
            charge_recording(conn, user_id=hold["user_id"], request_key=hold["request_key"], amount=charged,
                             description="Live transcription (interrupted)", source_id=f"realtime-hold:{hold['id']}")
            logger.info("realtime_interrupted_charged", extra={"user_id": hold["user_id"], "cost_usd_micros": charged})
    execute(conn, "DELETE FROM transcription_requests WHERE fingerprint_version = ? AND transcription_id IS NULL",
            (REALTIME_FINGERPRINT_VERSION,))
    execute(conn, "DELETE FROM credit_reservations WHERE kind = 'realtime'")


def on_shutdown() -> None:
    if pg_pool is not None:
        pg_pool.close()


def require_jwt_secret() -> None:
    if not JWT_SECRET:
        raise HTTPException(status_code=500, detail="JWT_SECRET is not configured.")


def require_openai_key() -> None:
    if not request_provider().api_key:
        raise HTTPException(status_code=500, detail="OPENAI_API_KEY is not configured.")


def create_token(user: dict[str, Any]) -> str:
    require_jwt_secret()
    now = datetime.now(timezone.utc)
    payload = {
        "iss": JWT_ISSUER,
        "sub": user["id"],
        "iat": int(now.timestamp()),
        "exp": int((now + timedelta(days=JWT_TTL_DAYS)).timestamp()),
        # Names this session, so signing out can end it here as well as on the device.
        "jti": str(uuid.uuid4()),
    }
    return jwt.encode(payload, JWT_SECRET, algorithm="HS256")


def authenticate_user(authorization: Optional[str], *, allow_ended: bool = False) -> tuple[dict[str, Any], dict[str, Any]]:
    require_jwt_secret()
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="Missing bearer token.")
    token = authorization.removeprefix("Bearer ").strip()
    try:
        payload = decode_session_token(token)
    except jwt.PyJWTError as exc:
        raise HTTPException(status_code=401, detail="Invalid bearer token.") from exc
    user_id = payload.get("sub")
    if not user_id:
        raise HTTPException(status_code=401, detail="Invalid bearer token.")
    with db() as conn:
        row = execute(conn, "SELECT * FROM users WHERE id = ?", (user_id,)).fetchone()
        ended = session_ended(conn, payload, row_to_dict(row)) if row else False
    if not row:
        raise HTTPException(status_code=401, detail="User no longer exists.")
    if ended and not allow_ended:
        raise HTTPException(status_code=401, detail="This session was signed out.")
    return row_to_dict(row), payload


def current_user(authorization: Annotated[Optional[str], Header()] = None) -> dict[str, Any]:
    return authenticate_user(authorization)[0]


def session_ended(conn: Any, payload: dict[str, Any], user: dict[str, Any]) -> bool:
    jti = payload.get("jti")
    if not jti:
        # Issued before sessions were named: ended together, at the user's
        # last sign-out from one of them.
        cutoff = user.get("unnamed_sessions_ended_at")
        return bool(cutoff) and int(payload["iat"]) <= int(cutoff)
    return execute(conn, "SELECT 1 FROM ended_sessions WHERE jti = ?", (jti,)).fetchone() is not None


def decode_session_token(token: str) -> dict[str, Any]:
    return jwt.decode(
        token,
        JWT_SECRET,
        algorithms=["HS256"],
        issuer=JWT_ISSUER,
        options={"require": ["sub", "iss", "iat", "exp"]},
    )


def lock_user(conn: Any, user_id: str) -> None:
    suffix = " FOR UPDATE" if is_postgres() else ""
    row = execute(conn, f"SELECT id FROM users WHERE id = ?{suffix}", (user_id,)).fetchone()
    if not row:
        raise HTTPException(status_code=401, detail="User no longer exists.")


def clear_expired_credit_reservations(conn: Any) -> None:
    execute(conn, "DELETE FROM credit_reservations WHERE created_at < ?", (reservation_cutoff_iso(),))


def reservation_cutoff_iso() -> str:
    cutoff = datetime.now(timezone.utc) - timedelta(seconds=CREDIT_RESERVATION_TTL_SECONDS)
    return cutoff.isoformat()


def ledger_balance_for_user(conn: Any, user_id: str) -> int:
    row = execute(
        conn,
        "SELECT COALESCE(SUM(amount_usd_micros), 0) AS balance FROM credit_ledger WHERE user_id = ?",
        (user_id,),
    ).fetchone()
    value = row_to_dict(row).get("balance", 0) if row else 0
    return int(value or 0)


def reserved_balance_for_user(conn: Any, user_id: str) -> int:
    row = execute(
        conn,
        """
        SELECT COALESCE(SUM(amount_usd_micros), 0) AS reserved
        FROM credit_reservations
        WHERE user_id = ? AND created_at >= ?
        """,
        (user_id, reservation_cutoff_iso()),
    ).fetchone()
    value = row_to_dict(row).get("reserved", 0) if row else 0
    return int(value or 0) + refund_held_for_user(conn, user_id)


def refund_held_for_user(conn: Any, user_id: str, *, excluding_transaction_id: str = "") -> int:
    """Credit Apple has been asked to refund and has not decided on yet."""
    cutoff = (datetime.now(timezone.utc) - timedelta(seconds=REFUND_HOLD_TTL_SECONDS)).isoformat()
    row = execute(
        conn,
        "SELECT COALESCE(SUM(amount_usd_micros), 0) AS held FROM storekit_refund_holds "
        "WHERE user_id = ? AND created_at >= ? AND transaction_id <> ?",
        (user_id, cutoff, excluding_transaction_id),
    ).fetchone()
    return int((row_to_dict(row).get("held", 0) if row else 0) or 0)


def balance_for_user(conn: Any, user_id: str) -> int:
    """The credit a user can spend now. It is never below zero."""
    return max(ledger_balance_for_user(conn, user_id) - reserved_balance_for_user(conn, user_id), 0)


def balance_payload(balance: int) -> BalancePayload:
    return BalancePayload(
        balance_usd_micros=balance,
        balance_credit_units=credit_units_from_usd_micros(balance),
        formatted=format_credits(balance),
    )


def insert_ledger(
    conn: Any,
    *,
    user_id: str,
    amount_usd_micros: int,
    kind: str,
    description: str,
    source_id: Optional[str] = None,
) -> None:
    execute(
        conn,
        """
        INSERT INTO credit_ledger (id, user_id, amount_usd_micros, kind, description, source_id, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        """,
        (str(uuid.uuid4()), user_id, amount_usd_micros, kind, description, source_id, utc_now()),
    )


def charged_for_recording(conn: Any, user_id: str, request_key: Optional[str]) -> int:
    """What one recording has been charged so far, over every way it was sent."""
    if not request_key:
        return 0
    row = execute(conn, "SELECT COALESCE(SUM(amount_usd_micros), 0) AS total FROM recording_charges "
                  "WHERE user_id = ? AND request_key = ?", (user_id, request_key)).fetchone()
    return int(row_to_dict(row)["total"] or 0)


def charge_recording(conn: Any, *, user_id: str, request_key: Optional[str], amount: int,
                     description: str, source_id: str) -> None:
    """Debits a charge for a recording and counts it towards that recording.

    Callers charge what the recording costs less `charged_for_recording`: a
    live session and an upload of the same recording are one recording, and
    together cost the dearer of the two."""
    insert_ledger(conn, user_id=user_id, amount_usd_micros=-amount, kind="transcription",
                  description=description, source_id=source_id)
    if request_key and amount:
        execute(conn, "INSERT INTO recording_charges (user_id, request_key, source_id, amount_usd_micros) "
                "VALUES (?, ?, ?, ?)", (user_id, request_key, source_id, amount))


def reserve_credit(conn: Any, *, user_id: str, amount_usd_micros: int, kind: str) -> str:
    lock_user(conn, user_id)
    clear_expired_credit_reservations(conn)
    balance = balance_for_user(conn, user_id)
    if balance < amount_usd_micros:
        raise HTTPException(status_code=402, detail=f"Insufficient credit. Need at least {format_credits(amount_usd_micros)}.")
    reservation_id = str(uuid.uuid4())
    execute(
        conn,
        """
        INSERT INTO credit_reservations (id, user_id, amount_usd_micros, kind, created_at)
        VALUES (?, ?, ?, ?, ?)
        """,
        (reservation_id, user_id, amount_usd_micros, kind, utc_now()),
    )
    return reservation_id


def release_credit_reservation(conn: Any, *, reservation_id: str, user_id: str) -> None:
    execute(conn, "DELETE FROM credit_reservations WHERE id = ? AND user_id = ?", (reservation_id, user_id))


def extend_credit_reservation(conn: Any, *, reservation_id: str, user_id: str, amount_usd_micros: int,
                              required_usd_micros: int) -> Optional[int]:
    """Adds up to amount_usd_micros to an existing hold and returns what was added.

    A balance short of the amount gives what it has, and that must be at least
    required_usd_micros. None when the hold is gone because a newer attempt released it.
    """
    lock_user(conn, user_id)
    clear_expired_credit_reservations(conn)
    if not execute(conn, "SELECT 1 FROM credit_reservations WHERE id = ? AND user_id = ?",
                   (reservation_id, user_id)).fetchone():
        return None
    added = max(0, min(amount_usd_micros, balance_for_user(conn, user_id)))
    if added < required_usd_micros:
        raise HTTPException(status_code=402, detail=f"Insufficient credit. Need at least {format_credits(required_usd_micros)}.")
    if added:
        execute(conn, "UPDATE credit_reservations SET amount_usd_micros = amount_usd_micros + ? WHERE id = ? AND user_id = ?",
                (added, reservation_id, user_id))
    return added


def apple_signin_private_key_pem() -> str:
    if APPLE_SIGNIN_PRIVATE_KEY:
        return APPLE_SIGNIN_PRIVATE_KEY.replace("\\n", "\n")
    if APPLE_SIGNIN_PRIVATE_KEY_B64:
        return base64.b64decode(APPLE_SIGNIN_PRIVATE_KEY_B64).decode("utf-8")
    if APPLE_SIGNIN_PRIVATE_KEY_PATH:
        with open(APPLE_SIGNIN_PRIVATE_KEY_PATH, "r", encoding="utf-8") as handle:
            return handle.read()
    return ""


def apple_signin_configured() -> bool:
    return bool(APPLE_SIGNIN_TEAM_ID and APPLE_SIGNIN_KEY_ID and apple_signin_private_key_pem())


def generate_apple_client_secret() -> str:
    # ES256 JWT used as the client_secret for Apple's token and revoke endpoints.
    now = datetime.now(timezone.utc)
    claims = {
        "iss": APPLE_SIGNIN_TEAM_ID,
        "iat": int(now.timestamp()),
        "exp": int((now + timedelta(minutes=10)).timestamp()),
        "aud": APPLE_ISSUER,
        "sub": APPLE_CLIENT_ID,
    }
    return jwt.encode(
        claims,
        apple_signin_private_key_pem(),
        algorithm="ES256",
        headers={"kid": APPLE_SIGNIN_KEY_ID},
    )


def exchange_apple_authorization_code(authorization_code: str, *, expected_sub: str) -> Optional[str]:
    # Trades the one-time auth code from Sign in with Apple for a refresh token
    # so the account can later be revoked on deletion. A configured production
    # server must retain a revocable session before accepting the sign-in.
    if not authorization_code or not apple_signin_configured():
        return None
    try:
        response = httpx.post(
            APPLE_TOKEN_URL,
            data={
                "client_id": APPLE_CLIENT_ID,
                "client_secret": generate_apple_client_secret(),
                "code": authorization_code,
                "grant_type": "authorization_code",
            },
            headers={"Content-Type": "application/x-www-form-urlencoded"},
            timeout=10.0,
        )
    except httpx.HTTPError as exc:
        logger.warning("apple_code_exchange_failed", extra={"error": exc.__class__.__name__})
        raise HTTPException(status_code=503, detail="Apple sign-in is temporarily unavailable. Try again shortly.") from exc
    if response.status_code != 200:
        logger.warning(
            "apple_code_exchange_rejected",
            extra={"status_code": response.status_code},
        )
        raise HTTPException(status_code=503, detail="Could not complete Apple sign-in. Try signing in again.")
    try:
        payload = response.json()
        token_payload = verify_apple_identity_token(payload.get("id_token", ""))
        refresh_token = payload.get("refresh_token")
    except (ValueError, AttributeError, HTTPException) as exc:
        raise HTTPException(status_code=502, detail="Could not validate Apple sign-in. Try signing in again.") from exc
    if token_payload.get("sub") != expected_sub:
        raise HTTPException(status_code=401, detail="Apple authorization code belongs to another account.")
    if not isinstance(refresh_token, str) or not refresh_token:
        raise HTTPException(status_code=502, detail="Apple did not return a revocable session. Try signing in again.")
    return refresh_token


def revoke_apple_token(refresh_token: str) -> bool:
    # Revokes the user's Apple token grant on account deletion. Best-effort.
    if not refresh_token or not apple_signin_configured():
        return False
    try:
        response = httpx.post(
            APPLE_REVOKE_URL,
            data={
                "client_id": APPLE_CLIENT_ID,
                "client_secret": generate_apple_client_secret(),
                "token": refresh_token,
                "token_type_hint": "refresh_token",
            },
            headers={"Content-Type": "application/x-www-form-urlencoded"},
            timeout=10.0,
        )
    except httpx.HTTPError as exc:
        logger.warning("apple_token_revoke_failed", extra={"error": exc.__class__.__name__})
        return False
    if response.status_code != 200:
        logger.warning(
            "apple_token_revoke_rejected",
            extra={"status_code": response.status_code},
        )
        return False
    return True


def grant_signup_credit_if_needed(user_id: str) -> None:
    # One-time welcome credit, idempotent via a retained keyed identity claim.
    # The marker and ledger grant are committed in the same transaction. Applied on
    # every sign-in that finds it missing so a grant that failed (or a crash
    # right after account creation) self-heals on the next sign-in. Runs in its
    # own transaction: on Postgres a failed statement aborts the enclosing
    # transaction, so this must never share one with the sign-in flow.
    if not SIGNUP_GRANT_ENABLED or SIGNUP_GRANT_USD_MICROS <= 0:
        return
    source_id = f"signup:{user_id}"
    try:
        with db() as conn:
            lock_user(conn, user_id)
            account = row_to_dict(execute(conn, "SELECT apple_sub FROM users WHERE id = ?", (user_id,)).fetchone())
            marker = execute(conn,
                "INSERT INTO signup_grant_claims (identity_hash, granted_at) VALUES (?, ?) "
                "ON CONFLICT (identity_hash) DO NOTHING",
                (signup_grant_identity_hash(account["apple_sub"]), utc_now()))
            if marker.rowcount == 0:
                return
            row = execute(conn, "SELECT 1 FROM credit_ledger WHERE source_id = ?", (source_id,)).fetchone()
            if row:
                return
            insert_ledger(
                conn,
                user_id=user_id,
                amount_usd_micros=SIGNUP_GRANT_USD_MICROS,
                kind="signup_grant",
                description="Welcome credit",
                source_id=source_id,
            )
    except Exception as exc:  # noqa: BLE001 - signup credit must never block sign-in
        if is_unique_violation(exc):
            return
        logger.exception("signup_grant_failed", extra={"user_id": user_id})


def signup_grant_identity_hash(apple_sub: str) -> str:
    # A dedicated stable key prevents JWT rotation from resetting eligibility.
    # Only explicit local fake-auth mode may use the development JWT key.
    key = SIGNUP_GRANT_HMAC_SECRET or (JWT_SECRET if APPLE_AUTH_DEV_BYPASS else "")
    if not key:
        raise RuntimeError("A stable SIGNUP_GRANT_HMAC_SECRET is required for welcome credit.")
    message = f"voicetype:signup:v1:{APPLE_CLIENT_ID}:{apple_sub}".encode()
    return hmac.new(key.encode(), message, hashlib.sha256).hexdigest()


def verify_apple_identity_token(identity_token: str) -> dict[str, Any]:
    if APPLE_AUTH_DEV_BYPASS and identity_token.startswith("dev:"):
        sub = identity_token.removeprefix("dev:") or "local-dev-user"
        return {"sub": sub, "email": f"{sub}@example.dev"}
    try:
        signing_key = apple_jwks.get_signing_key_from_jwt(identity_token)
        return jwt.decode(
            identity_token,
            signing_key.key,
            algorithms=["RS256"],
            audience=APPLE_CLIENT_ID,
            issuer=APPLE_ISSUER,
            options={"require": ["sub", "iss", "aud", "iat", "exp"]},
        )
    except jwt.PyJWTError as exc:
        raise HTTPException(status_code=401, detail="Invalid Apple identity token.") from exc


def upsert_apple_user(
    payload: dict[str, Any],
    request: AppleAuthRequest,
    refresh_token: Optional[str] = None,
    *,
    require_revocable_session: bool = False,
) -> dict[str, Any]:
    apple_sub = str(payload.get("sub") or "").strip()
    if not apple_sub:
        raise HTTPException(status_code=401, detail="Apple identity token is missing sub.")
    email = payload.get("email") or request.email
    full_name = request.full_name

    for attempt in (0, 1):
        try:
            with db() as conn:
                row = execute(conn, "SELECT * FROM users WHERE apple_sub = ?", (apple_sub,)).fetchone()
                # Check in the same transaction as the upsert: a missing code
                # must not create a new account without a token we can revoke.
                # An existing account may reuse its previously exchanged grant.
                if require_revocable_session and not (
                    refresh_token or row_to_dict(row).get("apple_refresh_token")
                ):
                    raise HTTPException(
                        status_code=400,
                        detail="Please sign in with Apple again to authorize account management.",
                    )
                if row:
                    user = row_to_dict(row)
                    execute(
                        conn,
                        "UPDATE users SET email = COALESCE(?, email), full_name = COALESCE(?, full_name), "
                        "apple_refresh_token = COALESCE(?, apple_refresh_token), updated_at = ? WHERE id = ?",
                        (email, full_name, refresh_token, utc_now(), user["id"]),
                    )
                    return row_to_dict(execute(conn, "SELECT * FROM users WHERE id = ?", (user["id"],)).fetchone())

                user_id = str(uuid.uuid4())
                now = utc_now()
                execute(
                    conn,
                    "INSERT INTO users (id, apple_sub, email, full_name, apple_refresh_token, created_at, updated_at) "
                    "VALUES (?, ?, ?, ?, ?, ?, ?)",
                    (user_id, apple_sub, email, full_name, refresh_token, now, now),
                )
                return row_to_dict(execute(conn, "SELECT * FROM users WHERE id = ?", (user_id,)).fetchone())
        except Exception as exc:
            # A concurrent first sign-in can win the INSERT race on apple_sub;
            # retry once so the UPDATE path picks up the existing row.
            if attempt == 0 and is_unique_violation(exc):
                continue
            raise
    raise HTTPException(status_code=500, detail="Could not create the user account.")


def decode_unverified_storekit_payload(jws: str) -> dict[str, Any]:
    parts = jws.split(".")
    if len(parts) != 3:
        raise HTTPException(status_code=400, detail="StoreKit transaction must be a compact JWS.")
    payload = parts[1] + "=" * (-len(parts[1]) % 4)
    try:
        decoded = json.loads(base64.urlsafe_b64decode(payload.encode("utf-8")))
        if not isinstance(decoded, dict):
            raise ValueError("Expected a transaction object.")
        return decoded
    except (ValueError, json.JSONDecodeError) as exc:
        raise HTTPException(status_code=400, detail="Invalid StoreKit transaction payload.") from exc


def load_apple_root_certificates() -> list[bytes]:
    certs: list[bytes] = []
    for path in [item.strip() for item in APPLE_ROOT_CERTIFICATE_PATHS.split(",") if item.strip()]:
        with open(path, "rb") as handle:
            certs.append(handle.read())
    for encoded in [item.strip() for item in APPLE_ROOT_CERTIFICATE_PEMS_B64.split(",") if item.strip()]:
        certs.append(base64.b64decode(encoded))
    return certs


def storekit_environment() -> Any:
    if Environment is None:
        return None
    mapping = {
        "PRODUCTION": Environment.PRODUCTION,
        "SANDBOX": Environment.SANDBOX,
        "XCODE": Environment.XCODE,
        "LOCAL_TESTING": Environment.LOCAL_TESTING,
    }
    return mapping.get(APPLE_STOREKIT_ENVIRONMENT, Environment.PRODUCTION)


def storekit_environment_from_name(name: Optional[str]) -> Any:
    # Map the environment string embedded in a StoreKit transaction
    # ("Sandbox", "Production", ...) to the App Store library's Environment.
    if Environment is None or not name:
        return None
    mapping = {
        "production": Environment.PRODUCTION,
        "sandbox": Environment.SANDBOX,
        "xcode": Environment.XCODE,
        "localtesting": Environment.LOCAL_TESTING,
        "local_testing": Environment.LOCAL_TESTING,
    }
    return mapping.get(str(name).strip().lower())


def storekit_environment_key(name: Any) -> Optional[str]:
    value = getattr(name, "value", name)
    if value is None:
        return None
    normalized = re.sub(r"[^a-z0-9]", "", str(value).strip().lower())
    mapping = {
        "production": "PRODUCTION",
        "sandbox": "SANDBOX",
        "xcode": "XCODE",
        "localtesting": "LOCAL_TESTING",
    }
    return mapping.get(normalized)


def accepted_storekit_environment_keys() -> set[str]:
    raw = STOREKIT_ACCEPTED_ENVIRONMENTS.strip()
    if not raw:
        return set()
    result: set[str] = set()
    for item in raw.split(","):
        key = storekit_environment_key(item)
        if key:
            result.add(key)
    return result


def ensure_storekit_environment_allowed(environment: Any) -> None:
    accepted = accepted_storekit_environment_keys()
    current = storekit_environment_key(environment)
    if not accepted or current not in accepted:
        raise HTTPException(status_code=403, detail="StoreKit transaction environment is not enabled for this server.")


def candidate_storekit_environments(preferred: Any) -> list[Any]:
    # A SignedDataVerifier rejects any transaction whose environment differs
    # from the one it was built for, so a single fixed environment breaks either
    # TestFlight (Sandbox) or the App Store (Production). Try the transaction's
    # own environment first, then the configured default, then both real
    # environments, so a purchase verifies no matter where it came from.
    if Environment is None:
        return []
    ordered = [preferred, storekit_environment(), Environment.SANDBOX, Environment.PRODUCTION]
    result: list[Any] = []
    for environment in ordered:
        # Apple's library intentionally skips signature verification for local
        # test environments. They must never be candidates in strict mode.
        if environment in (Environment.PRODUCTION, Environment.SANDBOX) and environment not in result:
            result.append(environment)
    return result


def verify_storekit_payload(jws: str) -> dict[str, Any]:
    if STOREKIT_VERIFICATION_MODE != "strict" and not (
        STOREKIT_VERIFICATION_MODE == "development" and ALLOW_UNVERIFIED_STOREKIT_JWS
    ):
        raise HTTPException(status_code=500, detail="StoreKit verification is not safely configured.")
    if STOREKIT_VERIFICATION_MODE == "strict":
        if ALLOW_UNVERIFIED_STOREKIT_JWS:
            raise HTTPException(status_code=500, detail="Unsigned transactions cannot be enabled in strict mode.")
        if SignedDataVerifier is None or Environment is None:
            raise HTTPException(status_code=500, detail="App Store Server Library is not installed.")
        certs = load_apple_root_certificates()
        if not certs:
            raise HTTPException(status_code=500, detail="APPLE_ROOT_CERTIFICATE_PATHS or APPLE_ROOT_CERTIFICATE_PEMS_B64 is required.")

        # Read the environment from the unverified payload only to pick which
        # verifier to try first; the signature itself is still fully verified.
        try:
            preferred_env = storekit_environment_from_name(
                decode_unverified_storekit_payload(jws).get("environment")
            )
        except HTTPException:
            preferred_env = None
        app_apple_id = int(APPLE_APP_APPLE_ID) if APPLE_APP_APPLE_ID else None

        last_error: Optional[Exception] = None
        retryable_error: Optional[Exception] = None
        for environment in candidate_storekit_environments(preferred_env):
            try:
                verifier = SignedDataVerifier(certs, True, environment, APPLE_BUNDLE_ID, app_apple_id)
                decoded = verifier.verify_and_decode_signed_transaction(jws)
            except Exception as exc:
                last_error = exc
                if getattr(exc, "status", None) is VerificationStatus.RETRYABLE_VERIFICATION_FAILURE:
                    retryable_error = exc
                continue
            environment_name = decoded.rawEnvironment or getattr(decoded.environment, "value", None)
            ensure_storekit_environment_allowed(environment_name)
            return {
                "product_id": decoded.productId,
                "transaction_id": decoded.transactionId,
                "original_transaction_id": decoded.originalTransactionId,
                "bundle_id": decoded.bundleId,
                "environment": environment_name,
                "app_account_token": decoded.appAccountToken,
                "revocation_date": decoded.revocationDate,
                "quantity": decoded.quantity,
                "type": decoded.rawType or getattr(decoded.type, "value", None),
                "revocation_type": decoded.rawRevocationType or getattr(decoded.revocationType, "value", None),
                "revocation_percentage": decoded.revocationPercentage,
            }
        logger.warning(
            "storekit_signature_rejected",
            extra={"error": (retryable_error or last_error).__class__.__name__ if (retryable_error or last_error) else None},
        )
        if retryable_error is not None:
            # Apple's certificate check could not be reached. The purchase is not wrong.
            raise HTTPException(status_code=503, detail="Purchase verification is temporarily unavailable.") from retryable_error
        raise HTTPException(status_code=401, detail="Invalid StoreKit transaction signature.") from last_error

    payload = decode_unverified_storekit_payload(jws)
    return {
        "product_id": payload.get("productId") or payload.get("product_id"),
        "transaction_id": payload.get("transactionId") or payload.get("transaction_id"),
        "original_transaction_id": payload.get("originalTransactionId") or payload.get("original_transaction_id"),
        "bundle_id": payload.get("bundleId") or payload.get("bundle_id"),
        "environment": payload.get("environment"),
        "app_account_token": payload.get("appAccountToken") or payload.get("app_account_token"),
        "revocation_date": payload.get("revocationDate", payload.get("revocation_date")),
        "quantity": payload.get("quantity"),
        "type": payload.get("type"),
        "revocation_type": payload.get("revocationType"),
        "revocation_percentage": payload.get("revocationPercentage"),
    }


def sandbox_credit_for_everyone_until() -> Optional[date]:
    """The last day every sandbox purchase adds credit, or None when it does not."""
    if "*" not in {item.strip() for item in STOREKIT_SANDBOX_CREDIT_USERS.split(",")}:
        return None
    try:
        until = date.fromisoformat(STOREKIT_SANDBOX_CREDIT_ALL_UNTIL.strip())
    except ValueError:
        return None
    return until if datetime.now(timezone.utc).date() <= until else None


def sandbox_purchase_adds_credit(user: dict[str, Any]) -> bool:
    allowed = {item.strip().lower() for item in STOREKIT_SANDBOX_CREDIT_USERS.split(",") if item.strip()}
    if sandbox_credit_for_everyone_until():
        return True
    # By account ID only: a stored email can come from the client, not from Apple.
    return str(user.get("id") or "").lower() in allowed


def app_store_server_private_key() -> bytes:
    if APP_STORE_SERVER_PRIVATE_KEY:
        return APP_STORE_SERVER_PRIVATE_KEY.replace("\\n", "\n").encode()
    if APP_STORE_SERVER_PRIVATE_KEY_B64:
        return base64.b64decode(APP_STORE_SERVER_PRIVATE_KEY_B64)
    if APP_STORE_SERVER_PRIVATE_KEY_PATH:
        with open(APP_STORE_SERVER_PRIVATE_KEY_PATH, "rb") as handle:
            return handle.read()
    return b""


def app_store_server_api_configured() -> bool:
    return bool(APP_STORE_SERVER_ISSUER_ID and APP_STORE_SERVER_KEY_ID and (
        APP_STORE_SERVER_PRIVATE_KEY or APP_STORE_SERVER_PRIVATE_KEY_B64 or APP_STORE_SERVER_PRIVATE_KEY_PATH))


def refund_consumption_answer(grant_usd_micros: int, unused_usd_micros: int) -> dict[str, Any]:
    """What Apple is told about a credit pack under a refund request.

    Apple decides the refund. The preference asks it to refund only the unused
    part: all of an untouched pack, a share of a partly used one, none of a spent one.
    """
    unused = max(0, min(grant_usd_micros, unused_usd_micros))
    consumed = (grant_usd_micros - unused) * 100_000 // grant_usd_micros
    preference = "DECLINE" if unused == 0 else "GRANT_FULL" if unused == grant_usd_micros else "GRANT_PRORATED"
    return {"consumption_percentage": consumed, "refund_preference": preference, "unused_usd_micros": unused}


def send_refund_consumption(transaction_id: str, environment: Any, answer: dict[str, Any]) -> bool:
    """Sends the answer to Apple. False when the App Store Server API key is not configured."""
    if not app_store_server_api_configured():
        return False
    from appstoreserverlibrary.api_client import AppStoreServerAPIClient
    from appstoreserverlibrary.models.ConsumptionRequest import ConsumptionRequest
    from appstoreserverlibrary.models.DeliveryStatus import DeliveryStatus
    from appstoreserverlibrary.models.RefundPreference import RefundPreference

    client = AppStoreServerAPIClient(
        app_store_server_private_key(), APP_STORE_SERVER_KEY_ID, APP_STORE_SERVER_ISSUER_ID, APPLE_BUNDLE_ID,
        storekit_environment_from_name(environment) or storekit_environment(),
    )
    client.send_consumption_information(transaction_id, ConsumptionRequest(
        # The privacy policy tells customers this is shared when they ask Apple for a refund.
        customerConsented=True,
        # Every account starts with free welcome credit to try the service.
        sampleContentProvided=True,
        deliveryStatus=DeliveryStatus.DELIVERED,
        consumptionPercentage=answer["consumption_percentage"],
        refundPreference=RefundPreference(answer["refund_preference"]),
    ))
    return True


def verify_storekit_notification(jws: str) -> dict[str, Any]:
    # The public webhook has no development/unsigned path, even when a local
    # app fixture is configured to accept simulated purchase transactions.
    if STOREKIT_VERIFICATION_MODE != "strict" or ALLOW_UNVERIFIED_STOREKIT_JWS:
        raise HTTPException(status_code=503, detail="StoreKit notifications require strict verification.")
    if SignedDataVerifier is None or Environment is None:
        raise HTTPException(status_code=503, detail="StoreKit notification verification is unavailable.")
    certs = load_apple_root_certificates()
    if not certs:
        raise HTTPException(status_code=503, detail="StoreKit notification verification is unavailable.")
    app_apple_id = int(APPLE_APP_APPLE_ID) if APPLE_APP_APPLE_ID else None
    retryable_error: Optional[Exception] = None
    for environment in candidate_storekit_environments(None):
        try:
            verifier = SignedDataVerifier(certs, True, environment, APPLE_BUNDLE_ID, app_apple_id)
            decoded = verifier.verify_and_decode_notification(jws)
        except Exception as exc:
            if getattr(exc, "status", None) is VerificationStatus.RETRYABLE_VERIFICATION_FAILURE:
                retryable_error = exc
            continue
        ensure_storekit_environment_allowed(environment.value)
        if decoded.version != "2.0" or not decoded.notificationUUID:
            raise HTTPException(status_code=400, detail="Invalid StoreKit notification metadata.")
        kind = decoded.rawNotificationType or getattr(decoded.notificationType, "value", None)
        if isinstance(decoded.signedDate, bool) or not isinstance(decoded.signedDate, int) or decoded.signedDate <= 0:
            raise HTTPException(status_code=400, detail="Invalid StoreKit notification timestamp.")
        data = decoded.data
        return {
            "notification_id": decoded.notificationUUID,
            "notification_type": kind,
            "signed_date": decoded.signedDate,
            "signed_transaction": data.signedTransactionInfo if data else None,
            "environment": environment.value,
        }
    if retryable_error is not None:
        raise HTTPException(status_code=503, detail="StoreKit notification verification is temporarily unavailable.") from retryable_error
    raise HTTPException(status_code=401, detail="Invalid StoreKit notification signature.")


def utc_today() -> date:
    return datetime.now(timezone.utc).date()


def model_retired(model: str, today: Optional[date] = None) -> bool:
    retires_on = MODEL_RETIREMENTS.get(model)
    return retires_on is not None and (today or utc_today()) >= retires_on


def service_default_model() -> str:
    # Requests that use the owner's setting keep working after it is shut down upstream.
    configured = request_provider().model.strip()
    return RECOMMENDED_MODEL if model_retired(configured) else configured


def resolve_model(model: Optional[str]) -> str:
    requested = (model or "").strip()
    selected = requested if requested and not model_retired(requested) else service_default_model()
    if selected not in MODEL_PRICING:
        raise HTTPException(status_code=400, detail=f"Unsupported transcription model: {selected}")
    return selected


def extract_usage(payload: dict[str, Any]) -> tuple[Optional[int], Optional[int]]:
    usage = payload.get("usage")
    usage = {} if usage is None else usage
    if not isinstance(usage, dict):
        raise HTTPException(status_code=502, detail="Transcription provider returned invalid usage.")
    def first_present(*keys: str) -> Any:
        return next((usage[key] for key in keys if usage.get(key) is not None), None)
    input_tokens = first_present("input_tokens", "audio_tokens", "prompt_tokens")
    output_tokens = first_present("output_tokens", "completion_tokens")
    def token_count(value: Any) -> Optional[int]:
        if value is None:
            return None
        if isinstance(value, bool) or not isinstance(value, int) or value < 0:
            raise HTTPException(status_code=502, detail="Transcription provider returned invalid usage.")
        return value

    return token_count(input_tokens), token_count(output_tokens)


def estimate_text_tokens(text: str) -> int:
    return max(1, math.ceil(len(text) / 4))


def apply_cost_markup(cost_usd_micros: int) -> int:
    if COST_MARKUP_BPS:
        return math.ceil(cost_usd_micros * (10_000 + COST_MARKUP_BPS) / 10_000)
    return cost_usd_micros


def calculate_cost(
    *,
    model: str,
    audio_seconds: float,
    transcript: str,
    input_tokens: Optional[int],
    output_tokens: Optional[int],
) -> tuple[int, str, int, int]:
    pricing = MODEL_PRICING[model]
    if pricing["basis"] == "audio_minutes":
        minutes = max(audio_seconds, 1.0) / 60
        cost = apply_cost_markup(math.ceil(minutes * pricing["per_minute_usd_micros"]))
        return max(cost, 1), "duration", math.ceil(minutes * 60), 0

    charged_input = input_tokens if input_tokens is not None else math.ceil(max(audio_seconds, 1.0) * FALLBACK_AUDIO_TOKENS_PER_SECOND)
    charged_output = output_tokens if output_tokens is not None else estimate_text_tokens(transcript)
    input_cost = charged_input * pricing["input_per_million_usd_micros"] / 1_000_000
    output_cost = charged_output * pricing["output_per_million_usd_micros"] / 1_000_000
    cost = apply_cost_markup(math.ceil(input_cost + output_cost))
    basis = "reported_usage" if input_tokens is not None and output_tokens is not None else "duration_estimate"
    return max(cost, 0), basis, charged_input, charged_output


def estimate_preflight_cost(model: str, audio_seconds: float) -> int:
    cost, _, _, _ = calculate_cost(
        model=model,
        audio_seconds=max(audio_seconds, 1.0),
        transcript="estimated transcript budget",
        input_tokens=None,
        # Fast or dense speech reaches about 10 output tokens a second. The hold
        # has to cover the final cost, because a charge never exceeds the balance.
        output_tokens=max(64, math.ceil(audio_seconds * 10)),
    )
    return max(cost, 1)


def estimate_reservation_cost(model: str, audio_seconds: float) -> int:
    # Duration is decoded from the actual media before reaching this function;
    # codec bitrate and client metadata are not reliable measures of duration.
    estimated = estimate_preflight_cost(model, audio_seconds)
    return max(estimated, MIN_TRANSCRIPTION_RESERVATION_USD_MICROS)


def realtime_cost(model: str, audio_seconds: float, *, minimum: bool = True) -> int:
    """Live audio is priced per minute sent to the provider. A finished clip pays for at least one second."""
    seconds = max(audio_seconds, 1.0) if minimum else audio_seconds
    if seconds <= 0:
        return 0
    return max(1, apply_cost_markup(math.ceil(seconds / 60 * REALTIME_PRICING[model])))


def realtime_default_model() -> str:
    configured = REALTIME_TRANSCRIPTION_MODEL
    return configured if configured in realtime.REALTIME_MODELS else "gpt-live-transcribe"


def realtime_available(user_id: Optional[str] = None) -> bool:
    if not REALTIME_TRANSCRIPTION_ENABLED or not provider_store.current().api_key:
        return False
    return user_id is None or not REALTIME_ALLOWED_USER_IDS or user_id in REALTIME_ALLOWED_USER_IDS


async def measure_audio_duration(audio: bytes) -> float:
    """Decode bounded audio locally so forged duration metadata cannot buy cheap work."""
    decoder = shutil.which("ffmpeg")
    if not decoder:
        raise HTTPException(status_code=503, detail="Audio validation is temporarily unavailable.")
    # The only input path is our private temporary file. Playlist/remote
    # demuxers are excluded; audio is deleted on success, error or cancellation.
    with tempfile.NamedTemporaryFile(prefix="voicetype-audio-", suffix=".audio") as source:
        source.write(audio)
        source.flush()
        command = [
            decoder, "-nostdin", "-v", "quiet", "-max_alloc", "33554432",
            "-threads", "1", "-filter_threads", "1", "-protocol_whitelist", "file,pipe",
            "-format_whitelist", "aac,flac,matroska,webm,mov,mp4,m4a,3gp,3g2,mj2,mp3,ogg,wav",
            "-probesize", "1048576", "-analyzeduration", "10000000", "-i", source.name,
            "-map", "0:a:0", "-t", str(MAX_AUDIO_SECONDS + 1), "-vn",
            "-ac", "1", "-ar", "16000", "-threads", "1", "-f", "s16le", "pipe:1",
        ]
        try:
            process = await asyncio.create_subprocess_exec(
                *command, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.DEVNULL,
            )
        except OSError as exc:
            raise HTTPException(status_code=503, detail="Audio validation is temporarily unavailable.") from exc
        try:
            output, _ = await asyncio.wait_for(process.communicate(), timeout=AUDIO_DECODE_TIMEOUT_SECONDS)
        except BaseException as exc:
            if process.returncode is None:
                process.kill()
            await process.communicate()
            if isinstance(exc, asyncio.TimeoutError):
                raise HTTPException(status_code=400, detail="Audio file could not be validated within the time limit.") from exc
            raise
        if process.returncode != 0 or not output:
            raise HTTPException(status_code=400, detail="Audio file is invalid or contains no readable audio.")
        seconds = len(output) / 32000  # 16 kHz, mono, signed 16-bit PCM.
        if seconds > MAX_AUDIO_SECONDS + 0.05:
            raise HTTPException(status_code=400, detail=f"A recording must be at most {MAX_AUDIO_SECONDS // 60} minutes.")
        return seconds


def provider_audio_duration(payload: dict[str, Any], measured_seconds: float) -> float:
    usage = payload.get("usage")
    value = usage.get("seconds") if isinstance(usage, dict) and usage.get("type") == "duration" else payload.get("duration")
    if value is None:
        return measured_seconds
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value < 0:
        raise HTTPException(status_code=502, detail="Transcription provider returned invalid audio duration.")
    return max(measured_seconds, float(value))


async def transcribe_audio(audio: bytes, filename: str, content_type: Optional[str], model: str, language: Optional[str],
                           prompt: Optional[str] = None, languages: tuple[str, ...] = (), keywords: tuple[str, ...] = ()) -> dict[str, Any]:
    require_openai_key()
    provider = request_provider()
    headers = {"Authorization": f"Bearer {provider.api_key}"}
    data = transcription_form(model, language=language, prompt=prompt, languages=languages, keywords=keywords)
    files = {"file": (filename, audio, content_type or "audio/m4a")}
    async with provider_http() as client:
        response = await client.post(f"{provider.base_url}/v1/audio/transcriptions", headers=headers, data=data, files=files)
    if response.status_code >= 400:
        # Log the provider response server-side only; its body can include
        # account-specific details that must not reach the client.
        logger.error(
            "transcription_provider_error",
            extra={"status_code": response.status_code},
        )
        raise HTTPException(status_code=502, detail="Transcription provider request failed.")
    try:
        payload = response.json()
    except ValueError as exc:
        raise HTTPException(status_code=502, detail="Transcription provider returned invalid data.") from exc
    # An empty transcript is still a processed, billed clip; the caller charges it.
    if not isinstance(payload, dict) or not isinstance(payload.get("text"), str):
        raise HTTPException(status_code=502, detail="Transcription provider returned no usable text.")
    return payload


class ProviderEventStream:
    """Incremental reader for the provider's server-sent JSON events."""

    def __init__(self) -> None:
        self.buffer, self.after_cr, self.name, self.data = b"", False, "", []

    def feed(self, chunk: bytes) -> list[tuple[str, dict[str, Any]]]:
        """(type, event) pairs completed by this chunk of the body. Raises
        ValueError for text that is not UTF-8 or data that is not a JSON object."""
        if not chunk:
            return []
        if self.after_cr and chunk.startswith(b"\n"):
            chunk = chunk[1:]  # The LF of a CRLF split between chunks.
        self.after_cr = chunk.endswith(b"\r")
        # Lines end only at CR, LF or CRLF. str.splitlines, and so httpx's
        # aiter_lines, also splits at characters such as U+2028 that JSON
        # strings may contain unescaped.
        lines = (self.buffer + chunk).splitlines(keepends=True)
        self.buffer = lines.pop() if lines and not lines[-1].endswith((b"\r", b"\n")) else b""
        events = []
        for raw in lines:
            line = raw.rstrip(b"\r\n").decode("utf-8")
            if line:
                # A comment line starts with ":", so it has no field name.
                field, _, value = line.partition(":")
                value = value[1:] if value.startswith(" ") else value
                if field == "data":
                    self.data.append(value)
                elif field == "event":
                    self.name = value
                continue
            data, name, self.name, self.data = "\n".join(self.data), self.name, "", []
            if data and data != "[DONE]":
                event = json.loads(data)
                if not isinstance(event, dict):
                    raise ValueError("Provider event is not a JSON object.")
                events.append((event.get("type") or name, event))
        return events


async def stream_transcribe_audio(audio: bytes, filename: str, content_type: Optional[str], model: str,
                                  language: Optional[str], prompt: Optional[str] = None,
                                  languages: tuple[str, ...] = (), keywords: tuple[str, ...] = (), *,
                                  on_delta: Callable[[str], None]) -> dict[str, Any]:
    """transcribe_audio with stream=true. Passes each text delta to on_delta and
    returns the final transcript.text.done event, which carries the usage."""
    require_openai_key()
    provider = request_provider()
    headers = {"Authorization": f"Bearer {provider.api_key}", "Accept": "text/event-stream"}
    data = transcription_form(model, language=language, prompt=prompt, languages=languages, keywords=keywords, stream=True)
    files = {"file": (filename, audio, content_type or "audio/m4a")}
    payload: Any = None
    async with provider_http() as client:
        async with client.stream("POST", f"{provider.base_url}/v1/audio/transcriptions",
                                 headers=headers, data=data, files=files) as response:
            if response.status_code >= 400:
                logger.error("transcription_provider_error", extra={"status_code": response.status_code})
                raise HTTPException(status_code=502, detail="Transcription provider request failed.")
            try:
                if response.headers.get("content-type", "").split(";")[0].strip().lower() != "text/event-stream":
                    # A model that cannot stream answers with its usual JSON body.
                    payload = json.loads(await response.aread())
                else:
                    reader = ProviderEventStream()
                    async for chunk in response.aiter_bytes():
                        for kind, event in reader.feed(chunk):
                            if kind == "transcript.text.delta":
                                delta = event.get("delta")
                                if isinstance(delta, str) and delta:
                                    on_delta(delta)
                            elif kind == "transcript.text.done":
                                payload = event
                                break
                            elif kind == "error":
                                error = event.get("error")
                                logger.error("transcription_provider_stream_error",
                                             extra={"error_code": error.get("code") if isinstance(error, dict) else None})
                                raise HTTPException(status_code=502, detail="Transcription provider request failed.")
                        if payload is not None:
                            break
            except ValueError as exc:
                raise HTTPException(status_code=502, detail="Transcription provider returned invalid data.") from exc
    if payload is None:
        # The stream ended without its final event.
        raise HTTPException(status_code=502, detail="Transcription service is temporarily unavailable. Try again.")
    # An empty transcript is still a processed, billed clip; the caller charges it.
    if not isinstance(payload, dict) or not isinstance(payload.get("text"), str):
        raise HTTPException(status_code=502, detail="Transcription provider returned no usable text.")
    return payload


class NoSpeechDetected(HTTPException):
    """A silent or accidental clip, not an outage: retrying cannot help."""

    code = "no_speech"

    def __init__(self) -> None:
        super().__init__(status_code=422, detail="No speech was detected in this recording. The audio was still processed and charged.")


@app.exception_handler(NoSpeechDetected)
async def no_speech_response(request: Request, exc: NoSpeechDetected) -> JSONResponse:
    # The app reads `code` and discards the clip instead of saving a retry.
    # The provider processed the audio, so the clip was charged like any other.
    return JSONResponse(status_code=exc.status_code, content={"detail": exc.detail, "code": exc.code})


def validated_transcript(payload: Any) -> str:
    transcript = payload.get("text") if isinstance(payload, dict) else None
    if not isinstance(transcript, str):
        raise HTTPException(status_code=502, detail="Transcription provider returned no usable text.")
    if not transcript.strip():
        raise NoSpeechDetected()
    return transcript.strip()


def transcription_payload(transcription: dict[str, Any], balance: int) -> dict[str, Any]:
    cost = transcription["cost_usd_micros"]
    return TranscriptionResponse(
        id=transcription["id"],
        transcript=transcription["transcript"],
        model=transcription["model"],
        charge=ChargePayload(
            cost_usd_micros=cost,
            cost_credit_units=credit_units_from_usd_micros(cost),
            formatted=format_credits(cost),
            pricing_basis=transcription["pricing_basis"],
        ),
        balance=balance_payload(balance),
    ).model_dump()


def sse_event(event: str, payload: dict[str, Any]) -> bytes:
    # json.dumps escapes CR and LF, so the data always fits on one line.
    return f"event: {event}\ndata: {json.dumps(payload, ensure_ascii=False, separators=(',', ':'))}\n\n".encode()


def stream_error_payload(exc: BaseException) -> dict[str, Any]:
    if not isinstance(exc, HTTPException):
        return {"status": 500, "detail": "Transcription failed. Try again."}
    payload: dict[str, Any] = {"status": exc.status_code, "detail": exc.detail}
    if getattr(exc, "code", None):
        payload["code"] = exc.code
    return payload


async def stream_transcription_worker(slots: Any, events: asyncio.Queue, *args: Any) -> None:
    """Runs one streamed transcription to the end, whether or not anyone still reads it."""
    terminal: tuple[str, Any] = (
        "error", HTTPException(status_code=502, detail="Transcription service is temporarily unavailable. Try again."))
    try:
        terminal = ("done", await perform_transcription(*args, on_delta=lambda delta: events.put_nowait(("delta", delta))))
    except Exception as exc:
        if not isinstance(exc, HTTPException):
            logger.error("transcription_stream_failed", exc_info=exc)
        terminal = ("error", exc)
    finally:
        # perform_transcription has charged, or released its hold and request
        # claim, before the client sees the last event.
        slots.release()
        events.put_nowait(terminal)


async def transcription_event_stream(first: tuple[str, Any], events: asyncio.Queue, user_id: str) -> AsyncIterator[bytes]:
    item: Optional[tuple[str, Any]] = first
    finished = False
    try:
        while True:
            if item is None:
                try:
                    item = await asyncio.wait_for(events.get(), timeout=TRANSCRIPTION_STREAM_KEEPALIVE_SECONDS)
                except asyncio.TimeoutError:
                    yield b": keepalive\n\n"
                    continue
            (kind, value), item = item, None
            if kind == "delta":
                # Deltas that queued up meanwhile go out as one event.
                while item is None and not events.empty():
                    queued = events.get_nowait()
                    if queued[0] == "delta":
                        value += queued[1]
                    else:
                        item = queued
                yield sse_event("delta", {"delta": value})
                continue
            finished = True
            if kind == "done":
                yield sse_event("done", value)
            else:
                yield sse_event("error", stream_error_payload(value))
            return
    finally:
        if not finished:
            # The worker still finishes and charges; a retry with the same
            # Idempotency-Key returns the saved result.
            logger.info("transcription_stream_client_disconnected", extra={"user_id": user_id})


async def finish_transcription_streams() -> None:
    loop = asyncio.get_running_loop()
    pending = [task for task in _transcription_stream_tasks if task.get_loop() is loop]
    if not pending:
        return
    _, unfinished = await asyncio.wait(pending, timeout=TRANSCRIPTION_STREAM_SHUTDOWN_GRACE_SECONDS)
    for task in unfinished:
        # Cancelling releases the hold and the request claim before the
        # database pool closes; the client's retry transcribes again.
        task.cancel()
    if unfinished:
        await asyncio.wait(unfinished)


@app.get("/health")
def health() -> dict[str, Any]:
    return {
        "ok": True,
        "service": "voicetype-api",
        "model": provider_store.current().model,
        "database": "postgres" if is_postgres() else "sqlite-local",
        "storekit_verification_mode": STOREKIT_VERIFICATION_MODE,
    }


@app.get("/privacy", response_class=HTMLResponse)
@app.get("/privacy-policy", response_class=HTMLResponse, include_in_schema=False)
@app.head("/privacy", response_class=HTMLResponse, include_in_schema=False)
@app.head("/privacy-policy", response_class=HTMLResponse, include_in_schema=False)
def privacy_policy() -> HTMLResponse:
    return HTMLResponse(content=privacy_policy_html())


@app.get("/support", response_class=HTMLResponse)
@app.get("/help", response_class=HTMLResponse, include_in_schema=False)
@app.head("/support", response_class=HTMLResponse, include_in_schema=False)
@app.head("/help", response_class=HTMLResponse, include_in_schema=False)
def support_page() -> HTMLResponse:
    return HTMLResponse(content=support_page_html())


@app.get("/health/ready")
def readiness() -> JSONResponse:
    try:
        provider = provider_store.current()
    except (RuntimeError, OSError):
        provider = None
    checks: dict[str, Any] = {
        "jwt_secret": bool(JWT_SECRET),
        "signup_grant_stable_secret": not SIGNUP_GRANT_ENABLED or bool(SIGNUP_GRANT_HMAC_SECRET),
        "audio_decoder": bool(shutil.which("ffmpeg")),
        "openai_api_key": bool(provider and provider.api_key),
        "database": False,
        "storekit_strict": STOREKIT_VERIFICATION_MODE == "strict" and not ALLOW_UNVERIFIED_STOREKIT_JWS,
        "storekit_app_account_token_required": REQUIRE_STOREKIT_APP_ACCOUNT_TOKEN,
        "apple_app_id": bool(APPLE_APP_APPLE_ID),
        "apple_root_certificates": bool(APPLE_ROOT_CERTIFICATE_PATHS or APPLE_ROOT_CERTIFICATE_PEMS_B64),
        "apple_signin_revoke_credentials": apple_signin_configured(),
        "refund_answers": "configured" if app_store_server_api_configured() else "missing_app_store_server_key",
        "dev_credit_disabled": not ALLOW_DEV_CREDIT,
        "apple_auth_dev_bypass_disabled": not APPLE_AUTH_DEV_BYPASS,
        "storekit_real_environments_only": bool(accepted_storekit_environment_keys())
        and accepted_storekit_environment_keys() <= {"SANDBOX", "PRODUCTION"},
        # Shown, not failed: it is meant to be on during App Review.
        "sandbox_credit_for_everyone_until": (lambda until: until.isoformat() if until else None)(
            sandbox_credit_for_everyone_until()),
    }
    try:
        with db() as conn:
            execute(conn, "SELECT 1").fetchone()
        checks["database"] = True
    except Exception as exc:
        checks["database_error"] = exc.__class__.__name__

    ok = all(value is True for value in checks.values() if isinstance(value, bool))
    return JSONResponse(
        status_code=200 if ok else 503,
        content={
            "ok": ok,
            "service": "voicetype-api",
            "model": provider.model if provider else "unavailable",
            "checks": checks,
        },
    )


@app.post("/v1/auth/apple", response_model=AuthResponse)
def auth_apple(request: AppleAuthRequest) -> AuthResponse:
    apple_payload = verify_apple_identity_token(request.identity_token)
    refresh_token = exchange_apple_authorization_code(
        request.authorization_code, expected_sub=str(apple_payload.get("sub") or "")
    ) if request.authorization_code else None
    user = upsert_apple_user(
        apple_payload,
        request,
        refresh_token=refresh_token,
        require_revocable_session=apple_signin_configured(),
    )
    grant_signup_credit_if_needed(user["id"])
    with db() as conn:
        balance = balance_for_user(conn, user["id"])
    return AuthResponse(token=create_token(user), user=AuthUser(id=user["id"], email=user.get("email")), balance=balance_payload(balance))


@app.get("/v1/me")
def me(user: Annotated[dict[str, Any], Depends(current_user)]) -> dict[str, Any]:
    with db() as conn:
        balance = balance_for_user(conn, user["id"])
    return {"user": AuthUser(id=user["id"], email=user.get("email")), "balance": balance_payload(balance)}


def live_session_usage_for_user(user_id: str) -> dict[str, int]:
    """Current live-session usage for one account. Must run on the event loop."""
    return {
        session["reservation_id"]: realtime_cost(session["model"], max(
            session["relay"].forwarded_seconds, session["relay"].text.usage_seconds), minimum=False)
        for session in list(_realtime_sessions.values()) if session["user_id"] == user_id
    }


def usage_not_in_ledger(conn: Any, user_id: str, live_usage: Optional[dict[str, int]] = None) -> int:
    """Credit already in use that the ledger does not show yet: audio a live
    session has sent, and transcriptions the provider is working on. The same
    is counted as used when Apple asks about an account that still exists."""
    live = live_usage if live_usage is not None else call_on_event_loop(lambda: live_session_usage_for_user(user_id))
    used = 0
    # Only active holds still open: expired holds are ignored and a session
    # whose hold is gone has been settled, so its charge is in the ledger.
    for row in execute(conn, "SELECT id, kind, amount_usd_micros, used_usd_micros FROM credit_reservations "
                       "WHERE user_id = ? AND created_at >= ?", (user_id, reservation_cutoff_iso())).fetchall():
        hold = row_to_dict(row)
        if hold["kind"] == "realtime":
            used += max(int(hold["used_usd_micros"] or 0), live.get(hold["id"], 0))
        elif hold["kind"] == "transcription":
            used += int(hold["amount_usd_micros"])
    return used


def remember_deleted_purchases(conn: Any, user_id: str, *, live_usage: Optional[dict[str, int]] = None) -> None:
    """Keeps, without the account, how much of each recent credit pack was unused.

    Without this a customer could spend a pack, delete the account and ask
    Apple for a refund that Apple would decide without knowing the pack was used.
    Credit already frozen for pending refund requests stays with those packs;
    the rest of the remaining balance is counted once, against the newest packs first.
    """
    cutoff = (datetime.now(timezone.utc) - timedelta(days=DELETED_PURCHASE_RETENTION_DAYS)).isoformat()
    execute(conn, "DELETE FROM storekit_deleted_purchases WHERE created_at < ?", (cutoff,))
    unspent = max(0, ledger_balance_for_user(conn, user_id) - usage_not_in_ledger(conn, user_id, live_usage=live_usage))
    hold_cutoff = (datetime.now(timezone.utc) - timedelta(seconds=REFUND_HOLD_TTL_SECONDS)).isoformat()
    holds = {
        row_to_dict(r)["transaction_id"]: int(row_to_dict(r)["amount_usd_micros"])
        for r in execute(
            conn,
            "SELECT transaction_id, amount_usd_micros FROM storekit_refund_holds "
            "WHERE user_id = ? AND created_at >= ?",
            (user_id, hold_cutoff),
        ).fetchall()
    }
    free_remaining = max(0, unspent - sum(holds.values()))
    held_remaining = unspent - free_remaining
    rows = execute(conn,
        "SELECT t.transaction_id, l.amount_usd_micros FROM storekit_transactions t "
        "JOIN credit_ledger l ON l.user_id = t.user_id AND l.source_id = ? || t.transaction_id "
        "LEFT JOIN storekit_refund_states r ON r.transaction_id = t.transaction_id "
        "WHERE t.user_id = ? AND t.created_at >= ? AND l.amount_usd_micros > 0 AND COALESCE(r.is_refunded, 0) = 0 "
        "ORDER BY t.created_at DESC", ("storekit:", user_id, cutoff)).fetchall()
    for row in rows:
        purchase = row_to_dict(row)
        tx_id = purchase["transaction_id"]
        grant = int(purchase["amount_usd_micros"])
        if tx_id in holds:
            unused = min(held_remaining, holds[tx_id], grant)
            held_remaining -= unused
        else:
            unused = min(free_remaining, grant)
            free_remaining -= unused
        execute(conn,
            "INSERT INTO storekit_deleted_purchases (transaction_id, grant_usd_micros, unused_usd_micros, created_at) "
            "VALUES (?, ?, ?, ?) ON CONFLICT (transaction_id) DO NOTHING",
            (tx_id, grant, unused, utc_now()))


@app.post("/v1/auth/sign-out")
def sign_out(authorization: Annotated[Optional[str], Header()] = None) -> dict[str, bool]:
    """Ends the session the token names. Signing out again is not an error."""
    user, payload = authenticate_user(authorization)
    with db() as conn:
        if payload.get("jti"):
            execute(conn, "INSERT INTO ended_sessions (jti, user_id, expires_at) VALUES (?, ?, ?) "
                    "ON CONFLICT (jti) DO NOTHING", (payload["jti"], user["id"], int(payload["exp"])))
        else:
            iat = int(payload["iat"])
            execute(conn,
                    "UPDATE users SET unnamed_sessions_ended_at = "
                    "CASE WHEN unnamed_sessions_ended_at IS NULL OR unnamed_sessions_ended_at < ? "
                    "THEN ? ELSE unnamed_sessions_ended_at END WHERE id = ?",
                    (iat, iat, user["id"]))
    return {"ok": True}


@app.delete("/v1/account")
def delete_account(user: Annotated[dict[str, Any], Depends(current_user)]) -> dict[str, Any]:
    # App Store Guideline 5.1.1(v): account deletion from inside the app.
    # Revokes the Apple token grant before removing the user row. A failed
    # revocation preserves the token so deletion can be retried.
    # Ledger, reservations, StoreKit transactions, and transcriptions are
    # removed by ON DELETE CASCADE.
    refresh_token = user.get("apple_refresh_token")
    revoked = revoke_apple_token(refresh_token) if refresh_token else False
    if refresh_token and not revoked:
        # Preserve the account and revocation token so the user can retry after
        # an Apple outage instead of permanently losing the means to revoke it.
        raise HTTPException(status_code=503, detail="Could not revoke Apple sign-in. Please try deleting your account again shortly.")
    # Live recordings stop with the account. What they already sent counts as
    # used credit in the record kept for refund requests.
    user_id = user["id"]

    def begin_delete() -> dict[str, int]:
        _deleting_users[user_id] = _deleting_users.get(user_id, 0) + 1
        for session in list(_realtime_sessions.values()):
            if session["user_id"] == user_id and not session.get("stopped"):
                session["stopped"] = True
                if hasattr(session["relay"], "stop"):
                    session["relay"].stop(realtime.superseded_error())
        return live_session_usage_for_user(user_id)

    def end_delete() -> None:
        remaining = _deleting_users.get(user_id, 0) - 1
        if remaining <= 0:
            _deleting_users.pop(user_id, None)
        else:
            _deleting_users[user_id] = remaining
        for session in list(_realtime_sessions.values()):
            if session["user_id"] == user_id and not session.get("stopped"):
                session["stopped"] = True
                if hasattr(session["relay"], "stop"):
                    session["relay"].stop(realtime.superseded_error())

    live_usage = call_on_event_loop(begin_delete)
    try:
        with db() as conn:
            lock_user(conn, user_id)
            remember_deleted_purchases(conn, user_id, live_usage=live_usage)
            execute(conn, "DELETE FROM users WHERE id = ?", (user_id,))
    finally:
        call_on_event_loop(end_delete)
    logger.info("account_deleted", extra={"user_id": user_id, "apple_token_revoked": revoked})
    return {"ok": True, "apple_token_revoked": revoked}


@app.get("/v1/transcription/models", response_model=TranscriptionModelsResponse)
def transcription_models() -> TranscriptionModelsResponse:
    default = service_default_model()
    models = []
    for model, details in SELECTABLE_MODELS.items():
        if model_retired(model):
            continue
        per_minute = apply_cost_markup(details["typical_per_minute_usd_micros"])
        retires_on = MODEL_RETIREMENTS.get(model)
        models.append(TranscriptionModel(
            id=model,
            name=MODEL_NAMES[model],
            recommended=model == RECOMMENDED_MODEL,
            streaming=details["streaming"],
            retires_on=retires_on.isoformat() if retires_on else None,
            pricing_basis=MODEL_PRICING[model]["basis"],
            credit_units_per_minute=credit_units_from_usd_micros(per_minute),
            formatted_per_minute=f"{format_credits(per_minute)}/min",
        ))
    live_default = realtime_default_model()
    live_models = []
    for model, settings in realtime.REALTIME_MODELS.items():
        per_minute = realtime_cost(model, 60)
        retires_on = MODEL_RETIREMENTS.get(model)
        live_models.append(RealtimeTranscriptionModel(
            id=model,
            name=REALTIME_MODEL_NAMES[model],
            recommended=model == live_default,
            live_only=model not in MODEL_PRICING,
            text_timing=settings["text_timing"],
            retires_on=retires_on.isoformat() if retires_on else None,
            pricing_basis="audio_minutes",
            credit_units_per_minute=credit_units_from_usd_micros(per_minute),
            formatted_per_minute=f"{format_credits(per_minute)}/min",
        ))
    # This request carries no account, so a user list set by the owner is
    # checked when a session starts; the app then uploads instead.
    live = RealtimeTranscriptionCatalog(available=realtime_available(), default_model=live_default, models=live_models)
    return TranscriptionModelsResponse(default_model=default, default_model_name=MODEL_NAMES.get(default, default),
                                       models=models, realtime=live)


@app.get("/v1/billing/products")
def products() -> dict[str, list[CreditProduct]]:
    return {"products": [CreditProduct(**product_payload(product)) for product in product_catalog()]}


@app.post("/v1/billing/storekit/transactions", response_model=PurchaseCreditResponse)
def storekit_transaction(
    request: StoreKitTransactionRequest,
    user: Annotated[dict[str, Any], Depends(current_user)],
) -> PurchaseCreditResponse:
    payload = verify_storekit_payload(request.signed_transaction)
    product_id = str(payload.get("product_id") or "")
    transaction_id = str(payload.get("transaction_id") or "")
    bundle_id = payload.get("bundle_id")
    app_account_token = payload.get("app_account_token")

    if not transaction_id:
        raise HTTPException(status_code=400, detail="StoreKit transaction is missing transactionId.")
    if bundle_id and bundle_id != APPLE_BUNDLE_ID:
        raise HTTPException(status_code=400, detail="StoreKit transaction bundle id does not match this app.")
    if REQUIRE_STOREKIT_APP_ACCOUNT_TOKEN and not app_account_token:
        raise HTTPException(status_code=400, detail="StoreKit transaction is missing appAccountToken.")
    if app_account_token and str(app_account_token).lower() != str(user["id"]).lower():
        raise HTTPException(status_code=403, detail="StoreKit transaction belongs to another app account.")
    if payload.get("revocation_date") is not None:
        raise HTTPException(status_code=400, detail="This App Store transaction has been refunded or revoked.")
    if payload.get("quantity") not in (None, 1) or payload.get("type") not in (None, "Consumable"):
        raise HTTPException(status_code=400, detail="Unsupported App Store credit-pack transaction.")

    product = product_by_id(product_id)
    credit = int(product["credit_usd_micros"])
    # A sandbox purchase is free for the buyer. It is recorded, so the app can
    # finish it, and adds credit only for accounts the operator listed.
    if storekit_environment_key(payload.get("environment")) == "SANDBOX" and not sandbox_purchase_adds_credit(user):
        credit = 0

    with db() as conn:
        lock_user(conn, user["id"])
        refund = row_to_dict(execute(conn, "SELECT is_refunded FROM storekit_refund_states WHERE transaction_id = ?", (transaction_id,)).fetchone())
        if refund.get("is_refunded"):
            raise HTTPException(status_code=400, detail="This App Store transaction has been refunded.")
        existing = execute(conn, "SELECT user_id FROM storekit_transactions WHERE transaction_id = ?", (transaction_id,)).fetchone()
        if existing:
            existing_user_id = row_to_dict(existing)["user_id"]
            if existing_user_id != user["id"]:
                raise HTTPException(status_code=409, detail="Transaction was already processed for another user.")
            logger.info("storekit_replay_ignored", extra={"user_id": user["id"], "transaction_id": transaction_id})
            return PurchaseCreditResponse(
                balance=balance_payload(balance_for_user(conn, user["id"])),
                granted_usd_micros=0,
                granted_credit_units=0,
                already_processed=True,
            )
        execute(
            conn,
            """
            INSERT INTO storekit_transactions
                (transaction_id, user_id, product_id, signed_transaction, environment,
                 original_transaction_id, app_account_token, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                transaction_id,
                user["id"],
                product_id,
                request.signed_transaction,
                payload.get("environment"),
                payload.get("original_transaction_id"),
                str(app_account_token) if app_account_token else None,
                utc_now(),
            ),
        )
        if credit:
            insert_ledger(
                conn,
                user_id=user["id"],
                amount_usd_micros=credit,
                kind="storekit_purchase",
                description=f"Credit pack: {product['display_name']}",
                source_id=f"storekit:{transaction_id}",
            )
        balance = balance_for_user(conn, user["id"])

    logger.info(
        "storekit_credit_granted" if credit else "storekit_sandbox_purchase_without_credit",
        extra={"user_id": user["id"], "transaction_id": transaction_id, "product_id": product_id, "credit_usd_micros": credit},
    )
    return PurchaseCreditResponse(
        balance=balance_payload(balance),
        granted_usd_micros=credit,
        granted_credit_units=credit_units_from_usd_micros(credit),
        already_processed=False,
    )


def apply_refund_state(conn: Any, *, event: dict[str, Any], transaction: dict[str, Any], user_id: str,
                       previous: dict[str, Any], original_grant: int) -> Optional[dict[str, Any]]:
    """Applies a REFUND or REFUND_REVERSED. Returns the response when the event changes nothing."""
    kind, transaction_id, product_id = event["notification_type"], transaction["transaction_id"], transaction["product_id"]
    # Apple's signedDate is immutable across retries. Only the most recent
    # snapshot may change state; a late REFUND must not undo a reversal.
    if previous and previous["signed_date"] >= event["signed_date"]:
        return {"ok": True, "ignored": True}
    refunded = kind == "REFUND"
    previously_refunded = bool(previous.get("is_refunded"))
    taken = int(previous.get("refunded_usd_micros") or 0) if previously_refunded else 0
    execute(conn, "DELETE FROM storekit_refund_holds WHERE transaction_id = ?", (transaction_id,))
    if original_grant > 0 and refunded != previously_refunded:
        if refunded:
            # Apple reports the refunded share of a prorated refund. Only that
            # share of the pack is taken back, and never more than is left:
            # the balance does not go below zero.
            share = transaction.get("revocation_percentage")
            prorated = (transaction.get("revocation_type") == "REFUND_PRORATED"
                        and isinstance(share, int) and not isinstance(share, bool) and 0 <= share <= 100_000)
            owed = math.ceil(original_grant * share / 100_000) if prorated else original_grant
            taken = min(owed, max(0, ledger_balance_for_user(conn, user_id)))
            if taken < owed:
                logger.warning("storekit_refund_exceeds_remaining_credit", extra={
                    "user_id": user_id, "transaction_id": transaction_id,
                    "refunded_usd_micros": owed, "recovered_usd_micros": taken})
            amount = -taken
        else:
            # Rows written before the recovered amount was stored took the whole pack.
            amount = taken if previous.get("refunded_usd_micros") is not None else original_grant
            taken = 0
        if amount:
            insert_ledger(conn, user_id=user_id, amount_usd_micros=amount,
                kind="storekit_refund" if refunded else "storekit_refund_reversed",
                description="App Store credit-pack refund" if refunded else "App Store refund reversed",
                source_id=f"storekit-notification:{event['notification_id']}")
    execute(conn,
        "INSERT INTO storekit_refund_states (transaction_id, user_id, product_id, is_refunded, signed_date, refunded_usd_micros) "
        "VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT (transaction_id) DO UPDATE SET "
        "is_refunded = excluded.is_refunded, signed_date = excluded.signed_date, "
        "refunded_usd_micros = excluded.refunded_usd_micros",
        (transaction_id, user_id, product_id, int(refunded), event["signed_date"], taken))
    execute(conn,
        "INSERT INTO storekit_notification_events (notification_id, user_id, transaction_id, notification_type, signed_date, created_at) "
        "VALUES (?, ?, ?, ?, ?, ?)",
        (event["notification_id"], user_id, transaction_id, kind, event["signed_date"], utc_now()))
    return None


@app.post("/v1/billing/storekit/notifications")
def storekit_notification(request: StoreKitNotificationRequest) -> dict[str, Any]:
    event = verify_storekit_notification(request.signedPayload)
    kind = event["notification_type"]
    if kind not in {"REFUND", "REFUND_REVERSED", "CONSUMPTION_REQUEST", "REFUND_DECLINED"}:
        return {"ok": True, "ignored": True}
    if not event.get("signed_transaction"):
        raise HTTPException(status_code=400, detail="Refund notification is missing its transaction.")
    transaction = verify_storekit_payload(event["signed_transaction"])
    if storekit_environment_key(transaction.get("environment")) != storekit_environment_key(event["environment"]):
        raise HTTPException(status_code=400, detail="StoreKit notification environment mismatch.")
    transaction_id, product_id = transaction.get("transaction_id"), transaction.get("product_id")
    if not transaction_id or not product_id:
        raise HTTPException(status_code=400, detail="Invalid refund transaction.")
    if kind == "REFUND" and transaction.get("revocation_date") is None:
        raise HTTPException(status_code=400, detail="Refund transaction is missing its revocation date.")
    account_token = str(transaction.get("app_account_token") or "").lower()
    if kind == "CONSUMPTION_REQUEST":
        with db() as conn:
            deleted = row_to_dict(execute(conn, "SELECT * FROM storekit_deleted_purchases WHERE transaction_id = ?",
                                          (transaction_id,)).fetchone())
        if deleted:
            # The account was deleted after this purchase. Apple is still told how much was used.
            answer = refund_consumption_answer(deleted["grant_usd_micros"], deleted["unused_usd_micros"])
            try:
                sent = send_refund_consumption(transaction_id, event["environment"], answer)
            except Exception as exc:
                logger.exception("storekit_consumption_answer_failed", extra={"transaction_id": transaction_id})
                raise HTTPException(status_code=503, detail="Could not answer the consumption request.") from exc
            logger.info("storekit_consumption_answered" if sent else "storekit_consumption_answer_not_configured", extra={
                "transaction_id": transaction_id, "consumption_percentage": answer["consumption_percentage"],
                "refund_preference": answer["refund_preference"], "account_deleted": True})
            return {"ok": True, "answered": sent}
    with db() as conn:
        original = row_to_dict(execute(conn, "SELECT user_id, product_id, environment FROM storekit_transactions WHERE transaction_id = ?", (transaction_id,)).fetchone())
        user_id = original.get("user_id") or account_token
        if not user_id:
            return {"ok": True, "ignored": True}
        suffix = " FOR UPDATE" if is_postgres() else ""
        if not execute(conn, f"SELECT id FROM users WHERE id = ?{suffix}", (user_id,)).fetchone():
            return {"ok": True, "ignored": True}
        if account_token and account_token != user_id.lower():
            raise HTTPException(status_code=400, detail="Refund transaction account mismatch.")
        if original and original["product_id"] != product_id:
            raise HTTPException(status_code=400, detail="Refund transaction product mismatch.")
        if original.get("environment") and storekit_environment_key(original["environment"]) != storekit_environment_key(event["environment"]):
            raise HTTPException(status_code=400, detail="Refund transaction environment mismatch.")
        if not original and not any(p["id"] == product_id for p in product_catalog()):
            return {"ok": True, "ignored": True}
        duplicate = execute(conn, "SELECT 1 FROM storekit_notification_events WHERE notification_id = ?", (event["notification_id"],)).fetchone()
        if duplicate:
            return {"ok": True, "already_processed": True}
        previous = row_to_dict(execute(conn, "SELECT * FROM storekit_refund_states WHERE transaction_id = ?", (transaction_id,)).fetchone())
        if previous and previous["user_id"] != user_id:
            raise HTTPException(status_code=400, detail="Refund state account mismatch.")
        original_grant = row_to_dict(execute(conn,
            "SELECT amount_usd_micros FROM credit_ledger WHERE user_id = ? AND source_id = ?",
            (user_id, f"storekit:{transaction_id}")).fetchone()).get("amount_usd_micros", 0)
        if kind in {"CONSUMPTION_REQUEST", "REFUND_DECLINED"}:
            answer = None
            if kind == "REFUND_DECLINED":
                execute(conn, "DELETE FROM storekit_refund_holds WHERE transaction_id = ?", (transaction_id,))
            elif original_grant > 0 and not previous.get("is_refunded"):
                # An out-of-order CONSUMPTION_REQUEST older than a decision
                # already delivered (REFUND_DECLINED / REFUND_REVERSED) must
                # not freeze credit again with no terminal event left to clear it.
                latest_decision = row_to_dict(execute(
                    conn,
                    "SELECT MAX(signed_date) AS signed_date FROM storekit_notification_events "
                    "WHERE transaction_id = ? AND notification_type IN ('REFUND', 'REFUND_DECLINED', 'REFUND_REVERSED')",
                    (transaction_id,),
                ).fetchone()).get("signed_date")
                superseded_by_decision = (
                    (previous and previous["signed_date"] >= event["signed_date"])
                    or (latest_decision is not None and int(latest_decision) >= event["signed_date"])
                )
                if not superseded_by_decision:
                    # Credit a transcription in progress is holding is about to be
                    # spent, so it is neither reported as unused nor frozen.
                    in_progress = reserved_balance_for_user(conn, user_id) - refund_held_for_user(conn, user_id)
                    unused = ledger_balance_for_user(conn, user_id) - in_progress - refund_held_for_user(
                        conn, user_id, excluding_transaction_id=transaction_id)
                    answer = refund_consumption_answer(original_grant, unused)
                    # The customer asked for this credit back, so it cannot be spent
                    # while Apple decides. A decision or the hold's age releases it.
                    execute(conn, "DELETE FROM storekit_refund_holds WHERE transaction_id = ?", (transaction_id,))
                    if answer["unused_usd_micros"]:
                        execute(conn,
                            "INSERT INTO storekit_refund_holds (transaction_id, user_id, amount_usd_micros, created_at) "
                            "VALUES (?, ?, ?, ?)", (transaction_id, user_id, answer["unused_usd_micros"], utc_now()))
            if answer is None:
                execute(conn,
                    "INSERT INTO storekit_notification_events (notification_id, user_id, transaction_id, notification_type, signed_date, created_at) "
                    "VALUES (?, ?, ?, ?, ?, ?)",
                    (event["notification_id"], user_id, transaction_id, kind, event["signed_date"], utc_now()))
                return {"ok": True}
        else:
            ignored = apply_refund_state(conn, event=event, transaction=transaction, user_id=user_id,
                                         previous=previous, original_grant=original_grant)
            if ignored:
                return ignored
    if kind == "CONSUMPTION_REQUEST":
        # Sent after the hold is committed. A failure here answers Apple with an
        # error, so Apple delivers the request again and the answer is retried.
        try:
            sent = send_refund_consumption(transaction_id, event["environment"], answer)
        except Exception as exc:
            logger.exception("storekit_consumption_answer_failed", extra={"transaction_id": transaction_id})
            raise HTTPException(status_code=503, detail="Could not answer the consumption request.") from exc
        with db() as conn:
            execute(conn,
                "INSERT INTO storekit_notification_events (notification_id, user_id, transaction_id, notification_type, signed_date, created_at) "
                "VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT (notification_id) DO NOTHING",
                (event["notification_id"], user_id, transaction_id, kind, event["signed_date"], utc_now()))
        logger.info("storekit_consumption_answered" if sent else "storekit_consumption_answer_not_configured", extra={
            "transaction_id": transaction_id, "consumption_percentage": answer["consumption_percentage"],
            "refund_preference": answer["refund_preference"]})
        return {"ok": True, "answered": sent}
    logger.info("storekit_refund_state_updated", extra={"transaction_id": transaction_id, "notification_type": kind})
    return {"ok": True}


@app.post("/v1/billing/dev-credit", response_model=PurchaseCreditResponse)
def grant_dev_credit(
    request: DevCreditRequest,
    user: Annotated[dict[str, Any], Depends(current_user)],
    x_voicetype_dev_credit_key: Annotated[Optional[str], Header(alias="X-VoiceType-Dev-Credit-Key")] = None,
) -> PurchaseCreditResponse:
    if not ALLOW_DEV_CREDIT:
        raise HTTPException(status_code=404, detail="Dev credit is disabled.")
    if DEV_CREDIT_SHARED_SECRET and not hmac.compare_digest(
        (x_voicetype_dev_credit_key or "").encode(), DEV_CREDIT_SHARED_SECRET.encode()
    ):
        raise HTTPException(status_code=404, detail="Dev credit is disabled.")
    if request.amount_usd_micros > DEV_CREDIT_MAX_USD_MICROS:
        raise HTTPException(status_code=400, detail=f"Dev credit is capped at {format_credits(DEV_CREDIT_MAX_USD_MICROS)}.")
    with db() as conn:
        lock_user(conn, user["id"])
        insert_ledger(
            conn,
            user_id=user["id"],
            amount_usd_micros=request.amount_usd_micros,
            kind="dev_credit",
            description="Local development credit",
            source_id=f"dev:{uuid.uuid4()}",
        )
        balance = balance_for_user(conn, user["id"])
    logger.info("dev_credit_granted", extra={"user_id": user["id"], "amount_usd_micros": request.amount_usd_micros})
    return PurchaseCreditResponse(
        balance=balance_payload(balance),
        granted_usd_micros=request.amount_usd_micros,
        granted_credit_units=credit_units_from_usd_micros(request.amount_usd_micros),
        already_processed=False,
    )


class _BufferedUpload:
    """In-memory copy of an uploaded clip so detached streaming tasks never read a closed UploadFile."""

    def __init__(self, data: bytes, filename: Optional[str], content_type: Optional[str]) -> None:
        self._data = data
        self.filename = filename
        self.content_type = content_type

    async def read(self, size: int = -1) -> bytes:
        return self._data if size < 0 else self._data[:size]


@app.post("/v1/transcriptions", response_model=TranscriptionResponse)
async def create_transcription(
    user: Annotated[dict[str, Any], Depends(current_user)],
    file: Annotated[UploadFile, File()],
    audio_seconds: Annotated[float, Form(ge=0, le=86400, allow_inf_nan=False)] = 0,
    language: Annotated[Optional[str], Form(max_length=32)] = None,
    model: Annotated[Optional[str], Form(max_length=128)] = None,
    idempotency_key: Annotated[Optional[str], Header(alias="Idempotency-Key", max_length=128)] = None,
    preferred_languages: Annotated[Optional[str], Form(max_length=256)] = None,
    vocabulary: Annotated[Optional[str], Form(max_length=16000)] = None,
    stream: Annotated[bool, Form()] = False,
) -> Response:
    # Reject excess work before loading/decoding the upload. No waiting queue
    # retains many 24 MB audio buffers on the small production server.
    slots = _transcription_slots
    if not slots.acquire(blocking=False):
        raise HTTPException(status_code=503, detail="Transcription service is busy. Please retry shortly.", headers={"Retry-After": "3"})
    provider_token = None
    worker = None
    try:
        provider_token = active_provider.set(provider_store.current())
        if not stream:
            args = (user, file, audio_seconds, language, model, idempotency_key, parse_context(preferred_languages, vocabulary))
            return JSONResponse(await perform_transcription(*args))
        # Read the upload before detaching the worker: FastAPI closes UploadFile
        # when the handler returns (including on an early client disconnect).
        buffered = _BufferedUpload(await file.read(MAX_AUDIO_BYTES + 1), file.filename, file.content_type)
        args = (user, buffered, audio_seconds, language, model, idempotency_key, parse_context(preferred_languages, vocabulary))
        # The response starts with the first transcript event. Validation, the
        # balance check, the request-key claim and the credit hold come before
        # it, so their failures stay ordinary HTTP errors.
        events: asyncio.Queue = asyncio.Queue()
        worker = asyncio.create_task(stream_transcription_worker(slots, events, *args))
        _transcription_stream_tasks.add(worker)
        worker.add_done_callback(_transcription_stream_tasks.discard)
        first = await events.get()
        if first[0] == "error":
            raise first[1]
        return StreamingResponse(
            transcription_event_stream(first, events, user["id"]), media_type="text/event-stream",
            # no-store keeps transcript/balance events out of caches;
            # no-transform keeps proxies from compressing (and so buffering)
            # events; nosniff keeps clients from holding them for type sniffing.
            headers={"Cache-Control": "no-store, no-cache, no-transform", "X-Accel-Buffering": "no",
                     "X-Content-Type-Options": "nosniff"},
        )
    finally:
        if provider_token is not None: active_provider.reset(provider_token)
        # The worker releases its slot itself once it has finished.
        if worker is None: slots.release()


async def perform_transcription(
    user: dict[str, Any], file: UploadFile, audio_seconds: float,
    language: Optional[str], model: Optional[str], idempotency_key: Optional[str],
    context: Optional[dict] = None, on_delta: Optional[Callable[[str], None]] = None,
) -> dict[str, Any]:
    selected_model = resolve_model(model)
    audio = await file.read(MAX_AUDIO_BYTES + 1)
    if not audio:
        raise HTTPException(status_code=400, detail="Audio file is empty.")
    if len(audio) > MAX_AUDIO_BYTES:
        raise HTTPException(status_code=413, detail=f"Audio file exceeds {MAX_AUDIO_BYTES} bytes.")
    request_key = idempotency_key.strip() if idempotency_key else None
    if idempotency_key is not None and (not request_key or not re.fullmatch(r"[A-Za-z0-9._-]{1,128}", request_key)):
        raise HTTPException(status_code=400, detail="Invalid transcription request key.")
    requested_model = model.strip() if model is not None else None
    context = context or {"languages": [], "vocabulary": []}
    fingerprint_fields = {"model": requested_model, "language": language, "audio_seconds": float(audio_seconds)}
    has_context = bool(context["languages"] or context["vocabulary"])
    if has_context:
        fingerprint_fields["dictation_context"] = context
    # Hashed in place: joining the fields to the audio would copy up to 24 MB.
    digest = hashlib.sha256(audio)
    digest.update(json.dumps(fingerprint_fields, separators=(",", ":")).encode())
    fingerprint = digest.hexdigest()

    if request_key:
        # A retry of a clip already transcribed is answered from what was
        # saved, before the audio is decoded again.
        def saved_result() -> Optional[dict[str, Any]]:
            with db() as conn:
                row = row_to_dict(execute(
                    conn, "SELECT t.* FROM transcription_requests r JOIN transcriptions t ON t.id = r.transcription_id "
                    "WHERE r.user_id = ? AND r.request_key = ? AND r.fingerprint_version = 2 AND r.fingerprint = ?",
                    (user["id"], request_key, fingerprint)).fetchone())
                return transcription_payload(row, balance_for_user(conn, user["id"])) if row else None
        replayed = await off_event_loop(saved_result)
        if replayed is not None:
            if not replayed["transcript"]:
                raise NoSpeechDetected()
            return replayed

    measured_seconds = await measure_audio_duration(audio)
    transcription_id = str(uuid.uuid4())
    reservation_id: Optional[str] = None
    reservation_cost = 0
    stop_live = False

    def claim() -> Optional[dict[str, Any]]:
        """Claims the request key and holds the credit. Returns an earlier result to replay."""
        nonlocal selected_model, reservation_id, reservation_cost, stop_live
        with db() as conn:
            lock_user(conn, user["id"])
            if request_key:
                previous = row_to_dict(execute(
                    conn, "SELECT * FROM transcription_requests WHERE user_id = ? AND request_key = ?",
                    (user["id"], request_key),
                ).fetchone())
                if previous:
                    completed = {}
                    if previous["transcription_id"]:
                        completed = row_to_dict(execute(
                            conn, "SELECT * FROM transcriptions WHERE id = ? AND user_id = ?",
                            (previous["transcription_id"], user["id"]),
                        ).fetchone())
                    live = previous["fingerprint_version"] == REALTIME_FINGERPRINT_VERSION
                    if live:
                        # A live session used this key first. Its fingerprint covers
                        # the settings, not the audio, so its result is only replayed
                        # for a recording of about the same length.
                        if previous["fingerprint"] != realtime_fingerprint(language, context) or (completed and abs(
                                completed["audio_seconds"] - measured_seconds) > max(2.0, 0.1 * measured_seconds)):
                            raise HTTPException(status_code=409, detail="This request key was already used for a different recording.")
                    elif previous["fingerprint_version"] == 1:
                        if has_context:
                            raise HTTPException(status_code=409, detail="This request key was already used with different preferences.")
                        # Old fingerprints included the then-current server default.
                        # Infer a pending legacy model only by an exact full-content
                        # hash match; completed records supply their original model.
                        candidates = [requested_model] if requested_model is not None else (
                            [completed["model"]] if completed else list(MODEL_PRICING)
                        )
                        matched = next((candidate for candidate in candidates if hashlib.sha256(
                            audio + json.dumps([candidate, language, float(audio_seconds)], separators=(",", ":")).encode()
                        ).hexdigest() == previous["fingerprint"]), None)
                        if matched is None:
                            raise HTTPException(status_code=409, detail="This request key was already used for a different recording.")
                        selected_model = matched
                    elif previous["fingerprint"] != fingerprint:
                        raise HTTPException(status_code=409, detail="This request key was already used for a different recording.")
                    else:
                        selected_model = previous["selected_model"] or selected_model
                    if completed:
                        if not completed["transcript"]:
                            # A silent clip was charged once; a retry is not charged again.
                            raise NoSpeechDetected()
                        return transcription_payload(completed, balance_for_user(conn, user["id"]))
                    # A live clip the app has finished is waited for. One still
                    # recording, or one the app gave up on, is replaced by this upload.
                    lease_started = previous["realtime_committed_at"] if live else previous["updated_at"]
                    remaining = (REALTIME_COMMIT_GRACE_SECONDS if live else TRANSCRIPTION_PROCESSING_LEASE_SECONDS) - (
                        datetime.now(timezone.utc) - datetime.fromisoformat(lease_started)
                    ).total_seconds() if lease_started else 0
                    if remaining > 0:
                        retry_after = str(max(1, math.ceil(remaining)))
                        raise HTTPException(status_code=409,
                            detail=f"This recording is still being transcribed. Retry in up to {retry_after} seconds.",
                            headers={"Retry-After": retry_after})
                    # A crashed worker can leave a claim behind. A replacement may
                    # claim an expired attempt; the old worker must verify ownership
                    # again before it can write any debit.
                    release_credit_reservation(conn, reservation_id=previous["attempt_id"], user_id=user["id"])
                    if live:
                        # The live session pays for the audio it already sent.
                        stop_live = True
            if model_retired(selected_model):
                # An unfinished attempt from before the upstream shutdown.
                selected_model = resolve_model(None)
            reservation_cost = estimate_reservation_cost(selected_model, measured_seconds)
            reservation_id = reserve_credit(
                conn,
                user_id=user["id"],
                amount_usd_micros=reservation_cost,
                kind="transcription",
            )
            if request_key:
                execute(
                    conn,
                    """
                    INSERT INTO transcription_requests
                        (user_id, request_key, fingerprint, attempt_id, transcription_id, updated_at, fingerprint_version, selected_model)
                    VALUES (?, ?, ?, ?, NULL, ?, 2, ?)
                    ON CONFLICT (user_id, request_key) DO UPDATE SET
                        attempt_id = excluded.attempt_id, updated_at = excluded.updated_at,
                        fingerprint = excluded.fingerprint, fingerprint_version = excluded.fingerprint_version,
                        selected_model = excluded.selected_model, realtime_committed_at = NULL
                    """,
                    (user["id"], request_key, fingerprint, reservation_id, utc_now(), selected_model),
                )
        return None

    def release() -> None:
        with db() as conn:
            release_credit_reservation(conn, reservation_id=reservation_id, user_id=user["id"])
            if request_key:
                execute(
                    conn, "DELETE FROM transcription_requests WHERE user_id = ? AND request_key = ? "
                    "AND attempt_id = ? AND transcription_id IS NULL",
                    (user["id"], request_key, reservation_id),
                )

    # The transaction waits for a pooled connection and the user's row lock. It
    # runs on a worker thread so other requests and live sessions keep moving.
    try:
        replayed = await off_event_loop(claim)
    except BaseException:
        if reservation_id:
            try:
                await off_event_loop(release)
            except Exception:
                pass
        raise
    if stop_live:
        stop_realtime_sessions(user["id"], request_key)
    if replayed is not None:
        return replayed

    charged = False
    try:
        try:
            if selected_model in MULTILINGUAL_MODELS:
                languages, keywords, prompt = multilingual_hints(context, language)
                input_language, hint_args = None, {"languages": languages, "keywords": keywords}
            else:
                input_language, prompt = provider_hints(context, language)
                hint_args = {}
            hint_args = {key: value for key, value in {**hint_args, "prompt": prompt}.items() if value}
            filename = file.filename or "recording.m4a"
            if on_delta is not None and SELECTABLE_MODELS.get(selected_model, {}).get("streaming"):
                provider_call = stream_transcribe_audio(audio, filename, file.content_type, selected_model, input_language,
                                                        on_delta=on_delta, **hint_args)
            else:
                provider_call = transcribe_audio(audio, filename, file.content_type, selected_model, input_language, **hint_args)
            payload = await asyncio.wait_for(provider_call, timeout=PROVIDER_REQUEST_TIMEOUT_SECONDS)
        except (httpx.HTTPError, asyncio.TimeoutError) as exc:
            raise HTTPException(status_code=502, detail="Transcription service is temporarily unavailable. Try again.") from exc
        try:
            transcript = normalize_transcript(validated_transcript(payload), context["languages"])
        except NoSpeechDetected:
            # The provider processed and billed the audio. A silent clip is
            # charged and saved like any other, then reported as no speech.
            transcript = ""
        input_tokens, output_tokens = extract_usage(payload)
        billable_seconds = provider_audio_duration(payload, measured_seconds)
        cost, pricing_basis, charged_input, charged_output = calculate_cost(
            model=selected_model,
            audio_seconds=billable_seconds,
            transcript=transcript,
            input_tokens=input_tokens,
            output_tokens=output_tokens,
        )

        def record_charge() -> tuple[int, int]:
            charged_cost = cost
            with db() as conn:
                lock_user(conn, user["id"])
                # An earlier debit attempt may have committed before its
                # connection dropped. Find it by transcription_id instead of
                # inserting a duplicate row or failing on retry.
                existing = row_to_dict(execute(
                    conn, "SELECT cost_usd_micros FROM transcriptions WHERE id = ? AND user_id = ?",
                    (transcription_id, user["id"]),
                ).fetchone())
                if existing:
                    return int(existing["cost_usd_micros"]), balance_for_user(conn, user["id"])
                if request_key:
                    claim = row_to_dict(execute(
                        conn, "SELECT attempt_id FROM transcription_requests WHERE user_id = ? AND request_key = ?",
                        (user["id"], request_key),
                    ).fetchone())
                    if claim.get("attempt_id") != reservation_id:
                        raise HTTPException(status_code=409, detail="A newer attempt is handling this recording. Try again shortly.", headers={"Retry-After": "3"})
                # Release this request's hold before calculating spendable funds. An
                # expired hold may already have been cleared by another request, so it
                # cannot safely be added back to the available balance.
                release_credit_reservation(conn, reservation_id=reservation_id, user_id=user["id"])
                available_balance = max(0, balance_for_user(conn, user["id"]))
                # What this recording was already charged, by a live session
                # that sent its audio before this upload, is not charged again.
                owed = max(0, cost - charged_for_recording(conn, user["id"], request_key))
                charged_cost = min(owed, available_balance)
                if charged_cost < owed:
                    logger.warning(
                        "transcription_charge_capped_by_available_balance",
                        extra={
                            "user_id": user["id"],
                            "model": selected_model,
                            "estimated_cost": reservation_cost,
                            "calculated_cost": cost,
                            "charged_cost": charged_cost,
                        },
                    )
                execute(
                    conn,
                    """
                    INSERT INTO transcriptions
                        (id, user_id, provider_account_id, model, audio_seconds, transcript, input_tokens,
                         output_tokens, cost_usd_micros, pricing_basis, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        transcription_id,
                        user["id"],
                        request_provider().account_id,
                        selected_model,
                        billable_seconds,
                        transcript,
                        charged_input,
                        charged_output,
                        charged_cost,
                        pricing_basis,
                        utc_now(),
                    ),
                )
                charge_recording(
                    conn, user_id=user["id"], request_key=request_key, amount=charged_cost,
                    description=f"{selected_model} transcription", source_id=f"transcription:{transcription_id}",
                )
                if request_key:
                    execute(
                        conn,
                        "UPDATE transcription_requests SET transcription_id = ?, updated_at = ? "
                        "WHERE user_id = ? AND request_key = ? AND attempt_id = ?",
                        (transcription_id, utc_now(), user["id"], request_key, reservation_id),
                    )
                return charged_cost, balance_for_user(conn, user["id"])

        # The provider has done the work and billed it. A brief database fault
        # must not turn that into a free clip, so the charge is tried again.
        for attempt in range(DEBIT_ATTEMPTS):
            try:
                charged_cost, balance = await off_event_loop(record_charge)
                charged = True
                break
            except HTTPException:
                raise
            except Exception:
                logger.exception("transcription_charge_retry", extra={"user_id": user["id"], "attempt": attempt + 1})
                if attempt == DEBIT_ATTEMPTS - 1:
                    raise
                await asyncio.sleep(0.5 * (attempt + 1))

    finally:
        # Covers upstream failures, malformed results, accounting failures and
        # cancellation; a failed request must not strand credit. Once
        # record_charge commits, the hold is already gone.
        if not charged:
            await off_event_loop(release)

    logger.info(
        "transcription_completed",
        extra={
            "user_id": user["id"],
            "model": selected_model,
            "cost_usd_micros": charged_cost,
            "pricing_basis": pricing_basis,
            "no_speech": not transcript,
        },
    )
    if not transcript:
        raise NoSpeechDetected()
    return transcription_payload({
        "id": transcription_id, "transcript": transcript, "model": selected_model,
        "cost_usd_micros": charged_cost, "pricing_basis": pricing_basis,
    }, balance)


# Live transcription. The app streams a clip over a WebSocket while it records
# and sees the text as it is spoken; realtime.py relays the audio to the
# provider. Sessions live in this process, so one server instance is assumed:
# startup releases every live hold and unfinished live request key.
_realtime_sessions: dict[str, dict[str, Any]] = {}
_deleting_users: dict[str, int] = {}
_realtime_opening = 0
# Live audio is charged for every second sent to the provider, however the
# session ends: the provider bills it and its text was shown as it was spoken.
# A session saves what it owes every few seconds, so a server that stops
# without warning still charges it at the next start.
REALTIME_METER_SAVE_SECONDS = 5
# Set by a stop signal. Uvicorn then closes each WebSocket with 1012, and only
# then does 1012 end a live session as server_restarting.
_server_stopping = False


def watch_for_server_stop() -> None:
    """Notes SIGINT and SIGTERM before uvicorn's own handlers shut the server down."""
    for sig in (signal.SIGINT, signal.SIGTERM):
        previous = signal.getsignal(sig)
        if not callable(previous):
            continue  # SIG_DFL or SIG_IGN: keep the default behaviour.

        def note_stop(signum: int, frame: Any, previous: Callable[..., Any] = previous) -> None:
            global _server_stopping
            _server_stopping = True
            previous(signum, frame)

        try:
            signal.signal(sig, note_stop)
        except ValueError:
            return  # Only the main thread handles signals; the test client runs the app in another.


def active_realtime_sessions() -> int:
    return sum(1 for session in _realtime_sessions.values() if not session["stopped"])


def stoppable_realtime_sessions(user_id: str, request_key: Optional[str] = None) -> list[dict[str, Any]]:
    """The live session for one recording, or each of the user's sessions still recording."""
    return [
        session for session in _realtime_sessions.values()
        if session["user_id"] == user_id and not session["stopped"]
        and (session["request_key"] == request_key if request_key else not session["committed"])
    ]


def stop_realtime_sessions(user_id: str, request_key: Optional[str] = None) -> None:
    for session in stoppable_realtime_sessions(user_id, request_key):
        session["stopped"] = True
        session["relay"].stop(realtime.superseded_error())


def realtime_fingerprint(language: Optional[str], context: dict[str, Any]) -> str:
    """Covers a live session's settings. An upload with the same request key must use the same ones."""
    fields: dict[str, Any] = {"kind": "realtime", "language": (language or "").strip() or None}
    if context["languages"] or context["vocabulary"]:
        fields["dictation_context"] = context
    return hashlib.sha256(json.dumps(fields, separators=(",", ":")).encode()).hexdigest()


def realtime_internal_error() -> realtime.RealtimeError:
    return realtime.RealtimeError("internal_error", 500, "Live transcription failed. Upload the recording instead.")


def realtime_http_error(exc: HTTPException) -> realtime.RealtimeError:
    if exc.status_code == 402:
        return realtime.RealtimeError("insufficient_credit", 402, str(exc.detail))
    if exc.status_code == 401:
        return realtime.RealtimeError("unauthorized", 401, str(exc.detail))
    return realtime_internal_error()


async def realtime_send(websocket: WebSocket, payload: dict[str, Any]) -> None:
    try:
        await websocket.send_text(json.dumps(payload, ensure_ascii=False, separators=(",", ":")))
    except Exception:
        pass  # The app has gone. A finished clip is saved for its upload to replay.


async def end_realtime_socket(websocket: WebSocket, error: realtime.RealtimeError) -> None:
    await realtime_send(websocket, error.payload())
    try:
        await websocket.close(1000 if error.code == "cancelled" else 1011 if error.status >= 500 else 1008)
    except Exception:
        pass


async def realtime_start_options(websocket: WebSocket) -> tuple[str, Optional[str], dict[str, Any]]:
    """Reads the start message: the audio format and the settings an upload of the same clip sends."""
    try:
        message = await asyncio.wait_for(websocket.receive(), realtime.START_TIMEOUT_SECONDS)
    except asyncio.TimeoutError:
        raise realtime.RealtimeError("timeout", 408, "The app did not start the recording.") from None
    except Exception:
        raise realtime.RealtimeError("disconnected", 499, "The app disconnected before the recording started.") from None
    if message["type"] == "websocket.disconnect":
        raise realtime.RealtimeError("disconnected", 499, "The app disconnected before the recording started.")
    text = message.get("text")
    try:
        data = json.loads(text) if isinstance(text, str) and len(text) <= realtime.MAX_TEXT_MESSAGE_CHARS else None
    except (ValueError, RecursionError):
        data = None
    if not isinstance(data, dict) or data.get("type") != "start":
        raise realtime.protocol_error("The first message must start the recording.")
    if data.get("format") != realtime.AUDIO_FORMAT:
        raise realtime.protocol_error(f"Audio must be {realtime.AUDIO_FORMAT}.")
    fields: dict[str, Optional[str]] = {}
    # The same limits as the upload form.
    for name, limit in (("model", 128), ("language", 32), ("preferred_languages", 256), ("vocabulary", 16000)):
        value = data.get(name)
        if value is not None and (not isinstance(value, str) or len(value) > limit):
            raise realtime.RealtimeError("invalid_request", 400, f"{name} must be text of at most {limit} characters.")
        fields[name] = value
    model = (fields["model"] or "").strip() or realtime_default_model()
    if model not in realtime.REALTIME_MODELS:
        raise realtime.RealtimeError("unsupported_model", 400, "This model does not support live transcription.")
    try:
        context = parse_context(fields["preferred_languages"], fields["vocabulary"])
    except HTTPException as exc:
        raise realtime.RealtimeError("invalid_request", 400, str(exc.detail)) from None
    return model, fields["language"], context


async def open_realtime_session(websocket: WebSocket, user: dict[str, Any]) -> dict[str, Any]:
    """Checks the request, holds credit for the first minute and claims the request key for this session."""
    user_id = user["id"]
    if not realtime_available(user_id):
        raise realtime.RealtimeError("realtime_unavailable", 403,
                                     "Live transcription is not available. Upload the recording instead.")
    if RATE_LIMIT_ENABLED:
        # The HTTP rate limit middleware does not see WebSockets.
        allowed, retry_after = check_rate_limit(websocket, limit=REALTIME_RATE_LIMIT_PER_WINDOW,
                                                window_seconds=RATE_LIMIT_WINDOW_SECONDS)
        if not allowed:
            raise realtime.RealtimeError("rate_limited", 429, "Too many requests. Please retry shortly.",
                                         retry_after=retry_after)
    request_key = (websocket.headers.get("idempotency-key") or "").strip()
    if not re.fullmatch(r"[A-Za-z0-9._-]{1,128}", request_key):
        raise realtime.RealtimeError("invalid_request", 400, "Invalid transcription request key.")
    model, language, context = await realtime_start_options(websocket)
    # A new clip ends the user's earlier ones still recording, so they leave room for it.
    # They are stopped only once this clip is accepted: a refused start leaves them recording.
    global _realtime_opening
    if (active_realtime_sessions() + _realtime_opening - len(stoppable_realtime_sessions(user_id))
            >= MAX_CONCURRENT_REALTIME_SESSIONS):
        raise realtime.RealtimeError("busy", 503, "Live transcription is busy. Upload the recording instead.",
                                     retry_after=3)
    try:
        provider = provider_store.current()
    except Exception:
        logger.exception("realtime_provider_config_failed", extra={"user_id": user_id})
        raise realtime_internal_error() from None
    languages, keywords, prompt = multilingual_hints(context, language)
    hold = max(MIN_TRANSCRIPTION_RESERVATION_USD_MICROS, realtime_cost(model, 60))
    reservation_id = ""

    def claim() -> None:
        nonlocal reservation_id
        with db() as conn:
            lock_user(conn, user_id)
            if execute(conn, "SELECT 1 FROM transcription_requests WHERE user_id = ? AND request_key = ?",
                       (user_id, request_key)).fetchone():
                raise realtime.RealtimeError("key_used", 409,
                                             "This request key was already used. Upload the recording instead.")
            reservation_id = reserve_credit(conn, user_id=user_id, amount_usd_micros=hold, kind="realtime")
            execute(conn, "UPDATE credit_reservations SET request_key = ? WHERE id = ?", (request_key, reservation_id))
            execute(
                conn,
                """
                INSERT INTO transcription_requests
                    (user_id, request_key, fingerprint, attempt_id, transcription_id, updated_at, fingerprint_version, selected_model)
                VALUES (?, ?, ?, ?, NULL, ?, ?, ?)
                """,
                (user_id, request_key, realtime_fingerprint(language, context), reservation_id, utc_now(),
                 REALTIME_FINGERPRINT_VERSION, model),
            )

    def unclaim() -> None:
        with db() as conn:
            release_credit_reservation(conn, reservation_id=reservation_id, user_id=user_id)
            execute(conn, "DELETE FROM transcription_requests WHERE user_id = ? AND request_key = ? "
                    "AND attempt_id = ? AND transcription_id IS NULL", (user_id, request_key, reservation_id))

    # Sessions being opened count towards the limit while their claim is on its thread.
    _realtime_opening += 1
    try:
        await off_event_loop(claim)
    except realtime.RealtimeError:
        raise
    except HTTPException as exc:
        if reservation_id:
            try:
                await off_event_loop(unclaim)
            except Exception:
                pass
        raise realtime_http_error(exc) from None
    except asyncio.CancelledError:
        if reservation_id:
            try:
                await off_event_loop(unclaim)
            except Exception:
                pass
        raise
    except Exception:
        if reservation_id:
            try:
                await off_event_loop(unclaim)
            except Exception:
                pass
        logger.exception("realtime_claim_failed", extra={"user_id": user_id})
        raise realtime_internal_error() from None
    finally:
        _realtime_opening -= 1
    if user_id in _deleting_users:
        try:
            await off_event_loop(unclaim)
        except Exception:
            pass
        raise realtime.superseded_error()
    # One recording at a time.
    stop_realtime_sessions(user_id)
    session: dict[str, Any] = {
        "id": str(uuid.uuid4()), "user_id": user_id, "request_key": request_key, "model": model,
        "languages": context["languages"], "reservation_id": reservation_id, "held": hold,
        "provider_account_id": provider.account_id, "committed": False, "stopped": False, "holds_all_credit": False,
        "metered_seconds": 0.0,
    }
    session["relay"] = realtime.RealtimeRelay(
        websocket, model=model, upstream_url=realtime.realtime_url(provider.base_url), api_key=provider.api_key,
        configuration=realtime.session_update(model, languages=languages, keywords=keywords, prompt=prompt),
        ready_payload={
            "session_id": session["id"], "model": model, "text_timing": realtime.REALTIME_MODELS[model]["text_timing"],
            "credit_units_per_minute": credit_units_from_usd_micros(realtime_cost(model, 60)),
        },
        reserve=lambda seconds: extend_realtime_hold(session, seconds),
        on_commit=lambda: mark_realtime_committed(session),
        server_stopping=lambda: _server_stopping,
    )
    _realtime_sessions[session["id"]] = session
    return session


async def extend_realtime_hold(session: dict[str, Any], seconds: float) -> None:
    """Keeps the credit hold ahead of the audio sent to the provider, about a minute at a time.

    A balance that cannot cover another minute is held whole, and the recording
    goes on until the audio sent would cost more than is held.
    """
    model, held = session["model"], session["held"]
    owed = realtime_cost(model, seconds, minimum=False)
    if seconds - session["metered_seconds"] >= REALTIME_METER_SAVE_SECONDS:
        def meter() -> int:
            with db() as conn:
                return execute(conn, "UPDATE credit_reservations SET used_usd_micros = ? WHERE id = ? AND user_id = ?",
                               (owed, session["reservation_id"], session["user_id"])).rowcount
        try:
            updated = await off_event_loop(meter)
        except HTTPException as exc:
            raise realtime_http_error(exc) from None
        if not updated:
            # An upload took over or the account was deleted and removed the hold.
            raise realtime.superseded_error()
        session["metered_seconds"] = seconds
    needed = realtime_cost(model, seconds + REALTIME_HOLD_AHEAD_SECONDS)
    if needed <= held or (session["holds_all_credit"] and owed <= held):
        return
    wanted = max(realtime_cost(model, 60), needed - held)
    def extend() -> Optional[int]:
        with db() as conn:
            return extend_credit_reservation(conn, reservation_id=session["reservation_id"],
                                             user_id=session["user_id"], amount_usd_micros=wanted,
                                             required_usd_micros=max(0, owed - held))
    try:
        added = await off_event_loop(extend)
    except HTTPException as exc:
        if exc.status_code == 402:
            raise realtime.RealtimeError("credit_exhausted", 402, "Your credit ran out during this recording.") from None
        raise realtime_http_error(exc) from None
    if added is None:
        # An upload of this recording took over and released the hold.
        raise realtime.superseded_error()
    session["held"] += added
    session["holds_all_credit"] = added < wanted


async def mark_realtime_committed(session: dict[str, Any]) -> None:
    """From now on an upload of this recording waits for the live result instead of replacing it."""
    now = utc_now()
    def mark() -> int:
        with db() as conn:
            return execute(
                conn,
                "UPDATE transcription_requests SET realtime_committed_at = ?, updated_at = ? "
                "WHERE user_id = ? AND request_key = ? AND attempt_id = ? AND transcription_id IS NULL",
                (now, now, session["user_id"], session["request_key"], session["reservation_id"]),
            ).rowcount
    try:
        updated = await off_event_loop(mark)
    except HTTPException as exc:
        raise realtime_http_error(exc) from None
    if not updated:
        raise realtime.superseded_error()
    session["committed"] = True


async def finish_realtime_relay(session: dict[str, Any]) -> tuple[realtime.RelayResult, str]:
    try:
        result = await session["relay"].run()
        try:
            transcript = normalize_transcript(validated_transcript({"text": result.text}), session["languages"])
        except NoSpeechDetected:
            if max(result.forwarded_seconds, result.usage_seconds) <= 0:
                raise
            # A silent clip is saved like an upload's: charged once, and an upload
            # with the same request key is told "no speech" instead of being charged again.
            transcript = ""
        return result, transcript
    except realtime.RealtimeError:
        raise
    except NoSpeechDetected as exc:
        raise realtime.RealtimeError("no_speech", 422, str(exc.detail)) from None
    except Exception:
        logger.exception("realtime_failed", extra={"user_id": session["user_id"], "session_id": session["id"]})
        raise realtime_internal_error() from None


def save_realtime_transcription(session: dict[str, Any], result: realtime.RelayResult, transcript: str) -> dict[str, Any]:
    """Charges a finished clip once and saves it, so an upload with the same request key replays it."""
    user_id, model = session["user_id"], session["model"]
    seconds = max(result.forwarded_seconds, result.usage_seconds)
    cost = realtime_cost(model, seconds)
    # One ID for every attempt to save this clip: an attempt that committed
    # without its caller learning so is found again, not charged again.
    transcription_id = session.setdefault("transcription_id", str(uuid.uuid4()))
    try:
        with db() as conn:
            lock_user(conn, user_id)
            claim = row_to_dict(execute(
                conn, "SELECT attempt_id, transcription_id FROM transcription_requests "
                "WHERE user_id = ? AND request_key = ?",
                (user_id, session["request_key"]),
            ).fetchone())
            if claim.get("attempt_id") != session["reservation_id"]:
                raise realtime.superseded_error()
            saved = claim.get("transcription_id") == transcription_id
            if saved:
                charged = int(row_to_dict(execute(
                    conn, "SELECT cost_usd_micros FROM transcriptions WHERE id = ?", (transcription_id,),
                ).fetchone())["cost_usd_micros"])
            else:
                release_credit_reservation(conn, reservation_id=session["reservation_id"], user_id=user_id)
                available = max(0, balance_for_user(conn, user_id))
                charged = min(max(0, cost - charged_for_recording(conn, user_id, session["request_key"])), available)
            if charged < cost and not saved:
                logger.warning("transcription_charge_capped_by_available_balance", extra={
                    "user_id": user_id, "model": model, "estimated_cost": session["held"],
                    "calculated_cost": cost, "charged_cost": charged,
                })
            if not saved:
                execute(
                    conn,
                    """
                    INSERT INTO transcriptions
                        (id, user_id, provider_account_id, model, audio_seconds, transcript, input_tokens,
                         output_tokens, cost_usd_micros, pricing_basis, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (transcription_id, user_id, session["provider_account_id"], model, seconds, transcript,
                     math.ceil(max(seconds, 1.0)), 0, charged, "duration", utc_now()),
                )
                charge_recording(conn, user_id=user_id, request_key=session["request_key"], amount=charged,
                                 description=f"{model} live transcription",
                                 source_id=f"transcription:{transcription_id}")
                execute(
                    conn,
                    "UPDATE transcription_requests SET transcription_id = ?, updated_at = ? "
                    "WHERE user_id = ? AND request_key = ? AND attempt_id = ?",
                    (transcription_id, utc_now(), user_id, session["request_key"], session["reservation_id"]),
                )
            balance = balance_for_user(conn, user_id)
    except realtime.RealtimeError:
        raise
    except HTTPException as exc:
        raise realtime_http_error(exc) from None
    except Exception:
        logger.exception("realtime_save_failed", extra={"user_id": user_id, "session_id": session["id"]})
        raise realtime_internal_error() from None
    logger.info("realtime_completed", extra={
        "user_id": user_id, "session_id": session["id"], "model": model, "audio_seconds": round(seconds, 2),
        "turns": result.turns, "cost_usd_micros": charged,
    })
    return transcription_payload({
        "id": transcription_id, "transcript": transcript, "model": model,
        "cost_usd_micros": charged, "pricing_basis": "duration",
    }, balance)


async def save_finished_realtime(session: dict[str, Any], result: realtime.RelayResult, transcript: str) -> dict[str, Any]:
    """Saves a finished clip, trying again after a brief database fault.

    The provider has transcribed and billed it. Giving up at the first fault
    would charge it as unfinished and then charge its upload as well."""
    for attempt in range(DEBIT_ATTEMPTS):
        try:
            return await off_event_loop(lambda: save_realtime_transcription(session, result, transcript))
        except realtime.RealtimeError as exc:
            if exc.code != "internal_error" or attempt == DEBIT_ATTEMPTS - 1:
                raise
            await asyncio.sleep(0.5 * (attempt + 1))
    raise realtime_internal_error()


async def settle_unfinished_realtime(session: dict[str, Any], cost: int) -> int:
    """Charges the audio an unfinished clip sent, trying again after a brief
    database fault: a hold left behind is later dropped without a charge."""
    for attempt in range(DEBIT_ATTEMPTS):
        try:
            return await off_event_loop(lambda: release_realtime_session(session, cost=cost))
        except HTTPException:
            raise
        except Exception:
            if attempt == DEBIT_ATTEMPTS - 1:
                raise
            await asyncio.sleep(0.5 * (attempt + 1))
    return 0


def release_realtime_session(session: dict[str, Any], *, cost: int = 0) -> int:
    """Releases the hold and the unfinished request key, charging up to cost. Returns the charge."""
    user_id = session["user_id"]
    with db() as conn:
        lock_user(conn, user_id)
        # The clip may have been saved and charged by a transaction whose caller
        # was cancelled before it learned the result. What the database says
        # decides, not what the caller remembers: a saved clip owes nothing more.
        saved = row_to_dict(execute(
            conn, "SELECT transcription_id FROM transcription_requests "
            "WHERE user_id = ? AND request_key = ? AND attempt_id = ?",
            (user_id, session["request_key"], session["reservation_id"]),
        ).fetchone())
        if saved.get("transcription_id"):
            return 0
        release_credit_reservation(conn, reservation_id=session["reservation_id"], user_id=user_id)
        execute(
            conn, "DELETE FROM transcription_requests WHERE user_id = ? AND request_key = ? "
            "AND attempt_id = ? AND transcription_id IS NULL",
            (user_id, session["request_key"], session["reservation_id"]),
        )
        # An upload that took this recording over released this hold and may hold
        # the same credit itself. The audio already transcribed is still owed, so
        # it is charged against the ledger, not against what other holds leave free.
        # If another server start already charged this session as interrupted,
        # or this release already ran once, only the audio sent since is owed.
        settled = execute(conn, "SELECT COALESCE(SUM(-amount_usd_micros), 0) AS total FROM credit_ledger "
                          "WHERE user_id = ? AND source_id IN (?, ?)",
                          (user_id, f"realtime-hold:{session['reservation_id']}",
                           f"realtime:{session['id']}")).fetchone()
        # An upload of the same recording may have been charged first; the
        # recording is paid for once.
        prior = max(int(row_to_dict(settled)["total"] or 0),
                    charged_for_recording(conn, user_id, session["request_key"]))
        charged = min(max(0, cost - prior), max(0, ledger_balance_for_user(conn, user_id)))
        if charged:
            charge_recording(conn, user_id=user_id, request_key=session["request_key"], amount=charged,
                             description=f"{session['model']} live transcription (unfinished)",
                             source_id=f"realtime:{session['id']}")
    return charged


async def end_unfinished_realtime(websocket: WebSocket, session: dict[str, Any], error: realtime.RealtimeError) -> None:
    relay = session["relay"]
    seconds = max(relay.forwarded_seconds, relay.text.usage_seconds)
    cost = realtime_cost(session["model"], seconds, minimum=False)
    charged = 0
    try:
        charged = await settle_unfinished_realtime(session, cost)
    except Exception as exc:
        # A deleted account takes its hold and request key with it.
        if not (isinstance(exc, HTTPException) and exc.status_code == 401):
            logger.exception("realtime_release_failed", extra={"user_id": session["user_id"], "session_id": session["id"]})
    logger.info("realtime_ended", extra={
        "user_id": session["user_id"], "session_id": session["id"], "model": session["model"], "code": error.code,
        "audio_seconds": round(seconds, 2), "cost_usd_micros": charged,
    })
    await end_realtime_socket(websocket, error)


@app.websocket("/v1/realtime/transcriptions")
async def realtime_transcription(websocket: WebSocket) -> None:
    # Refused before the handshake completes, which the app sees as HTTP 403
    # and treats like an older server: it uploads the recording instead.
    if realtime.PROTOCOL not in websocket.scope.get("subprotocols", []):
        await websocket.close(1008)
        return
    try:
        user = await off_event_loop(lambda: current_user(websocket.headers.get("authorization")))
    except HTTPException:
        await websocket.close(1008)
        return
    try:
        await websocket.accept(subprotocol=realtime.PROTOCOL)
    except Exception:
        return
    try:
        session = await open_realtime_session(websocket, user)
    except realtime.RealtimeError as exc:
        await end_realtime_socket(websocket, exc)
        return
    settled = False
    try:
        try:
            result, transcript = await finish_realtime_relay(session)
            done = await save_finished_realtime(session, result, transcript)
        except realtime.RealtimeError as exc:
            await end_unfinished_realtime(websocket, session, exc)
            settled = True
            return
        settled = True
        if not transcript:
            await end_realtime_socket(websocket, realtime.RealtimeError("no_speech", 422, str(NoSpeechDetected().detail)))
            return
        await realtime_send(websocket, {"type": "done", **done})
        try:
            await websocket.close(1000)
        except Exception:
            pass
    finally:
        _realtime_sessions.pop(session["id"], None)
        if not settled:
            # Cancelled with the server. The audio already sent is still charged.
            try:
                relay = session["relay"]
                owed = realtime_cost(
                    session["model"], max(relay.forwarded_seconds, relay.text.usage_seconds), minimum=False)
                await settle_unfinished_realtime(session, owed)
            except Exception:
                logger.exception("realtime_release_failed", extra={"user_id": user["id"], "session_id": session["id"]})
