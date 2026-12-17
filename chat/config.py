"""
Framework-agnostic configuration for the Penpal brain.

Works identically inside:
1. Cloudflare Python Workers (`WorkerEntrypoint.env` bound per request)
2. Standalone Python worker server (`os.environ` / `.env`)
3. Django test suite (`django.conf.settings` + `@override_settings`)
"""

from __future__ import annotations

import contextvars
from contextlib import contextmanager
import os
import sys
from typing import Any

_worker_env: contextvars.ContextVar[dict[str, Any] | None] = contextvars.ContextVar(
    "penpal_worker_env", default=None
)

_DEFAULTS: dict[str, Any] = {
    "GEMINI_API_KEY": "",
    "GEMINI_MODEL": "gemini-3.5-flash-lite",
    "GEMINI_FAST_MODEL": "",
    "GEMINI_VERIFY_MODEL": "",
    "GEMINI_IMPORT_MODEL": "",
    "GEMINI_ILLUSTRATOR_MODEL": "",
    "GEMINI_IMAGE_MODEL": "gemini-3.1-flash-lite-image",
    "GEMINI_DETAILED_IMAGE_MODEL": "gemini-3.1-flash-lite-image",
    "GEMINI_TIMEOUT_SECONDS": 240,
    "ILLUSTRATOR_TRACE_ENABLED": True,
    "GEMINI_LANGUAGE_MODEL": "",
    "GEMINI_DEBATE_MODEL": "",
    "GEMINI_VISION_MODEL": "",
    "PENPAL_TOKENS": set(),
    "PENPAL_REQUIRE_APP_JWS": False,
    "PENPAL_ALLOW_SANDBOX_JWS": False,
    "PENPAL_APP_APPLE_ID": "",
    "PENPAL_BUNDLE_ID": "anurag.penpal",
    "APPLE_IAP_KEY_ID": "",
    "APPLE_IAP_ISSUER_ID": "",
    "APPLE_IAP_PRIVATE_KEY": "",
    "RATE_LIMIT_PER_MINUTE": 20,
    "RATE_LIMIT_PER_DAY": 100,
    "PENPAL_DEV": False,
    "DEV_MODE": False,
    "CORS_ALLOWED_ORIGINS": [],
}

_BOOL_KEYS = {"ILLUSTRATOR_TRACE_ENABLED", "PENPAL_DEV", "DEV_MODE", "PENPAL_REQUIRE_APP_JWS", "PENPAL_ALLOW_SANDBOX_JWS"}
_INT_KEYS = {"RATE_LIMIT_PER_MINUTE", "RATE_LIMIT_PER_DAY", "GEMINI_TIMEOUT_SECONDS"}


def parse_tokens(raw: Any) -> set[str]:
    if isinstance(raw, (set, list, tuple, frozenset)):
        return {str(t).strip() for t in raw if str(t).strip()}
    if isinstance(raw, str):
        return {t.strip() for t in raw.split(",") if t.strip()}
    return set()


def _parse_origins(raw: Any) -> list[str]:
    if isinstance(raw, (list, tuple, set, frozenset)):
        return [str(o).strip() for o in raw if str(o).strip()]
    if isinstance(raw, str):
        return [o.strip() for o in raw.split(",") if o.strip()]
    return []


def _is_js_undefined(val: Any) -> bool:
    return type(val).__name__ == "JsUndefined"


def _coerce(name: str, value: Any) -> Any:
    if value is None or _is_js_undefined(value):
        return None
    if name == "PENPAL_TOKENS":
        return parse_tokens(value)
    if name == "CORS_ALLOWED_ORIGINS":
        return _parse_origins(value)
    if name in _BOOL_KEYS:
        if isinstance(value, bool):
            return value
        s = str(value).strip().lower()
        if not s:
            return bool(_DEFAULTS.get(name, False))
        return s in ("1", "true", "yes", "on")
    if name in _INT_KEYS:
        try:
            return int(value)
        except (TypeError, ValueError):
            return _DEFAULTS[name]
    return str(value)


