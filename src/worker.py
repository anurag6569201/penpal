"""
Cloudflare Python Worker entrypoint for the Penpal brain (`penpal-brain`).

Deploys directly to Cloudflare Workers (`uv run pywrangler deploy`) using the
`python_workers` runtime, and can also be run locally as a standalone zero-Django
server on port 8000 (`python src/worker.py`).
"""

from __future__ import annotations

from collections.abc import Mapping
from datetime import datetime, timedelta, timezone
from pathlib import Path
import sys
import json
from urllib.parse import urlsplit

# Ensure the repository root is on sys.path both in Pyodide and local execution.
_ROOT = Path(__file__).resolve().parent.parent
if str(_ROOT) not in sys.path:
    sys.path.insert(0, str(_ROOT))

# Prefer the packaged math dependencies in the Python Worker filesystem.
if sys.platform == "emscripten":
    for location in sys.path:
        archive = Path(location) / "penpal-math.zip"
        if archive.is_file():
            sys.path.insert(0, str(archive))
            break

from chat.config import bind_worker_env, parse_tokens  # noqa: E402
from chat import access, entitlements, quota  # noqa: E402
from chat.router import (  # noqa: E402
    MAX_REQUEST_BODY_BYTES,
    dispatch,
    preflight_request,
)

try:
    from workers import Response, WorkerEntrypoint
except ImportError:
    class WorkerEntrypoint:  # type: ignore[no-redef]
        def __init__(self, ctx=None, env=None):
            self.ctx = ctx
            self.env = env

    class Response:  # type: ignore[no-redef]
        def __init__(self, body: str | bytes = "", status: int = 200,
                     headers: dict[str, str] | None = None):
            self.status = status
            self.headers = dict(headers or {})
            self.body = body.encode("utf-8") if isinstance(body, str) else body


def _extract_headers(request: object) -> dict[str, str]:
    headers: dict[str, str] = {}
    req_headers = getattr(request, "headers", None)
    if req_headers is None:
        return headers
    if isinstance(req_headers, Mapping):
        return {str(k): str(v) for k, v in req_headers.items() if v is not None}
    try:
        for key, value in req_headers.entries():
            headers[str(key)] = str(value)
    except Exception:  # noqa: BLE001
        for name in (
            "Authorization",
            "Content-Type",
            "Content-Length",
            "Origin",
            "Accept",
            "X-Penpal-Token",
            "X-Penpal-Device-Id",
            "X-Penpal-App-JWS",
            "X-Penpal-Pro-JWS",
            "CF-Connecting-IP",
            "X-Conversation-Id",
        ):
            try:
                val = req_headers.get(name)
            except Exception:  # noqa: BLE001
                val = None
            if val:
                headers[name] = str(val)
    return headers


