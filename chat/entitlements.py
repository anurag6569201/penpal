"""Verify Apple-signed app identity and consumable purchases on the server.

The client may inspect StoreKit entitlements for its UI, but it never decides
which backend routes are paid. Neither an installation UUID nor a bundled API
token is an authority for a paid request.
"""

from __future__ import annotations

from dataclasses import dataclass
import base64
from pathlib import Path
import time
from typing import Any, Mapping

from .config import runtime_settings as settings
from .quota import CREDIT_PACKS

PRO_PRODUCT_IDS = frozenset({
    "anurag.penpal.pro.monthly",
    "anurag.penpal.pro.yearly",
})
PRO_ROUTES = frozenset({
    "/api/interactive", "/api/arrange", "/api/worksheet",
    "/api/solve-worksheet", "/api/import-page", "/api/illustrate",
    "/api/trace-image", "/api/trace", "/api/vision-turn",
})
REPAIR_ROUTE = "/api/interactive/repair"
APP_JWS_HEADER = "x-penpal-app-jws"
PRO_JWS_HEADER = "x-penpal-pro-jws"
MAX_JWS_LENGTH = 16_384


class EntitlementError(ValueError):
    """Signed identity is absent, invalid, or not entitled."""


@dataclass(frozen=True)
class AppIdentity:
    principal: str
    environment: str

    @property
    def usage_key(self) -> str:
        """Keep sandbox balances and quotas separate from live accounts."""
        return f"sandbox:{self.principal}" if self.environment == "Sandbox" else self.principal


def _header(headers: Mapping[str, Any], name: str) -> str:
    wanted = name.lower()
    for key, value in headers.items():
        normalized = str(key).lower().replace("http_", "").replace("_", "-")
        if normalized == wanted:
            return str(value or "").strip()
    return ""


def _root_certificates() -> list[bytes]:
    root = Path(__file__).resolve().parent.parent
    candidates = (root / "certs", root / "src" / "certs")
    cert_dir = next((candidate for candidate in candidates if candidate.is_dir()), None)
    if cert_dir is None:
        try:
            from .release_assets import APPLE_ROOTS_BASE64
            return [base64.b64decode(encoded) for encoded in APPLE_ROOTS_BASE64]
        except (ImportError, ValueError) as exc:
            raise EntitlementError("Apple certificate bundle is missing") from exc
    names = ("AppleIncRootCertificate.cer", "AppleRootCA-G2.cer", "AppleRootCA-G3.cer")
    try:
        return [(cert_dir / name).read_bytes() for name in names]
    except OSError as exc:
        raise EntitlementError("Apple certificate bundle is incomplete") from exc


def _verifiers():
    # Import only when signed StoreKit identity is required. Local development
    # and offline backend tests do not need the crypto package at startup.
    from appstoreserverlibrary.models.Environment import Environment
    from appstoreserverlibrary.signed_data_verifier import SignedDataVerifier

    roots = _root_certificates()
    bundle_id = str(settings.PENPAL_BUNDLE_ID or "").strip()
    app_id = str(settings.PENPAL_APP_APPLE_ID or "").strip()
    if not bundle_id or not app_id.isdecimal():
        raise EntitlementError("App Store verification is not configured")
    yield "Production", SignedDataVerifier(
        roots, False, Environment.PRODUCTION, bundle_id, int(app_id)
    )
    if getattr(settings, "PENPAL_ALLOW_SANDBOX_JWS", False):
        yield "Sandbox", SignedDataVerifier(
            roots, False, Environment.SANDBOX, bundle_id, None
        )


def _signed_value(headers: Mapping[str, Any], header_name: str) -> str:
    value = _header(headers, header_name)
    if not value or len(value) > MAX_JWS_LENGTH or value.count(".") != 2:
        raise EntitlementError("A valid App Store purchase proof is required")
    return value


def verify_app(headers: Mapping[str, Any]) -> AppIdentity:
    signed = _signed_value(headers, APP_JWS_HEADER)
    for environment, verifier in _verifiers():
        try:
            payload = verifier.verify_and_decode_app_transaction(signed)
        except Exception:  # The next allowed environment may match.
            continue
        principal = str(payload.appTransactionId or "").strip()
        if principal:
            return AppIdentity(principal=principal, environment=environment)
    raise EntitlementError("App Store app identity could not be verified")


