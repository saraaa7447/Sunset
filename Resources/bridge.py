#!/usr/bin/env python3
"""
JSON-lines bridge between Sunset and the Python atproto SDK.

The Swift app starts this process and writes one JSON object per line to
stdin. Each request has the shape:

    {"id": 1, "method": "home_timeline", "params": {"count": 40}}

The bridge writes one response per line to stdout:

    {"id": 1, "result": {"skeets": [...]}}
    {"id": 1, "error": "..."}

Anything written to stderr is forwarded to the app's console. Keeping the
bridge out of process means an SDK error cannot take the UI down with it.
"""

from __future__ import annotations

import asyncio
import base64
import json
import os
import re
import sys
import threading
import time
import traceback
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Awaitable, Callable
from urllib.error import HTTPError, URLError
from urllib.parse import unquote, urlencode, urlparse
from urllib.request import Request, urlopen

try:
    from atproto import AsyncClient, SessionEvent, models
    from atproto_client.exceptions import AtProtocolError
except ImportError as exc:  # pragma: no cover - setup script installs this
    print(
        "Sunset bridge requires the atproto Python package. "
        "Run Sunset/setup-python.sh first.",
        file=sys.stderr,
    )
    raise exc

try:
    from atproto_oauth import AsyncOAuthClient, JsonFileStore
    from atproto_oauth.loopback import LoopbackCallbackServer

    OAUTH_AVAILABLE = True
except ImportError:  # pragma: no cover - older SDK bundles have no OAuth support
    AsyncOAuthClient = None  # type: ignore[assignment]
    JsonFileStore = None  # type: ignore[assignment]
    LoopbackCallbackServer = None  # type: ignore[assignment]
    OAUTH_AVAILABLE = False


APP_NAME = "Sunset"
SESSION_DIR = Path.home() / "Library" / "Application Support" / APP_NAME
SESSION_FILE = SESSION_DIR / "session.json"
LEGACY_SESSION_FILE = SESSION_DIR / "cookies.json"
LOCAL_BOOKMARKS_FILE = SESSION_DIR / "local_bookmarks.json"
# OAuth tokens and DPoP keys are owned by atproto_oauth's session store. Sunset
# only keeps the DID/handle of the account that last used browser sign-in.
OAUTH_SESSION_FILE = SESSION_DIR / "oauth-sessions.json"
OAUTH_ACCOUNT_FILE = SESSION_DIR / "oauth-account.json"
OAUTH_KEYCHAIN_SERVICE = "Sunset OAuth Sessions"
OAUTH_KEYCHAIN_ACCOUNT = "oauth-sessions"
OAUTH_WAIT_SECONDS = 300.0
# "atproto" alone does not grant repo writes or chat on current providers.
# Ask for the legacy transition scopes as well so browser sign-in can post,
# like, follow, and message. Providers that reject them fall back to atproto.
OAUTH_SCOPES = "atproto transition:generic transition:chat.bsky"
OAUTH_BASIC_SCOPE = "atproto"
OAUTH_SCOPE_VERSION = 2

SKYLENS_BASE = "https://skylens.redflag.ps"
PLC_BASE = "https://plc.directory"
DEFAULT_SERVICE_URL = "https://bsky.social"
PUBLIC_HTTP_TIMEOUT = 6.0
PUBLIC_CACHE_TTL = 60.0
PUBLIC_FAILURE_COOLDOWN = 300.0
MAX_PUBLIC_RESPONSE_BYTES = 2_000_000
PUBLIC_USER_AGENT = f"{APP_NAME}/1.0 (macOS; public ATProto lookup)"

MAX_PAGE_SIZE = 100
REPLY_PAGE_SIZE = 10
# app.bsky.feed.getPostThread allows up to 1000 parent levels. Ask for the
# whole chain so long threads don't need repeated opens.
DETAIL_ANCESTOR_LIMIT = 1000
FOLLOWER_SNAPSHOT_PAGE_SIZE = 100
FOLLOWER_SNAPSHOT_MAX_IDS = 2_000
FOLLOWER_SNAPSHOT_MAX_PAGES = 20
FOLLOWER_SNAPSHOT_DEADLINE_MS = 7_000
UNSUPPORTED_DM_MEDIA = "Bluesky direct messages don’t support photo or video attachments."
UNSUPPORTED_LIKES_TAB = "Bluesky only exposes your own liked skeets. You can’t view another account’s likes here."


_VERBOSE = "--verbose" in sys.argv[1:] or os.getenv("SUNSET_BRIDGE_VERBOSE") == "1"

# How long a single method may run before the bridge reports a friendly timeout.
DEFAULT_METHOD_TIMEOUT = 30.0
METHOD_TIMEOUTS: dict[str, float] = {
    "oauth_login": OAUTH_WAIT_SECONDS + 60.0,
    "oauth_restore": 60.0,
    "oauth_clear": 30.0,
    "login_with_token": 45.0,
    "create_skeet": 900.0,
    "dm_conversations": 45.0,
    "dm_history": 45.0,
    "send_dm": 45.0,
    "notifications": 45.0,
    "skeet_detail": 45.0,
    "profile_connections": 60.0,
    "follower_ids": 12.0,
    "set_pinned_post": 30.0,
    "account_details": 60.0,
    "user_lists": 45.0,
    "list_management_lists": 60.0,
    "list_create": 45.0,
    "list_delete": 45.0,
    "list_add_member": 60.0,
    "list_remove_member": 60.0,
    "list_members": 45.0,
}


# Requests that must not overlap: they mutate server or local state where
# order matters (like then unlike, follow then unfollow, mark-read). They
# run one at a time in arrival order. Everything else runs concurrently.
ORDERED_METHODS = frozenset({
    "like", "unlike", "reskeet", "unreskeet", "bookmark", "unbookmark",
    "follow", "unfollow", "block", "unblock_user", "mute_user", "unmute_user",
    "delete_skeet", "set_pinned_post",
    "list_create", "list_delete", "list_add_member", "list_remove_member",
    "send_dm", "delete_dm", "dm_reaction",
    "mark_notifications_read", "mark_dm_read", "mark_all_dm_read",
})
# Requests that replace or tear down the signed-in session.
SESSION_METHODS = frozenset({
    "oauth_login", "oauth_restore", "oauth_clear",
    "login_with_token", "set_cookies", "load_cookies",
})
# Upper bound on requests running at once, so a burst of prefetches doesn't
# trip the service's rate limits.
MAX_CONCURRENT_REQUESTS = 8


BRIDGE_LOG = Path.home() / "Library" / "Logs" / "Sunset" / "bridge.log"
# Past this size the log moves to bridge.log.1 (replacing the previous one),
# so the two files together stay around 4 MB.
BRIDGE_LOG_MAX_BYTES = 2 * 1024 * 1024


def log_event(name: str, detail: str = "") -> None:
    """Write a short diagnostic line to stderr and the bridge log. Never log credentials."""
    suffix = f" {detail}" if detail else ""
    line = f"[SunsetBridge] {name}{suffix}"
    print(line, file=sys.stderr, flush=True)
    try:
        BRIDGE_LOG.parent.mkdir(parents=True, exist_ok=True)
        try:
            if BRIDGE_LOG.stat().st_size > BRIDGE_LOG_MAX_BYTES:
                BRIDGE_LOG.replace(BRIDGE_LOG.with_name(BRIDGE_LOG.name + ".1"))
        except FileNotFoundError:
            pass
        with BRIDGE_LOG.open("a", encoding="utf-8") as handle:
            handle.write(f"[{datetime.now(timezone.utc).isoformat()}] {line}\n")
    except OSError:
        pass


_STDOUT_LOCK = threading.Lock()


def write_message(message: dict[str, Any]) -> None:
    """Write one protocol line to stdout.

    Requests run concurrently, so every protocol write goes through here as a
    single locked write: responses and events never interleave mid-line.
    """
    line = json.dumps(message, ensure_ascii=False, separators=(",", ":")) + "\n"
    with _STDOUT_LOCK:
        sys.stdout.write(line)
        sys.stdout.flush()


def emit_event(name: str, **payload: Any) -> None:
    """Write an unsolicited JSON event to stdout (bridge protocol channel)."""
    write_message({"event": name, **payload})


def now_ms() -> int:
    return int(time.time() * 1000)


def to_dict(value: Any) -> dict[str, Any]:
    """Convert an atproto/Pydantic model into a plain snake_case dictionary."""
    if value is None:
        return {}
    if isinstance(value, dict):
        return dict(value)
    if hasattr(value, "model_dump"):
        try:
            return value.model_dump(mode="python", by_alias=False, exclude_none=True)
        except TypeError:
            return value.model_dump(by_alias=False, exclude_none=True)
    if hasattr(value, "dict"):
        try:
            return value.dict(by_alias=False, exclude_none=True)  # type: ignore[call-arg]
        except TypeError:
            return value.dict()  # type: ignore[call-arg]
    return {}


def field(value: Any, name: str, default: Any = None) -> Any:
    """Read a field from either a dictionary or a model-like object."""
    if value is None:
        return default
    if isinstance(value, dict):
        result = value.get(name, default)
        return default if result is None else result
    try:
        result = getattr(value, name, default)
    except Exception:
        return default
    return default if result is None else result


def thread_view_post(thread: Any) -> dict[str, Any] | None:
    """Unwrap a Bluesky thread node into its PostView dictionary.

    ``getPostThread`` returns ``threadViewPost`` wrappers with a ``post`` field,
    not bare post views. Accept a bare post too so cached/test payloads keep
    working, but skip not-found and blocked nodes.
    """
    data = to_dict(thread)
    py_type = str(data.get("py_type") or data.get("$type") or "")
    if "notFoundPost" in py_type or "blockedPost" in py_type:
        return None
    post = data.get("post")
    if isinstance(post, dict) and post.get("uri"):
        return post
    return data if data.get("uri") else None


def blocked_thread_skeet(thread: Any) -> dict[str, Any] | None:
    """Serialize a blocked thread node so the UI can show a saved copy.

    Bluesky omits the record for blocked posts. The URI is still present, so
    Sunset can match it against the local archive and keep the thread intact.
    """
    data = to_dict(thread)
    py_type = str(data.get("py_type") or data.get("$type") or "")
    if "blockedPost" not in py_type and not data.get("blocked"):
        return None
    uri = str(data.get("uri") or "").strip()
    if not uri:
        return None
    author_data = to_dict(data.get("author"))
    author_did = str(author_data.get("did") or "")
    author = serialize_user({"did": author_did}, None)
    author["id"] = author_did or uri
    author["name"] = "Blocked skeet"
    author["handle"] = "blocked"
    return {
        "id": uri,
        "status_id": uri,
        "cid": None,
        "text": "",
        "link_facets": [],
        "created_at": "",
        "author": author,
        "reply_count": 0,
        "reskeet_count": 0,
        "like_count": 0,
        "quote_count": 0,
        "bookmark_count": 0,
        "is_liked": False,
        "is_reskeeted": False,
        "is_bookmarked": False,
        "media": [],
        "quoted_skeet": None,
        "reply_context": None,
        "reply_to_id": None,
        "lang": None,
        "is_reskeet": False,
        "reskeeted_by": None,
        "is_sensitive": False,
        "is_blocked": True,
        "like_uri": None,
        "reskeet_uri": None,
    }


def as_int(value: Any, default: int = 0) -> int:
    try:
        return int(value or 0)
    except (TypeError, ValueError):
        return default


def as_bool(value: Any) -> bool:
    if isinstance(value, str):
        return value.strip().lower() in {"1", "true", "yes", "y"}
    return bool(value)


def iso_to_ms(value: Any) -> int:
    """Convert an ISO-8601 string (or number) to epoch milliseconds."""
    if value is None or value == "":
        return 0
    if isinstance(value, (int, float)):
        number = float(value)
        return int(number * 1000) if number < 10_000_000_000 else int(number)
    if isinstance(value, datetime):
        return int(value.timestamp() * 1000)
    text = str(value).strip()
    if text.isdigit():
        number = int(text)
        return number * 1000 if number < 10_000_000_000 else number
    try:
        parsed = datetime.fromisoformat(text.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=timezone.utc)
        return int(parsed.timestamp() * 1000)
    except ValueError:
        return 0


def iso_string(value: Any) -> str:
    if isinstance(value, datetime):
        return value.isoformat().replace("+00:00", "Z")
    if isinstance(value, str):
        return value
    milliseconds = iso_to_ms(value)
    if not milliseconds:
        return ""
    return datetime.fromtimestamp(milliseconds / 1000, tz=timezone.utc).isoformat().replace("+00:00", "Z")


def clamp_count(value: Any, default: int = 40) -> int:
    return max(1, min(MAX_PAGE_SIZE, as_int(value, default)))


def request_cursor(params: dict[str, Any]) -> str | None:
    cursor = params.get("cursor") or params.get("next_cursor") or params.get("max_id")
    if cursor in (None, "", 0):
        return None
    return str(cursor)


def result_cursor(response: Any) -> str | None:
    cursor = field(response, "cursor", None)
    return str(cursor) if cursor else None


def safe_error_text(error: BaseException) -> str:
    text = str(error).strip()
    if not text:
        text = type(error).__name__
    text = text.replace("\n", " ").strip()
    return text[:300]


def is_method_not_found(error: BaseException) -> bool:
    text = safe_error_text(error).lower()
    name = type(error).__name__.lower()
    return (
        "unknownmethod" in text
        or "method not found" in text
        or "method_not_found" in name
        or ("not found" in text and "bookmark" in text)
    )


def is_oauth_scope_error(error: BaseException) -> bool:
    """Whether a provider rejected an OAuth scope request during authorize()."""
    text = safe_error_text(error).lower()
    return "invalid_scope" in text or (
        "scope" in text
        and any(word in text for word in ("unsupported", "not supported", "unknown", "not registered"))
    )


def friendly_error(error: BaseException) -> str:
    """Turn SDK exceptions into short, actionable AppKit-friendly messages."""
    name = type(error).__name__
    text = safe_error_text(error)
    lowered = text.lower()

    if is_method_not_found(error):
        return "This Bluesky service doesn’t support that feature."
    if "authfactor" in lowered or "two-factor" in lowered or "2fa" in lowered:
        return "This account requires two-factor authentication. Sign in with an app password instead."
    if "oauth" in lowered and ("not supported" in lowered or "unsupported" in lowered):
        return "This provider doesn’t support browser sign-in. Use an app password instead."
    if "authorization was not completed" in lowered or "authorization request expired" in lowered:
        return "Browser sign-in wasn’t completed in time. Try again."
    if "app password" in lowered and ("direct message" in lowered or "dm" in lowered or "permission" in lowered):
        return "This app password needs Direct Message access enabled in Bluesky settings."
    if "app password" in lowered and ("invalid" in lowered or "expired" in lowered or "revoked" in lowered):
        return "That app password is invalid or expired. Create a new one in Bluesky settings."
    if "rate limit" in lowered or "ratelimit" in name.lower():
        return "Bluesky is rate limiting requests. Wait a moment and try again."
    if "timed out" in lowered or "timeout" in lowered or "invokeTimeout" in name:
        return "Bluesky didn’t respond in time. Try again."
    if (
        "insufficient_scope" in lowered
        or "insufficient scope" in lowered
        or "missing required scope" in lowered
        or name == "ScopeMissingError"
    ):
        return "Your browser sign-in doesn’t allow this action. Sign in again to grant access."
    if "expired" in lowered or "unauthorized" in lowered or name in {"UnauthorizedError", "LoginRequiredError"}:
        return "Your session has expired. Sign in again."
    if "network" in lowered or name == "NetworkError":
        return "Couldn’t reach Bluesky. Check your internet connection and try again."
    if "direct message" in lowered and "attach" in lowered:
        return UNSUPPORTED_DM_MEDIA
    if "text is too long" in lowered or "max_length" in lowered:
        return "This skeet is longer than Bluesky allows."
    if "not found" in lowered:
        return "That Bluesky item could not be found."
    if name == "AtProtocolError":
        return f"Bluesky request failed: {text}"
    return text


def is_not_found_error(error: BaseException) -> bool:
    """Whether a bridge error means a stale/missing Bluesky object."""
    return error_code(error) == "not_found"


def convo_id_from(response: Any) -> str:
    """Read a conversation ID from either a dict or an atproto model view."""
    convo = field(response, "convo", None)
    return str(field(convo, "id", "") or "")


class SessionInvalidError(RuntimeError):
    """The stored session can't be used and the user has to sign in again."""


# XRPC error names that mean the credentials themselves are no longer valid.
AUTH_INVALID_XRPC_ERRORS = {"expiredtoken", "invalidtoken", "authenticationrequired", "authmissing"}
# OAuth SDK errors raised when there is no usable session. The SDK deletes the
# stored session itself before raising these.
AUTH_INVALID_OAUTH_ERRORS = {"tokenrefresherror", "tokenrevokederror", "tokeninvaliderror", "authmethodunsatisfiableerror"}


def is_auth_invalid(error: BaseException) -> bool:
    """Whether the session was rejected, as opposed to a transient failure.

    Network errors, timeouts and rate limits must not count: the Swift side
    deletes the saved session when this is true.
    """
    if isinstance(error, SessionInvalidError):
        return True
    name = type(error).__name__.lower()
    if name in AUTH_INVALID_OAUTH_ERRORS:
        return True
    response = getattr(error, "response", None)
    if response is None:
        return False
    if name == "unauthorizederror" and getattr(response, "status_code", None) == 401:
        return True
    xrpc_error = str(field(getattr(response, "content", None), "error", "") or "").lower()
    return xrpc_error in AUTH_INVALID_XRPC_ERRORS


def error_code(error: BaseException) -> str | None:
    """Classify errors that need a distinct reaction from the Swift side.

    `auth_invalid` means the saved session is dead. Otherwise only
    deletion-like outcomes get a code. Rate limits, timeouts, network
    failures, and unsupported features stay ordinary errors, even when their
    text mentions "available" or "not found".
    """
    if is_auth_invalid(error):
        return "auth_invalid"

    name = type(error).__name__.lower()
    text = safe_error_text(error).lower()
    sdk_error = str(field(error, "error", "") or "").lower()

    if is_method_not_found(error):
        return None
    if (
        "rate limit" in text
        or "ratelimit" in name
        or "timed out" in text
        or "timeout" in text
        or "invoketimeout" in name
        or "network" in text
        or "networkerror" in name
        or "unauthorized" in text
        or "expired" in text
        or "authfactor" in text
        or "two-factor" in text
        or "2fa" in text
        or "authentication" in text
        or name in {"unauthorizederror", "loginrequirederror", "authenticationerror"}
        or "unsupported" in text
        or "doesn’t support" in text
        or "does not support" in text
        or "don’t support" in text
    ):
        return None

    if "skeet" in text and "no longer available" in text:
        return "skeet_unavailable"
    if (
        "not found" in text
        or "could not be found" in text
        or "notfound" in name
        or "notfound" in sdk_error
        or "no such record" in text
    ):
        return "not_found"
    return None


def ensure_session_dir() -> Path:
    SESSION_DIR.mkdir(parents=True, exist_ok=True)
    try:
        os.chmod(SESSION_DIR, 0o700)
    except OSError:
        pass
    return SESSION_DIR


def write_private_json(path: Path, payload: Any) -> None:
    ensure_session_dir()
    data = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.write(descriptor, data)
    finally:
        os.close(descriptor)
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass


# --- macOS Keychain (OAuth session storage) ---------------------------------
# OAuth session data includes refresh/access tokens and a DPoP private key.
# Store it in the Keychain instead of a plain JSON file.

import ctypes


def _load_keychain_frameworks():

    sec = ctypes.CDLL("/System/Library/Frameworks/Security.framework/Versions/Current/Security")
    cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/Versions/Current/CoreFoundation")

    cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
    cf.CFStringCreateWithCString.restype = ctypes.c_void_p
    cf.CFDataCreate.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_long]
    cf.CFDataCreate.restype = ctypes.c_void_p
    cf.CFDataGetLength.argtypes = [ctypes.c_void_p]
    cf.CFDataGetLength.restype = ctypes.c_long
    cf.CFDataGetBytePtr.argtypes = [ctypes.c_void_p]
    cf.CFDataGetBytePtr.restype = ctypes.c_void_p
    cf.CFDictionaryCreate.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_void_p),
        ctypes.POINTER(ctypes.c_void_p),
        ctypes.c_long,
        ctypes.c_void_p,
        ctypes.c_void_p,
    ]
    cf.CFDictionaryCreate.restype = ctypes.c_void_p
    cf.CFRelease.argtypes = [ctypes.c_void_p]
    cf.CFRelease.restype = None

    sec.SecItemCopyMatching.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
    sec.SecItemCopyMatching.restype = ctypes.c_int32
    sec.SecItemAdd.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    sec.SecItemAdd.restype = ctypes.c_int32
    sec.SecItemUpdate.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    sec.SecItemUpdate.restype = ctypes.c_int32
    sec.SecItemDelete.argtypes = [ctypes.c_void_p]
    sec.SecItemDelete.restype = ctypes.c_int32
    return sec, cf


try:
    _SEC, _CF = _load_keychain_frameworks()
except Exception:  # pragma: no cover - non-mac or missing frameworks
    _SEC = _CF = None

_KCF_STRING_ENCODING_UTF8 = 0x08000100
_ERR_SEC_SUCCESS = 0
_ERR_SEC_ITEM_NOT_FOUND = -25300
_ERR_SEC_DUPLICATE_ITEM = -25299


def _cfstr(value: str):
    return _CF.CFStringCreateWithCString(None, value.encode("utf-8"), _KCF_STRING_ENCODING_UTF8)


def _cfdata(value: bytes):
    return _CF.CFDataCreate(None, value, len(value))


def _sec_symbol(name: str):
    return ctypes.c_void_p.in_dll(_SEC, name)


def _cf_symbol(name: str):
    return ctypes.c_void_p.in_dll(_CF, name)


def _cfdict(pairs: list[tuple[Any, Any]]):
    import ctypes

    keys = (ctypes.c_void_p * len(pairs))(*[k for k, _ in pairs])
    values = (ctypes.c_void_p * len(pairs))(*[v for _, v in pairs])
    # NULL callbacks are acceptable here: we keep all CF objects alive for the
    # duration of the Security call, and the framework copies values it stores.
    return _CF.CFDictionaryCreate(None, keys, values, len(pairs), None, None)


def _keychain_get(service: str, account: str) -> str | None:
    if _SEC is None or _CF is None:
        return None
    import ctypes

    service_cf = _cfstr(service)
    account_cf = _cfstr(account)
    query = _cfdict(
        [
            (_sec_symbol("kSecClass"), _sec_symbol("kSecClassGenericPassword")),
            (_sec_symbol("kSecAttrService"), service_cf),
            (_sec_symbol("kSecAttrAccount"), account_cf),
            (_sec_symbol("kSecReturnData"), _cf_symbol("kCFBooleanTrue")),
            (_sec_symbol("kSecMatchLimit"), _sec_symbol("kSecMatchLimitOne")),
        ]
    )
    result = ctypes.c_void_p()
    status = _SEC.SecItemCopyMatching(query, ctypes.byref(result))
    _CF.CFRelease(query)
    _CF.CFRelease(service_cf)
    _CF.CFRelease(account_cf)
    if status == _ERR_SEC_ITEM_NOT_FOUND:
        return None
    if status != _ERR_SEC_SUCCESS or not result.value:
        return None
    try:
        length = _CF.CFDataGetLength(result)
        ptr = _CF.CFDataGetBytePtr(result)
        return ctypes.string_at(ptr, length).decode("utf-8")
    finally:
        _CF.CFRelease(result)


