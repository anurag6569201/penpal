"""Atomic free-use limits and non-expiring Studio credit wallets."""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timezone

FREE_STUDIO_PER_DAY = 2
REQUESTS_PER_DAY = 100

# Credit pack identifiers are consumable App Store products. Product type and
# credit amount are decided on the server; the client never supplies a value.
CREDIT_PACKS = {
    "anurag.penpal.ai.credits.100": 100,
    "anurag.penpal.ai.credits.250": 250,
    "anurag.penpal.ai.credits.500": 500,
}

# Credit charges reserve an estimated $0.01 of Gemini usage per credit, with
# a 25% buffer for bounded route fan-out. Keep the costs aligned with the caps
# and retry counts in gemini.py. Packs currently sell for about $0.05/credit
# before Apple's commission. Basic writing and math stay free under the 100
# request daily limit; Studio gives two free creations per UTC day.
CREDIT_ROUTE_COSTS = {
    "/api/interactive": 75,
    # Automatic repairs are bundled into the original interactive-block cost.
    # They still count toward the ordinary request/rate cap.
    "/api/arrange": 200,
    "/api/worksheet": 15,
    "/api/solve-worksheet": 15,
    "/api/import-page": 8,
    "/api/illustrate": 5,
    "/api/trace-image": 1,
    "/api/trace": 1,
    "/api/vision-turn": 20,
}


@dataclass(frozen=True)
class UsageReservation:
    kind: str
    day: str


def today_utc() -> str:
    return datetime.now(timezone.utc).date().isoformat()


def is_null_row(row) -> bool:
    return row is None or type(row).__name__ in ("JsNull", "JsUndefined")


async def credit_balance(db, principal: str) -> int:
    row = await db.prepare(
        "SELECT balance FROM penpal_credit_wallet WHERE principal = ?"
    ).bind(principal).first()
    return 0 if is_null_row(row) else max(0, int(row.balance))


async def free_studio_remaining(db, principal: str, *, today: str | None = None) -> int:
    current_day = today or today_utc()
    row = await db.prepare(
        "SELECT studio_used FROM penpal_daily_usage WHERE principal = ? AND day = ?"
    ).bind(principal, current_day).first()
    used = 0 if is_null_row(row) else max(0, int(row.studio_used))
    return max(0, FREE_STUDIO_PER_DAY - used)


# Consume one of today's free Studio actions and count the cloud request in the
# same atomic statement. A concurrent request cannot receive the same slot.
FREE_STUDIO_SQL = """
INSERT INTO penpal_daily_usage (principal, day, requests_used, studio_used)
VALUES (?, ?, 1, 1)
ON CONFLICT (principal, day) DO UPDATE SET
    requests_used = penpal_daily_usage.requests_used + 1,
    studio_used = penpal_daily_usage.studio_used + 1
WHERE penpal_daily_usage.requests_used < ?
  AND penpal_daily_usage.studio_used < ?
RETURNING studio_used
"""

REQUEST_SQL = """
INSERT INTO penpal_daily_usage (principal, day, requests_used)
VALUES (?, ?, 1)
ON CONFLICT (principal, day) DO UPDATE SET
    requests_used = penpal_daily_usage.requests_used + 1
WHERE penpal_daily_usage.requests_used < ?
RETURNING requests_used
"""

DEBIT_CREDIT_SQL = """
UPDATE penpal_credit_wallet
SET balance = balance - ?
WHERE principal = ? AND balance >= ?
RETURNING balance
"""

ROLLBACK_STUDIO_SQL = """
UPDATE penpal_daily_usage
SET requests_used = MAX(0, requests_used - 1),
    studio_used = MAX(0, studio_used - 1)
WHERE principal = ? AND day = ?
"""

ROLLBACK_REQUEST_SQL = """
UPDATE penpal_daily_usage
SET requests_used = MAX(0, requests_used - 1)
WHERE principal = ? AND day = ?
"""

REFUND_CREDIT_SQL = """
UPDATE penpal_credit_wallet
SET balance = balance + ?
WHERE principal = ?
"""


async def consume(db, principal: str, path: str) -> UsageReservation | None:
    """Reserve a free daily request/Studio slot or debit purchased credits."""
    current_day = today_utc()
    cost = CREDIT_ROUTE_COSTS.get(path)
    if cost is not None:
        free_result = await db.prepare(FREE_STUDIO_SQL).bind(
            principal, current_day, REQUESTS_PER_DAY, FREE_STUDIO_PER_DAY
        ).first()
        if not is_null_row(free_result):
            return UsageReservation("free_studio", current_day)

        # Paid Studio actions still count toward the hard daily request ceiling.
        # Reserve that slot before charging; if the balance is insufficient,
        # immediately return the request slot to the user.
        request_result = await db.prepare(REQUEST_SQL).bind(
            principal, current_day, REQUESTS_PER_DAY
        ).first()
        if is_null_row(request_result):
            return None
        try:
            result = await db.prepare(DEBIT_CREDIT_SQL).bind(
                cost, principal, cost
            ).first()
        except Exception:
            try:
                await db.prepare(ROLLBACK_REQUEST_SQL).bind(principal, current_day).run()
            except Exception:
                pass
            raise
        if is_null_row(result):
            await db.prepare(ROLLBACK_REQUEST_SQL).bind(principal, current_day).run()
            return None
        return UsageReservation("credits", current_day)

    result = await db.prepare(REQUEST_SQL).bind(
        principal, current_day, REQUESTS_PER_DAY
    ).first()
    return UsageReservation("request", current_day) if not is_null_row(result) else None


async def rollback(db, principal: str, path: str, reservation: UsageReservation) -> None:
    """Undo a reservation when validation or generation returns an error."""
    if reservation.kind == "free_studio":
        await db.prepare(ROLLBACK_STUDIO_SQL).bind(principal, reservation.day).run()
    elif reservation.kind == "request":
        await db.prepare(ROLLBACK_REQUEST_SQL).bind(principal, reservation.day).run()
    elif reservation.kind == "credits":
        cost = CREDIT_ROUTE_COSTS.get(path, 0)
        if cost > 0:
            await db.prepare(REFUND_CREDIT_SQL).bind(cost, principal).run()
            await db.prepare(ROLLBACK_REQUEST_SQL).bind(principal, reservation.day).run()


async def record_purchase(
    db,
    *,
    principal: str,
    transaction_id: str,
    product_id: str,
    purchased_at_ms: int,
) -> tuple[int, bool]:
    """Record a verified Apple consumable once; a DB trigger credits the wallet."""
    credits = CREDIT_PACKS.get(product_id)
    if credits is None:
        raise ValueError("Unknown credit product")
    result = await db.prepare(
        "INSERT OR IGNORE INTO penpal_credit_purchases "
        "(transaction_id, principal, product_id, credits, purchased_at_ms) "
        "VALUES (?, ?, ?, ?, ?) RETURNING transaction_id"
    ).bind(transaction_id, principal, product_id, credits, purchased_at_ms).first()
    credited = not is_null_row(result)
    return await credit_balance(db, principal), credited


async def remaining_daily_requests(db, principal: str, *, today: str | None = None) -> int:
    current_day = today or today_utc()
    row = await db.prepare(
        "SELECT requests_used FROM penpal_daily_usage WHERE principal = ? AND day = ?"
    ).bind(principal, current_day).first()
    used = 0 if is_null_row(row) else max(0, int(row.requests_used))
    return max(0, REQUESTS_PER_DAY - used)
