"""
PEN-26 — access control and rate limiting.

Works in both Cloudflare Python Workers (via `check_headers`) and Django
(via `check(request)`).
"""

from __future__ import annotations

from collections import OrderedDict, deque
from collections.abc import Mapping
import secrets
import threading
import time
from typing import Any

from .config import has_bound_worker_env, runtime_settings as settings
from . import entitlements

_lock = threading.Lock()
_MAX_BUCKETS = 4096
# bucket_key -> deque[timestamp]; bounded both in timestamps and bucket count.
_minute_hits: OrderedDict[str, deque[float]] = OrderedDict()
_day_hits: OrderedDict[str, deque[float]] = OrderedDict()

MINUTE = 60
DAY = 86_400


def _token_from_headers(headers: Mapping[str, Any]) -> str | None:
    """
    Extract token from `Authorization: Bearer <token>` or `X-Penpal-Token`.
    Handles both standard HTTP header names and WSGI `HTTP_*` META keys.
    """
    lowered = {str(k).lower(): str(v) for k, v in headers.items() if v is not None}
    auth = lowered.get("authorization") or lowered.get("http_authorization") or ""
    if auth.lower().startswith("bearer "):
        return auth[7:].strip() or None
    custom = (
        lowered.get("x-penpal-token")
        or lowered.get("http_x_penpal_token")
        or ""
    ).strip()
    return custom or None


def _client_token(request) -> str | None:
    meta = getattr(request, "META", None)
    if isinstance(meta, Mapping):
        return _token_from_headers(meta)
    headers = getattr(request, "headers", None)
    if isinstance(headers, Mapping):
        return _token_from_headers(headers)
    return None


def _token_is_valid(candidate: str, configured: set[str]) -> bool:
    """
    Constant-time UTF-8 byte comparison across all configured tokens.
    Comparing `.encode("utf-8")` prevents `secrets.compare_digest` from raising
    `TypeError` when a client sends non-ASCII characters (e.g. smart quotes).
    """
    cand_bytes = candidate.encode("utf-8", errors="surrogatepass")
    matched = False
    for known in configured:
        if secrets.compare_digest(cand_bytes, known.encode("utf-8", errors="surrogatepass")):
            matched = True
    return matched


def _prune(hits: deque[float], window: int, now: float) -> None:
    while hits and now - hits[0] > window:
        hits.popleft()


def _get_bucket(
    store: OrderedDict[str, deque[float]],
    key: str,
    window: int,
    now: float,
) -> deque[float]:
    q = store.get(key)
    if q is not None:
        _prune(q, window, now)
        store.move_to_end(key)
        return q
    # Sweep expired/oldest entries before inserting so memory is strictly bounded.
    if len(store) >= _MAX_BUCKETS:
        stale = [k for k, v in store.items() if not v or now - v[-1] > window]
        for k in stale:
            store.pop(k, None)
        while len(store) >= _MAX_BUCKETS:
            store.popitem(last=False)
    q = deque()
    store[key] = q
    return q


def _rate_limit_keys(token: str, headers: Mapping[str, Any]) -> tuple[str, str | None]:
    """
    Build `(primary_bucket_key, aggregate_ceiling_key)`.

    - On Cloudflare Workers (`has_bound_worker_env()`), `CF-Connecting-IP` is
      verified by Cloudflare edge. Combining `device_id` (when sent) for per-
      student fairness on shared school Wi-Fi with an aggregate per-IP ceiling
      (10x per-device limit) prevents both classroom NAT starvation AND
      `X-Penpal-Device-Id` rotation spoofing from a single IP.
    - Outside Cloudflare Workers (Django / local server), `CF-Connecting-IP` is
      untrusted and ignored; we key on `token` directly (plus `REMOTE_ADDR` if
      present) so rotating `X-Penpal-Device-Id` cannot bypass rate limits.
    """
    lowered = {str(k).lower(): str(v) for k, v in headers.items() if v is not None}
    device_id = (
        lowered.get("x-penpal-device-id")
        or lowered.get("http_x_penpal_device_id")
        or ""
    ).strip()[:64]

    if has_bound_worker_env():
        cf_ip = (
            lowered.get("cf-connecting-ip")
            or lowered.get("http_cf_connecting_ip")
            or ""
        ).strip()[:64]
        if cf_ip and device_id:
            return f"{token}:ip:{cf_ip}:dev:{device_id}", f"{token}:ipcap:{cf_ip}"
        if cf_ip:
            return f"{token}:ip:{cf_ip}", None
        if device_id:
            return f"{token}:dev:{device_id}", f"{token}:tokcap"
        return token, None

    remote_ip = (lowered.get("remote_addr") or "").strip()[:64]
    if remote_ip and remote_ip not in ("127.0.0.1", "::1", "testclient"):
        return f"{token}:ip:{remote_ip}", None
    return token, None


