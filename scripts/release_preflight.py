#!/usr/bin/env python3
"""Fail closed if a production Worker deploy lacks its identity/usage binding."""

from __future__ import annotations

import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parent.parent


def main() -> int:
    config = json.loads((ROOT / "wrangler.jsonc").read_text())
    errors: list[str] = []
    variables = config.get("vars", {})
    if str(variables.get("PENPAL_REQUIRE_APP_JWS", "")).lower() != "true":
        errors.append("PENPAL_REQUIRE_APP_JWS must be true")
    app_id = str(variables.get("PENPAL_APP_APPLE_ID", ""))
    if not app_id.isascii() or not app_id.isdecimal():
        errors.append("PENPAL_APP_APPLE_ID must be the numeric App Store Connect app ID")
    databases = config.get("d1_databases", [])
    if not any(db.get("binding") == "DB" and db.get("database_id") for db in databases):
        errors.append("wrangler.jsonc needs a production D1 binding named DB")
    info = (ROOT / "penpal" / "Info.plist").read_text()
    if "PENPAL_ACCESS_TOKEN" in info:
        errors.append("Remove PENPAL_ACCESS_TOKEN from the app Info.plist")
    base = (ROOT / "Config" / "Base.xcconfig").read_text()
    if "PENPAL_PRIVACY_POLICY_URL = https:" not in base:
        errors.append("Configure a public HTTPS privacy policy URL")
    if "PENPAL_SUPPORT_EMAIL = " not in base or "PENPAL_SUPPORT_EMAIL = \n" in base:
        errors.append("Configure a public support email")

    if errors:
        for error in errors:
            print(f"Release blocked: {error}", file=sys.stderr)
        return 1
    print("Local production configuration checks passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