class Default(WorkerEntrypoint):
    """Cloudflare Python Worker entrypoint (`main = "src/worker.py"`)."""

    async def fetch(self, request):
        env = getattr(self, "env", None)
        with bind_worker_env(env):
            return await self._fetch_bound(request, env)

    async def _fetch_bound(self, request, env):
        method = str(getattr(request, "method", "GET"))
        url = str(getattr(request, "url", "/"))
        path = urlsplit(url).path.rstrip("/") or "/"
        headers = _extract_headers(request)
        if path in ("/privacy", "/support") and method.upper() == "GET":
            try:
                html = (Path(__file__).parent / f"{path[1:]}.html").read_text()
            except OSError:
                from chat.release_assets import PRIVACY_HTML, SUPPORT_HTML
                html = PRIVACY_HTML if path == "/privacy" else SUPPORT_HTML
            return Response(html,
                            headers={"Content-Type": "text/html; charset=utf-8",
                                     "Cache-Control": "public, max-age=3600"})

        if path == "/api/quota" and method.upper() == "GET":
            denied = access.check_headers(headers)
            if denied is not None:
                status, extra_headers, payload = denied
                return Response(json.dumps(payload), status=status,
                                headers={"Content-Type": "application/json", **extra_headers})
            try:
                identity = entitlements.verify_app(headers)
                db = getattr(env, "DB", None)
                if db is None:
                    raise RuntimeError("Missing D1 binding")
                remaining = await quota.free_studio_remaining(db, identity.usage_key)
                credits = await quota.credit_balance(db, identity.usage_key)
                return Response(json.dumps({
                    "remaining_studio": remaining,
                    "credit_balance": credits,
                    "free_studio_daily_limit": quota.FREE_STUDIO_PER_DAY,
                }),
                                headers={"Content-Type": "application/json"})
            except entitlements.EntitlementError:
                return Response('{"error":"App Store identity could not be verified"}',
                                status=401, headers={"Content-Type": "application/json"})
            except Exception:
                return Response('{"error":"Usage service unavailable"}',
                                status=503, headers={"Content-Type": "application/json"})

        if path == "/api/credits/purchase":
            if method.upper() != "POST":
                return Response('{"error":"Method not allowed"}', status=405,
                                headers={"Content-Type": "application/json"})
            denied = access.check_headers(headers)
            if denied is not None:
                status, extra_headers, payload = denied
                return Response(json.dumps(payload), status=status,
                                headers={"Content-Type": "application/json", **extra_headers})
            try:
                identity = entitlements.verify_app(headers)
            except entitlements.EntitlementError:
                return Response('{"error":"App Store identity could not be verified"}',
                                status=401, headers={"Content-Type": "application/json"})
            db = getattr(env, "DB", None)
            if db is None:
                return Response('{"error":"Usage store is not configured"}', status=503,
                                headers={"Content-Type": "application/json"})
            for key, value in headers.items():
                if str(key).lower() == "content-length" and value:
                    try:
                        if int(value) > 24_000:
                            return Response('{"error":"Purchase proof is too large"}',
                                            status=413,
                                            headers={"Content-Type": "application/json"})
                    except ValueError:
                        return Response('{"error":"Invalid Content-Length"}', status=400,
                                        headers={"Content-Type": "application/json"})
            try:
                body_text = await request.text()
                if len(body_text.encode("utf-8")) > 24_000:
                    return Response('{"error":"Purchase proof is too large"}', status=413,
                                    headers={"Content-Type": "application/json"})
                body = json.loads(body_text)
                signed = body.get("signed_transaction") if isinstance(body, dict) else None
                purchase = entitlements.verify_credit_transaction(signed, identity)
                balance, credited = await quota.record_purchase(
                    db,
                    principal=identity.usage_key,
                    transaction_id=purchase.transaction_id,
                    product_id=purchase.product_id,
                    purchased_at_ms=purchase.purchased_at_ms,
                )
                return Response(json.dumps({
                    "credit_balance": balance,
                    "credited": credited,
                }), headers={"Content-Type": "application/json"})
            except entitlements.EntitlementError:
                return Response('{"error":"Credit purchase could not be verified"}',
                                status=401, headers={"Content-Type": "application/json"})
            except (ValueError, TypeError, json.JSONDecodeError):
                return Response('{"error":"Invalid credit purchase request"}', status=400,
                                headers={"Content-Type": "application/json"})
            except Exception:
                return Response('{"error":"Credit wallet unavailable"}', status=503,
                                headers={"Content-Type": "application/json"})

        # Validate route, HTTP method, Content-Length, and auth BEFORE buffering
        # the body into Pyodide's 128 MB heap.
        early = preflight_request(method=method, url_or_path=url, headers=headers, env=env)
        if early is not None:
            return Response(
                early.body_text(),
                status=early.status,
                headers=early.merged_headers(),
            )

        # A signed app download identifies an Apple Account. D1 applies an
        # atomic daily quota before the body is read or a Gemini call is made.
        reservation = None
        if str(getattr(env, "PENPAL_REQUIRE_APP_JWS", "")).lower() in ("true", "1", "yes"):
            try:
                identity = entitlements.verify_app(headers)
                db = getattr(env, "DB", None)
                if db is None:
                    return Response('{"error":"Usage store is not configured"}', status=503,
                                    headers={"Content-Type": "application/json"})
                reservation = await quota.consume(db, identity.usage_key, path)
            except entitlements.EntitlementError:
                return Response('{"error":"App Store identity could not be verified"}', status=401,
                                headers={"Content-Type": "application/json"})
            except Exception:
                return Response('{"error":"Usage service unavailable"}', status=503,
                                headers={"Content-Type": "application/json"})
            if reservation is None:
                remaining_requests = await quota.remaining_daily_requests(
                    db, identity.usage_key
                )
                if remaining_requests == 0:
                    return Response(json.dumps({"error": "Daily cloud limit reached"}), status=429,
                                    headers={"Content-Type": "application/json"})
                credit_cost = quota.CREDIT_ROUTE_COSTS.get(path, 0)
                if credit_cost:
                    balance = await quota.credit_balance(db, identity.usage_key)
                    return Response(json.dumps({
                        "error": "Not enough Studio credits",
                        "required_credits": credit_cost,
                        "credit_balance": balance,
                    }), status=402,
                                    headers={"Content-Type": "application/json"})
                return Response(json.dumps({"error": "Daily cloud limit reached"}), status=429,
                                headers={"Content-Type": "application/json"})

        body_text = ""
        if method.upper() not in ("GET", "HEAD", "OPTIONS"):
            try:
                body_text = await request.text()
            except Exception:
                if reservation is not None:
                    try:
                        await quota.rollback(db, identity.usage_key, path, reservation)
                    except Exception:
                        pass
                return Response('{"error":"Could not read request body"}', status=400,
                                headers={"Content-Type": "application/json"})
            if len(body_text.encode("utf-8")) > MAX_REQUEST_BODY_BYTES:
                if reservation is not None:
                    try:
                        await quota.rollback(db, identity.usage_key, path, reservation)
                    except Exception:
                        pass
                return Response(
                    '{"error": "Request payload too large"}',
                    status=413,
                    headers={"Content-Type": "application/json"},
                )

        try:
            result = dispatch(
                method=method,
                url_or_path=url,
                headers=headers,
                body=body_text,
                env=env,
                skip_access_check=True,
            )
        except Exception:
            if reservation is not None:
                try:
                    await quota.rollback(db, identity.usage_key, path, reservation)
                except Exception:
                    pass
            return Response('{"error":"Request could not be completed"}', status=503,
                            headers={"Content-Type": "application/json"})
        if reservation is not None and result.status >= 400:
            try:
                await quota.rollback(db, identity.usage_key, path, reservation)
            except Exception:
                pass
        merged_headers = result.merged_headers()
        if result.is_stream and result.stream is not None:
            try:
                from js import TransformStream, Uint8Array  # type: ignore[import-not-found]
                from pyodide.ffi import to_js  # type: ignore[import-not-found]
                import asyncio

                ts = TransformStream.new()
                writer = ts.writable.getWriter()

                async def _pump() -> None:
                    try:
                        for chunk in result.iter_chunks():
                            encoded = chunk.encode("utf-8")
                            await writer.write(Uint8Array.new(to_js(encoded)))
                            await asyncio.sleep(0)
                    finally:
                        await writer.close()

                task = asyncio.ensure_future(_pump())
                ctx = getattr(self, "ctx", None)
                if ctx is not None and hasattr(ctx, "waitUntil"):
                    ctx.waitUntil(to_js(task))
                return Response(ts.readable, status=result.status, headers=merged_headers)
            except Exception:  # noqa: BLE001 — local/non-JS fallback
                pass

        return Response(
            result.body_text(),
            status=result.status,
            headers=merged_headers,
        )

    async def scheduled(self, controller, env, ctx):
        cutoff = (datetime.now(timezone.utc) - timedelta(days=30)).date().isoformat()
        db = getattr(env, "DB", None)
        if db is not None:
            await db.prepare("DELETE FROM penpal_daily_usage WHERE day < ?").bind(cutoff).run()
            old_ms = int((datetime.now(timezone.utc) - timedelta(days=30)).timestamp() * 1000)
            await db.prepare("DELETE FROM penpal_pro_status WHERE valid_until_ms < ?").bind(old_ms).run()