def _is_dev_mode() -> bool:
    return bool(
        getattr(settings, "PENPAL_DEV", False)
        or getattr(settings, "DEV_MODE", False)
    )


def check_headers(
    headers: Mapping[str, Any],
) -> tuple[int, dict[str, str], dict[str, Any]] | None:
    """
    Framework-agnostic access & rate-limit guard for Cloudflare Workers and HTTP routers.
    Returns `(status_code, extra_headers, json_body)` when denied, else `None`.
    """
    if getattr(settings, "PENPAL_REQUIRE_APP_JWS", False):
        try:
            identity = entitlements.verify_app(headers)
        except entitlements.EntitlementError:
            return (401, {}, {"error": "A valid App Store app identity is required."})
        token = identity.usage_key
        # The signed App Store identity is stable across the account's devices.
        # The client-controlled installation ID must not split its quota.
        headers = {}
    else:
        token = None

    configured = set(getattr(settings, "PENPAL_TOKENS", set()) or set())
    if token is None and not configured:
        if _is_dev_mode():
            return None
        return (
            503,
            {},
            {"error": "Server authentication is not configured."},
        )
    elif token is None:
        token = _token_from_headers(headers)
        if not token or not _token_is_valid(token, configured):
            return (401, {}, {"error": "Invalid or missing access token."})

    bucket_key, cap_key = _rate_limit_keys(token, headers)
    now = time.time()
    per_minute = max(1, int(getattr(settings, "RATE_LIMIT_PER_MINUTE", 20)))
    per_day = max(1, int(getattr(settings, "RATE_LIMIT_PER_DAY", 100)))
    with _lock:
        minute = _get_bucket(_minute_hits, bucket_key, MINUTE, now)
        day = _get_bucket(_day_hits, bucket_key, DAY, now)

        if len(minute) >= per_minute:
            retry = max(1, int(MINUTE - (now - minute[0])) + 1)
            return (
                429,
                {"Retry-After": str(retry)},
                {"error": "Too many requests — give it a moment."},
            )

        if len(day) >= per_day:
            retry = max(1, int(DAY - (now - day[0])) + 1)
            return (
                429,
                {"Retry-After": str(retry)},
                {"error": "Daily limit reached."},
            )

        if cap_key is not None:
            cap_minute = _get_bucket(_minute_hits, cap_key, MINUTE, now)
            cap_day = _get_bucket(_day_hits, cap_key, DAY, now)
            if len(cap_minute) >= per_minute * 10:
                retry = max(1, int(MINUTE - (now - cap_minute[0])) + 1)
                return (
                    429,
                    {"Retry-After": str(retry)},
                    {"error": "Too many requests from this network — give it a moment."},
                )
            if len(cap_day) >= per_day * 10:
                retry = max(1, int(DAY - (now - cap_day[0])) + 1)
                return (
                    429,
                    {"Retry-After": str(retry)},
                    {"error": "Daily network limit reached."},
                )
            cap_minute.append(now)
            cap_day.append(now)

        minute.append(now)
        day.append(now)
    return None


def check(request):
    """
    Django REST Framework wrapper around `check_headers`.
    Returns an error `Response` when the request must be refused, else `None`.
    """
    from rest_framework.response import Response

    meta = getattr(request, "META", None) or getattr(request, "headers", None) or {}
    denied = check_headers(meta)
    if denied is None:
        return None
    status_code, extra_headers, payload = denied
    response = Response(payload, status=status_code)
    for k, v in extra_headers.items():
        response[k] = v
    return response


def reset() -> None:
    """Test hook."""
    with _lock:
        _minute_hits.clear()
        _day_hits.clear()