def _read_attr_or_key(env: Any, key: str) -> Any:
    if isinstance(env, dict):
        return env.get(key, None)
    try:
        val = getattr(env, key, None)
    except Exception:  # noqa: BLE001
        return None
    return None if _is_js_undefined(val) else val


def extract_env_dict(env: Any) -> dict[str, Any]:
    """Convert a Cloudflare Worker `env` object or mapping into a Python dict."""
    if env is None:
        return {}
    out: dict[str, Any] = {}
    for k in _DEFAULTS:
        val = _read_attr_or_key(env, k)
        if val is None and k == "ILLUSTRATOR_TRACE_ENABLED":
            val = _read_attr_or_key(env, "ILLUSTRATOR_TRACE")
        if (val is None or str(val).strip() == "") and k == "PENPAL_TOKENS":
            val = _read_attr_or_key(env, "PENPAL_ACCESS_TOKEN")
        if val is not None:
            coerced = _coerce(k, val)
            if coerced is not None:
                out[k] = coerced

    # A bound Worker `env` is a production/Worker isolate unless it explicitly
    # opts into PENPAL_DEV=1. Setting explicit defaults on `out` ensures an
    # unset PENPAL_TOKENS on Cloudflare Workers fails closed rather than
    # falling through to host environment or permissive defaults.
    dev = bool(out.get("PENPAL_DEV", False) or out.get("DEV_MODE", False))
    out["PENPAL_DEV"] = dev
    out["DEV_MODE"] = dev
    out.setdefault("PENPAL_TOKENS", set())
    return out


def has_bound_worker_env() -> bool:
    """True when executing inside an active Cloudflare Worker `env` binding."""
    bound = _worker_env.get()
    return bool(bound)


@contextmanager
def bind_worker_env(env: Any):
    """Bind Cloudflare Worker `self.env` for the duration of a request."""
    if env is None:
        yield {}
        return
    extracted = extract_env_dict(env)
    token = _worker_env.set(extracted)
    try:
        yield extracted
    finally:
        _worker_env.reset(token)


def _django_settings():
    if "django.conf" not in sys.modules:
        return None
    try:
        from django.conf import settings as dj_settings
        if dj_settings.configured:
            return dj_settings
    except Exception:  # noqa: BLE001
        return None
    return None


class RuntimeSettings:
    """
    Drop-in proxy for `settings.<NAME>` that resolves from:
    1. Bound Cloudflare Worker `env` (if inside a Worker fetch handler)
    2. Configured `django.conf.settings` (if running under Django / `manage.py test`)
    3. `os.environ`
    4. `_DEFAULTS`
    """

    def __getattr__(self, name: str) -> Any:
        bound = _worker_env.get()
        if bound and name in bound:
            return bound[name]

        dj = _django_settings()
        if dj is not None and hasattr(dj, name):
            return getattr(dj, name)
        if name == "PENPAL_DEV" and dj is not None and hasattr(dj, "DEV_MODE"):
            return bool(getattr(dj, "DEV_MODE"))

        env_val = os.environ.get(name)
        if env_val is None and name == "ILLUSTRATOR_TRACE_ENABLED":
            env_val = os.environ.get("ILLUSTRATOR_TRACE")
        if env_val is None and name == "DEV_MODE":
            env_val = os.environ.get("PENPAL_DEV")
        if env_val is not None:
            coerced = _coerce(name, env_val)
            if coerced is not None:
                return coerced

        if name in _DEFAULTS:
            default = _DEFAULTS[name]
            if isinstance(default, set):
                return set(default)
            if isinstance(default, list):
                return list(default)
            return default

        raise AttributeError(f"RuntimeSettings has no attribute {name!r}")


runtime_settings = RuntimeSettings()