def decode_pro(headers: Mapping[str, Any], app: AppIdentity, *,
               now_ms: int | None = None, allow_expired: bool = False):
    signed = _header(headers, PRO_JWS_HEADER)
    if not signed:
        return None
    if len(signed) > MAX_JWS_LENGTH or signed.count(".") != 2:
        return None
    now_ms = now_ms if now_ms is not None else int(time.time() * 1000)
    for environment, verifier in _verifiers():
        if environment != app.environment:
            continue
        try:
            payload = verifier.verify_and_decode_signed_transaction(signed)
        except Exception:
            return None
        valid = (
            payload.appTransactionId == app.principal
            and payload.productId in PRO_PRODUCT_IDS
            and payload.expiresDate is not None
            and (allow_expired or payload.expiresDate > now_ms)
            and payload.revocationDate is None
            and payload.isUpgraded is not True
        )
        return payload if valid else None
    return None


def verify_pro(headers: Mapping[str, Any], app: AppIdentity, *, now_ms: int | None = None) -> bool:
    return decode_pro(headers, app, now_ms=now_ms) is not None


@dataclass(frozen=True)
class VerifiedCreditPurchase:
    transaction_id: str
    product_id: str
    purchased_at_ms: int


def verify_credit_transaction(signed_transaction: str, app: AppIdentity) -> VerifiedCreditPurchase:
    """Verify a consumable transaction and bind it to this signed app identity."""
    from appstoreserverlibrary.models.Type import Type

    signed = str(signed_transaction or "").strip()
    if not signed or len(signed) > MAX_JWS_LENGTH or signed.count(".") != 2:
        raise EntitlementError("A valid App Store credit purchase is required")
    for environment, verifier in _verifiers():
        if environment != app.environment:
            continue
        try:
            payload = verifier.verify_and_decode_signed_transaction(signed)
        except Exception as exc:
            raise EntitlementError("Credit purchase could not be verified") from exc
        product_id = str(payload.productId or "").strip()
        transaction_id = str(payload.transactionId or "").strip()
        if (
            payload.appTransactionId != app.principal
            or payload.bundleId != settings.PENPAL_BUNDLE_ID
            or product_id not in CREDIT_PACKS
            or not transaction_id
            or payload.type != Type.CONSUMABLE
            or payload.quantity not in (None, 1)
            or payload.revocationDate is not None
            or payload.purchaseDate is None
        ):
            raise EntitlementError("Credit purchase does not belong to this app account")
        return VerifiedCreditPurchase(
            transaction_id=f"sandbox:{transaction_id}" if environment == "Sandbox" else transaction_id,
            product_id=product_id,
            purchased_at_ms=int(payload.purchaseDate),
        )
    raise EntitlementError("Credit purchase environment is not enabled")


async def confirm_pro_with_apple(payload, app: AppIdentity) -> bool:
    """Check Apple's current subscription status, including refunds/revocations."""
    from appstoreserverlibrary.api_client import AsyncAppStoreServerAPIClient
    from appstoreserverlibrary.models.Environment import Environment
    from appstoreserverlibrary.models.Status import Status

    private_key = str(settings.APPLE_IAP_PRIVATE_KEY or "").replace("\\n", "\n").encode()
    key_id = str(settings.APPLE_IAP_KEY_ID or "").strip()
    issuer_id = str(settings.APPLE_IAP_ISSUER_ID or "").strip()
    original_id = str(payload.originalTransactionId or "").strip()
    if not (private_key and key_id and issuer_id and original_id):
        return False
    environment = Environment.PRODUCTION if app.environment == "Production" else Environment.SANDBOX
    client = AsyncAppStoreServerAPIClient(
        private_key, key_id, issuer_id, str(settings.PENPAL_BUNDLE_ID), environment
    )
    try:
        response = await client.get_all_subscription_statuses(original_id)
    except Exception:
        return False
    finally:
        await client.async_close()

    if response.bundleId != settings.PENPAL_BUNDLE_ID:
        return False
    for group in response.data or []:
        for last in group.lastTransactions or []:
            if last.status not in (Status.ACTIVE, Status.BILLING_GRACE_PERIOD):
                continue
            if not last.signedTransactionInfo:
                continue
            current = decode_pro(
                {PRO_JWS_HEADER: last.signedTransactionInfo}, app,
                allow_expired=(last.status == Status.BILLING_GRACE_PERIOD),
            )
            if current and current.originalTransactionId == original_id:
                return True
    return False