def run_local_server(host: str = "0.0.0.0", port: int = 8000) -> None:
    """Run the Penpal Worker router locally on port 8000 without Django."""
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    import os

    try:
        from dotenv import load_dotenv
        load_dotenv(_ROOT / ".env")
    except ImportError:
        pass

    dev_mode = os.environ.get("PENPAL_DEV", "").strip().lower() in ("1", "true", "yes", "on")
    if os.environ.get("PENPAL_REQUIRE_APP_JWS", "").strip().lower() in ("1", "true", "yes", "on"):
        raise RuntimeError("Signed App Store mode requires the Cloudflare Worker and its D1 binding.")
    tokens = parse_tokens(os.environ.get("PENPAL_TOKENS", ""))
    if not dev_mode and not tokens:
        raise RuntimeError(
            "Refusing to start without PENPAL_TOKENS (or PENPAL_DEV=1 for local dev)."
        )

    class WorkerHTTPRequestHandler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def _send_route_response(self, result) -> None:
            merged = result.merged_headers()
            if result.is_stream and result.stream is not None:
                self.send_response(result.status)
                for k, v in merged.items():
                    self.send_header(k, v)
                self.send_header("Connection", "close")
                self.end_headers()
                for chunk in result.iter_chunks():
                    data = chunk.encode("utf-8")
                    if data:
                        self.wfile.write(data)
                        self.wfile.flush()
                self.close_connection = True
                return

            body_bytes = result.body_text().encode("utf-8")
            self.send_response(result.status)
            for k, v in merged.items():
                self.send_header(k, v)
            self.send_header("Content-Length", str(len(body_bytes)))
            self.end_headers()
            if body_bytes:
                self.wfile.write(body_bytes)

        def _handle(self) -> None:
            hdrs = {k: v for k, v in self.headers.items()}
            hdrs["REMOTE_ADDR"] = self.client_address[0] if self.client_address else ""
            early = preflight_request(
                method=self.command,
                url_or_path=self.path,
                headers=hdrs,
            )
            if early is not None:
                self._send_route_response(early)
                return

            raw_len = self.headers.get("Content-Length") or "0"
            try:
                length = int(raw_len)
            except ValueError:
                length = -1
            if length < 0 or length > MAX_REQUEST_BODY_BYTES:
                self.send_response(413 if length > MAX_REQUEST_BODY_BYTES else 400)
                payload = b'{"error": "Invalid or oversized Content-Length"}'
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return

            body = self.rfile.read(length) if length > 0 else b""
            result = dispatch(
                method=self.command,
                url_or_path=self.path,
                headers=hdrs,
                body=body,
                skip_access_check=True,
            )
            self._send_route_response(result)

        def do_GET(self) -> None:  # noqa: N802
            self._handle()

        def do_POST(self) -> None:  # noqa: N802
            self._handle()

        def do_OPTIONS(self) -> None:  # noqa: N802
            self._handle()

    server = ThreadingHTTPServer((host, port), WorkerHTTPRequestHandler)
    print(f"Penpal Python Worker listening on http://{host}:{port}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    run_local_server()