def _keychain_set(service: str, account: str, value: str) -> None:
    if _SEC is None or _CF is None:
        raise RuntimeError("macOS Keychain is unavailable for OAuth session storage.")
    service_cf = _cfstr(service)
    account_cf = _cfstr(account)
    data_cf = _cfdata(value.encode("utf-8"))
    query = _cfdict(
        [
            (_sec_symbol("kSecClass"), _sec_symbol("kSecClassGenericPassword")),
            (_sec_symbol("kSecAttrService"), service_cf),
            (_sec_symbol("kSecAttrAccount"), account_cf),
        ]
    )
    attributes = _cfdict(
        [
            (_sec_symbol("kSecValueData"), data_cf),
            (
                _sec_symbol("kSecAttrAccessible"),
                _sec_symbol("kSecAttrAccessibleWhenUnlockedThisDeviceOnly"),
            ),
        ]
    )
    status = _SEC.SecItemAdd(
        _cfdict(
            [
                (_sec_symbol("kSecClass"), _sec_symbol("kSecClassGenericPassword")),
                (_sec_symbol("kSecAttrService"), service_cf),
                (_sec_symbol("kSecAttrAccount"), account_cf),
                (_sec_symbol("kSecValueData"), data_cf),
                (
                    _sec_symbol("kSecAttrAccessible"),
                    _sec_symbol("kSecAttrAccessibleWhenUnlockedThisDeviceOnly"),
                ),
            ]
        ),
        None,
    )
    if status == _ERR_SEC_DUPLICATE_ITEM:
        status = _SEC.SecItemUpdate(query, attributes)
    _CF.CFRelease(query)
    _CF.CFRelease(attributes)
    _CF.CFRelease(service_cf)
    _CF.CFRelease(account_cf)
    _CF.CFRelease(data_cf)
    if status != _ERR_SEC_SUCCESS:
        raise RuntimeError(f"Could not save OAuth session to Keychain (status {status}).")


def _keychain_delete(service: str, account: str) -> None:
    if _SEC is None or _CF is None:
        return
    service_cf = _cfstr(service)
    account_cf = _cfstr(account)
    query = _cfdict(
        [
            (_sec_symbol("kSecClass"), _sec_symbol("kSecClassGenericPassword")),
            (_sec_symbol("kSecAttrService"), service_cf),
            (_sec_symbol("kSecAttrAccount"), account_cf),
        ]
    )
    _SEC.SecItemDelete(query)
    _CF.CFRelease(query)
    _CF.CFRelease(service_cf)
    _CF.CFRelease(account_cf)


class KeychainJSONStore:
    """Keychain-backed JSON object store with the JsonFileStore interface.

    OAuth session data contains refresh/access tokens and DPoP key material, so
    it belongs in the macOS Keychain rather than a plain JSON file. The whole
    mapping is stored as one JSON object under a single Generic Password item.
    """

    def __init__(self, service: str, account: str, legacy_file: Path | None = None) -> None:
        self._service = service
        self._account = account
        self._legacy_file = legacy_file
        self._lock = __import__("threading").Lock()
        self._migrate_legacy_file()

    def _migrate_legacy_file(self) -> None:
        if self._legacy_file is None or not self._legacy_file.exists():
            return
        try:
            with self._legacy_file.open("r", encoding="utf-8") as handle:
                content = json.load(handle)
        except (OSError, ValueError):
            return
        if not isinstance(content, dict) or not content:
            try:
                self._legacy_file.unlink()
            except OSError:
                pass
            return
        with self._lock:
            existing = self._read_unlocked()
            if not existing:
                self._write_unlocked(content)
        try:
            self._legacy_file.unlink()
        except OSError:
            pass

    def _read_unlocked(self) -> dict[str, Any]:
        raw = _keychain_get(self._service, self._account)
        if not raw:
            return {}
        try:
            content = json.loads(raw)
        except (ValueError, TypeError):
            return {}
        return content if isinstance(content, dict) else {}

    def _write_unlocked(self, content: dict[str, Any]) -> None:
        _keychain_set(
            self._service,
            self._account,
            json.dumps(content, ensure_ascii=False, separators=(",", ":")),
        )

    def get(self, key: str) -> dict[str, Any] | None:
        with self._lock:
            value = self._read_unlocked().get(key)
        return value if isinstance(value, dict) else None

    def set(self, key: str, value: Any) -> None:
        data = value.to_dict() if hasattr(value, "to_dict") else value
        with self._lock:
            content = self._read_unlocked()
            content[key] = data
            self._write_unlocked(content)

    def delete(self, key: str) -> None:
        with self._lock:
            content = self._read_unlocked()
            if key in content:
                del content[key]
                self._write_unlocked(content)

    def all(self) -> dict[str, Any]:
        with self._lock:
            return dict(self._read_unlocked())


