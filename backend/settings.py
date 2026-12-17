"""
Django settings for Penpal brain (Gemini).
"""

from pathlib import Path
import os
from dotenv import load_dotenv

BASE_DIR = Path(__file__).resolve().parent.parent
load_dotenv(BASE_DIR / ".env")

def _flag(name: str, default: str = "false") -> bool:
    return os.getenv(name, default).strip().lower() in ("1", "true", "yes")


# PEN-25 — SECURE BY DEFAULT.
#
# This used to default to DEBUG=true, ALLOWED_HOSTS=["*"] and open CORS, so
# forgetting a single env var in production exposed everything. The default is
# now locked down; the permissive LAN setup is an explicit opt-in:
#
#     PENPAL_DEV=1 python manage.py runserver 0.0.0.0:8000
#
# The failure mode is inverted on purpose. Forgetting the flag now breaks your
# phone's connection — annoying and instantly obvious. The old default failed
# silently and unsafely, which is the one thing a security default must not do.
DEV_MODE = _flag("PENPAL_DEV")
DEBUG = DEV_MODE or _flag("DJANGO_DEBUG")

# NOTE: every security-critical decision below keys off DEV_MODE, never
# DEBUG. `.env` sets DJANGO_DEBUG and load_dotenv puts it in the environment,
# so a deployment that accidentally ships its .env would otherwise re-enable
# debug — and with it the insecure fallbacks — without anyone noticing.
# DEV_MODE can only be turned on from the command line, deliberately.
SECRET_KEY = os.getenv("DJANGO_SECRET_KEY", "")
if not SECRET_KEY:
    if DEV_MODE:
        SECRET_KEY = "django-insecure-dev-only-change-me"
    else:
        raise RuntimeError(
            "DJANGO_SECRET_KEY must be set when not running in dev mode. "
            "Generate one with: python -c "
            "'from django.core.management.utils import get_random_secret_key; "
            "print(get_random_secret_key())'"
        )

_raw_hosts = [
    h.strip()
    for h in os.getenv("ALLOWED_HOSTS", "localhost,127.0.0.1,0.0.0.0").split(",")
    if h.strip()
]
# Only dev mode gets the wildcard, so a phone can reach the Mac's LAN IP
# without editing .env every time the address changes.
ALLOWED_HOSTS = ["*"] if DEV_MODE else _raw_hosts

# Production hardening. Keyed off DEV_MODE for the reason above: a stray
# DJANGO_DEBUG=true in a shipped .env must not silently disable this.
if not DEV_MODE:
    SECURE_CONTENT_TYPE_NOSNIFF = True
    SECURE_REFERRER_POLICY = "same-origin"
    SESSION_COOKIE_SECURE = True
    CSRF_COOKIE_SECURE = True
    X_FRAME_OPTIONS = "DENY"
    if _flag("PENPAL_HTTPS", "true"):
        SECURE_SSL_REDIRECT = True
        SECURE_HSTS_SECONDS = 31536000
        SECURE_HSTS_INCLUDE_SUBDOMAINS = True

INSTALLED_APPS = [
    "django.contrib.admin",
    "django.contrib.auth",
    "django.contrib.contenttypes",
    "django.contrib.sessions",
    "django.contrib.messages",
    "django.contrib.staticfiles",
    "corsheaders",
    "rest_framework",
    "chat",
]

MIDDLEWARE = [
    "django.middleware.security.SecurityMiddleware",
    "corsheaders.middleware.CorsMiddleware",
    "django.contrib.sessions.middleware.SessionMiddleware",
    "django.middleware.common.CommonMiddleware",
    "django.middleware.csrf.CsrfViewMiddleware",
    "django.contrib.auth.middleware.AuthenticationMiddleware",
    "django.contrib.messages.middleware.MessageMiddleware",
    "django.middleware.clickjacking.XFrameOptionsMiddleware",
]

ROOT_URLCONF = "backend.urls"

TEMPLATES = [
    {
        "BACKEND": "django.template.backends.django.DjangoTemplates",
        "DIRS": [],
        "APP_DIRS": True,
        "OPTIONS": {
            "context_processors": [
                "django.template.context_processors.request",
                "django.contrib.auth.context_processors.auth",
                "django.contrib.messages.context_processors.messages",
            ],
        },
    },
]

WSGI_APPLICATION = "backend.wsgi.application"

DATABASES = {
    "default": {
        "ENGINE": "django.db.backends.sqlite3",
        "NAME": BASE_DIR / "db.sqlite3",
    }
}

AUTH_PASSWORD_VALIDATORS = [
    {"NAME": "django.contrib.auth.password_validation.UserAttributeSimilarityValidator"},
    {"NAME": "django.contrib.auth.password_validation.MinimumLengthValidator"},
    {"NAME": "django.contrib.auth.password_validation.CommonPasswordValidator"},
    {"NAME": "django.contrib.auth.password_validation.NumericPasswordValidator"},
]

LANGUAGE_CODE = "en-us"
TIME_ZONE = "UTC"
USE_I18N = True
USE_TZ = True

STATIC_URL = "static/"
DEFAULT_AUTO_FIELD = "django.db.models.BigAutoField"

# iOS Simulator / device talking to local Django. Wide-open CORS is dev-only;
# in production the allowed origins must be named explicitly.
CORS_ALLOW_ALL_ORIGINS = DEV_MODE
CORS_ALLOWED_ORIGINS = [
    o.strip() for o in os.getenv("CORS_ALLOWED_ORIGINS", "").split(",") if o.strip()
]
CORS_ALLOW_HEADERS = [
    "accept",
    "accept-encoding",
    "authorization",
    "content-type",
    "dnt",
    "origin",
    "user-agent",
    "x-csrftoken",
    "x-requested-with",
    "x-conversation-id",
    "x-penpal-token",
    "x-penpal-device-id",
]

DATA_UPLOAD_MAX_MEMORY_SIZE = 10 * 1024 * 1024

REST_FRAMEWORK = {
    "DEFAULT_RENDERER_CLASSES": [
        "rest_framework.renderers.JSONRenderer",
    ],
    "DEFAULT_PARSER_CLASSES": [
        "rest_framework.parsers.JSONParser",
    ],
    "UNAUTHENTICATED_USER": None,
}

GEMINI_API_KEY = os.getenv("GEMINI_API_KEY", "")
GEMINI_MODEL = os.getenv("GEMINI_MODEL", "gemini-3.5-flash-lite")
# Hard deadline for one Gemini call. A hung request otherwise holds a worker
# until the process restarts. Generous on purpose: a large interactive build
# with a 64k output budget can legitimately take minutes.
GEMINI_TIMEOUT_SECONDS = int(os.getenv("GEMINI_TIMEOUT_SECONDS", "240"))
# PEN-29 — cheaper model for problems the CAS has already solved exactly.
# Defaults to empty, which routes everything to GEMINI_MODEL: the saving is
# opt-in, so nobody gets a quietly weaker answer without choosing it.
GEMINI_FAST_MODEL = os.getenv("GEMINI_FAST_MODEL", "")

# Photo import (PEN-35) reads a photographed page rather than solving a
# problem, which is a different job with different accuracy/cost trade-offs
# than the solve pipeline. Independently configurable so it can be pointed at
# a different model without touching GEMINI_MODEL. Defaults to empty, which
# falls back to GEMINI_MODEL.
GEMINI_IMPORT_MODEL = os.getenv("GEMINI_IMPORT_MODEL", "")

# PEN-36 — imaginative line-art planning. Independently configurable because
# long structured stroke output has different cost/quality needs than chat.
# Empty keeps the deployment simple by falling back to GEMINI_MODEL.
GEMINI_ILLUSTRATOR_MODEL = os.getenv("GEMINI_ILLUSTRATOR_MODEL", "")

# PEN-36 (trace path) — Balanced uses the fast image model; Detailed uses the
# premium model. Kept independently configurable so deployments can choose
# their own latency/cost ceiling without changing the client quality contract.
GEMINI_IMAGE_MODEL = os.getenv("GEMINI_IMAGE_MODEL", "gemini-3.1-flash-lite-image")
GEMINI_DETAILED_IMAGE_MODEL = os.getenv(
    "GEMINI_DETAILED_IMAGE_MODEL", "gemini-3.1-flash-lite-image"
)

# Legacy/default tier for clients that omit `quality`: on selects Detailed image
# tracing; off selects a Quick direct plan. Modern clients send their explicit
# tier. Direct-plan remains the bounded fallback if an image trace fails.
ILLUSTRATOR_TRACE_ENABLED = os.getenv("ILLUSTRATOR_TRACE", "1").lower() in (
    "1", "true", "yes", "on")

# PEN-37 — structured conversation plus correction. Empty uses GEMINI_MODEL.
GEMINI_LANGUAGE_MODEL = os.getenv("GEMINI_LANGUAGE_MODEL", "")

# PEN-38 — good-faith counterargument generation. Empty uses GEMINI_MODEL.
GEMINI_DEBATE_MODEL = os.getenv("GEMINI_DEBATE_MODEL", "")

# PEN-39 — image classification and non-math visual responses.
# Verified visual maths continues to use GEMINI_MODEL's math pipeline.
GEMINI_VISION_MODEL = os.getenv("GEMINI_VISION_MODEL", "")

# PEN-26 — access control.
#
# Comma-separated shared tokens. When empty AND dev mode is on, the API stays
# open for LAN testing. When empty and dev mode is OFF, the app refuses to
# start rather than quietly serving an unauthenticated, quota-spending API.
PENPAL_REQUIRE_APP_JWS = _flag("PENPAL_REQUIRE_APP_JWS")
if PENPAL_REQUIRE_APP_JWS and not DEV_MODE:
    raise RuntimeError("Signed App Store mode requires the Cloudflare Worker and its D1 binding.")
PENPAL_ALLOW_SANDBOX_JWS = _flag("PENPAL_ALLOW_SANDBOX_JWS")
PENPAL_APP_APPLE_ID = os.getenv("PENPAL_APP_APPLE_ID", "")
PENPAL_BUNDLE_ID = os.getenv("PENPAL_BUNDLE_ID", "anurag.penpal")
APPLE_IAP_KEY_ID = os.getenv("APPLE_IAP_KEY_ID", "")
APPLE_IAP_ISSUER_ID = os.getenv("APPLE_IAP_ISSUER_ID", "")
APPLE_IAP_PRIVATE_KEY = os.getenv("APPLE_IAP_PRIVATE_KEY", "")
PENPAL_TOKENS = {
    t.strip() for t in os.getenv("PENPAL_TOKENS", "").split(",") if t.strip()
}
if not PENPAL_TOKENS and not PENPAL_REQUIRE_APP_JWS and not DEV_MODE:
    raise RuntimeError(
        "PENPAL_TOKENS must be set when not running in dev mode — otherwise "
        "anyone who can reach this server can spend your Gemini quota. "
        "Set PENPAL_TOKENS=<random-string> for local server access, "
        "or run with PENPAL_DEV=1 for local testing."
    )

# Per-token limits. Solve requests are the expensive ones (solve + verify,
# sometimes + correction), so they get their own tighter budget.
RATE_LIMIT_PER_MINUTE = int(os.getenv("RATE_LIMIT_PER_MINUTE", "20"))
RATE_LIMIT_PER_DAY = int(os.getenv("RATE_LIMIT_PER_DAY", "100"))