def read_json_file(path: Path) -> Any | None:
    try:
        with path.open("r", encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return None


def save_session_string(session_string: str) -> None:
    if session_string:
        write_private_json(SESSION_FILE, {"session": session_string})


def session_string_from(value: Any) -> str | None:
    if isinstance(value, str):
        return value.strip() or None
    if isinstance(value, dict):
        for key in ("session", "session_string"):
            candidate = value.get(key)
            if isinstance(candidate, str) and candidate.strip():
                return candidate.strip()
    return None


def oauth_account_info() -> dict[str, Any] | None:
    """Return the DID/handle of the account last signed in via OAuth."""
    payload = read_json_file(OAUTH_ACCOUNT_FILE)
    if not isinstance(payload, dict):
        return None
    did = str(payload.get("did") or "").strip()
    if not did.startswith("did:"):
        return None
    try:
        scope_version = int(payload.get("scope_version") or 1)
    except (TypeError, ValueError):
        scope_version = 1
    return {
        "did": did,
        "handle": str(payload.get("handle") or "").strip().lstrip("@"),
        "service": str(payload.get("service") or "").strip(),
        "scope_version": scope_version,
    }


def save_oauth_account(
    did: str,
    handle: str = "",
    service: str = "",
    scope_version: int = OAUTH_SCOPE_VERSION,
) -> None:
    write_private_json(
        OAUTH_ACCOUNT_FILE,
        {
            "did": did,
            "handle": handle.lstrip("@"),
            "service": service,
            "scope_version": scope_version,
        },
    )


def clear_oauth_account() -> None:
    try:
        OAUTH_ACCOUNT_FILE.unlink()
    except OSError:
        pass


def normalize_service_url(value: Any) -> str | None:
    """Reduce a PDS/service input to its origin (no path or /xrpc suffix)."""
    text = str(value or "").strip()
    if not text:
        return None
    if "://" not in text:
        text = "https://" + text
    parsed = urlparse(text)
    if parsed.scheme not in {"http", "https"} or not parsed.netloc:
        raise RuntimeError("Service must be a URL, for example https://example.com")
    return f"{parsed.scheme}://{parsed.netloc}"


def service_from_session_string(session_string: str) -> str | None:
    """Read the PDS origin saved inside an atproto session string."""
    fields = session_string.split(":::")
    if len(fields) < 5:
        return None
    try:
        return normalize_service_url(fields[4])
    except RuntimeError:
        return None


def did_document_url(did: str) -> str | None:
    """Public DID document URL for a PLC or web DID."""
    if did.startswith("did:plc:"):
        return f"{PLC_BASE}/{did}"
    if did.startswith("did:web:"):
        parts = [unquote(part) for part in did[len("did:web:"):].split(":")]
        host = parts[0] if parts else ""
        if not host:
            return None
        path = "/".join(parts[1:])
        return f"https://{host}/{path}/did.json" if path else f"https://{host}/.well-known/did.json"
    return None


async def discover_service_for_handle(handle: str) -> str | None:
    """Resolve a handle's DID document and return its advertised PDS origin."""
    text = str(handle or "").strip().lstrip("@")
    if not text:
        return None
    try:
        if text.startswith("did:"):
            did: Any = text
        else:
            resolver = AsyncClient()
            response = await resolver.resolve_handle(text)
            did = field(response, "did", None)
        if not did:
            return None
        doc_url = did_document_url(str(did))
        if not doc_url:
            return None
        label = urlparse(doc_url).netloc or "identity directory"
        result = await fetch_public_json(doc_url, f"did-doc-{did}", label)
        endpoint = current_pds_from_doc(result.get("data")) if result.get("available") else ""
        return normalize_service_url(endpoint)
    except Exception as exc:
        log_event("discover service", safe_error_text(exc))
        return None


def load_local_bookmarks() -> list[str]:
    payload = read_json_file(LOCAL_BOOKMARKS_FILE)
    if isinstance(payload, dict):
        items = payload.get("uris") or payload.get("bookmarks") or []
    elif isinstance(payload, list):
        items = payload
    else:
        items = []
    return [str(item) for item in items if isinstance(item, str) and item]


def save_local_bookmarks(uris: list[str]) -> None:
    unique: list[str] = []
    for uri in uris:
        if uri not in unique:
            unique.append(uri)
    write_private_json(LOCAL_BOOKMARKS_FILE, {"uris": unique})


def parse_ref(value: Any) -> dict[str, Any]:
    """Parse an AT URI, `uri|cid`, bsky.app URL, or handle plus rkey."""
    if value is None:
        return {}
    text = str(value).strip()
    if not text:
        return {}

    if "|" in text:
        uri, cid = text.split("|", 1)
        result: dict[str, Any] = {"uri": uri.strip(), "cid": cid.strip() or None}
        result.update(parse_uri(result["uri"]))
        return result

    if text.startswith("at://"):
        result = {"uri": text}
        result.update(parse_uri(text))
        return result

    parsed = urlparse(text if "://" in text else f"https://{text}")
    parts = [unquote(part) for part in parsed.path.split("/") if part]
    host = (parsed.netloc or "").lower()
    if "bsky.app" in host and len(parts) >= 4 and parts[0] == "profile" and parts[2] == "post":
        return {"handle": parts[1].lstrip("@"), "rkey": parts[3]}

    if "/" in text and not text.startswith("@"):
        handle, rkey = text.rsplit("/", 1)
        if "." in handle:
            return {"handle": handle.lstrip("@"), "rkey": rkey}

    if text.startswith("@") and "." in text:
        return {"handle": text.lstrip("@")}
    if "." in text and " " not in text:
        return {"handle": text.lstrip("@")}
    return {}


def parse_uri(uri: str) -> dict[str, str]:
    """Return {did, collection, rkey} for an AT URI."""
    match = re.match(r"^at://([^/]+)/([^/]+)/([^/?#]+)", uri or "")
    if not match:
        return {}
    return {"did": match.group(1), "collection": match.group(2), "rkey": match.group(3)}


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def list_repo_rkey(list_uri: Any) -> tuple[str, str]:
    parsed = parse_uri(str(list_uri or "").strip())
    repo = parsed.get("did") or ""
    rkey = parsed.get("rkey") or ""
    if not repo or not rkey:
        raise RuntimeError("A valid list AT URI is required.")
    return repo, rkey


def purpose_for_record(value: Any) -> str:
    short = str(value or "curatelist").strip().lower().lstrip("#")
    if short.endswith("modlist"):
        return "app.bsky.graph.defs#modlist"
    if short.endswith("curatelist"):
        return "app.bsky.graph.defs#curatelist"
    raise RuntimeError("purpose must be modlist or curatelist.")


def query_purposes() -> list[str]:
    return ["modlist", "curatelist"]


def status_id(uri: str, cid: str | None) -> str:
    return f"{uri}|{cid}" if cid else uri


def skeet_rkey(value: Any) -> str | None:
    parsed = parse_ref(value)
    return parsed.get("rkey")


async def resolve_actor(client: AsyncClient, actor: Any) -> str:
    """Resolve a handle, DID, or profile URL into a DID."""
    if actor is None:
        raise RuntimeError("A Bluesky handle or DID is required.")
    text = str(actor).strip()
    if text.startswith("did:"):
        return text
    if "://" in text or text.startswith("bsky.app/"):
        parsed = parse_ref(text)
        handle = parsed.get("handle")
        if handle:
            text = handle
    text = text.lstrip("@")
    if not text:
        raise RuntimeError("A Bluesky handle or DID is required.")
    response = await client.resolve_handle(text)
    did = field(response, "did", None)
    if not did:
        raise RuntimeError(f"Couldn’t resolve the Bluesky handle {text}.")
    return str(did)


async def followed_by(client: AsyncClient, actor: str, viewer: str | None) -> bool:
    """Return whether ``actor`` follows ``viewer``."""
    if not actor or not viewer or actor == viewer:
        return False
    try:
        response = await client.app.bsky.graph.get_relationships(
            {"actor": actor, "others": [viewer]}
        )
        for item in field(response, "relationships", []) or []:
            if as_bool(to_dict(item).get("following")):
                return True
    except Exception as exc:
        log_event("followed_by", safe_error_text(exc))
    return False


async def viewer_following_dids(
    client: AsyncClient,
    viewer: str | None,
    max_pages: int = 10,
    limit: int = 100,
) -> set[str]:
    """Bounded fallback set when bulk getRelationships is unavailable."""
    if not viewer:
        return set()
    dids: set[str] = set()
    cursor: str | None = None
    for _ in range(max_pages):
        try:
            response = await client.app.bsky.graph.get_follows(
                {"actor": viewer, "limit": limit, "cursor": cursor}
            )
        except Exception as exc:
            log_event("viewer_following_dids", safe_error_text(exc))
            break
        for profile in field(response, "follows", []) or []:
            did = str(to_dict(profile).get("did") or "")
            if did:
                dids.add(did)
        cursor = result_cursor(response)
        if not cursor:
            break
    return dids


async def hydrate_connection_relationships(
    client: AsyncClient,
    viewer: str | None,
    profiles: list[Any],
) -> list[dict[str, Any]]:
    """Return profile dicts with authoritative viewer follow flags.

    `getFollowers` / `getFollows` profile views do not always carry both
    `viewer.following` and `viewer.followed_by`. Batch `getRelationships` gives
    the exact state for every row, which keeps follow buttons and follows-you
    badges in sync with the list the user is looking at.
    """
    items = [to_dict(profile) for profile in profiles]
    if not viewer or not items:
        return items

    dids: list[str] = []
    for item in items:
        did = str(item.get("did") or item.get("id") or "")
        if did and did not in dids:
            dids.append(did)
    if not dids:
        return items

    relationships: dict[str, dict[str, Any]] = {}
    for start in range(0, len(dids), 30):
        chunk = dids[start : start + 30]
        try:
            response = await client.app.bsky.graph.get_relationships(
                {"actor": viewer, "others": chunk}
            )
        except Exception as exc:
            log_event("hydrate_connection_relationships", safe_error_text(exc))
            following_dids = await viewer_following_dids(client, viewer)
            if following_dids:
                for item in items:
                    did = str(item.get("did") or item.get("id") or "")
                    viewer_state = to_dict(item.get("viewer"))
                    viewer_state["following"] = did in following_dids
                    item["viewer"] = viewer_state
            return items
        for relationship in field(response, "relationships", []) or []:
            data = to_dict(relationship)
            did = str(data.get("did") or "")
            if did:
                relationships[did] = data

    for item in items:
        did = str(item.get("did") or item.get("id") or "")
        relationship = relationships.get(did)
        if relationship is None:
            continue
        viewer_state = to_dict(item.get("viewer"))
        viewer_state["following"] = relationship.get("following") or None
        viewer_state["followed_by"] = relationship.get("followed_by") or None
        item["viewer"] = viewer_state
    return items


async def resolve_skeet(
    client: AsyncClient,
    value: Any,
    fallback_did: str | None = None,
) -> tuple[str, str | None, Any]:
    """Resolve a skeet reference to (AT URI, CID, Bluesky view)."""
    parsed = parse_ref(value)
    if parsed.get("legacy"):
        raise RuntimeError("This skeet was created before Sunset and has no Bluesky link.")

    uri = parsed.get("uri")
    if not uri:
        handle = parsed.get("handle") or (fallback_did if fallback_did and fallback_did.startswith("did:") else None)
        rkey = parsed.get("rkey")
        if not handle or not rkey:
            raise RuntimeError("A Bluesky skeet link or AT URI is required.")
        did = await resolve_actor(client, handle)
        uri = f"at://{did}/app.bsky.feed.post/{rkey}"

    cid = parsed.get("cid")
    response = await client.get_posts([uri])
    skeets = list(field(response, "posts", []) or [])
    skeet = skeets[0] if skeets else None
    if skeet is None:
        raise RuntimeError("That Bluesky skeet is no longer available.")
    if not cid:
        cid = field(skeet, "cid", None)
    return uri, str(cid) if cid else None, skeet


def aspect_ratio_dict(value: Any) -> dict[str, int]:
    data = to_dict(value)
    return {
        "width": as_int(data.get("width")),
        "height": as_int(data.get("height")),
    }


def serialize_profile_link(link: Any) -> dict[str, Any]:
    """Serialize an app.bsky.actor.defs#profileLinkView for the Swift UI."""
    data = to_dict(link)
    return {
        "uri": str(data.get("uri") or ""),
        "cid": str(data.get("cid") or ""),
        "url": str(data.get("url") or "").strip(),
        "title": str(data.get("title") or "").strip(),
        "icon": str(data.get("icon") or "").strip(),
    }


def serialize_user(
    account: Any,
    viewer_did: str | None = None,
    followed_by: bool = False,
    website: str | None = None,
) -> dict[str, Any]:
    data = to_dict(account)
    did = data.get("did") or data.get("id")
    handle = str(data.get("handle") or "")
    display_name = str(data.get("display_name") or data.get("name") or "")
    viewer = to_dict(data.get("viewer"))
    verification = to_dict(data.get("verification"))
    is_verified = (
        verification.get("verified_status") == "valid"
        or as_bool(data.get("verified"))
        or as_bool(data.get("is_verified"))
    )
    # Bluesky viewer state stores `following`/`blocking`/`blocked_by` as AT
    # URI strings, not booleans. `as_bool` alone would read them as False.
    following_value = viewer.get("following")
    is_following = (
        (isinstance(following_value, str) and following_value.startswith("at://"))
        or as_bool(following_value)
        or as_bool(data.get("is_following"))
    )
    followed_by_value = viewer.get("followed_by")
    is_followed_by = (
        bool(followed_by)
        or (isinstance(followed_by_value, str) and followed_by_value.startswith("at://"))
        or as_bool(followed_by_value)
        or as_bool(data.get("is_followed_by"))
    )
    following_uri = following_value if isinstance(following_value, str) and following_value else None
    blocking_uri = viewer.get("blocking") if isinstance(viewer.get("blocking"), str) else None
    blocked_by_uri = viewer.get("blocked_by") if isinstance(viewer.get("blocked_by"), str) else None
    website_url = str(website or data.get("website") or "").strip()
    if not website_url.startswith(("http://", "https://")):
        website_url = ""

    raw_links = data.get("links")
    profile_links = (
        [serialize_profile_link(link) for link in raw_links]
        if isinstance(raw_links, list)
        else []
    )

    return {
        "id": str(did or handle),
        "name": display_name or handle,
        "handle": handle.lstrip("@"),
        "profile_image_url": data.get("avatar") or data.get("profile_image_url") or "",
        "banner_url": data.get("banner") or data.get("profile_banner_url") or "",
        "is_verified": is_verified,
        "bio": str(data.get("description") or data.get("bio") or ""),
        "pronouns": str(data.get("pronouns") or "").strip(),
        "website": website_url,
        "profile_links": profile_links,
        "following": as_int(data.get("follows_count", data.get("following_count"))),
        "followers": as_int(data.get("followers_count")),
        "is_following": is_following,
        "is_followed_by": is_followed_by,
        # Extra keys are ignored by the Swift mapper but useful internally.
        "did": str(did or ""),
        "follow_uri": following_uri,
        "block_uri": blocking_uri,
        "blocked_by_uri": blocked_by_uri,
        "viewer_did": viewer_did,
    }


def serialize_label(label: Any) -> dict[str, Any]:
    data = to_dict(label)
    return {
        "value": str(data.get("val") or data.get("value") or ""),
        "source": str(data.get("src") or data.get("source") or ""),
        "uri": str(data.get("uri") or ""),
        "created_at": iso_string(data.get("created_at") or data.get("createdAt")),
    }


def serialize_list_summary(item: Any, is_member: bool | None = None) -> dict[str, Any]:
    data = to_dict(item)
    owner = to_dict(data.get("creator"))
    viewer_state = to_dict(field(item, "viewer", None))
    if is_member is None:
        is_member = as_bool(viewer_state.get("is_member")) or bool(to_dict(field(item, "list_item", None)))
    return {
        "id": str(data.get("uri") or ""),
        "name": str(data.get("name") or ""),
        "purpose": str(data.get("purpose") or ""),
        "description": str(data.get("description") or ""),
        "owner_handle": str(owner.get("handle") or ""),
        "is_member": bool(is_member),
    }


def serialize_media_item(item: dict[str, Any], author_did: str = "") -> dict[str, Any]:
    aspect = item.get("aspect_ratio") or {}
    width = as_int(to_dict(aspect).get("width")) or None
    height = as_int(to_dict(aspect).get("height")) or None
    return {
        "id": item.get("cid") or item.get("id"),
        "kind": item.get("kind") or "photo",
        "thumbnail_url": item.get("thumbnail_url") or item.get("thumb") or item.get("thumbnail"),
        "playback_url": item.get("playback_url") or item.get("playlist"),
        "alt_text": item.get("alt_text") or item.get("alt") or None,
        "is_sensitive": as_bool(item.get("is_sensitive")),
        "width": width,
        "height": height,
        "duration_ms": as_int(item.get("duration_ms")) or None,
    }


def blob_cid(blob: Any) -> str:
    """CID string of an uploaded blob (a BlobRef model or its JSON form)."""
    ref = field(blob, "ref", None)
    link = field(ref, "link", None) or to_dict(ref).get("$link") or to_dict(ref).get("link")
    return str(link or "")


def created_media(uploaded: list[dict[str, Any]], author_did: str) -> list[dict[str, Any]]:
    """Media for a just-posted skeet, from its uploaded blobs, using the same
    CDN URLs the AppView returns."""
    if not author_did:
        return []
    media: list[dict[str, Any]] = []
    videos = [item for item in uploaded if item.get("kind") == "video"]
    images = [item for item in uploaded if item.get("kind") == "image"]
    for item in (videos[:1] if videos else images[:4]):
        cid = blob_cid(item.get("blob"))
        if not cid:
            continue
        aspect = to_dict(item.get("aspect_ratio"))
        if item.get("kind") == "video":
            base = f"https://video.bsky.app/watch/{author_did}/{cid}"
            entry = {
                "kind": "gif" if item.get("presentation") == "gif" else "video",
                "cid": cid,
                "thumbnail_url": f"{base}/thumbnail.jpg",
                "playback_url": f"{base}/playlist.m3u8",
            }
        else:
            entry = {
                "kind": "photo",
                "cid": cid,
                "thumbnail_url": f"https://cdn.bsky.app/img/feed_thumbnail/plain/{author_did}/{cid}",
            }
        entry["alt"] = item.get("alt") or None
        entry["aspect_ratio"] = aspect or None
        media.append(serialize_media_item(entry, author_did))
    return media


def media_from_embed(embed: Any, author_did: str = "") -> list[dict[str, Any]]:
    data = to_dict(embed)
    if not data:
        return []

    py_type = str(data.get("py_type") or data.get("$type") or "")
    media: list[dict[str, Any]] = []

    if "recordWithMedia" in py_type:
        media.extend(media_from_embed(data.get("media"), author_did))

    if "images#view" in py_type or "images" in py_type:
        for image in data.get("images", []) or []:
            image_data = to_dict(image)
            media.append(
                serialize_media_item(
                    {
                        "kind": "photo",
                        "fullsize": image_data.get("fullsize"),
                        "thumbnail_url": image_data.get("thumb") or image_data.get("fullsize"),
                        "alt": image_data.get("alt"),
                        "aspect_ratio": image_data.get("aspect_ratio"),
                    },
                    author_did,
                )
            )
    elif "gallery" in py_type:
        for image in data.get("items", []) or []:
            image_data = to_dict(image)
            media.append(
                serialize_media_item(
                    {
                        "kind": "photo",
                        "thumbnail_url": image_data.get("thumbnail") or image_data.get("fullsize"),
                        "alt": image_data.get("alt"),
                        "aspect_ratio": image_data.get("aspect_ratio"),
                    },
                    author_did,
                )
            )
    elif "video" in py_type:
        video_data = data
        cid = video_data.get("cid")
        presentation = video_data.get("presentation")
        thumbnail = video_data.get("thumbnail")
        if not thumbnail and cid and author_did:
            thumbnail = f"https://video.bsky.app/watch/{author_did}/{cid}/thumbnail.jpg"
        media.append(
            serialize_media_item(
                {
                    "kind": "gif" if presentation == "gif" else "video",
                    "cid": cid,
                    "thumbnail_url": thumbnail,
                    "playback_url": video_data.get("playlist"),
                    "alt": video_data.get("alt"),
                    "aspect_ratio": video_data.get("aspect_ratio"),
                },
                author_did,
            )
        )
    # External link cards are not media; serialize_link_card handles them.

    return media


def serialize_link_card(embed: Any) -> dict[str, Any] | None:
    """The link preview card of an `app.bsky.embed.external` embed.

    It may sit directly on the skeet or as the media half of a
    recordWithMedia (a quote plus a link card).
    """
    data = to_dict(embed)
    if not data:
        return None
    py_type = str(data.get("py_type") or data.get("$type") or "")
    if "recordWithMedia" in py_type:
        return serialize_link_card(data.get("media"))
    if "external" not in py_type:
        return None

    external = to_dict(data.get("external") or data)
    uri = str(external.get("uri") or "").strip()
    if not uri:
        return None
    thumb = external.get("thumb")
    if isinstance(thumb, dict):
        # Only hydrated views carry a URL; a raw record blob has none.
        thumb = thumb.get("url") or thumb.get("fullsize")
    thumb_url = thumb if isinstance(thumb, str) and thumb.startswith("http") else None
    return {
        "uri": uri,
        "title": str(external.get("title") or "").strip(),
        "description": str(external.get("description") or "").strip(),
        "thumbnail_url": thumb_url,
    }


def serialize_link_facets(record: Any) -> list[dict[str, Any]]:
    """Keep only link facets, which carry the full URL for shortened text."""
    data = to_dict(record)
    facets: list[dict[str, Any]] = []
    for raw_facet in data.get("facets") or []:
        facet = to_dict(raw_facet)
        index = to_dict(facet.get("index"))
        raw_start = index.get("byte_start", index.get("byteStart"))
        raw_end = index.get("byte_end", index.get("byteEnd"))
        if raw_start is None or raw_end is None:
            continue
        try:
            start = int(raw_start)
            end = int(raw_end)
        except (TypeError, ValueError):
            continue
        if start < 0 or end <= start:
            continue
        for raw_feature in facet.get("features") or []:
            feature = to_dict(raw_feature)
            feature_type = str(feature.get("py_type") or feature.get("$type") or "")
            if "link" not in feature_type:
                continue
            uri = str(feature.get("uri") or "").strip()
            if not uri:
                continue
            facets.append({"start": start, "end": end, "url": uri})
            break
    return facets


def serialize_quoted(embed: Any, viewer_did: str | None = None) -> dict[str, Any] | None:
    """Serialize a Bluesky quote or parent skeet for an embedded card."""
    data = to_dict(embed)
    if not data:
        return None
    py_type = str(data.get("py_type") or "")
    if "recordWithMedia" in py_type:
        # `media` here belongs to the outer skeet. Read quoted media from
        # `record`, since the outer skeet renders its own media.
        return serialize_quoted(data.get("record"), viewer_did)
    if "record#view" not in py_type:
        return None

    record_view = to_dict(data.get("record"))
    if "viewRecord" not in str(record_view.get("py_type") or ""):
        return None

    author = to_dict(record_view.get("author"))
    value = to_dict(record_view.get("value"))
    uri = str(record_view.get("uri") or "")
    cid = record_view.get("cid")
    author_did = str(author.get("did") or "")
    verification = to_dict(author.get("verification"))
    media: list[dict[str, Any]] = []
    link_card: dict[str, Any] | None = None
    for nested_embed in record_view.get("embeds") or []:
        media.extend(media_from_embed(nested_embed, author_did))
        link_card = link_card or serialize_link_card(nested_embed)

    return {
        "id": uri,
        "status_id": status_id(uri, str(cid) if cid else None),
        "text": str(value.get("text") or ""),
        "link_facets": serialize_link_facets(value),
        "author": str(author.get("display_name") or author.get("handle") or "Unknown"),
        "handle": str(author.get("handle") or "unknown"),
        "username": str(author.get("handle") or "unknown"),
        "author_avatar_url": str(author.get("avatar") or ""),
        "author_is_verified": bool(
            verification.get("verified_status") == "valid"
            or as_bool(author.get("verified"))
        ),
        "created_at": iso_string(record_view.get("indexed_at") or value.get("created_at")),
        "media": media[:4],
        "link_card": link_card,
        "is_sensitive": is_sensitive(
            {"labels": record_view.get("labels"), "record": value}
        ),
        "viewer_did": viewer_did or "",
    }


def embedded_skeet_dict(skeet: dict[str, Any] | None) -> dict[str, Any] | None:
    """Build an embedded card from an already serialized skeet dictionary."""
    if not skeet:
        return None
    author = to_dict(skeet.get("author"))
    return {
        "id": skeet.get("id"),
        "status_id": skeet.get("status_id"),
        "text": skeet.get("text"),
        "link_facets": skeet.get("link_facets") or [],
        "author": author.get("name") or "Unknown",
        "handle": author.get("handle") or "unknown",
        "username": author.get("handle") or "unknown",
        "author_avatar_url": author.get("profile_image_url") or "",
        "author_is_verified": bool(author.get("is_verified")),
        "created_at": skeet.get("created_at"),
        "media": skeet.get("media") or [],
        "link_card": skeet.get("link_card"),
        "is_sensitive": bool(skeet.get("is_sensitive")),
        "viewer_did": "",
    }


def embedded_skeet(skeet: Any, viewer_did: str | None = None) -> dict[str, Any] | None:
    """Build an embedded card from a full Bluesky skeet view."""
    if not skeet:
        return None
    skeet = serialize_skeet(skeet, viewer_did)
    author = to_dict(skeet.get("author"))
    return {
        "id": skeet.get("id"),
        "status_id": skeet.get("status_id"),
        "text": skeet.get("text"),
        "link_facets": skeet.get("link_facets") or [],
        "author": author.get("name") or "Unknown",
        "handle": author.get("handle") or "unknown",
        "username": author.get("handle") or "unknown",
        "author_avatar_url": author.get("profile_image_url") or "",
        "author_is_verified": bool(author.get("is_verified")),
        "created_at": skeet.get("created_at"),
        "media": skeet.get("media") or [],
        "link_card": skeet.get("link_card"),
        "is_sensitive": bool(skeet.get("is_sensitive")),
        "viewer_did": viewer_did or "",
    }


def is_sensitive(skeet_data: dict[str, Any]) -> bool:
    sensitive_values = {
        "nsfw",
        "nudity",
        "sexual",
        "graphic-media",
        "porn",
        "adult",
    }
    labels = list(skeet_data.get("labels") or [])
    labels.extend(list(to_dict(skeet_data.get("record")).get("labels") or []))
    for label in labels:
        item = to_dict(label)
        if str(item.get("value") or "").lower() in sensitive_values:
            return True
    return as_bool(skeet_data.get("sensitive"))


def serialize_skeet(
    skeet: Any,
    viewer_did: str | None = None,
    bookmarked_uris: set[str] | None = None,
    reason: Any = None,
) -> dict[str, Any]:
    data = to_dict(skeet)
    uri = str(data.get("uri") or "")
    cid = data.get("cid")
    author_data = to_dict(data.get("author"))
    author = serialize_user(author_data, viewer_did)
    record = to_dict(data.get("record"))
    viewer = to_dict(data.get("viewer"))
    bookmarked = bookmarked_uris or set()
    reason_data = to_dict(reason)
    reskeeted_by = None
    if reason_data:
        by = to_dict(reason_data.get("by"))
        if by:
            reskeeted_by = serialize_user(by, viewer_did)

    embed = data.get("embed")
    languages = record.get("langs") or []
    reply = to_dict(record.get("reply"))
    reply_parent = to_dict(reply.get("parent"))
    like_uri = viewer.get("like")
    reskeet_uri = viewer.get("repost")

    return {
        "id": uri,
        "status_id": status_id(uri, str(cid) if cid else None),
        "cid": str(cid) if cid else None,
        "text": str(record.get("text") or ""),
        "link_facets": serialize_link_facets(record),
        "created_at": iso_string(record.get("created_at") or data.get("indexed_at")),
        "author": author,
        "reply_count": as_int(data.get("reply_count")),
        "reply_disabled": as_bool(viewer.get("reply_disabled")),
        "reskeet_count": as_int(data.get("repost_count")),
        "like_count": as_int(data.get("like_count")),
        "quote_count": as_int(data.get("quote_count")),
        "bookmark_count": as_int(data.get("bookmark_count")),
        "is_liked": bool(like_uri),
        "is_reskeeted": bool(reskeet_uri),
        "is_bookmarked": bool(viewer.get("bookmarked")) or uri in bookmarked,
        "media": media_from_embed(embed, str(author_data.get("did") or "")),
        "quoted_skeet": serialize_quoted(embed, viewer_did),
        "link_card": serialize_link_card(embed),
        "reply_context": None,
        "reply_to_id": str(reply_parent.get("uri") or "") or None,
        "reply_root_id": str(to_dict(reply.get("root")).get("uri") or "") or None,
        "lang": str(languages[0]) if languages else None,
        "is_reskeet": bool(reason_data),
        "reskeeted_by": reskeeted_by,
        "is_sensitive": is_sensitive(data),
        "is_blocked": bool(data.get("blocked")),
        "like_uri": like_uri if isinstance(like_uri, str) else None,
        "reskeet_uri": reskeet_uri if isinstance(reskeet_uri, str) else None,
    }


def skeet_has_search_media(skeet: dict[str, Any]) -> bool:
    """True when a serialized skeet has a displayable image or video item.

    serialize_skeet emits `media` items with `kind` in {photo, video, gif} and
    `thumbnail_url` / `playback_url`; Swift renders those same keys.
    """
    for item in skeet.get("media") or []:
        data = to_dict(item)
        if str(data.get("kind") or "photo") not in {"photo", "video", "gif"}:
            continue
        if data.get("thumbnail_url") or data.get("playback_url"):
            return True
    return False


def feed_items(response: Any) -> list[tuple[Any, Any, Any]]:
    """(post, reason, reply parent) for each feed entry.

    Timeline-style responses include each reply's parent post. Keeping it
    saves a getPosts round trip per page in attach_reply_contexts.
    """
    items: list[tuple[Any, Any, Any]] = []
    for item in list(field(response, "feed", []) or []) + list(field(response, "posts", []) or []):
        data = to_dict(item)
        if data.get("post"):
            parent = to_dict(to_dict(data.get("reply")).get("parent"))
            # Not-found and blocked parents have no author or record.
            usable = parent if parent.get("uri") and parent.get("author") and parent.get("record") else None
            items.append((data["post"], data.get("reason"), usable))
        elif data.get("uri"):
            items.append((item, None, None))
    return items


def serialize_feed(
    response: Any,
    viewer_did: str | None,
    bookmarked_uris: set[str],
    skeet_filter: Callable[[dict[str, Any]], bool] | None = None,
) -> dict[str, Any]:
    skeets: list[dict[str, Any]] = []
    for skeet, reason, parent in feed_items(response):
        skeet = serialize_skeet(skeet, viewer_did, bookmarked_uris, reason)
        if skeet_filter and not skeet_filter(skeet):
            continue
        if parent is not None and skeet.get("reply_to_id") == parent.get("uri"):
            skeet["reply_context"] = embedded_skeet(parent, viewer_did)
        skeets.append(skeet)
    return {"skeets": skeets, "next_cursor": result_cursor(response)}


def serialize_list(item: Any) -> dict[str, Any]:
    data = to_dict(item)
    return {
        "id": str(data.get("uri") or ""),
        "name": str(data.get("name") or ""),
        "description": str(data.get("description") or ""),
        "member_count": as_int(data.get("list_item_count")),
        "uri": str(data.get("uri") or ""),
        "cid": str(data.get("cid") or ""),
        "purpose": str(data.get("purpose") or ""),
        "avatar_url": data.get("avatar"),
    }


def serialize_message(message: Any, my_did: str, profiles: dict[str, Any] | None = None) -> dict[str, Any] | None:
    data = to_dict(message)
    py_type = str(data.get("py_type") or data.get("$type") or "")
    if "deletedMessageView" in py_type:
        text = "Message deleted"
        is_deleted = True
    elif "systemMessageView" in py_type:
        text = "Bluesky system message"
        is_deleted = True
    else:
        text = str(to_dict(data.get("text")).get("text") or data.get("text") or "")
        if not text and isinstance(data.get("text"), dict):
            text = ""
        is_deleted = False

    sender = to_dict(data.get("sender"))
    sender_did = str(sender.get("did") or "")
    profile = (profiles or {}).get(sender_did)
    sender_user = serialize_user(profile, my_did) if profile else {
        "id": sender_did,
        "name": sender_did or "Unknown",
        "handle": sender_did or "unknown",
        "profile_image_url": "",
        "is_verified": False,
        "bio": "",
        "following": 0,
        "followers": 0,
        "is_following": False,
    }

    reactions: list[dict[str, Any]] = []
    for reaction in data.get("reactions") or []:
        item = to_dict(reaction)
        sender = to_dict(item.get("sender"))
        sender_did = str(sender.get("did") or "")
        participants = [sender_did] if sender_did else []
        is_mine = my_did in participants if my_did else False
        reactions.append(
            {
                "emoji": str(item.get("value") or ""),
                "count": as_int(item.get("count"), 1),
                "participants": participants,
                "sender_id": my_did if is_mine else (participants[0] if participants else ""),
                "is_mine": is_mine,
            }
        )

    message_id = str(data.get("id") or "")
    if not text and not is_deleted:
        return None
    return {
        "id": message_id,
        "text": text,
        "conversation_id": str(data.get("convo_id") or ""),
        "sender_id": sender_did,
        "is_from_me": sender_did == my_did,
        "timestamp_ms": iso_to_ms(data.get("sent_at")),
        "time": iso_string(data.get("sent_at")),
        "media": None,
        "reactions": reactions,
        "is_deleted": is_deleted,
    }


def serialize_conversation(
    convo: Any,
    my_did: str,
    profiles: dict[str, Any] | None = None,
) -> dict[str, Any] | None:
    data = to_dict(convo)
    convo_id = str(data.get("id") or "")
    if not convo_id:
        return None
    members = [to_dict(member) for member in (data.get("members") or [])]
    others = [member for member in members if member.get("did") != my_did] or members
    profile_map = profiles or {}
    participants: list[dict[str, Any]] = []
    for member in others:
        did = str(member.get("did") or "")
        profile = profile_map.get(did, member)
        participants.append(serialize_user(profile, my_did))
    participant = participants[0] if participants else {
        "id": my_did,
        "name": "Bluesky DM",
        "handle": "bluesky",
        "profile_image_url": "",
        "is_verified": False,
        "bio": "",
        "following": 0,
        "followers": 0,
        "is_following": False,
    }
    last_message = None
    if data.get("last_message"):
        # The JSON key is `last_message` even though the view expects `lastMessage`.
        last_message = serialize_message(data["last_message"], my_did, profile_map)
    return {
        "id": convo_id,
        "conversation_id": convo_id,
        "participant": participant,
        "participants": participants,
        "is_group": len(members) > 2 or "group" in str(data.get("kind") or "").lower(),
        "messages": [last_message] if last_message else [],
        "unread_count": as_int(data.get("unread_count")),
    }


def notification_type(reason: str) -> str:
    mapping = {
        "like": "like",
        "like-via-repost": "like",
        "repost": "reskeet",
        "repost-via-repost": "reskeet",
        "follow": "follow",
        "starterpack-joined": "follow",
        "mention": "mention",
        "reply": "reply",
        "quote": "mention",
        "subscribed-post": "mention",
        "verified": "mention",
        "unverified": "mention",
        "contact-match": "follow",
    }
    return mapping.get(reason, "mention")


def notification_message(reason: str, handle: str) -> str:
    name = handle or "Someone"
    messages = {
        "like": f"{name} liked your skeet",
        "like-via-repost": f"{name} liked your reskeet",
        "repost": f"{name} reskeeted your skeet",
        "repost-via-repost": f"{name} reskeeted your reskeet",
        "follow": f"{name} followed you",
        "starterpack-joined": f"{name} joined from a starter pack",
        "mention": f"{name} mentioned you",
        "reply": f"{name} replied to your skeet",
        "quote": f"{name} quoted your skeet",
        "subscribed-post": f"{name} skeeted something you follow",
        "verified": f"{name} was verified",
        "unverified": f"{name} lost verification",
        "contact-match": f"{name} is in your contacts",
    }
    return messages.get(reason, f"{name} sent a notification")


def notification_bucket(value: Any) -> str:
    """Stable one-hour bucket for grouping simultaneous Bluesky events."""
    text = str(value or "")
    try:
        parsed = datetime.fromisoformat(text.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=timezone.utc)
        return parsed.astimezone(timezone.utc).strftime("%Y%m%d%H")
    except (TypeError, ValueError):
        return re.sub(r"[^0-9A-Za-z]", "", text)[:16] or "unknown"


def notification_group_id(kind: str, bucket: str, subject: str) -> str:
    suffix = re.sub(r"[^A-Za-z0-9._-]", "_", subject)[-100:] or "viewer"
    return f"group|{kind}|{bucket}|{suffix}"


def notification_group_message(reason: str, handles: list[str]) -> str:
    phrases = {
        "like": "liked your skeet",
        "like-via-repost": "liked your reskeet",
        "repost": "reskeeted your skeet",
        "repost-via-repost": "reskeeted your reskeet",
        "follow": "followed you",
        "starterpack-joined": "joined from a starter pack",
        "contact-match": "is in your contacts",
    }
    verb = phrases.get(reason, "sent you a notification")
    names: list[str] = []
    seen: set[str] = set()
    for raw in handles:
        handle = str(raw or "").lstrip("@").lower()
        if not handle or handle in seen:
            continue
        seen.add(handle)
        names.append(handle)
    if not names:
        return notification_message(reason, "")
    if len(names) == 1:
        return notification_message(reason, names[0])
    if len(names) == 2:
        return f"{names[0]} and {names[1]} {verb}"
    return f"{names[0]}, {names[1]} and {len(names) - 2} others {verb}"


SINGLE_ACTOR_POST_ACTIONS = {
    "like": "{name} liked {count} of your skeets",
    "reskeet": "{name} reskeeted {count} of your skeets",
    "reply": "{name} replied to {count} of your skeets",
    "quote": "{name} quoted {count} of your skeets",
    "mention": "{name} mentioned you in {count} skeets",
}


def notification_day(timestamp_ms: Any) -> str:
    """UTC calendar day for a notification, or empty when time is unknown."""
    milliseconds = as_int(timestamp_ms)
    if milliseconds <= 0:
        return ""
    try:
        return datetime.fromtimestamp(
            milliseconds / 1000, tz=timezone.utc
        ).strftime("%Y-%m-%d")
    except (OverflowError, OSError, ValueError):
        return ""


def notification_skeet_payloads(item: dict[str, Any]) -> list[dict[str, Any]]:
    """Every serialized skeet carried by a notification row."""
    grouped = item.get("grouped_skeets")
    if isinstance(grouped, list) and grouped:
        payloads = [to_dict(payload) for payload in grouped]
        payloads = [payload for payload in payloads if payload]
        if payloads:
            return payloads
    skeet = to_dict(item.get("skeet"))
    return [skeet] if skeet else []


def notification_skeet_id(payload: dict[str, Any]) -> str:
    for value in (payload.get("id"), payload.get("status_id")):
        text = str(value or "")
        if text:
            return text
    return ""


def notification_subjects(item: dict[str, Any]) -> list[str]:
    """Posts this notification acted on, used to count distinct targets."""
    payloads = notification_skeet_payloads(item)
    if str(item.get("type") or "") == "reply":
        context = to_dict(item.get("reply_context"))
        for value in (context.get("id"), context.get("status_id")):
            text = str(value or "")
            if text:
                return [text]
    subjects: list[str] = []
    for payload in payloads:
        subject = notification_skeet_id(payload)
        if subject and subject not in subjects:
            subjects.append(subject)
    return subjects


def collapse_single_actor_notifications(
    items: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    """Combine one actor's same-day actions on several different posts.

    The combined row takes the place of the newest notification in the group.
    Unlike Bluesky's server grouping, this is keyed by calendar day so a group
    never spans midnight. Multi-actor rows are left untouched.
    """
    groups: dict[tuple[str, str, str], list[int]] = {}
    for index, item in enumerate(items):
        if len(to_dict(item.get("from_users")) or []) > 1:
            continue
        kind = str(item.get("type") or "")
        if kind not in SINGLE_ACTOR_POST_ACTIONS:
            continue
        day = notification_day(item.get("timestamp_ms"))
        if not day:
            continue
        actor = to_dict(item.get("from_user"))
        actor_key = str(
            actor.get("did") or actor.get("id") or actor.get("handle") or ""
        ).lower()
        if not actor_key:
            continue
        groups.setdefault((kind, actor_key, day), []).append(index)

    replacements: dict[int, dict[str, Any]] = {}
    removed: set[int] = set()
    for (kind, _, _), indices in groups.items():
        if len(indices) < 2:
            continue
        subjects: dict[int, list[str]] = {}
        for index in indices:
            values = notification_subjects(items[index])
            if values:
                subjects[index] = values
        all_subjects = {
            subject for values in subjects.values() for subject in values
        }
        if len(all_subjects) < 2:
            continue

        newest = max(indices, key=lambda index: as_int(items[index].get("timestamp_ms")))
        merged = dict(items[newest])
        actor = to_dict(merged.get("from_user"))
        name = str(actor.get("handle") or actor.get("name") or "Someone")
        merged["message"] = SINGLE_ACTOR_POST_ACTIONS[kind].format(
            name=name,
            count=len(all_subjects),
        )
        # Keep the actor readable in the Shinigami Eyes-colored prefix.
        if name != "Someone":
            actor["handle"] = name
            merged["from_user"] = actor
            merged["from_users"] = [actor]
        source_ids: list[str] = []
        for index in indices:
            own_id = str(items[index].get("id") or "")
            candidates = [own_id] + list(items[index].get("source_ids") or [])
            for source_id in candidates:
                text = str(source_id or "")
                if text and text not in source_ids:
                    source_ids.append(text)
        if source_ids:
            merged["source_ids"] = source_ids

        # Keep every post so Swift can show a timeline list, not one subject
        # card. Newest first.
        grouped_skeets: list[dict[str, Any]] = []
        seen_subjects: set[str] = set()
        for index in sorted(
            indices,
            key=lambda value: as_int(items[value].get("timestamp_ms")),
            reverse=True,
        ):
            for payload in notification_skeet_payloads(items[index]):
                subject = notification_skeet_id(payload)
                if not subject:
                    candidate_subjects = subjects.get(index) or []
                    subject = candidate_subjects[0] if candidate_subjects else ""
                if subject and subject in seen_subjects:
                    continue
                grouped_skeets.append(payload)
                if subject:
                    seen_subjects.add(subject)
        merged["grouped_skeets"] = grouped_skeets
        replacements[newest] = merged
        removed.update(index for index in indices if index != newest)

    if not removed:
        return items
    return [
        replacements.get(index, item)
        for index, item in enumerate(items)
        if index not in removed
    ]


def notification_filter_name(params: dict[str, Any]) -> str:
    value = params.get("type") or params.get("filter") or "all"
    name = str(value).strip().lower()
    if name in {"mentions", "verified"}:
        return "all"
    allowed = {"all", "people_i_follow", "replies", "follows", "post_alerts"}
    return name if name in allowed else "all"


def notification_matches_filter(
    type_name: Any,
    reason: Any,
    wanted: str,
    is_from_followed: bool = False,
) -> bool:
    if wanted == "all":
        return True
    if wanted == "people_i_follow":
        return bool(is_from_followed)

    if type_name:
        kind = grouped_notification_kind(type_name)
    else:
        kind = notification_type(str(reason or "").strip().lower())

    if wanted == "replies":
        return kind in {"reply", "mention", "quote"}
    if wanted == "follows":
        return kind == "follow"
    if wanted == "post_alerts":
        return kind in {"like", "reskeet"}
    return True


def grouped_notification_kind(py_type: Any) -> str:
    suffix = str(py_type or "").rsplit("#", 1)[-1]
    mapping = {
        "likeGroup": "like",
        "likeViaRepostGroup": "like",
        "multiPostLikeGroup": "like",
        "multiPostLikeViaRepostGroup": "like",
        "generatorLikeGroup": "like",
        "repostGroup": "reskeet",
        "repostViaRepostGroup": "reskeet",
        "multiPostRepostGroup": "reskeet",
        "multiPostRepostViaRepostGroup": "reskeet",
        "followGroup": "follow",
        "followBackNotification": "follow",
        "starterPackJoinedNotification": "follow",
        "contactMatchNotification": "follow",
        "replyNotification": "reply",
        "quoteNotification": "quote",
        "mentionNotification": "mention",
        "subscribedPostGroup": "mention",
        "verifiedNotification": "mention",
        "unverifiedNotification": "mention",
    }
    return mapping.get(suffix, "mention")


def grouped_notification_dids(kind: dict[str, Any]) -> list[str]:
    dids: list[str] = []
    primary = field(kind, "actor", None)
    if primary:
        dids.append(str(primary))
    for item in field(kind, "items", []) or []:
        actor = field(item, "actor", None)
        if actor:
            dids.append(str(actor))

    # Reply, quote, and mention kinds carry only the post URI, not an actor
    # DID. Recover the DID from the at:// URI instead of using a placeholder.
    if not dids:
        suffix = str(kind.get("py_type") or "").rsplit("#", 1)[-1]
        if suffix in {"replyNotification", "quoteNotification", "mentionNotification"}:
            post = field(kind, "post", None)
            did = parse_uri(str(post or "")).get("did")
            if did:
                dids.append(did)
    return list(dict.fromkeys(dids))


def grouped_notification_posts(kind: dict[str, Any]) -> list[str]:
    posts: list[str] = []
    primary = field(kind, "post", None)
    if primary:
        posts.append(str(primary))
    for item in field(kind, "items", []) or []:
        post = field(item, "post", None)
        if post:
            posts.append(str(post))
    return list(dict.fromkeys(posts))


def grouped_notification_message(
    py_type: Any,
    handles: list[str],
    count: int,
    post_count: int,
) -> str:
    suffix = str(py_type or "").rsplit("#", 1)[-1]
    names: list[str] = []
    seen: set[str] = set()
    for raw in handles:
        handle = str(raw or "").lstrip("@").lower()
        if handle and handle not in seen:
            seen.add(handle)
            names.append(handle)
    if not names:
        names = ["Someone"]

    if len(names) == 1:
        subject = names[0]
    elif len(names) == 2:
        subject = f"{names[0]} and {names[1]}"
    elif len(names) == 3:
        subject = f"{names[0]}, {names[1]} and {names[2]}"
    else:
        subject = f"{names[0]}, {names[1]} and {len(names) - 2} others"

    if suffix in {
        "multiPostLikeGroup",
        "multiPostLikeViaRepostGroup",
    }:
        noun = "reskeets" if suffix == "multiPostLikeViaRepostGroup" else "skeets"
        singular = "reskeet" if suffix == "multiPostLikeViaRepostGroup" else "skeet"
        target = f"{post_count} of your {noun}" if post_count > 1 else f"your {singular}"
        return f"{subject} liked {target}"
    if suffix in {
        "multiPostRepostGroup",
        "multiPostRepostViaRepostGroup",
    }:
        noun = "reskeets" if suffix == "multiPostRepostViaRepostGroup" else "skeets"
        singular = "reskeet" if suffix == "multiPostRepostViaRepostGroup" else "skeet"
        target = f"{post_count} of your {noun}" if post_count > 1 else f"your {singular}"
        return f"{subject} reskeeted {target}"

    messages = {
        "likeGroup": "liked your skeet",
        "likeViaRepostGroup": "liked your reskeet",
        "generatorLikeGroup": "liked your feed",
        "repostGroup": "reskeeted your skeet",
        "repostViaRepostGroup": "reskeeted your reskeet",
        "followGroup": "followed you",
        "followBackNotification": "followed you back",
        "starterPackJoinedNotification": "joined from a starter pack",
        "contactMatchNotification": "is in your contacts",
        "replyNotification": "replied to your skeet",
        "quoteNotification": "quoted your skeet",
        "mentionNotification": "mentioned you",
        "subscribedPostGroup": "skeeted something you follow",
        "verifiedNotification": "was verified",
        "unverifiedNotification": "lost verification",
    }
    verb = messages.get(suffix, "sent you a notification")
    if suffix in {"likeGroup", "repostGroup", "likeViaRepostGroup", "repostViaRepostGroup"} and count > len(names):
        verb = verb.replace("your skeet", f"{count} of your skeets")
    return f"{subject} {verb}"


# Public data only. Skylens is optional. Failures show partial results.

_PUBLIC_CACHE: dict[str, tuple[float, Any]] = {}
_PUBLIC_FAILURES: dict[str, tuple[float, str]] = {}


def public_error_message(service: str, error: BaseException) -> str:
    status = getattr(error, "code", None)
    if status == 503:
        return f"{service} is temporarily unavailable. Try again shortly."
    if status == 429:
        return f"{service} is rate limiting requests. Try again shortly."
    if status == 404:
        return f"{service} has no public record for this account."
    text = safe_error_text(error).lower()
    if "timed out" in text or "timeout" in text:
        return f"{service} didn’t respond in time."
    if isinstance(error, URLError):
        return f"Couldn’t reach {service}. Check your internet connection."
    if isinstance(error, HTTPError):
        return f"{service} request failed: {safe_error_text(error)}"
    return f"{service} lookup failed: {safe_error_text(error)}"


async def fetch_public_json(
    url: str,
    cache_key: str,
    service: str,
    force: bool = False,
) -> dict[str, Any]:
    """Fetch a small public JSON document with a short-lived cache/cooldown."""
    now = time.monotonic()

    if not force:
        cached = _PUBLIC_CACHE.get(cache_key)
        if cached and now - cached[0] < PUBLIC_CACHE_TTL:
            return {"available": True, "data": cached[1], "error": None, "cached": True}

        failed = _PUBLIC_FAILURES.get(cache_key)
        if failed and now - failed[0] < PUBLIC_FAILURE_COOLDOWN:
            return {"available": False, "data": None, "error": failed[1], "cached": True}

    def load() -> Any:
        request = Request(
            url,
            headers={
                "Accept": "application/json",
                "User-Agent": PUBLIC_USER_AGENT,
            },
        )
        with urlopen(request, timeout=PUBLIC_HTTP_TIMEOUT) as response:
            raw = response.read(MAX_PUBLIC_RESPONSE_BYTES + 1)
        if len(raw) > MAX_PUBLIC_RESPONSE_BYTES:
            raise RuntimeError("public response was too large")
        return json.loads(raw.decode("utf-8"))

    try:
        data = await asyncio.to_thread(load)
        if not isinstance(data, (dict, list)):
            raise RuntimeError("unexpected response shape")
    except Exception as exc:
        message = public_error_message(service, exc)
        _PUBLIC_FAILURES[cache_key] = (now, message)
        return {"available": False, "data": None, "error": message, "cached": False}

    _PUBLIC_CACHE[cache_key] = (now, data)
    _PUBLIC_FAILURES.pop(cache_key, None)
    return {"available": True, "data": data, "error": None, "cached": False}


def skylens_list_url(kind: str, subject: str, cursor: str | None, limit: int) -> str:
    query = {
        "type": kind,
        "subject": subject,
        "limit": str(max(1, min(100, limit))),
    }
    if cursor:
        query["cursor"] = str(cursor)
    return f"{SKYLENS_BASE}/api/list?{urlencode(query)}"


def serialize_skylens_record(record: Any, tab: str) -> dict[str, Any]:
    data = to_dict(record)
    record_time = iso_string(data.get("time"))
    status = str(data.get("status") or "")
    did = str(data.get("did") or "")

    if tab == "onlists":
        list_uri = str(data.get("list") or "")
        parsed = parse_uri(list_uri)
        return {
            "kind": "list",
            "id": list_uri or f"{did}:{data.get('rkey', '')}",
            "did": parsed.get("did") or did,
            "handle": "",
            "display_name": "",
            "avatar_url": "",
            "list_uri": list_uri,
            "list_name": "",
            "list_purpose": "",
            "list_owner_handle": parsed.get("did") or did,
            "list_description": "",
            "record_time": record_time,
            "status": status,
            "source": "Skylens",
        }

    return {
        "kind": "account",
        "id": did,
        "did": did,
        "handle": did,
        "display_name": "",
        "avatar_url": "",
        "list_uri": "",
        "list_name": "",
        "list_purpose": "",
        "list_owner_handle": "",
        "list_description": "",
        "record_time": record_time,
        "status": status,
        "source": "Skylens",
    }


def chunked(items: list[Any], size: int) -> list[list[Any]]:
    return [items[index:index + size] for index in range(0, len(items), size)]


def profile_has_identity(profile: Any) -> bool:
    data = to_dict(profile)
    return bool(str(data.get("handle") or "").strip()) and bool(
        str(data.get("display_name") or data.get("name") or "").strip()
    )


async def hydrate_profile_map(
    client: Any,
    profiles: dict[str, Any],
    label: str,
) -> None:
    """Fill in DIDs that arrived without a handle/display name.

    Bluesky conversation members are often DID-only. getMessages returns
    `related_profiles`, but listConvos does not, so without this pass some DM
    rows show a blank name while others look fine.
    """
    missing = sorted(
        did for did, profile in profiles.items()
        if did and not profile_has_identity(profile)
    )
    for chunk in chunked(missing, 25):
        try:
            response = await client.get_profiles(chunk)
        except Exception as exc:
            log_event(f"{label} hydration", safe_error_text(exc))
            continue
        for profile in field(response, "profiles", []) or []:
            did = str(field(profile, "did", "") or "")
            if did:
                profiles[did] = profile


async def hydrate_public_entries(
    client: AsyncClient,
    entries: list[dict[str, Any]],
    viewer: str | None,
) -> list[dict[str, Any]]:
    """Fill in display names without changing the public record identity."""
    dids = sorted({entry["did"] for entry in entries
                   if entry.get("kind") == "account" and entry.get("did")})
    profiles: dict[str, dict[str, Any]] = {}
    for chunk in chunked(dids, 25):
        try:
            response = await client.get_profiles(chunk)
        except Exception as exc:
            log_event("public profile hydration", safe_error_text(exc))
            continue
        for profile in field(response, "profiles", []) or []:
            serialized = serialize_user(profile, viewer)
            if serialized.get("id"):
                profiles[str(serialized["id"])] = serialized

    list_uris = sorted({entry["list_uri"] for entry in entries
                        if entry.get("kind") == "list" and entry.get("list_uri")})
    semaphore = asyncio.Semaphore(8)

    async def load_list(uri: str) -> tuple[str, Any | None]:
        async with semaphore:
            try:
                detail = await client.app.bsky.graph.get_list({"list": uri})
                return uri, field(detail, "list", None)
            except Exception as exc:
                log_event("public list hydration", safe_error_text(exc))
                return uri, None

    hydrated_lists: dict[str, dict[str, Any]] = {}
    if list_uris:
        loaded = await asyncio.gather(*(load_list(uri) for uri in list_uris))
        for uri, item in loaded:
            if item is not None:
                hydrated_lists[uri] = serialize_list_summary(item)

    for entry in entries:
        if entry.get("kind") == "account":
            profile = profiles.get(str(entry.get("did") or ""), {})
            entry["handle"] = str(profile.get("handle") or entry.get("did") or "")
            entry["display_name"] = str(profile.get("name") or entry["handle"])
            entry["avatar_url"] = str(profile.get("profile_image_url") or "")
            continue

        summary = hydrated_lists.get(str(entry.get("list_uri") or ""), {})
        entry["list_name"] = str(summary.get("name") or "Unnamed list")
        entry["list_purpose"] = str(summary.get("purpose") or "")
        entry["list_owner_handle"] = str(summary.get("owner_handle") or entry.get("list_owner_handle") or "")
        entry["list_description"] = str(summary.get("description") or "")
    return entries


def plc_handle(operation: Any) -> str:
    op = to_dict(operation)
    for alias in op.get("alsoKnownAs", []) or []:
        text = str(alias).strip()
        if text.startswith("at://"):
            return text[5:]
    return str(op.get("handle") or "")


def plc_pds(operation: Any) -> str:
    op = to_dict(operation)
    services = to_dict(op.get("services"))
    pds = to_dict(services.get("atproto_pds"))
    endpoint = str(pds.get("endpoint") or pds.get("serviceEndpoint") or "")
    if not endpoint:
        for key, value in services.items():
            if str(key).endswith("#atproto_pds"):
                service = to_dict(value)
                endpoint = str(service.get("endpoint") or service.get("serviceEndpoint") or "")
                if endpoint:
                    break
    return endpoint or str(op.get("service") or "")


def current_pds_from_doc(doc: Any) -> str:
    data = to_dict(doc)
    for service in data.get("service", []) or []:
        item = to_dict(service)
        if str(item.get("id") or "").endswith("#atproto_pds"):
            return str(item.get("serviceEndpoint") or item.get("endpoint") or "")
    return ""


def normalize_chat_did(value: Any) -> str | None:
    text = str(value or "").strip()
    return text if text.startswith("did:") else None


def chat_did_from_doc(doc: Any) -> str | None:
    """Return a service DID if the document advertises a chat service."""
    data = to_dict(doc)
    doc_id = str(data.get("id") or "").strip()
    if not doc_id.startswith("did:"):
        return None
    for service in data.get("service", []) or []:
        item = to_dict(service)
        service_id = str(item.get("id") or "").lower()
        service_type = str(item.get("type") or "").lower()
        if (
            service_id.endswith("#bsky_chat")
            or service_type == "bskychatservice"
            or service_type == "chat.bsky"
        ):
            return doc_id
    return None


def unique_history(items: list[dict[str, str]]) -> list[dict[str, str]]:
    ordered = sorted(items, key=lambda item: iso_to_ms(item.get("at")))
    result: list[dict[str, str]] = []
    for item in ordered:
        if result and result[-1]["value"] == item["value"]:
            continue
        result.append(item)
    return result


def parse_plc_audit(entries: Any) -> dict[str, Any]:
    """Extract public handle/PDS history and the earliest non-nullified date."""
    handles: list[dict[str, str]] = []
    pdses: list[dict[str, str]] = []
    join_ms = 0

    for raw in entries if isinstance(entries, list) else []:
        item = to_dict(raw)
        if as_bool(item.get("nullified")):
            continue
        created = iso_string(item.get("createdAt"))
        created_ms = iso_to_ms(created)
        if created_ms and (not join_ms or created_ms < join_ms):
            join_ms = created_ms
        operation = item.get("operation")

        handle = plc_handle(operation)
        if handle:
            handles.append({"value": handle, "at": created})

        pds = plc_pds(operation)
        if pds:
            pdses.append({"value": pds, "at": created})

    return {
        "handles": unique_history(handles),
        "pdses": unique_history(pdses),
        "joined_at": iso_string(join_ms),
    }


class Bridge:
    hydrate_connection_relationships = hydrate_connection_relationships

    def __init__(self) -> None:
        self.client: AsyncClient | None = None
        self.chat_client: AsyncClient | None = None
        self.session_string: str | None = None
        self._buffered_session: str | None = None
        self.service: str | None = None
        self.chat_service_override: str | None = None
        self.oauth_client: Any = None
        self.oauth_session: Any = None
        self.auth_mode: str = "app_password"
        # Requests run concurrently (see serve()). Session setup and client
        # re-creation take client_lock so concurrent requests after a reset
        # trigger one re-login, not one each. Mutations take write_lock so
        # quick toggles (like, then unlike) reach the server in order.
        self.client_lock = asyncio.Lock()
        self.write_lock = asyncio.Lock()
        self.read_slots = asyncio.Semaphore(MAX_CONCURRENT_REQUESTS)

    @staticmethod
    def _emit_event(name: str, **payload: Any) -> None:
        """Send an unsolicited line to Swift, outside the request/response flow."""
        emit_event(name, **payload)

    def _oauth_session_store(self) -> KeychainJSONStore:
        ensure_session_dir()
        return KeychainJSONStore(OAUTH_KEYCHAIN_SERVICE, OAUTH_KEYCHAIN_ACCOUNT, OAUTH_SESSION_FILE)

    def _oauth_client(self) -> Any:
        if self.oauth_client is None:
            if not OAUTH_AVAILABLE:
                raise RuntimeError("Browser sign-in isn't available in this build. Use an app password instead.")
            # Loopback native client: no registration needed. Tokens and DPoP
            # keys are stored in the macOS Keychain (migrating any legacy file).
            self.oauth_client = AsyncOAuthClient.loopback(
                scope=OAUTH_SCOPES,
                session_store=self._oauth_session_store(),
                timeout=15.0,
            )
        return self.oauth_client

    async def _adopt_oauth_session(self, session: Any, handle_hint: str = "") -> dict[str, Any]:
        """Attach a restored/created OAuth session to a fresh XRPC client."""
        api = AsyncClient()
        await api.login_oauth(session)
        self.client = api
        self.chat_client = None
        self.session_string = None
        self._buffered_session = None
        self.oauth_session = session
        self.auth_mode = "oauth"
        self.service = str(session.pds_endpoint or DEFAULT_SERVICE_URL)
        self.chat_service_override = None

        user: dict[str, Any] | None = None
        try:
            user = await self.my_profile()
        except Exception as exc:
            log_event("oauth profile", safe_error_text(exc))
        if user is None:
            user = serialize_user(
                {"did": session.did, "handle": handle_hint.lstrip("@")},
                session.did,
            )
        return user

    async def oauth_login(self, params: dict[str, Any]) -> dict[str, Any]:
        """Start ATProto OAuth, open the browser, and finish the code exchange."""
        handle = str(
            params.get("handle")
            or params.get("identifier")
            or params.get("login")
            or ""
        ).strip().lstrip("@")
        if not handle:
            raise RuntimeError("Enter your ATProto handle.")

        # With an explicit service, bind the authorization to that PDS instead
        # of letting the resolver pick one from the handle.
        service_hint = normalize_service_url(
            params.get("service") or params.get("pds") or params.get("server")
        )
        identifier = service_hint or handle
        client = self._oauth_client()

        with LoopbackCallbackServer(client.client_metadata["redirect_uris"]) as server:
            try:
                url = await client.authorize(identifier, redirect_uri=server.redirect_uri)
            except Exception as exc:
                if not is_oauth_scope_error(exc):
                    raise
                # Some providers only support the basic scope. A loopback
                # client can request a subset of its registered scopes, so
                # retry without the transition scopes in that case.
                log_event("oauth scope fallback", safe_error_text(exc))
                url = await client.authorize(
                    identifier,
                    redirect_uri=server.redirect_uri,
                    scope=OAUTH_BASIC_SCOPE,
                )
            # Swift opens this in the user's browser while we wait for redirect.
            self._emit_event("oauth_url", url=url)
            log_event("oauth authorize", url)
            callback_params = await asyncio.to_thread(server.wait, OAUTH_WAIT_SECONDS)
            result = await client.callback(callback_params)

        session = result.session
        user = await self._adopt_oauth_session(session, handle)
        save_oauth_account(
            session.did,
            str(user.get("handle") or handle),
            self.service or "",
        )
        return {
            "ok": True,
            "oauth": True,
            "user": user,
            "did": session.did,
            "handle": str(user.get("handle") or handle),
            "service": self.service or DEFAULT_SERVICE_URL,
        }

    async def oauth_restore(self, params: dict[str, Any]) -> dict[str, Any]:
        """Restore a browser-sign-in session by DID, refreshing its tokens."""
        info = oauth_account_info()
        did = str(params.get("did") or (info["did"] if info else "")).strip()
        if not did:
            raise SessionInvalidError("No browser sign-in session is saved.")

        # The single oauth-account.json marker is only for launch restore. A
        # saved-account switch passes an explicit DID and must not depend on it.
        if not params.get("did") and info and info["scope_version"] < OAUTH_SCOPE_VERSION:
            raise SessionInvalidError("Browser sign-in needs updated permissions. Sign in again in the browser.")

        # Sessions created before we requested write/chat transition scopes only
        # have "atproto" and cannot post. Force a one-time re-authorization.
        stored = self._oauth_session_store().get(did)
        if isinstance(stored, dict):
            token_set = stored.get("token_set")
            if isinstance(token_set, dict):
                scope = str(token_set.get("scope") or "")
                if scope and "transition:generic" not in scope.split():
                    raise SessionInvalidError(
                        "Browser sign-in needs updated permissions. Sign in again in the browser."
                    )

        session = await self._oauth_client().restore(did)
        handle_hint = str(
            params.get("handle") or (info["handle"] if info else "") or ""
        )
        user = await self._adopt_oauth_session(session, handle_hint)
        # Keep the launch-restore marker in sync with the adopted session so
        # relaunch restores the last active browser account.
        save_oauth_account(
            session.did,
            str(user.get("handle") or handle_hint),
            self.service or "",
        )
        return {
            "ok": True,
            "oauth": True,
            "user": user,
            "did": session.did,
            "handle": str(user.get("handle") or handle_hint),
            "service": self.service or DEFAULT_SERVICE_URL,
        }

    async def oauth_clear(self, params: dict[str, Any]) -> dict[str, Any]:
        """Revoke the browser session and forget it locally."""
        info = oauth_account_info()
        did = str(params.get("did") or (info["did"] if info else "")).strip()
        if did:
            if self.oauth_client is not None:
                try:
                    await self.oauth_client.revoke(did)
                except Exception as exc:
                    log_event("oauth revoke", safe_error_text(exc))
            else:
                # No live client; still remove any stored session material.
                try:
                    self._oauth_session_store().delete(did)
                except Exception as exc:
                    log_event("oauth clear", safe_error_text(exc))
        clear_oauth_account()
        # Remove legacy plaintext session file if it somehow remains.
        try:
            OAUTH_SESSION_FILE.unlink()
        except OSError:
            pass
        self.oauth_client = None
        self.oauth_session = None
        self.auth_mode = "app_password"
        return {"ok": True}

    def _new_client(self, service: str | None = None) -> AsyncClient:
        # An explicit service (PDS) lets non-Bluesky ATProto accounts sign in.
        # None keeps the SDK default (bsky.social).
        base_url = normalize_service_url(service) if service else None
        client = AsyncClient(base_url=base_url)

        @client.on_session_change
        async def persist_session(event: SessionEvent, session: Any) -> None:
            # Skip IMPORT writeback, it is harmless but unnecessary. Save the
            # session on CREATE and REFRESH.
            if event == SessionEvent.IMPORT:
                return
            session_string = client.export_session_string()
            save_session_string(session_string)
            self.session_string = session_string
            self._buffered_session = session_string

        return client

    async def ensure_client(self) -> AsyncClient:
        if self.client is not None:
            return self.client
        async with self.client_lock:
            # Another request may have re-created it while this one waited.
            if self.client is not None:
                return self.client
            return await self._create_client()

    async def _create_client(self) -> AsyncClient:
        """Rebuild the XRPC client from the saved session. Hold client_lock."""
        if self.auth_mode == "oauth" and self.oauth_session is not None:
            # A failed request may have reset the XRPC client; the OAuth
            # session itself is still valid and can be reattached.
            await self._adopt_oauth_session(self.oauth_session, "")
            assert self.client is not None
            return self.client
        if not self.session_string:
            old = read_json_file(SESSION_FILE) or read_json_file(LEGACY_SESSION_FILE)
            self.session_string = session_string_from(old)
        if not self.session_string:
            raise SessionInvalidError("No Sunset session is configured. Sign in with your handle and app password first.")
        await self.set_cookies(
            {"session": self.session_string, "chat_service": self.chat_service_override}
        )
        assert self.client is not None
        return self.client

    async def resolve_chat_service_did(self, client: AsyncClient) -> str:
        """Find the chat service this account's PDS should proxy to.

        Most providers use Bluesky's hosted chat service. A provider that
        advertises its own #bsky_chat service in the account DID document is
        honored instead. An explicit override always wins.
        """
        if self.chat_service_override:
            return self.chat_service_override
        session = getattr(client, "_session", None)
        found = chat_did_from_doc(
            field(session, "did_doc", None) or field(session, "didDoc", None)
        )
        if found:
            return found
        try:
            did = await self.my_did()
        except RuntimeError:
            did = ""

        candidates: list[str] = []
        if did:
            candidates.append(str(did))
        if self.service:
            host = urlparse(self.service).netloc.split(":")[0]
            if host:
                candidates.extend([f"did:web:{host}", f"did:web:chat.{host}"])
        for candidate in dict.fromkeys(candidates):
            url = did_document_url(candidate)
            if not url:
                continue
            result = await fetch_public_json(
                url,
                f"did-doc-{candidate}",
                urlparse(url).netloc or "identity directory",
            )
            if result.get("available"):
                found = chat_did_from_doc(result.get("data"))
                if found:
                    return found
        return "did:web:api.bsky.chat"

    async def chat(self) -> AsyncClient:
        client = await self.ensure_client()
        if self.chat_client is None:
            did = await self.resolve_chat_service_did(client)
            log_event("chat proxy", did)
            self.chat_client = client.with_proxy("bsky_chat", did)
        return self.chat_client

    async def my_did(self) -> str:
        client = await self.ensure_client()
        me = client.me
        if me is not None and field(me, "did", None):
            return str(field(me, "did"))
        session = getattr(client, "_session", None)
        did = field(session, "did", None)
        if did:
            return str(did)
        auth_did = getattr(client, "_auth_session_did", None)
        if auth_did:
            return str(auth_did)
        raise RuntimeError("Couldn’t determine the signed-in ATProto account.")

    async def viewer_did(self) -> str | None:
        try:
            return await self.my_did()
        except Exception:
            return None

    async def my_profile(self) -> dict[str, Any]:
        client = await self.ensure_client()
        me = client.me
        if me is None:
            did = await self.my_did()
            me = await client.get_profile(did)
        return serialize_user(me, await self.viewer_did())

    def bookmarked_uris(self) -> set[str]:
        return set(load_local_bookmarks())

    async def fetch_skeets(self, uris: list[str]) -> dict[str, Any]:
        client = await self.ensure_client()
        unique: list[str] = []
        for uri in uris:
            if uri and uri not in unique:
                unique.append(uri)
        found: dict[str, Any] = {}

        async def fetch_chunk(chunk: list[str]) -> None:
            try:
                response = await client.get_posts(chunk)
                for skeet in field(response, "posts", []) or []:
                    uri_value = field(skeet, "uri", None)
                    if uri_value:
                        found[str(uri_value)] = skeet
            except Exception as exc:
                log_event("fetch_skeets", safe_error_text(exc))

        # getPosts takes 25 URIs; fetch the chunks in parallel.
        chunks = [unique[start : start + 25] for start in range(0, len(unique), 25)]
        await asyncio.gather(*(fetch_chunk(chunk) for chunk in chunks))
        return found

    async def attach_reply_contexts(
        self,
        skeets: list[dict[str, Any]],
        viewer: str | None,
        known: dict[str, Any] | None = None,
    ) -> list[dict[str, Any]]:
        """Embed each reply's parent so feeds can draw a connected thread.

        Parents already attached (feed responses include them) or present in
        ``known`` (post views by URI) are not fetched again.
        """
        replies = [
            skeet for skeet in skeets
            if skeet.get("reply_to_id") and not skeet.get("reply_context")
        ]
        if not replies:
            return skeets
        known = known or {}
        missing = [
            str(skeet["reply_to_id"]) for skeet in replies
            if str(skeet["reply_to_id"]) not in known
        ]
        parents = {**known, **(await self.fetch_skeets(missing) if missing else {})}
        for skeet in replies:
            skeet["reply_context"] = embedded_skeet(
                parents.get(skeet["reply_to_id"]), viewer
            )
        return skeets

    async def reset_client(self) -> None:
        """Drop the XRPC client after a transport failure or timeout.

        The next request rebuilds it from the saved session. Requests already
        running keep their own reference and finish normally.
        """
        self.client = None
        self.chat_client = None
        self.service = None

    async def login_with_token(self, params: dict[str, Any]) -> dict[str, Any]:
        handle = (
            params.get("handle")
            or params.get("login")
            or params.get("identifier")
            or params.get("username")
        )
        password = (
            params.get("password")
            or params.get("app_password")
            or params.get("token")
        )
        handle = str(handle or "").strip().lstrip("@")
        password = str(password or "").strip()
        if not handle or not password:
            raise RuntimeError("Enter your ATProto handle and app password.")

        service_param = (
            params.get("service")
            or params.get("pds")
            or params.get("server")
            or params.get("base_url")
            or params.get("service_url")
        )
        service = normalize_service_url(service_param)
        if service is None and not handle.lower().endswith(".bsky.social"):
            # Discover the account's PDS from its DID document so accounts on
            # other providers and self-hosted servers reach the right host.
            service = await discover_service_for_handle(handle)
        service = service or DEFAULT_SERVICE_URL
        log_event("login service", f"{handle}: {service}")

        client = self._new_client(service)
        profile = await client.login(login=handle, password=password)
        session_string = client.export_session_string()
        if session_string:
            save_session_string(session_string)
            self.session_string = session_string
            self._buffered_session = session_string

        self.client = client
        self.service = service
        self.auth_mode = "app_password"
        self.oauth_session = None
        clear_oauth_account()
        # Resolve the chat proxy on first DM use so sign-in stays fast.
        self.chat_client = None
        self.chat_service_override = normalize_chat_did(
            params.get("chat_service") or params.get("chat_did")
        )
        user = serialize_user(profile or await self.my_profile(), await self.viewer_did())
        return {
            "user": user,
            "cookies": {"session": session_string},
            "cookie_count": 1 if session_string else 0,
            "has_session": bool(session_string),
            "service": service,
        }

    async def set_cookies(self, params: Any) -> dict[str, Any]:
        chat_service_param = None
        if isinstance(params, dict):
            chat_service_param = params.get("chat_service") or params.get("chat_did")
        if isinstance(params, dict) and isinstance(params.get("cookies"), (dict, str)):
            params = params["cookies"]
        session_string = session_string_from(params)
        if not session_string:
            raise RuntimeError("No Sunset session string was provided.")
        # Session strings carry the PDS origin; restore it before importing so
        # every XRPC call goes back to the account's own server.
        service = service_from_session_string(session_string) or normalize_service_url(
            params.get("service") if isinstance(params, dict) else None
        )
        client = self._new_client(service)
        await client.login(session_string=session_string)
        self.client = client
        self.service = service
        self.auth_mode = "app_password"
        self.oauth_session = None
        clear_oauth_account()
        self.chat_client = None
        self.chat_service_override = normalize_chat_did(chat_service_param)
        self.session_string = session_string
        user = None
        try:
            user = await self.my_profile()
        except Exception as exc:
            log_event("set_cookies profile", safe_error_text(exc))
        result: dict[str, Any] = {
            "ok": True,
            "cookie_count": 1,
            "has_session": True,
            "cookies": {"session": session_string},
            "service": service or DEFAULT_SERVICE_URL,
        }
        if user:
            result["user"] = user
        return result

    async def load_cookies(self, params: dict[str, Any]) -> dict[str, Any]:
        path_text = params.get("path")
        path = Path(str(path_text)).expanduser() if path_text else SESSION_FILE
        payload = read_json_file(path)
        if payload is None:
            payload = read_json_file(LEGACY_SESSION_FILE)
        session_string = session_string_from(payload)
        if not session_string:
            return {"ok": False, "cookie_count": 0, "has_session": False}
        return await self.set_cookies({"session": session_string})

    async def home_timeline(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        count = clamp_count(params.get("count", 40))
        viewer = await self.viewer_did()
        bookmarks = self.bookmarked_uris()
        response = await client.get_timeline(limit=count, cursor=request_cursor(params))
        # Bluesky's home timeline is chronological. Both app tabs share it.
        result = serialize_feed(response, viewer, bookmarks)
        await self.attach_reply_contexts(result["skeets"], viewer)
        return result

    async def following_timeline(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.home_timeline(params)

    async def bookmarks_method(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        count = clamp_count(params.get("count", 40))
        cursor = request_cursor(params)
        viewer = await self.viewer_did()
        bookmarked = self.bookmarked_uris()
        skeets: list[Any] = []
        next_cursor: str | None = None
        try:
            response = await client.app.bsky.bookmark.get_bookmarks({"limit": count, "cursor": cursor})
            for item in field(response, "bookmarks", []) or []:
                view = field(item, "item", None)
                if view:
                    skeets.append((view, None))
            next_cursor = result_cursor(response)
            for uri, cid in ((field(field(item, "subject"), "uri"), field(field(item, "subject"), "cid")) for item in field(response, "bookmarks", []) or []):
                if uri:
                    bookmarked.add(str(uri))
                    if cid:
                        bookmarked.add(status_id(str(uri), str(cid)))
        except AtProtocolError as exc:
            if not is_method_not_found(exc):
                raise
            uris = load_local_bookmarks()
            fetched = await self.fetch_skeets(uris)
            skeets = [(fetched[uri], None) for uri in uris if uri in fetched]
            next_cursor = None

        skeets = [serialize_skeet(skeet, viewer, bookmarked, reason) for skeet, reason in skeets]
        return {"skeets": skeets, "next_cursor": next_cursor}

    async def search(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        query = str(params.get("query") or params.get("q") or "").strip()
        if not query:
            return {"skeets": [], "users": [], "next_cursor": None}
        count = clamp_count(params.get("count", 40))
        viewer = await self.viewer_did()
        bookmarks = self.bookmarked_uris()
        tab = str(params.get("tab") or "").strip().lower()

        if tab == "people":
            actors = await client.app.bsky.actor.search_actors(
                {"q": query.lstrip("@"), "limit": count, "cursor": request_cursor(params)}
            )
            return {
                "skeets": [],
                "users": [serialize_user(actor, viewer) for actor in field(actors, "actors", []) or []],
                "next_cursor": result_cursor(actors),
            }

        response = await client.app.bsky.feed.search_posts(
            {
                "q": query,
                "limit": count,
                "cursor": request_cursor(params),
                "sort": "top" if tab == "top" else "latest",
            }
        )
        skeets = [
            serialize_skeet(skeet, viewer, bookmarks)
            for skeet in field(response, "posts", []) or []
        ]
        if tab == "media":
            # No server-side media search. Filter search_posts locally, pages
            # can be sparse.
            skeets = [skeet for skeet in skeets if skeet_has_search_media(skeet)]

        users: list[dict[str, Any]] = []
        # The People tab covers actor search. Other tabs skip this extra
        # lookup.
        if tab not in {"top", "latest", "people", "media"} and (query.startswith("@") or "." in query):
            try:
                actors = await client.app.bsky.actor.search_actors({"q": query.lstrip("@"), "limit": 20})
                users = [serialize_user(actor, viewer) for actor in field(actors, "actors", []) or []]
            except Exception as exc:
                log_event("search actors", safe_error_text(exc))

        return {"skeets": skeets, "users": users, "next_cursor": result_cursor(response)}

    async def trends(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        response = await client.app.bsky.unspecced.get_trending_topics()
        trends: list[dict[str, Any]] = []
        for topic in (field(response, "topics", []) or [])[:20]:
            data = to_dict(topic)
            name = str(data.get("display_name") or data.get("topic") or "").strip()
            if not name:
                continue
            trends.append({
                "name": name,
                "topic": str(data.get("topic") or name),
                "link": str(data.get("link") or ""),
                "description": str(data.get("description") or ""),
                "posts_count": 0,
            })
        return {"trends": trends}

    async def lists(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        did = await self.my_did()
        result: list[dict[str, Any]] = []
        seen: set[str] = set()
        try:
            owned = await client.app.bsky.graph.get_lists({"actor": did, "limit": MAX_PAGE_SIZE})
            for item in field(owned, "lists", []) or []:
                serialized = serialize_list(item)
                if serialized["id"] and serialized["id"] not in seen:
                    serialized["is_owner"] = True
                    serialized["is_member"] = True
                    seen.add(serialized["id"])
                    result.append(serialized)
        except Exception as exc:
            log_event("get_lists", safe_error_text(exc))
        try:
            member = await client.app.bsky.graph.get_lists_with_membership(
                {"actor": did, "limit": MAX_PAGE_SIZE}
            )
            for wrapper in field(member, "lists_with_membership", []) or []:
                item = field(wrapper, "list", None)
                serialized = serialize_list(item)
                if serialized["id"] and serialized["id"] not in seen:
                    serialized["is_owner"] = False
                    serialized["is_member"] = True
                    seen.add(serialized["id"])
                    result.append(serialized)
        except Exception as exc:
            log_event("get_lists_with_membership", safe_error_text(exc))
        return {"lists": result}

    async def list_skeets(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        list_id = str(params.get("list_id") or params.get("id") or "").strip()
        if not list_id:
            raise RuntimeError("list_skeets requires a list_id.")
        viewer = await self.viewer_did()
        bookmarks = self.bookmarked_uris()
        response = await client.app.bsky.feed.get_list_feed(
            {
                "list": list_id,
                "limit": clamp_count(params.get("count", 40)),
                "cursor": request_cursor(params),
            }
        )
        result = serialize_feed(response, viewer, bookmarks)
        await self.attach_reply_contexts(result["skeets"], viewer)
        return result

    async def user_lists(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        actor_input = str(
            params.get("did") or params.get("user_id") or params.get("handle") or params.get("actor") or ""
        ).strip().lstrip("@").lower()
        actor = await resolve_actor(client, actor_input)
        viewer = await self.viewer_did()
        is_self = bool(viewer and viewer == actor)
        result: list[dict[str, Any]] = []
        seen: set[str] = set()

        def append_list(item: Any, is_owner: bool) -> None:
            serialized = serialize_list(item)
            list_id = serialized.get("id") or ""
            if not list_id or list_id in seen:
                return
            serialized["is_owner"] = is_owner
            serialized["is_member"] = False
            seen.add(list_id)
            result.append(serialized)

        try:
            owned = await client.app.bsky.graph.get_lists({
                "actor": actor,
                "limit": MAX_PAGE_SIZE,
                "purposes": query_purposes(),
                "cursor": request_cursor(params),
            })
            for item in field(owned, "lists", []) or []:
                append_list(item, is_owner=is_self)
        except Exception as exc:
            log_event("get_lists for user", safe_error_text(exc))

        try:
            member = await client.app.bsky.graph.get_lists_with_membership({
                "actor": actor,
                "limit": MAX_PAGE_SIZE,
                "purposes": query_purposes(),
                "cursor": request_cursor(params),
            })
            for wrapper in field(member, "lists_with_membership", []) or []:
                append_list(field(wrapper, "list", None), is_owner=False)
        except Exception as exc:
            log_event("get_lists_with_membership for user", safe_error_text(exc))

        return {"lists": result, "next_cursor": result_cursor(member) if 'member' in locals() else None}

    async def list_management_lists(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        target_input = str(
            params.get("did") or params.get("user_id") or params.get("handle") or ""
        ).strip().lstrip("@").lower()
        target_did = await resolve_actor(client, target_input) if target_input else ""
        repo = await self.my_did()

        member_by_list: set[str] = set()
        cursor: str | None = None
        while True:
            page = await client.app.bsky.graph.listitem.list(
                repo=repo, limit=MAX_PAGE_SIZE, cursor=cursor
            )
            for uri, raw in (getattr(page, "records", {}) or {}).items():
                item = to_dict(raw)
                if target_did and str(item.get("subject") or "") == target_did:
                    member_by_list.add(str(item.get("list") or ""))
            cursor = result_cursor(page)
            if not cursor:
                break

        result: list[dict[str, Any]] = []
        cursor = request_cursor(params)
        while True:
            response = await client.app.bsky.graph.get_lists({
                "actor": repo,
                "limit": MAX_PAGE_SIZE,
                "purposes": query_purposes(),
                "cursor": cursor,
            })
            for item in field(response, "lists", []) or []:
                serialized = serialize_list(item)
                serialized["is_owner"] = True
                serialized["is_member"] = serialized.get("id") in member_by_list
                result.append(serialized)
            cursor = result_cursor(response)
            if not cursor:
                break
        return {"lists": result}

    async def list_create(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        name = str(params.get("name") or "").strip()
        if not name:
            raise RuntimeError("list_create requires a name.")
        description = str(params.get("description") or "").strip() or None
        record = models.AppBskyGraphList.Record(
            name=name,
            purpose=purpose_for_record(params.get("purpose") or "curatelist"),
            description=description,
            created_at=utc_now(),
        )
        response = await client.app.bsky.graph.list.create(
            repo=await self.my_did(), record=record
        )
        uri = str(field(response, "uri") or "")
        serialized: dict[str, Any] = {"id": uri, "name": name, "description": description or ""}
        try:
            detail = await client.app.bsky.graph.get_list({"list": uri})
            serialized = serialize_list(field(detail, "list", None) or serialized)
        except Exception as exc:
            log_event("hydrate created list", safe_error_text(exc))
        serialized["id"] = serialized.get("id") or uri
        serialized["is_owner"] = True
        return {"list": serialized}

    async def list_delete(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        list_uri = str(params.get("list_id") or params.get("id") or "").strip()
        repo, rkey = list_repo_rkey(list_uri)
        await client.app.bsky.graph.list.delete(repo=repo, rkey=rkey)
        return {"ok": True}

    async def _find_listitem_uris(
        self,
        client: AsyncClient,
        repo: str,
        list_uri: str,
        subject_did: str,
    ) -> list[str]:
        matches: list[str] = []
        cursor: str | None = None
        while True:
            page = await client.app.bsky.graph.listitem.list(
                repo=repo, limit=MAX_PAGE_SIZE, cursor=cursor
            )
            for uri, raw in (getattr(page, "records", {}) or {}).items():
                item = to_dict(raw)
                if (
                    str(item.get("list") or "") == list_uri
                    and str(item.get("subject") or "") == subject_did
                ):
                    matches.append(str(uri))
            cursor = result_cursor(page)
            if not cursor:
                return matches

    async def list_add_member(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        list_uri = str(params.get("list_id") or "").strip()
        if not list_uri:
            raise RuntimeError("list_add_member requires a list_id.")
        subject = await resolve_actor(
            client,
            params.get("did") or params.get("user_id") or params.get("handle"),
        )
        repo = await self.my_did()
        existing = await self._find_listitem_uris(client, repo, list_uri, subject)
        if existing:
            return {"ok": True, "already_member": True}
        record = models.AppBskyGraphListitem.Record(
            list=list_uri, subject=subject, created_at=utc_now()
        )
        response = await client.app.bsky.graph.listitem.create(repo=repo, record=record)
        return {"ok": True, "uri": str(field(response, "uri") or "")}

    async def list_remove_member(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        list_uri = str(params.get("list_id") or "").strip()
        if not list_uri:
            raise RuntimeError("list_remove_member requires a list_id.")
        subject = await resolve_actor(
            client,
            params.get("did") or params.get("user_id") or params.get("handle"),
        )
        repo = await self.my_did()
        removed = 0
        for uri in await self._find_listitem_uris(client, repo, list_uri, subject):
            rkey = parse_uri(uri).get("rkey") or ""
            if rkey:
                await client.app.bsky.graph.listitem.delete(repo=repo, rkey=rkey)
                removed += 1
        return {"ok": True, "removed": removed}

    async def list_members(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        list_uri = str(params.get("list_id") or "").strip()
        if not list_uri:
            raise RuntimeError("list_members requires a list_id.")
        viewer = await self.viewer_did()
        response = await client.app.bsky.graph.get_list({
            "list": list_uri,
            "limit": clamp_count(params.get("count", 50)),
            "cursor": request_cursor(params),
        })
        users = [
            serialize_user(field(item, "subject"), viewer)
            for item in field(response, "items", []) or []
        ]
        return {"users": users, "next_cursor": result_cursor(response)}

    async def profile_user(self, params: dict[str, Any]) -> dict[str, Any]:
        """Fast profile header lookup: follow state and basic account data only.

        The full `profile` method also waits on the website record, the skeet
        feed and extra details. Swift uses this method first so the Follow
        button reflects the server immediately while those load separately.
        """
        client = await self.ensure_client()
        handle = str(params.get("handle") or params.get("user_id") or params.get("actor") or "").strip()
        if not handle:
            handle = await self.my_did()
        actor = await resolve_actor(client, handle)
        account = await client.get_profile(actor)
        viewer = await self.viewer_did()
        return {"user": serialize_user(account, viewer)}

    async def profile(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        handle = str(params.get("handle") or params.get("user_id") or params.get("actor") or "").strip()
        if not handle:
            handle = await self.my_did()
        actor = await resolve_actor(client, handle)
        account = await client.get_profile(actor)
        website = ""
        try:
            record = await client.app.bsky.actor.profile.get(repo=actor, rkey="self")
            value = to_dict(field(record, "value", None))
            candidate = str(value.get("website") or "").strip()
            if candidate.startswith(("http://", "https://")):
                website = candidate
        except Exception as exc:
            log_event("profile website", safe_error_text(exc))
        viewer = await self.viewer_did()
        result: dict[str, Any] = {
            # `get_profile` already includes the viewer's followed_by boolean.
            # `serialize_user` reads it, so no extra graph call is needed.
            "user": serialize_user(account, viewer, website=website)
        }

        # `profile` returns the account and the selected profile feed. Keep
        # that contract and reuse the tab mapping below.
        if params.get("skeet_type") is not None or params.get("count") is not None:
            try:
                feed = await self.profile_skeets({**params, "handle": handle or actor})
                result.update(feed)
            except Exception as exc:
                log_event("profile feed", safe_error_text(exc))
                result.update({"skeets": [], "next_cursor": None})
        return result

    async def set_pinned_post(self, params: dict[str, Any]) -> dict[str, Any]:
        """Pin one of the current account's Skeets to its Bluesky profile.

        An empty URI clears the pin. The profile record is read first so all
        existing fields are preserved and the CID is used as a compare-and-swap
        guard against clobbering a concurrent profile edit.
        """
        client = await self.ensure_client()
        did = await self.my_did()
        uri = str(params.get("uri") or "").strip()
        pinned = None
        if uri:
            rkey = uri.rsplit("/", 1)[-1].strip()
            if not rkey:
                raise RuntimeError("Invalid Skeet link for pinning.")
            post = await client.com.atproto.repo.get_record(
                {
                    "repo": did,
                    "collection": "app.bsky.feed.post",
                    "rkey": rkey,
                }
            )
            cid = str(field(post, "cid", "") or "")
            if not cid:
                raise RuntimeError("Could not resolve that Skeet for pinning.")
            pinned = models.ComAtprotoRepoStrongRef.Main(uri=uri, cid=cid)

        profile = await client.app.bsky.actor.profile.get(repo=did, rkey="self")
        value = field(profile, "value", None)
        if hasattr(value, "model_copy"):
            updated = value.model_copy(update={"pinned_post": pinned}, deep=True)
        else:
            updated_dict = to_dict(value)
            updated_dict.pop("py_type", None)
            if pinned is not None:
                updated_dict["pinned_post"] = pinned
            else:
                updated_dict.pop("pinned_post", None)
            updated = models.AppBskyActorProfile.Record(**updated_dict)

        await client.com.atproto.repo.put_record(
            {
                "repo": did,
                "collection": "app.bsky.actor.profile",
                "rkey": "self",
                "record": updated,
                "swap_record": field(profile, "cid", None),
            }
        )
        return {"pinned": bool(uri), "uri": uri}

    async def user(self, params: dict[str, Any]) -> dict[str, Any]:
        return await self.profile(params)

    async def profile_connections(self, params: dict[str, Any]) -> dict[str, Any]:
        """List a profile's followers or follows using ATProto graph queries."""
        client = await self.ensure_client()
        handle = str(
            params.get("handle") or params.get("user_id") or params.get("actor") or ""
        ).strip()
        if not handle:
            handle = await self.my_did()
        actor = await resolve_actor(client, handle)
        tab = str(params.get("tab") or "followers").strip().lower()
        following_only = as_bool(params.get("following_only")) or tab == "followersyouknow"
        viewer = await self.viewer_did()
        count = clamp_count(params.get("count", 40))
        cursor = request_cursor(params)
        force = as_bool(params.get("force"))

        if tab in {"onlists", "blockedby"}:
            return await self.public_connections(client, actor, viewer, tab, count, cursor, force)

        if tab == "following":
            response = await client.app.bsky.graph.get_follows(
                {"actor": actor, "limit": count, "cursor": cursor}
            )
            actors = field(response, "follows", []) or []
            profiles = await self.hydrate_connection_relationships(viewer, actors)
            users = [serialize_user(profile, viewer) for profile in profiles]
            return {"users": users, "next_cursor": result_cursor(response)}

        # Plain followers use a single-page fetch.
        if not following_only:
            response = await client.app.bsky.graph.get_followers(
                {"actor": actor, "limit": count, "cursor": cursor}
            )
            actors = field(response, "followers", []) or []
            profiles = await self.hydrate_connection_relationships(viewer, actors)
            users = [serialize_user(profile, viewer) for profile in profiles]
            return {"users": users, "next_cursor": result_cursor(response)}

        # Followers you know: intersect the viewer's follows with the target's
        # followers. One follow fetch avoids a getRelationships call per page.
        following_dids = await viewer_following_dids(
            client, viewer, max_pages=30, limit=100
        )
        if not following_dids:
            return {"users": [], "next_cursor": None}

        users: list[dict[str, Any]] = []
        next_cursor: str | None = cursor
        pages = 0
        while True:
            response = await client.app.bsky.graph.get_followers(
                {"actor": actor, "limit": count, "cursor": next_cursor}
            )
            for profile in field(response, "followers", []) or []:
                item = to_dict(profile)
                did = str(item.get("did") or item.get("id") or "")
                if did not in following_dids:
                    continue
                viewer_state = to_dict(item.get("viewer"))
                viewer_state["following"] = True
                item["viewer"] = viewer_state
                users.append(serialize_user(item, viewer))
            next_cursor = result_cursor(response)
            pages += 1
            if len(users) >= count or not next_cursor or pages >= 30:
                break
        return {"users": users[:count], "next_cursor": next_cursor}

    async def follower_ids(self, params: dict[str, Any]) -> dict[str, Any]:
        """Bounded DID-only follower snapshot via app.bsky.graph.getFollowers.

        Local observation only. A capped/partial page walk never authorizes
        anything and is reported with complete=False so Swift skips diffs.
        """
        client = await self.ensure_client()
        actor_input = str(
            params.get("actor") or params.get("did") or params.get("handle") or ""
        ).strip()
        if not actor_input:
            actor_input = await self.my_did()
        actor = await resolve_actor(client, actor_input)
        if not actor.startswith("did:"):
            raise RuntimeError("follower_ids requires a DID actor.")

        max_ids = min(
            FOLLOWER_SNAPSHOT_MAX_IDS,
            max(1, as_int(params.get("max_ids") or FOLLOWER_SNAPSHOT_MAX_IDS, FOLLOWER_SNAPSHOT_MAX_IDS)),
        )
        max_pages = min(
            FOLLOWER_SNAPSHOT_MAX_PAGES,
            max(1, as_int(params.get("max_pages") or FOLLOWER_SNAPSHOT_MAX_PAGES, FOLLOWER_SNAPSHOT_MAX_PAGES)),
        )
        deadline_ms = min(
            FOLLOWER_SNAPSHOT_DEADLINE_MS,
            max(1_000, as_int(params.get("deadline_ms") or FOLLOWER_SNAPSHOT_DEADLINE_MS, FOLLOWER_SNAPSHOT_DEADLINE_MS)),
        )

        started = time.monotonic()
        cursor = request_cursor(params)
        ids: list[str] = []
        seen: set[str] = set()
        pages = 0
        complete = True

        while pages < max_pages:
            if (time.monotonic() - started) * 1000 >= deadline_ms:
                complete = False
                break
            response = await client.app.bsky.graph.get_followers(
                {"actor": actor, "limit": FOLLOWER_SNAPSHOT_PAGE_SIZE, "cursor": cursor}
            )
            profiles = field(response, "followers", []) or []
            pages += 1
            for profile in profiles:
                did = str(field(profile, "did", "") or "")
                if did.startswith("did:") and did not in seen:
                    seen.add(did)
                    ids.append(did)

            cursor = result_cursor(response)
            if not profiles or not cursor:
                complete = not cursor
                break
            if len(ids) >= max_ids or pages >= max_pages:
                complete = False
                break

        return {
            "actor": actor,
            "ids": ids[:max_ids],
            "next_cursor": cursor if not complete else None,
            "complete": complete,
            "page_count": pages,
            "elapsed_ms": int((time.monotonic() - started) * 1000),
        }

    async def public_connections(
        self,
        client: AsyncClient,
        actor: str,
        viewer: str | None,
        tab: str,
        count: int,
        cursor: str | None,
        force: bool = False,
    ) -> dict[str, Any]:
        """Public list/block lookups for the profile connections tabs.

        Both tabs come from Skylens' public reverse index. Every failure is
        surfaced as a partial result; no result here changes moderation state
        or grants access to anything.
        """
        page_size = max(1, min(50, count))
        kind = tab
        url = skylens_list_url(kind, actor, cursor, page_size)
        payload = await fetch_public_json(
            url,
            f"skylens:{kind}:{actor}:{cursor or ''}:{page_size}",
            "Skylens",
            force=force,
        )
        available = bool(payload["available"])
        error = payload.get("error")
        partial = not available
        total: int | None = None
        next_cursor: str | None = None
        entries: list[dict[str, Any]] = []

        data = payload.get("data")
        if available and isinstance(data, dict):
            records = list(data.get("records") or [])
            entries = [serialize_skylens_record(record, tab) for record in records]
            next_cursor = str(data.get("cursor")) if data.get("cursor") else None
            total = as_int(data.get("total"), 0)
            gone = as_int(data.get("gone"), 0)
            partial = bool(gone) or any(entry.get("status") for entry in entries)
            if gone:
                error = f"{gone} record(s) belong to unavailable accounts."
        elif available:
            available = False
            partial = True
            error = "Skylens returned an unexpected response."

        entries = entries[:page_size]
        if entries:
            entries = await hydrate_public_entries(client, entries, viewer)

        return {
            "items": entries,
            "next_cursor": next_cursor,
            "total": total,
            "source": "Skylens",
            "available": available,
            "partial": partial,
            "error": error,
        }

    async def account_details(self, params: dict[str, Any]) -> dict[str, Any]:
        """Account facts for the About page from ATProto and public PLC data.

        List and block relationships are handled on the profile connections
        tabs. This payload keeps the historical relationship fields for cache
        compatibility while adding public identity history.
        """
        client = await self.ensure_client()
        handle = str(
            params.get("handle") or params.get("actor") or params.get("did") or ""
        ).strip()
        if not handle:
            handle = await self.my_did()
        actor = await resolve_actor(client, handle)
        viewer = await self.viewer_did()
        force = as_bool(params.get("force"))

        profile = await client.get_profile(actor)
        profile_dict = to_dict(profile)
        did = str(profile_dict.get("did") or actor)
        viewer_state = to_dict(profile_dict.get("viewer"))

        async def summarize_block_list_uri(uri: Any) -> dict[str, Any]:
            """Hydrate the list URI returned by get_relationships for display."""
            uri_text = str(uri or "").strip()
            if not uri_text:
                return {}
            list_item: Any = uri_text
            try:
                detail = await client.app.bsky.graph.get_list({"list": uri_text})
                list_item = field(detail, "list", None) or uri_text
            except Exception as exc:
                log_event("account block list", safe_error_text(exc))
            summary = serialize_list_summary(list_item, is_member=True)
            summary["id"] = summary.get("id") or uri_text
            summary["name"] = summary.get("name") or "Block list"
            return summary

        viewer_list_block = viewer_state.get("blocking_by_list")
        initial_viewer_list_blocks: list[dict[str, Any]] = []
        if viewer_list_block:
            initial_viewer_list_blocks.append(
                serialize_list_summary(viewer_list_block, is_member=True)
            )

        result: dict[str, Any] = {
            "user": serialize_user(profile, viewer),
            "did": did,
            "handle": str(profile_dict.get("handle") or handle).lstrip("@"),
            "created_at": iso_string(profile_dict.get("created_at")),
            "is_self": bool(viewer and did == viewer),
            "labels": [],
            "lists_with_membership": [],
            "owned_lists": [],
            "blocked_by_viewer": bool(viewer_state.get("blocking")),
            "viewer_blocks_account": bool(
                viewer_state.get("blocking") or viewer_list_block
            ),
            "account_blocks_viewer": bool(viewer_state.get("blocked_by")),
            "viewer_blocks_account_via_list": initial_viewer_list_blocks,
            "account_blocks_viewer_via_list": [],
            "joined_at": iso_string(profile_dict.get("created_at")),
            "last_active_at": "",
            "handle_history": [],
            "pds_history": [],
            "current_pds": "",
            "history_available": False,
            "history_source": "",
            "history_error": "",
        }
        inline_labels = field(profile_dict, "labels", []) or []
        seen_labels: set[tuple[str, str, str]] = set()
        for label in inline_labels:
            item = serialize_label(label)
            key = (item["value"], item["source"], item["uri"])
            if key not in seen_labels:
                seen_labels.add(key)
                result["labels"].append(item)

        # Relationships only matter between two different actors.
        if viewer and did != viewer:
            try:
                rel_response = await client.app.bsky.graph.get_relationships(
                    {"actor": did, "others": [viewer]}
                )
                relationships = field(rel_response, "relationships", []) or []
                if relationships:
                    rel = to_dict(relationships[0])
                    # `actor` is the viewed account and `others` is the viewer.
                    # `followed_by` means the viewer follows them, `following` the reverse.
                    result["user"]["is_following"] = bool(rel.get("followed_by"))
                    result["user"]["is_followed_by"] = bool(rel.get("following"))
                    result["account_blocks_viewer"] = bool(rel.get("blocking")) or bool(
                        rel.get("blocking_by_list")
                    )
                    result["viewer_blocks_account"] = bool(rel.get("blocked_by")) or bool(
                        rel.get("blocked_by_list")
                    )
                    result["blocked_by_viewer"] = result["viewer_blocks_account"]
                    blocking_list = rel.get("blocking_by_list")
                    blocked_by_list = rel.get("blocked_by_list")
                    result["account_blocks_viewer_via_list"] = []
                    result["viewer_blocks_account_via_list"] = []
                    if blocking_list:
                        result["account_blocks_viewer_via_list"].append(
                            await summarize_block_list_uri(blocking_list)
                        )
                    if blocked_by_list:
                        result["viewer_blocks_account_via_list"].append(
                            await summarize_block_list_uri(blocked_by_list)
                        )
            except Exception as exc:
                log_event("account relationship", safe_error_text(exc))

        try:
            lists_response = await client.app.bsky.graph.get_lists_with_membership(
                {
                    "actor": did,
                    "limit": MAX_PAGE_SIZE,
                    "purposes": ["modlist", "curatelist"],
                }
            )
            for item in field(lists_response, "lists_with_membership", []) or []:
                list_data = field(item, "list", None)
                result["lists_with_membership"].append(
                    serialize_list_summary(list_data, is_member=bool(to_dict(field(item, "list_item", None))))
                )
        except Exception as exc:
            log_event("account list membership", safe_error_text(exc))

        try:
            owned_response = await client.app.bsky.graph.get_lists(
                {
                    "actor": did,
                    "limit": MAX_PAGE_SIZE,
                    "purposes": ["modlist", "curatelist"],
                }
            )
            for item in field(owned_response, "lists", []) or []:
                result["owned_lists"].append(serialize_list_summary(item, is_member=False))
        except Exception as exc:
            log_event("account owned lists", safe_error_text(exc))

        try:
            label_response = await client.com.atproto.label.query_labels(
                {"uri_patterns": [f"at://{did}/*"], "limit": MAX_PAGE_SIZE}
            )
            for label in field(label_response, "labels", []) or []:
                item = serialize_label(label)
                key = (item["value"], item["source"], item["uri"])
                if key not in seen_labels:
                    seen_labels.add(key)
                    result["labels"].append(item)
        except Exception as exc:
            log_event("account labels", safe_error_text(exc))

        # Identity history comes from PLC, not the Bluesky AppView. Falls
        # back to the AppView creation date.
        if did.startswith("did:plc:"):
            audit = await fetch_public_json(
                f"{PLC_BASE}/{did}/log/audit",
                f"plc-audit:{did}",
                "PLC directory",
                force=force,
            )
            if audit["available"] and isinstance(audit["data"], list):
                history = parse_plc_audit(audit["data"])
                result["handle_history"] = history["handles"]
                result["pds_history"] = history["pdses"]
                if history["joined_at"]:
                    result["joined_at"] = history["joined_at"]
                result["history_available"] = True
                result["history_source"] = "PLC directory"
            else:
                result["history_error"] = str(audit.get("error") or "PLC history is unavailable.")

            document = await fetch_public_json(
                f"{PLC_BASE}/{did}",
                f"plc-doc:{did}",
                "PLC directory",
                force=force,
            )
            if document["available"] and isinstance(document["data"], dict):
                result["current_pds"] = current_pds_from_doc(document["data"])
            elif not result["history_error"]:
                result["history_error"] = str(document.get("error") or "Current PDS is unavailable.")
        else:
            result["history_error"] = "Identity history is only published for did:plc accounts."

        if result["is_self"]:
            try:
                blocks_response = await client.app.bsky.graph.get_blocks(
                    {"limit": MAX_PAGE_SIZE}
                )
                result["blocked_accounts"] = [
                    serialize_user(item, viewer)
                    for item in field(blocks_response, "blocks", []) or []
                ]
            except Exception as exc:
                log_event("account own blocks", safe_error_text(exc))

        # Best-effort last active from the newest post or reply.
        # `posts_with_replies` covers both in one request.
        try:
            recent = await client.app.bsky.feed.get_author_feed(
                {"actor": did, "filter": "posts_with_replies", "limit": 1}
            )
            feed_items = list(field(recent, "feed", []) or [])
            if feed_items:
                post = to_dict(field(feed_items[0], "post", feed_items[0]))
                created = post.get("created_at") or post.get("indexed_at")
                result["last_active_at"] = iso_string(created)
        except Exception as exc:
            log_event("account last active", safe_error_text(exc))

        return result

    async def skeets(self, params: dict[str, Any]) -> dict[str, Any]:
        """Alias used by some callers for a profile's skeet feed."""
        return await self.profile_skeets(params)

    async def profile_skeets(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        handle = str(params.get("handle") or params.get("user_id") or params.get("actor") or "").strip()
        if not handle:
            handle = await self.my_did()
        actor = await resolve_actor(client, handle)
        tab = str(params.get("skeet_type") or params.get("filter") or "skeets").lower()
        viewer = await self.viewer_did()
        bookmarks = self.bookmarked_uris()
        count = clamp_count(params.get("count", 40))
        cursor = request_cursor(params)

        if tab in {"likes", "liked"}:
            my_did = await self.my_did()
            if actor != my_did:
                raise RuntimeError(UNSUPPORTED_LIKES_TAB)
            response = await client.app.bsky.feed.get_actor_likes(
                {"actor": actor, "limit": count, "cursor": cursor}
            )
            return serialize_feed(response, viewer, bookmarks)

        filter_name = "posts_no_replies"
        skeet_filter = None
        limit = count

        if tab in {"reskeets", "reskeet", "reposts"}:
            # Author feeds include reposts in every filter, so fetch more and
            # keep only the repost entries.
            skeet_filter = lambda skeet: bool(skeet.get("is_reskeet"))
            limit = min(MAX_PAGE_SIZE, count * 3)
        elif tab in {"replies", "reply", "thread"}:
            filter_name = "posts_with_replies"
        elif tab in {"media", "photos", "videos"}:
            filter_name = "posts_with_media"

        response = await client.app.bsky.feed.get_author_feed(
            {
                "actor": actor,
                "filter": filter_name,
                "limit": limit,
                "cursor": cursor,
            }
        )
        result = serialize_feed(response, viewer, bookmarks, skeet_filter)
        if tab in {"replies", "reply", "thread"}:
            result["skeets"] = [
                skeet
                for skeet in await self.attach_reply_contexts(result["skeets"], viewer)
                if skeet.get("reply_to_id")
            ]
        return result

    async def skeet_detail(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        skeet_id = str(params.get("skeet_id") or params.get("id") or "").strip()
        if not skeet_id:
            raise RuntimeError("skeet_detail requires a skeet_id.")
        viewer = await self.viewer_did()
        bookmarks = self.bookmarked_uris()
        uri, _cid, _skeet = await resolve_skeet(client, skeet_id, viewer)
        response = await client.get_post_thread(
            uri, depth=6, parent_height=DETAIL_ANCESTOR_LIMIT
        )
        thread = field(response, "thread", None)
        main_skeet = thread_view_post(thread)
        main_serialized = (
            serialize_skeet(main_skeet, viewer, bookmarks)
            if main_skeet is not None
            else blocked_thread_skeet(thread)
        )
        if main_serialized is None:
            raise RuntimeError("That Bluesky skeet is no longer available.")

        # `parent_height` returns every ancestor, newest first. Serialize them
        # oldest first so the detail view can walk `reply_to_id`. A blocked
        # node keeps its URI so a local saved copy can fill in the content.
        ancestors_serialized: list[dict[str, Any]] = []
        nearest_parent_post: dict[str, Any] | None = None
        ancestor_node = to_dict(thread)
        while len(ancestors_serialized) < DETAIL_ANCESTOR_LIMIT:
            parent_node = field(ancestor_node, "parent", None)
            if not parent_node:
                break
            parent_post = thread_view_post(parent_node)
            if parent_post is not None:
                if nearest_parent_post is None:
                    nearest_parent_post = parent_post
                ancestors_serialized.append(
                    serialize_skeet(parent_post, viewer, bookmarks)
                )
            else:
                blocked = blocked_thread_skeet(parent_node)
                if blocked is None:
                    break
                ancestors_serialized.append(blocked)
            ancestor_node = to_dict(parent_node)
        ancestors_serialized.reverse()

        # Ancestors already contain their parents in this list, so build each
        # reply_context locally instead of fetching it again. This makes the
        # "replying to" card show up immediately in the detail ancestor rows.
        ancestors_by_id = {
            str(item.get("id") or ""): item
            for item in ancestors_serialized
            if item.get("id")
        }
        for item in ancestors_serialized:
            parent_id = str(item.get("reply_to_id") or "")
            if parent_id and parent_id in ancestors_by_id:
                item["reply_context"] = embedded_skeet_dict(
                    ancestors_by_id[parent_id]
                )

        reply_posts: list[dict[str, Any]] = []

        def collect_replies(value: Any, depth: int = 0) -> None:
            if depth > 4 or len(reply_posts) >= 200:
                return
            node = to_dict(value)
            for reply_node in node.get("replies") or []:
                reply_post = thread_view_post(reply_node)
                if reply_post is not None and len(reply_posts) < 200:
                    reply_posts.append(reply_post)
                collect_replies(reply_node, depth + 1)

        collect_replies(thread)
        offset = as_int(params.get("cursor"), 0)
        offset = max(0, offset)
        page_posts = reply_posts[offset : offset + REPLY_PAGE_SIZE]
        page = [
            serialize_skeet(reply_post, viewer, bookmarks)
            for reply_post in page_posts
        ]
        # Each reply's parent is the main post or another reply in this thread.
        thread_posts = {
            str(post["uri"]): post
            for post in [main_skeet, *reply_posts]
            if post and post.get("uri")
        }
        await self.attach_reply_contexts(page, viewer, known=thread_posts)
        next_offset = offset + REPLY_PAGE_SIZE

        # Action state for every reply in the thread, not just the current
        # page. Swift uses this to refresh likes, reskeets and reply counts on
        # replies that are already cached locally.
        def reply_action_state(reply_post: dict[str, Any]) -> dict[str, Any]:
            reply_viewer = to_dict(reply_post.get("viewer"))
            return {
                "id": str(reply_post.get("uri") or ""),
                "reply_count": as_int(reply_post.get("reply_count")),
                "reply_disabled": as_bool(reply_viewer.get("reply_disabled")),
                "reskeet_count": as_int(reply_post.get("repost_count")),
                "like_count": as_int(reply_post.get("like_count")),
                "bookmark_count": as_int(reply_post.get("bookmark_count")),
                "is_liked": bool(reply_viewer.get("like")),
                "is_reskeeted": bool(reply_viewer.get("repost")),
                "is_bookmarked": bool(reply_viewer.get("bookmarked"))
                or str(reply_post.get("uri") or "") in bookmarks,
            }

        reply_ids = [
            str(reply_post.get("uri") or "")
            for reply_post in reply_posts
            if reply_post.get("uri")
        ]
        reply_states = [
            reply_action_state(reply_post) for reply_post in reply_posts
        ]

        if not ancestors_serialized and main_serialized.get("reply_to_id"):
            parent_uri = str(main_serialized["reply_to_id"])
            parents = await self.fetch_skeets([parent_uri])
            parent = parents.get(parent_uri)
            if parent:
                ancestors_serialized = [serialize_skeet(parent, viewer, bookmarks)]
                main_serialized["reply_context"] = embedded_skeet(parent, viewer)

        if nearest_parent_post is not None:
            if not main_serialized.get("reply_to_id"):
                main_serialized["reply_to_id"] = str(
                    nearest_parent_post.get("uri") or ""
                ) or None
            if main_serialized.get("reply_context") is None:
                main_serialized["reply_context"] = embedded_skeet(
                    nearest_parent_post, viewer
                )

        return {
            "skeet": main_serialized,
            "ancestors": ancestors_serialized,
            "replies": page,
            # A capped response cannot prove that cached replies disappeared,
            # so Swift only marks deleted rows when the ID list is complete.
            "replies_truncated": len(reply_posts) >= 200,
            "reply_ids": reply_ids,
            "reply_states": reply_states,
            "next_cursor": str(next_offset) if next_offset < len(reply_posts) else None,
        }

    async def notifications(self, params: dict[str, Any]) -> dict[str, Any]:
        try:
            return await self._notifications_grouped(params)
        except Exception as exc:
            log_event("grouped notifications", safe_error_text(exc))
            return await self._notifications_legacy(params)

    async def _notifications_grouped(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        count = clamp_count(params.get("count", 40))
        requested_filter = notification_filter_name(params)
        fetch_count = count if requested_filter == "all" else MAX_PAGE_SIZE
        viewer = await self.viewer_did()
        bookmarks = self.bookmarked_uris()
        response = await client.app.bsky.notification.get_grouped_notifications(
            {"limit": fetch_count, "cursor": request_cursor(params)}
        )

        groups = list(field(response, "groups", []) or [])
        related: dict[str, dict[str, Any]] = {}
        for view in field(response, "related_views", []) or []:
            view_data = to_dict(view)
            # Standalone profile views carry did and handle directly. Post
            # views keep the author under `author`.
            profile = view_data if view_data.get("handle") else to_dict(view_data.get("author"))
            did = str(profile.get("did") or "")
            if did:
                related[did] = profile

        post_uris: list[str] = []
        group_data = [to_dict(group) for group in groups]
        for notification in group_data:
            kind_data = to_dict(notification.get("kind") or {})
            for uri in grouped_notification_posts(kind_data):
                if uri not in post_uris:
                    post_uris.append(uri)
            # Reply notifications put the reply in `post` and the parent in
            # `parent`. Fetch both to show the reply with compact context.
            if grouped_notification_kind(
                str(kind_data.get("py_type") or "")
            ) == "reply":
                parent_uri = field(kind_data, "parent", None)
                if parent_uri and str(parent_uri) not in post_uris:
                    post_uris.append(str(parent_uri))
        skeets = await self.fetch_skeets(post_uris)
        for skeet in skeets.values():
            # fetch_skeets returns PostView models, not dicts.
            author = to_dict(field(skeet, "author", None))
            author_did = str(author.get("did") or author.get("id") or "")
            if author_did and author_did not in related:
                related[author_did] = author

        items: list[dict[str, Any]] = []
        for notification in group_data:
            data = notification
            kind_data = to_dict(data.get("kind") or {})
            type_name = str(kind_data.get("py_type") or data.get("py_type") or "")
            kind = grouped_notification_kind(type_name)
            posts = grouped_notification_posts(kind_data)
            actors: list[dict[str, Any]] = []
            for did in grouped_notification_dids(kind_data):
                profile = related.get(did) or {
                    "did": did,
                    "handle": did,
                    "display_name": did,
                }
                # Some related views are already serialized by `serialize_user`.
                # Keep them as is instead of flattening again.
                if "profile_image_url" in profile:
                    actors.append(profile)
                else:
                    actors.append(serialize_user(profile, viewer))
            if not actors:
                actors.append(serialize_user(
                    {
                        "did": "",
                        "handle": "unknown",
                        "display_name": "Unknown account",
                    },
                    viewer,
                ))
            if not notification_matches_filter(
                type_name,
                "",
                requested_filter,
                is_from_followed=any(bool(actor.get("is_following")) for actor in actors),
            ):
                continue

            group_id = str(data.get("id") or "")
            if not group_id:
                continue
            bucket = notification_bucket(data.get("indexed_at"))
            legacy_subjects = posts or ["viewer"]
            source_ids = [group_id] + [
                notification_group_id(kind, bucket, subject) for subject in legacy_subjects
            ]
            source_ids = list(dict.fromkeys(source_ids))
            primary_subject = skeets.get(posts[0]) if posts else None
            # `post` is the incoming reply and `parent` is the skeet it answers.
            # Use `post` for both the card and the reply body.
            if kind == "reply" and posts:
                primary_subject = skeets.get(posts[0]) or primary_subject
            primary_payload = (
                serialize_skeet(primary_subject, viewer, bookmarks)
                if primary_subject is not None
                else None
            )
            # One server-side group can cover several posts. Keep every
            # subject so the row opens a timeline, not a single card.
            grouped_payloads = [
                primary_payload if index == 0 and primary_payload is not None
                else serialize_skeet(skeets[uri], viewer, bookmarks)
                for index, uri in enumerate(posts)
                if skeets.get(uri) is not None
            ]
            reply_text = ""
            reply_context: dict[str, Any] | None = None
            if kind == "reply":
                # Grouped notifications hold raw post views, so the reply text
                # is nested in `record`. Fall back to the serialized post.
                if primary_subject is not None:
                    record = to_dict(field(primary_subject, "record", {}))
                    reply_text = str(
                        record.get("text")
                        or field(primary_subject, "text", "")
                        or (primary_payload or {}).get("text")
                        or ""
                    )
                parent_uri = field(kind_data, "parent", None)
                if parent_uri:
                    reply_context = embedded_skeet(skeets.get(str(parent_uri)), viewer)

            items.append({
                "id": group_id,
                "from_user": actors[0],
                "from_users": actors,
                "source_ids": source_ids,
                "type": kind,
                "message": grouped_notification_message(
                    type_name,
                    [str(actor.get("handle") or "") for actor in actors],
                    as_int(data.get("count")) or len(actors),
                    len(posts),
                ),
                "timestamp_ms": iso_to_ms(data.get("indexed_at")),
                "is_read": as_bool(data.get("is_read")),
                "skeet": primary_payload,
                "reply_text": reply_text,
                "reply_context": reply_context,
                "grouped_skeets": grouped_payloads if len(grouped_payloads) > 1 else [],
            })

        return {
            "notifications": collapse_single_actor_notifications(items),
            "next_cursor": result_cursor(response),
        }

    async def _notifications_legacy(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        count = clamp_count(params.get("count", 40))
        requested_filter = notification_filter_name(params)
        fetch_count = count if requested_filter == "all" else MAX_PAGE_SIZE
        viewer = await self.viewer_did()
        bookmarks = self.bookmarked_uris()
        response = await client.app.bsky.notification.list_notifications(
            {"limit": fetch_count, "cursor": request_cursor(params)}
        )
        raw = list(field(response, "notifications", []) or [])
        subject_uris = [
            str(field(item, "reason_subject") or "")
            for item in raw
            if field(item, "reason_subject") and notification_type(str(field(item, "reason") or "")) in {"like", "reskeet", "mention", "reply"}
        ]
        # Reply notifications use `reason_subject` for the parent and `uri` for
        # the reply. Fetch both for the body and compact context.
        skeet_uris = [
            str(field(item, "uri") or "")
            for item in raw
            if notification_type(str(field(item, "reason") or "")) in {"mention", "reply"}
        ]
        skeets = await self.fetch_skeets(subject_uris + skeet_uris)

        items: list[dict[str, Any]] = []
        grouped: dict[tuple[str, str, str], dict[str, Any]] = {}
        for notification in raw:
            data = to_dict(notification)
            actor = serialize_user(data.get("author"), viewer)
            reason = str(data.get("reason") or "mention")
            if not notification_matches_filter(
                "",
                reason,
                requested_filter,
                is_from_followed=bool(actor.get("is_following")),
            ):
                continue
            kind = notification_type(reason)
            notification_id = f"{data.get('uri') or ''}|{data.get('indexed_at') or ''}"
            skeet = None
            subject_uri = str(data.get("reason_subject") or "")
            if kind in {"like", "reskeet"}:
                skeet = skeets.get(subject_uri)
            elif kind in {"mention", "reply"}:
                skeet = skeets.get(str(data.get("uri") or "")) or skeets.get(subject_uri)
            skeet_payload = serialize_skeet(skeet, viewer, bookmarks) if skeet else None
            reply_text = ""
            reply_context: dict[str, Any] | None = None
            if kind in {"mention", "reply"}:
                reply_text = str((skeet_payload or {}).get("text") or "")
                if kind == "reply" and subject_uri:
                    reply_context = embedded_skeet(skeets.get(subject_uri), viewer)

            group_key: tuple[str, str, str] | None = None
            if kind in {"like", "reskeet", "follow"}:
                group_subject = subject_uri if kind in {"like", "reskeet"} else "viewer"
                group_key = (
                    kind,
                    group_subject,
                    notification_bucket(data.get("indexed_at")),
                )

            if group_key is not None and group_key in grouped:
                group = grouped[group_key]
                actor_key = str(actor.get("id") or actor.get("handle") or "").lower()
                known_keys = {
                    str(user.get("id") or user.get("handle") or "").lower()
                    for user in group["from_users"]
                }
                if actor_key not in known_keys:
                    group["from_users"].append(actor)
                if notification_id not in group["source_ids"]:
                    group["source_ids"].append(notification_id)
                if group.get("skeet") is None and skeet_payload is not None:
                    group["skeet"] = skeet_payload
                if not group.get("reply_text") and reply_text:
                    group["reply_text"] = reply_text
                if group.get("reply_context") is None and reply_context is not None:
                    group["reply_context"] = reply_context
                group["message"] = notification_group_message(
                    reason,
                    [str(user.get("handle") or "") for user in group["from_users"]],
                )
                continue

            payload = {
                "id": (
                    notification_group_id(*group_key)
                    if group_key is not None
                    else notification_id
                ),
                "from_user": actor,
                "from_users": [actor],
                "source_ids": [notification_id],
                "type": kind,
                "message": notification_message(reason, actor.get("handle", "")),
                "timestamp_ms": iso_to_ms(data.get("indexed_at")),
                "skeet": skeet_payload,
                "reply_text": reply_text,
                "reply_context": reply_context,
            }
            items.append(payload)
            if group_key is not None:
                grouped[group_key] = payload

        return {
            "notifications": collapse_single_actor_notifications(items),
            "next_cursor": result_cursor(response),
        }

    async def dm_conversations(self, params: dict[str, Any]) -> dict[str, Any]:
        chat = await self.chat()
        client = await self.ensure_client()
        my_did = await self.my_did()
        response = await chat.chat.bsky.convo.list_convos(
            {"limit": clamp_count(params.get("count", 40)), "cursor": request_cursor(params)}
        )
        convos = list(field(response, "convos", []) or [])
        profiles: dict[str, Any] = {}
        for convo in convos:
            for member in field(convo, "members", []) or []:
                did = field(member, "did", None)
                if did:
                    profiles[str(did)] = field(member, "profile", None) or member
            for participant in field(convo, "participants", []) or []:
                did = field(participant, "did", None)
                if did:
                    profiles[str(did)] = field(participant, "profile", None) or participant
            last = field(convo, "last_message", None)
            if last:
                sender = field(last, "sender", None)
                did = field(sender, "did", None)
                if did:
                    profiles[str(did)] = field(sender, "profile", None) or sender

        await hydrate_profile_map(client, profiles, "DM conversation profile")

        conversations = [
            serialized
            for convo in convos
            if (serialized := serialize_conversation(convo, my_did, profiles)) is not None
        ]
        conversations.sort(key=lambda item: as_int(item.get("messages", [{}])[-1].get("timestamp_ms") if item.get("messages") else 0), reverse=True)
        recipients: list[dict[str, Any]] = []
        seen: set[str] = set()
        for conversation in conversations:
            for participant in conversation.get("participants", [conversation["participant"]]):
                did = str(participant.get("id") or "")
                if did and did not in seen:
                    seen.add(did)
                    recipients.append(participant)
        return {
            "conversations": conversations,
            "recipients": recipients,
            "next_cursor": result_cursor(response),
        }

    async def dm_history(self, params: dict[str, Any]) -> dict[str, Any]:
        chat = await self.chat()
        client = await self.ensure_client()
        my_did = await self.my_did()
        convo_id = str(params.get("conversation_id") or params.get("convo_id") or "").strip()
        recipient = str(params.get("user_id") or params.get("handle") or "").strip()

        async def resolve_conversation() -> str:
            nonlocal convo_id
            if not recipient:
                return ""
            other_did = await resolve_actor(client, recipient)
            convo_response = await chat.chat.bsky.convo.get_convo_for_members(
                {"members": [my_did, other_did]}
            )
            convo_id = convo_id_from(convo_response)
            return convo_id

        if not convo_id and not recipient:
            raise RuntimeError("dm_history requires a conversation_id or recipient.")
        if not convo_id:
            await resolve_conversation()
        if not convo_id:
            raise RuntimeError("Couldn’t find that Bluesky conversation.")

        history_params = {
            "convo_id": convo_id,
            "limit": clamp_count(params.get("count", 50)),
            "cursor": request_cursor(params),
        }
        try:
            response = await chat.chat.bsky.convo.get_messages(history_params)
        except Exception as exc:
            # A cached conversation ID can go stale. Resolve the convo from its
            # members and retry before surfacing a generic not-found error.
            if not recipient or not is_not_found_error(exc):
                raise
            log_event("dm_history stale convo", safe_error_text(exc))
            if not await resolve_conversation():
                raise
            history_params["convo_id"] = convo_id
            response = await chat.chat.bsky.convo.get_messages(history_params)

        profiles: dict[str, Any] = {}
        for profile in field(response, "related_profiles", []) or []:
            did = field(profile, "did", None)
            if did:
                profiles[str(did)] = profile
        await hydrate_profile_map(client, profiles, "DM history profile")
        messages = []
        for message in field(response, "messages", []) or []:
            serialized = serialize_message(message, my_did, profiles)
            if serialized:
                messages.append(serialized)
        messages.sort(key=lambda item: as_int(item.get("timestamp_ms")))
        return {"messages": messages, "next_cursor": result_cursor(response)}

    async def send_dm(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        media = params.get("media")
        if isinstance(media, list) and media:
            raise RuntimeError(UNSUPPORTED_DM_MEDIA)
        if isinstance(media, dict) and media:
            raise RuntimeError(UNSUPPORTED_DM_MEDIA)
        text = str(params.get("text") or "").strip()
        if not text:
            raise RuntimeError("Enter a message before sending.")

        my_did = await self.my_did()
        convo_id = str(params.get("conversation_id") or params.get("convo_id") or "").strip()
        chat = await self.chat()
        other_did = ""
        recipient = str(params.get("user_id") or params.get("handle") or "").strip()

        async def resolve_conversation() -> str:
            nonlocal convo_id, other_did
            if not recipient:
                return ""
            other_did = await resolve_actor(client, recipient)
            convo_response = await chat.chat.bsky.convo.get_convo_for_members(
                {"members": [my_did, other_did]}
            )
            convo_id = convo_id_from(convo_response)
            return convo_id

        if not convo_id and not recipient:
            raise RuntimeError("send_dm requires a recipient or conversation_id.")
        if not convo_id:
            await resolve_conversation()
        if not convo_id:
            raise RuntimeError("Couldn’t open that Bluesky conversation.")

        if not other_did:
            convo_response = await chat.chat.bsky.convo.get_convo({"convo_id": convo_id})
            convo_data = to_dict(field(convo_response, "convo"))
            for member in convo_data.get("members") or []:
                did = str(to_dict(member).get("did") or "")
                if did and did != my_did:
                    other_did = did
                    break

        message_params = {"convo_id": convo_id, "message": {"text": text}}
        try:
            response = await chat.chat.bsky.convo.send_message(message_params)
        except Exception as exc:
            if not recipient or not is_not_found_error(exc):
                raise
            log_event("send_dm stale convo", safe_error_text(exc))
            if not await resolve_conversation():
                raise
            message_params["convo_id"] = convo_id
            response = await chat.chat.bsky.convo.send_message(message_params)
        message = field(response, "message", None)
        serialized = serialize_message(message, my_did) if message else None
        if serialized is None:
            serialized = {
                "id": f"local-{now_ms()}",
                "text": text,
                "conversation_id": convo_id,
                "sender_id": my_did,
                "is_from_me": True,
                "timestamp_ms": now_ms(),
                "time": iso_string(now_ms()),
                "media": None,
                "reactions": [],
            }
        recipient_user = None
        if other_did:
            try:
                recipient_profile = await client.get_profile(other_did)
                recipient_user = serialize_user(recipient_profile, my_did)
            except Exception as exc:
                log_event("send_dm recipient", safe_error_text(exc))
        if recipient_user is None:
            recipient_user = await self.my_profile()
        return {
            "message": serialized,
            "conversation_id": convo_id,
            "user": recipient_user,
        }

    async def delete_dm(self, params: dict[str, Any]) -> dict[str, Any]:
        chat = await self.chat()
        convo_id = str(params.get("conversation_id") or params.get("convo_id") or "").strip()
        message_id = str(params.get("message_id") or params.get("id") or "").strip()
        if not convo_id or not message_id:
            raise RuntimeError("delete_dm requires a conversation_id and message_id.")
        await chat.chat.bsky.convo.delete_message_for_self(
            {"convo_id": convo_id, "message_id": message_id}
        )
        return {"ok": True, "id": message_id}

    async def dm_reaction(self, params: dict[str, Any]) -> dict[str, Any]:
        chat = await self.chat()
        convo_id = str(params.get("conversation_id") or params.get("convo_id") or "").strip()
        message_id = str(params.get("message_id") or params.get("id") or "").strip()
        emoji = str(params.get("emoji") or params.get("value") or "").strip()
        if not convo_id or not message_id or not emoji:
            raise RuntimeError("dm_reaction requires a conversation_id, message_id, and emoji.")
        data: dict[str, Any] = {"convo_id": convo_id, "message_id": message_id, "value": emoji}
        if as_bool(params.get("remove")) or str(params.get("action") or "").lower() == "remove":
            response = await chat.chat.bsky.convo.remove_reaction(data)
        else:
            response = await chat.chat.bsky.convo.add_reaction(data)
        message = field(response, "message", None)
        my_did = await self.my_did()
        return {"message": serialize_message(message, my_did) if message else None, "ok": True}

    async def like(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        skeet_id = str(params.get("skeet_id") or params.get("id") or "").strip()
        viewer = await self.viewer_did()
        uri, cid, _skeet = await resolve_skeet(client, skeet_id, viewer)
        if not cid:
            raise RuntimeError("Couldn’t like this skeet because Bluesky did not return its CID.")
        response = await client.like(uri, cid)
        return {"ok": True, "uri": str(field(response, "uri") or ""), "like_uri": str(field(response, "uri") or "")}

    async def unlike(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        skeet_id = str(params.get("skeet_id") or params.get("id") or "").strip()
        parsed = parse_ref(skeet_id)
        like_uri = str(params.get("like_uri") or parsed.get("uri") or "")
        if "app.bsky.feed.like" not in like_uri:
            viewer = await self.viewer_did()
            _uri, _cid, skeet = await resolve_skeet(client, skeet_id, viewer)
            like_uri = str(to_dict(field(skeet, "viewer")).get("like") or "")
        if not like_uri:
            raise RuntimeError("Couldn’t find the like record to remove.")
        await client.unlike(like_uri)
        return {"ok": True}

    async def reskeet(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        skeet_id = str(params.get("skeet_id") or params.get("id") or "").strip()
        viewer = await self.viewer_did()
        uri, cid, _skeet = await resolve_skeet(client, skeet_id, viewer)
        if not cid:
            raise RuntimeError("Couldn’t reskeet this skeet because Bluesky did not return its CID.")
        response = await client.repost(uri, cid)
        return {"ok": True, "uri": str(field(response, "uri") or ""), "reskeet_uri": str(field(response, "uri") or "")}

    async def unreskeet(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        skeet_id = str(params.get("skeet_id") or params.get("id") or "").strip()
        parsed = parse_ref(skeet_id)
        reskeet_uri = str(params.get("reskeet_uri") or parsed.get("uri") or "")
        if "app.bsky.feed.repost" not in reskeet_uri:
            viewer = await self.viewer_did()
            _uri, _cid, skeet = await resolve_skeet(client, skeet_id, viewer)
            reskeet_uri = str(to_dict(field(skeet, "viewer")).get("repost") or "")
        if not reskeet_uri:
            raise RuntimeError("Couldn’t find the reskeet record to remove.")
        await client.unrepost(reskeet_uri)
        return {"ok": True}

    async def bookmark(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        skeet_id = str(params.get("skeet_id") or params.get("id") or "").strip()
        viewer = await self.viewer_did()
        uri, cid, _skeet = await resolve_skeet(client, skeet_id, viewer)
        server_ok = True
        try:
            await client.app.bsky.bookmark.create_bookmark({"uri": uri, "cid": cid or ""})
        except AtProtocolError as exc:
            if not is_method_not_found(exc):
                raise
            server_ok = False
        bookmarks = load_local_bookmarks()
        reference = status_id(uri, cid)
        for value in (uri, reference):
            if value not in bookmarks:
                bookmarks.append(value)
        save_local_bookmarks(bookmarks)
        return {"ok": True, "used_server": server_ok, "status_id": reference}

    async def unbookmark(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        skeet_id = str(params.get("skeet_id") or params.get("id") or "").strip()
        parsed = parse_ref(skeet_id)
        uri = str(parsed.get("uri") or skeet_id)
        cid = parsed.get("cid")
        server_ok = True
        try:
            await client.app.bsky.bookmark.delete_bookmark({"uri": uri, "cid": cid or ""})
        except AtProtocolError as exc:
            if not is_method_not_found(exc):
                raise
            server_ok = False
        bookmarks = load_local_bookmarks()
        reference = status_id(uri, cid) if cid else uri
        removable = {uri, reference}
        if cid:
            removable.add(f"{uri}|{cid}")
        save_local_bookmarks([item for item in bookmarks if item not in removable])
        return {"ok": True, "used_server": server_ok}

    async def follow(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        user_id = str(params.get("user_id") or params.get("handle") or "").strip()
        did = await resolve_actor(client, user_id or params.get("handle"))
        response = await client.follow(did)
        return {"ok": True, "uri": str(field(response, "uri") or "")}

    async def unfollow(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        user_id = str(params.get("user_id") or params.get("handle") or "").strip()
        did = await resolve_actor(client, user_id)
        my_did = await self.my_did()
        response = await client.app.bsky.graph.get_relationships({"actor": my_did, "others": [did]})
        relationships = list(field(response, "relationships", []) or [])
        follow_uri = ""
        for relationship in relationships:
            data = to_dict(relationship)
            candidate = data.get("following")
            if isinstance(candidate, str) and candidate:
                follow_uri = candidate
                break
        if not follow_uri:
            raise RuntimeError("Couldn’t find the follow record to remove.")
        await client.unfollow(follow_uri)
        return {"ok": True}

    async def block(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        did_text = str(
            params.get("did") or params.get("user_id") or params.get("handle") or ""
        ).strip()
        if not did_text:
            raise RuntimeError("block requires a target did.")
        target_did = await resolve_actor(client, did_text)
        repo = await self.my_did()

        # Blocking twice writes a duplicate record. Treat an existing block as
        # success so the action stays idempotent.
        try:
            relationships = await client.app.bsky.graph.get_relationships(
                {"actor": repo, "others": [target_did]}
            )
            for relationship in field(relationships, "relationships", []) or []:
                if to_dict(relationship).get("blocking"):
                    return {"ok": True, "already_blocked": True, "did": target_did}
        except Exception as exc:
            log_event("block existing", safe_error_text(exc))

        record = models.AppBskyGraphBlock.Record(
            subject=target_did,
            created_at=datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
        )
        response = await client.app.bsky.graph.block.create(repo=repo, record=record)
        return {
            "ok": True,
            "uri": str(field(response, "uri") or ""),
            "cid": str(field(response, "cid") or ""),
            "did": target_did,
        }

    def _validate_media(self, media: Any) -> list[dict[str, Any]]:
        if not media:
            return []
        if isinstance(media, dict):
            media = [media]
        items = [to_dict(item) for item in list(media) if item]
        for item in items:
            # The app could not prepare this attachment (e.g. a GIF that did
            # not convert); say why rather than "could not be read".
            if item.get("error"):
                raise RuntimeError(str(item["error"]))
        if len(items) > 4:
            raise RuntimeError("Bluesky allows up to four photos per skeet.")
        videos = [
            item
            for item in items
            if str(item.get("kind") or item.get("media_kind") or "").lower() in {"video", "gif"}
        ]
        if videos and len(items) > 1:
            raise RuntimeError("Bluesky allows one video per skeet, and videos can’t be mixed with photos.")
        return items

    async def _upload_video_via_service(self, binary: bytes, mime_type: str, name: str) -> Any:
        """Upload a video through Bluesky's video service and return its blob ref.

        Follows the recommended flow from Bluesky docs:
        service auth (aud=PDS, lxm=com.atproto.repo.uploadBlob) -> uploadVideo to
        video.bsky.app -> poll getJobStatus until a blob ref is available -> use blob
        in the post's app.bsky.embed.video.
        """
        client = await self.ensure_client()
        did = await self.my_did()
        if not did:
            raise RuntimeError("No active Bluesky session for video upload.")

        pds_host = urlparse(str(getattr(client, "_base_url", "") or "https://bsky.social")).hostname or "bsky.social"
        auth = await client.com.atproto.server.get_service_auth(
            models.ComAtprotoServerGetServiceAuth.Params(
                aud=f"did:web:{pds_host}",
                lxm="com.atproto.repo.uploadBlob",
                exp=int(time.time()) + 30 * 60,
            )
        )
        token = str(field(auth, "token") or "")
        if not token:
            raise RuntimeError("Bluesky did not authorize the video upload.")

        import httpx

        headers = {
            "Authorization": f"Bearer {token}",
            "Content-Type": mime_type or "video/mp4",
            "Content-Length": str(len(binary)),
        }
        params = {"did": did, "name": name or "video.mp4"}
        timeout = httpx.Timeout(900.0, connect=30.0)

        total = len(binary) or 1
        sent = {"n": 0}
        log_event("video upload start", f"pds={pds_host} bytes={len(binary)} name={name or 'video.mp4'}")
        started = time.monotonic()

        async def upload_body() -> Any:
            chunk_size = 256 * 1024
            for i in range(0, len(binary), chunk_size):
                chunk = binary[i : i + chunk_size]
                sent["n"] += len(chunk)
                if i == 0 or sent["n"] == total or sent["n"] // (2 * 1024 * 1024) != (sent["n"] - len(chunk)) // (2 * 1024 * 1024):
                    emit_event(
                        "video_upload_progress",
                        stage="uploading",
                        progress=min(100, int(sent["n"] * 100 / total)),
                        sent_bytes=sent["n"],
                        total_bytes=total,
                    )
                    log_event("video upload bytes", f"{sent['n']}/{total} {int((time.monotonic() - started) * 1000)}ms")
                yield chunk

        async with httpx.AsyncClient(timeout=timeout) as http:
            emit_event("video_upload_progress", stage="uploading", progress=0, sent_bytes=0, total_bytes=total)
            upload = await http.post(
                "https://video.bsky.app/xrpc/app.bsky.video.uploadVideo",
                params=params,
                content=upload_body(),
                headers=headers,
            )
            log_event("video upload response", f"status={upload.status_code} {int((time.monotonic() - started) * 1000)}ms")
            if upload.status_code >= 400:
                detail = ""
                payload: dict[str, Any] = {}
                try:
                    payload = upload.json()
                    detail = str(payload.get("message") or payload.get("error") or "")
                except Exception:
                    detail = upload.text[:200]
                # already_exists / "video already processed" may still include a usable
                # jobId or blob (per Bluesky docs). Prefer the blob/job over failing.
                job = payload.get("jobStatus") if isinstance(payload, dict) else None
                if not isinstance(job, dict) and isinstance(payload, dict):
                    job = payload
                if isinstance(job, dict):
                    blob = job.get("blob")
                    if blob:
                        if isinstance(blob, dict):
                            from atproto_client.models.blob_ref import BlobRef

                            return BlobRef.model_validate(blob)
                        return blob
                    existing_job_id = str(job.get("jobId") or job.get("job_id") or "")
                    if existing_job_id:
                        job_id = existing_job_id
                        log_event("video upload already exists", f"job={job_id} status={upload.status_code} detail={detail}")
                        # Fall through to polling below.
                        job = {"jobId": job_id, "state": str(job.get("state") or "JOB_STATE_CREATED")}
                    else:
                        raise RuntimeError(
                            f"Bluesky video upload failed ({upload.status_code}){': ' + detail if detail else '.'}"
                        )
                else:
                    raise RuntimeError(
                        f"Bluesky video upload failed ({upload.status_code}){': ' + detail if detail else '.'}"
                    )
            else:
                job = upload.json().get("jobStatus") or upload.json()
            job_id = str(job.get("jobId") or job.get("job_id") or "")
            blob = job.get("blob")
            if blob:
                if isinstance(blob, dict):
                    from atproto_client.models.blob_ref import BlobRef

                    return BlobRef.model_validate(blob)
                return blob
            if not job_id:
                raise RuntimeError("Bluesky did not return a video processing job.")
            log_event("video job", f"id={job_id} state={job.get('state') or 'unknown'}")
            emit_event(
                "video_upload_progress",
                stage="processing",
                progress=0,
                state=str(job.get("state") or "JOB_STATE_CREATED"),
            )

            # Poll for processing completion. getJobStatus may report errors but still
            # return a blob for already-processed videos, so always prefer blob.
            for poll in range(180):  # up to ~6 minutes
                status = await http.get(
                    "https://video.bsky.app/xrpc/app.bsky.video.getJobStatus",
                    params={"jobId": job_id},
                )
                if poll % 5 == 0:
                    log_event("video job poll", f"poll={poll} status={status.status_code}")
                if status.status_code >= 400:
                    detail = ""
                    payload: dict[str, Any] = {}
                    try:
                        payload = status.json()
                        detail = str(payload.get("message") or payload.get("error") or "")
                    except Exception:
                        detail = status.text[:200]
                    job = payload.get("jobStatus") if isinstance(payload, dict) else None
                    if isinstance(job, dict) and job.get("blob"):
                        blob = job["blob"]
                        if isinstance(blob, dict):
                            from atproto_client.models.blob_ref import BlobRef

                            return BlobRef.model_validate(blob)
                        return blob
                    raise RuntimeError(
                        f"Bluesky video processing status failed ({status.status_code}){': ' + detail if detail else '.'}"
                    )
                payload = status.json().get("jobStatus") or status.json()
                state = str(payload.get("state") or "")
                blob = payload.get("blob")
                if blob:
                    log_event("video job complete", f"state={state}")
                    if isinstance(blob, dict):
                        from atproto_client.models.blob_ref import BlobRef

                        return BlobRef.model_validate(blob)
                    return blob
                progress = payload.get("progress")
                log_event("video job status", f"state={state} progress={progress}")
                emit_event(
                    "video_upload_progress",
                    stage="processing",
                    progress=int(progress) if isinstance(progress, (int, float)) else None,
                    state=state,
                )
                if state == "JOB_STATE_FAILED":
                    err = str(payload.get("error") or payload.get("message") or "Video processing failed.")
                    raise RuntimeError(err)
                await asyncio.sleep(2)

        raise RuntimeError("Bluesky video processing timed out.")

    async def _upload_media(self, items: list[dict[str, Any]]) -> list[dict[str, Any]]:
        client = await self.ensure_client()
        uploaded: list[dict[str, Any]] = []
        for item in items:
            path_text = str(item.get("path") or item.get("url") or item.get("file_path") or "").strip()
            data = item.get("data")
            if isinstance(data, str):
                try:
                    binary = base64.b64decode(data)
                except ValueError as exc:
                    raise RuntimeError("A skeet attachment could not be decoded.") from exc
            elif isinstance(data, (bytes, bytearray)):
                binary = bytes(data)
            elif path_text and not path_text.startswith(("http://", "https://")):
                path = Path(path_text).expanduser()
                if not path.exists():
                    raise RuntimeError(f"Attachment no longer exists: {path.name}")
                binary = path.read_bytes()
            else:
                raise RuntimeError("A skeet attachment could not be read.")

            kind = str(item.get("kind") or item.get("media_kind") or "image").lower()
            is_video = kind in {"video", "gif"}
            if is_video:
                # Use Bluesky's video service for videos, and for GIFs, which the
                # app sends as an MP4 (supports large files and server-side
                # processing). Fall back to repo upload_blob if the video
                # service is unavailable.
                name = str(item.get("filename") or item.get("name") or Path(path_text).name or "video.mp4")
                mime_type = str(item.get("mime_type") or item.get("mimeType") or "video/mp4")
                try:
                    blob = await self._upload_video_via_service(binary, mime_type, name)
                except Exception as exc:
                    import httpx

                    # Only fall back to the older repo-upload path when the video
                    # service itself is unreachable. Don't hide upload/processing errors.
                    if not isinstance(exc, (httpx.ConnectError, httpx.ConnectTimeout)):
                        raise
                    log_event("video service unreachable; trying repo blob", safe_error_text(exc))
                    blob_response = await client.upload_blob(binary)
                    blob = field(blob_response, "blob", None)
            else:
                blob_response = await client.upload_blob(binary)
                blob = field(blob_response, "blob", None)
            if not blob:
                raise RuntimeError("Bluesky did not accept an attachment.")
            ratio = item.get("aspect_ratio") or {}
            aspect = None
            width = as_int(to_dict(ratio).get("width"))
            height = as_int(to_dict(ratio).get("height"))
            if width > 0 and height > 0:
                aspect = models.AppBskyEmbedDefs.AspectRatio(width=width, height=height)
            uploaded.append(
                {
                    "kind": "video" if is_video else "image",
                    # Bluesky plays these looped and silent, like a GIF.
                    "presentation": "gif" if kind == "gif" else None,
                    "blob": blob,
                    "alt": str(item.get("alt_text") or item.get("alt") or ""),
                    "aspect_ratio": aspect,
                }
            )
        return uploaded

    async def _reply_ref(self, reply_to: Any) -> Any:
        client = await self.ensure_client()
        viewer = await self.viewer_did()
        uri, cid, skeet = await resolve_skeet(client, reply_to, viewer)
        if not cid:
            raise RuntimeError("Couldn’t reply to this skeet because Bluesky did not return its CID.")
        parent = models.ComAtprotoRepoStrongRef.Main(uri=uri, cid=cid)
        record = to_dict(field(skeet, "record"))
        reply = to_dict(record.get("reply"))
        root_data = to_dict(reply.get("root"))
        root_uri = str(root_data.get("uri") or uri)
        root_cid = str(root_data.get("cid") or cid)
        root = models.ComAtprotoRepoStrongRef.Main(uri=root_uri, cid=root_cid)
        return models.AppBskyFeedPost.ReplyRef(parent=parent, root=root)

    async def _quote_embed(self, url: Any) -> Any:
        client = await self.ensure_client()
        viewer = await self.viewer_did()
        uri, cid, _skeet = await resolve_skeet(client, url, viewer)
        if not cid:
            raise RuntimeError("Couldn’t quote this skeet because Bluesky did not return its CID.")
        strong_ref = models.ComAtprotoRepoStrongRef.Main(uri=uri, cid=cid)
        return models.AppBskyEmbedRecord.Main(record=strong_ref)

    def _media_embed(self, uploaded: list[dict[str, Any]]) -> Any:
        images = [item for item in uploaded if item["kind"] == "image"]
        videos = [item for item in uploaded if item["kind"] == "video"]
        if videos:
            video = videos[0]
            return models.AppBskyEmbedVideo.Main(
                video=video["blob"],
                alt=video["alt"] or None,
                aspect_ratio=video["aspect_ratio"],
                presentation=video.get("presentation"),
            )
        if images:
            return models.AppBskyEmbedImages.Main(
                images=[
                    models.AppBskyEmbedImages.Image(
                        image=item["blob"],
                        alt=item["alt"],
                        aspect_ratio=item["aspect_ratio"],
                    )
                    for item in images[:4]
                ]
            )
        return None

    async def create_skeet(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        text = str(params.get("text") or "").strip()
        media = self._validate_media(params.get("media"))
        if not text and not media:
            raise RuntimeError("Write something before skeeting.")

        uploaded = await self._upload_media(media)
        media_embed = self._media_embed(uploaded)
        quote_embed = None
        attachment_url = params.get("attachment_url") or params.get("quote_url") or params.get("url")
        if attachment_url:
            quote_embed = await self._quote_embed(attachment_url)

        embed = None
        if media_embed and quote_embed:
            embed = models.AppBskyEmbedRecordWithMedia.Main(record=quote_embed, media=media_embed)
        elif media_embed:
            embed = media_embed
        elif quote_embed:
            embed = quote_embed

        reply_ref = None
        reply_to = params.get("reply_to_id") or params.get("reply_to") or params.get("in_reply_to")
        if reply_to:
            reply_ref = await self._reply_ref(reply_to)

        facets = None
        if text:
            try:
                facets_result = await client.detect_facets(text)
                facets = list(facets_result) if facets_result else None
            except Exception as exc:
                log_event("detect_facets", safe_error_text(exc))

        response = await client.send_post(
            text=text,
            embed=embed,
            reply_to=reply_ref,
            facets=facets,
        )
        uri = str(field(response, "uri") or "")
        cid = str(field(response, "cid") or "")
        skeeted = None
        if uri:
            # The AppView usually indexes a new post within a second or two.
            # Without the indexed view the timeline got a stand-in with no
            # images, so give it a few short tries first.
            for delay in (0.0, 0.4, 0.8, 1.2):
                if delay:
                    await asyncio.sleep(delay)
                fetched = await self.fetch_skeets([uri])
                skeeted = fetched.get(uri)
                if skeeted is not None:
                    break
        if skeeted is not None:
            skeet = serialize_skeet(skeeted, await self.viewer_did(), self.bookmarked_uris())
        else:
            author = await self.my_profile()
            author_did = str(author.get("id") or author.get("did") or "")
            reply_parent = to_dict(field(reply_ref, "parent", None)) if reply_ref else {}
            reply_root = to_dict(field(reply_ref, "root", None)) if reply_ref else {}
            skeet = {
                "id": uri,
                "status_id": status_id(uri, cid or None),
                "text": text,
                "created_at": iso_string(now_ms()),
                "author": author,
                "reply_count": 0,
                "reskeet_count": 0,
                "like_count": 0,
                "quote_count": 0,
                "bookmark_count": 0,
                "is_liked": False,
                "is_reskeeted": False,
                "is_bookmarked": False,
                # Built from the uploaded blobs, so the stand-in still shows
                # the attachments. The CDN serves them once the post exists.
                "media": created_media(uploaded, author_did),
                "quoted_skeet": None,
                "reply_to_id": str(reply_parent.get("uri") or "") or None,
                "reply_root_id": str(reply_root.get("uri") or "") or None,
                "is_reskeet": False,
                "reskeeted_by": None,
                "is_sensitive": False,
                "lang": None,
            }
        return {"skeet": skeet, "id": uri, "status_id": status_id(uri, cid or None)}

    async def delete_skeet(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        skeet_id = str(params.get("skeet_id") or params.get("id") or "").strip()
        viewer = await self.viewer_did()
        uri, _cid, _skeet = await resolve_skeet(client, skeet_id, viewer)
        await client.delete_post(uri)
        return {"ok": True, "id": uri}

    async def _skeet_target(self, params: dict[str, Any]) -> tuple[AsyncClient, str, str | None]:
        client = await self.ensure_client()
        value = (
            params.get("skeet_id")
            or params.get("id")
            or params.get("uri")
            or params.get("url")
        )
        uri, cid, _skeet = await resolve_skeet(client, value, await self.viewer_did())
        return client, uri, cid

    async def skeet_likes(self, params: dict[str, Any]) -> dict[str, Any]:
        client, uri, cid = await self._skeet_target(params)
        viewer = await self.viewer_did()
        response = await client.app.bsky.feed.get_likes(
            {
                "uri": uri,
                "cid": cid,
                "limit": clamp_count(params.get("count", 100)),
                "cursor": request_cursor(params),
            }
        )
        users = [
            serialize_user(actor, viewer)
            for actor in (
                field(like, "actor", None)
                for like in field(response, "likes", []) or []
            )
            if actor
        ]
        return {"users": users, "next_cursor": result_cursor(response)}

    async def skeet_reskeets(self, params: dict[str, Any]) -> dict[str, Any]:
        client, uri, cid = await self._skeet_target(params)
        viewer = await self.viewer_did()
        response = await client.app.bsky.feed.get_reposted_by(
            {
                "uri": uri,
                "cid": cid,
                "limit": clamp_count(params.get("count", 100)),
                "cursor": request_cursor(params),
            }
        )
        users = [serialize_user(actor, viewer) for actor in field(response, "reposted_by", []) or []]
        return {"users": users, "next_cursor": result_cursor(response)}

    async def skeet_quotes(self, params: dict[str, Any]) -> dict[str, Any]:
        client, uri, cid = await self._skeet_target(params)
        viewer = await self.viewer_did()
        response = await client.app.bsky.feed.get_quotes(
            {
                "uri": uri,
                "cid": cid,
                "limit": clamp_count(params.get("count", 100)),
                "cursor": request_cursor(params),
                "sort": "latest",
            }
        )
        users: list[dict[str, Any]] = []
        seen: set[str] = set()
        for post in field(response, "posts", []) or []:
            author = field(post, "author", None)
            if not author:
                continue
            serialized = serialize_user(author, viewer)
            key = str(serialized.get("id") or serialized.get("handle") or "")
            if key and key not in seen:
                seen.add(key)
                users.append(serialized)
        return {"users": users, "next_cursor": result_cursor(response)}

    async def notification_unread_count(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        payload: dict[str, Any] = {}
        if params.get("seen_at"):
            payload["seen_at"] = str(params["seen_at"])
        if "priority" in params:
            payload["priority"] = as_bool(params.get("priority"))
        response = await client.app.bsky.notification.get_unread_count(payload)
        return {"count": as_int(field(response, "count", 0))}

    async def mark_notifications_read(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        seen_at = str(params.get("seen_at") or "").strip()
        if not seen_at:
            seen_at = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
        await client.app.bsky.notification.update_seen({"seen_at": seen_at})
        return {"ok": True, "seen_at": seen_at}

    async def dm_unread_counts(self, params: dict[str, Any]) -> dict[str, Any]:
        chat = await self.chat()
        response = await chat.chat.bsky.convo.get_unread_counts({"include_group_chats": True})
        accepted = as_int(field(response, "unread_accepted_convos", 0))
        requests = as_int(field(response, "unread_request_convos", 0))
        return {"count": accepted + requests, "accepted": accepted, "requests": requests}

    async def mark_dm_read(self, params: dict[str, Any]) -> dict[str, Any]:
        chat = await self.chat()
        conversation_id = str(
            params.get("conversation_id") or params.get("id") or params.get("convo_id") or ""
        ).strip()
        if not conversation_id:
            raise RuntimeError("A conversation ID is required.")
        payload: dict[str, Any] = {"convo_id": conversation_id}
        if params.get("message_id"):
            payload["message_id"] = str(params["message_id"])
        await chat.chat.bsky.convo.update_read(payload)
        return {"ok": True, "conversation_id": conversation_id}

    async def mark_all_dm_read(self, params: dict[str, Any]) -> dict[str, Any]:
        chat = await self.chat()
        response = await chat.chat.bsky.convo.update_all_read({"status": "accepted"})
        return {"ok": True, "updated_count": as_int(field(response, "updated_count", 0))}

    async def _resolve_actor_did(self, client: AsyncClient, value: Any) -> str:
        text = str(value or "").strip()
        if text.startswith("did:"):
            return text
        return await resolve_actor(client, text)

    async def mute_user(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        did = await self._resolve_actor_did(
            client,
            params.get("did") or params.get("handle") or params.get("user_id"),
        )
        await client.mute(did)
        return {"ok": True, "did": did}

    async def unmute_user(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        did = await self._resolve_actor_did(
            client,
            params.get("did") or params.get("handle") or params.get("user_id"),
        )
        await client.unmute(did)
        return {"ok": True, "did": did}

    async def muted_users(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        viewer = await self.viewer_did()
        response = await client.app.bsky.graph.get_mutes(
            {"limit": clamp_count(params.get("count", 100)), "cursor": request_cursor(params)}
        )
        users = [serialize_user(item, viewer) for item in field(response, "mutes", []) or []]
        return {"users": users, "next_cursor": result_cursor(response)}

    async def blocked_users(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        viewer = await self.viewer_did()
        response = await client.app.bsky.graph.get_blocks(
            {"limit": clamp_count(params.get("count", 100)), "cursor": request_cursor(params)}
        )
        users = [serialize_user(item, viewer) for item in field(response, "blocks", []) or []]
        return {"users": users, "next_cursor": result_cursor(response)}

    async def unblock_user(self, params: dict[str, Any]) -> dict[str, Any]:
        client = await self.ensure_client()
        did = await self._resolve_actor_did(
            client,
            params.get("did") or params.get("handle") or params.get("user_id"),
        )
        uri = str(params.get("block_uri") or "").strip()
        if not uri:
            response = await client.app.bsky.graph.get_blocks({"limit": MAX_PAGE_SIZE})
            for item in field(response, "blocks", []) or []:
                if str(field(item, "did", "")) != did:
                    continue
                blocking = to_dict(field(item, "viewer", None)).get("blocking")
                if isinstance(blocking, str):
                    uri = blocking
                break
        parts = [part for part in uri.split("/") if part]
        if len(parts) < 4 or parts[0] != "at:":
            raise RuntimeError("Couldn’t find the block record to remove.")
        await client.app.bsky.graph.block.delete(repo=parts[1], rkey=parts[-1])
        return {"ok": True, "did": did}

    async def ping(self, params: dict[str, Any]) -> dict[str, Any]:
        import importlib.metadata

        try:
            version = importlib.metadata.version("atproto")
        except Exception:
            version = "unknown"
        return {
            "ok": True,
            "app": APP_NAME,
            "sdk": "atproto",
            "sdk_version": version,
            "time_ms": now_ms(),
        }


METHODS: dict[str, Callable[[Bridge, dict[str, Any]], Awaitable[dict[str, Any]]]] = {
    "ping": Bridge.ping,
    "oauth_login": Bridge.oauth_login,
    "oauth_restore": Bridge.oauth_restore,
    "oauth_clear": Bridge.oauth_clear,
    "login_with_token": Bridge.login_with_token,
    "set_cookies": Bridge.set_cookies,
    "load_cookies": Bridge.load_cookies,
    "home_timeline": Bridge.home_timeline,
    "following_timeline": Bridge.following_timeline,
    "bookmarks": Bridge.bookmarks_method,
    "search": Bridge.search,
    "trends": Bridge.trends,
    "lists": Bridge.lists,
    "list_skeets": Bridge.list_skeets,
    "user_lists": Bridge.user_lists,
    "list_management_lists": Bridge.list_management_lists,
    "list_create": Bridge.list_create,
    "list_delete": Bridge.list_delete,
    "list_add_member": Bridge.list_add_member,
    "list_remove_member": Bridge.list_remove_member,
    "list_members": Bridge.list_members,
    "profile": Bridge.profile,
    "profile_user": Bridge.profile_user,
    "profile_connections": Bridge.profile_connections,
    "follower_ids": Bridge.follower_ids,
    "account_details": Bridge.account_details,
    "profile_skeets": Bridge.profile_skeets,
    "skeets": Bridge.skeets,
    "skeet_detail": Bridge.skeet_detail,
    "notifications": Bridge.notifications,
    "user": Bridge.user,
    "like": Bridge.like,
    "unlike": Bridge.unlike,
    "reskeet": Bridge.reskeet,
    "unreskeet": Bridge.unreskeet,
    "bookmark": Bridge.bookmark,
    "unbookmark": Bridge.unbookmark,
    "follow": Bridge.follow,
    "unfollow": Bridge.unfollow,
    "block": Bridge.block,
    "create_skeet": Bridge.create_skeet,
    "delete_skeet": Bridge.delete_skeet,
    "set_pinned_post": Bridge.set_pinned_post,
    "dm_conversations": Bridge.dm_conversations,
    "dm_history": Bridge.dm_history,
    "send_dm": Bridge.send_dm,
    "delete_dm": Bridge.delete_dm,
    "dm_reaction": Bridge.dm_reaction,
    "skeet_likes": Bridge.skeet_likes,
    "skeet_reskeets": Bridge.skeet_reskeets,
    "skeet_quotes": Bridge.skeet_quotes,
    "notification_unread_count": Bridge.notification_unread_count,
    "mark_notifications_read": Bridge.mark_notifications_read,
    "dm_unread_counts": Bridge.dm_unread_counts,
    "mark_dm_read": Bridge.mark_dm_read,
    "mark_all_dm_read": Bridge.mark_all_dm_read,
    "mute_user": Bridge.mute_user,
    "unmute_user": Bridge.unmute_user,
    "muted_users": Bridge.muted_users,
    "blocked_users": Bridge.blocked_users,
    "unblock_user": Bridge.unblock_user,
}


async def run_handler(
    bridge: Bridge,
    method: str,
    handler: Callable[[Bridge, dict[str, Any]], Awaitable[Any]],
    params: dict[str, Any],
) -> Any:
    """Run one request with the concurrency rule for its kind of method."""
    if method in SESSION_METHODS:
        async with bridge.client_lock:
            return await handler(bridge, params)
    async with bridge.read_slots:
        if method in ORDERED_METHODS:
            async with bridge.write_lock:
                return await handler(bridge, params)
        return await handler(bridge, params)


async def dispatch(bridge: Bridge, request_id: Any, method: str, params: dict[str, Any]) -> dict[str, Any]:
    handler = METHODS.get(method)
    if handler is None:
        return {"id": request_id, "error": f"Unknown bridge method: {method}"}

    timeout = METHOD_TIMEOUTS.get(method, DEFAULT_METHOD_TIMEOUT)
    log_event("request", f"{method} id={request_id}")
    started = time.monotonic()
    try:
        result = await asyncio.wait_for(
            run_handler(bridge, method, handler, params), timeout=timeout
        )
        if result is None:
            result = {"ok": True}
        log_event("response", f"{method} {int((time.monotonic() - started) * 1000)}ms")
        return {"id": request_id, "result": result}
    except asyncio.CancelledError:
        await bridge.reset_client()
        raise
    except asyncio.TimeoutError:
        log_event("timeout", f"{method} after {int((time.monotonic() - started) * 1000)}ms limit={timeout}s")
        await bridge.reset_client()
        return {"id": request_id, "error": f"Bluesky didn’t respond in time during {method}. Try again."}
    except BaseException as exc:  # noqa: BLE001 - one bad request must not kill the bridge
        log_event("error", f"{method}: {safe_error_text(exc)}")
        if _VERBOSE:
            traceback.print_exc(file=sys.stderr)
        if isinstance(exc, (ConnectionError, OSError)):
            await bridge.reset_client()
        return {"id": request_id, "error": friendly_error(exc), "error_code": error_code(exc)}


async def handle_request(bridge: Bridge, request_id: Any, method: str, params: dict[str, Any]) -> None:
    write_message(await dispatch(bridge, request_id, method, params))


async def serve() -> None:
    bridge = Bridge()
    loop = asyncio.get_running_loop()
    # Each request runs as its own task so a slow call (a video upload, a big
    # thread) doesn't hold up timelines, notifications, and DMs behind it.
    # Keep references so running tasks aren't garbage collected.
    running: set[asyncio.Task[None]] = set()

    # Images travel as base64 in one JSON line, so the 64 KiB StreamReader
    # default is too small for a normal photo.
    reader = asyncio.StreamReader(limit=128 * 1024 * 1024)
    protocol = asyncio.StreamReaderProtocol(reader)
    await loop.connect_read_pipe(lambda: protocol, sys.stdin)

    while True:
        line = await reader.readline()
        if not line:
            break
        text = line.decode("utf-8", errors="replace").strip()
        if not text:
            continue
        try:
            request = json.loads(text)
        except ValueError as exc:
            write_message({"id": None, "error": f"Invalid JSON request: {exc}"})
            continue
        if not isinstance(request, dict):
            write_message({"id": None, "error": "Expected a JSON object request."})
            continue

        request_id = request.get("id")
        method = str(request.get("method") or "")
        params = request.get("params")
        if not isinstance(params, dict):
            params = {}
        task = asyncio.create_task(handle_request(bridge, request_id, method, params))
        running.add(task)
        task.add_done_callback(running.discard)


if __name__ == "__main__":
    try:
        asyncio.run(serve())
    except KeyboardInterrupt:
        pass
