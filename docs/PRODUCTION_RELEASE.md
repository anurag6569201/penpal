# Penpal production release

The Cloudflare Worker handles Penpal’s Cloud AI requests and uses D1 to store
daily usage and non-expiring Studio credit balances. The iOS app sends an
Apple-signed app transaction so the Worker can verify the app and identify
its wallet.

The Worker runs Gemini answer verification without the optional SymPy helper
to fit Cloudflare's startup memory limit. The iOS app still handles offline
math, and the local Python backend still includes SymPy.

## 1. App Store Connect

1. The Penpal app record already exists for bundle ID `anurag.penpal`; its
   numeric Apple app ID is `6845498255`. This is not the developer team ID or
   the local StoreKit file's `_applicationInternalID`.
2. Create three **new Consumable** products in App Store Connect (Apple does
   not allow changing an existing product's type):
   `anurag.penpal.ai.credits.100` (100 credits, US$4.99),
   `anurag.penpal.ai.credits.250` (250 credits, US$12.99), and
   `anurag.penpal.ai.credits.500` (500 credits, US$24.99). Add English (U.S.)
   names and descriptions consistent with the in-app paywall, choose local
   storefront prices, attach the products to the first app version (1.0)
   submitted for review, and provide an IAP review screenshot. Keep the
   existing subscription products unavailable for sale; this build does not
   use them. The local `Config/Penpal.storekit` file is only a test catalog.
   Confirm the Paid Apps Agreement is active so sandbox purchases work.
3. The Worker verifies Apple's signed app and purchase transactions against
   Apple's root certificates. It does not need an App Store Connect `.p8`
   signing key for this verification flow.
4. The app privacy policy URL
   (`https://penpal-brain.anuragsingh6569201.workers.dev/privacy/`), Support
   URL (`https://penpal-brain.anuragsingh6569201.workers.dev/support/`), and
   support email (`anurag6569201@gmail.com`) are already saved. The pages in
   `src/` are served by the deployed Worker. Review the privacy page and make
   sure App Privacy matches `penpal/PrivacyInfo.xcprivacy` and the actual
   Cloudflare, Google, Apple Speech, and interactive-block data flows.
5. Finish the App Privacy questionnaire, age rating, export compliance, review
   contact, and review notes. Verify the listing draft in
   [`APP_STORE_LISTING.md`](APP_STORE_LISTING.md), upload the release build,
   capture required iPhone/iPad screenshots, and add all three credit packs to
   the version 1.0 submission.

## 2. Cloudflare D1 and secrets

Production uses the dedicated `penpal-production` D1 database bound as
`DB` in `wrangler.jsonc`. The same file sets Apple app ID `6845498255` and
requires a signed App Store identity for Cloud AI. The Gemini API key is a
Cloudflare Worker secret.

`PENPAL_ALLOW_SANDBOX_JWS` is enabled for TestFlight and App Review. Sandbox
transactions use separate balances and usage counters. Set the flag to
`false` before making the approved build publicly available. Use TestFlight
to verify the purchase flow with Apple-signed sandbox transactions.

## 3. Validation and rollout

```bash
uv run pywrangler deploy --dry-run
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild -project penpal.xcodeproj -scheme penpal -configuration Release \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

Then deploy the Worker, verify `/privacy/`, `/support/`, and `/api/health/`,
upload a signed archive to TestFlight, and verify the third daily Studio action,
all three consumable purchases, offline purchase recovery, duplicate delivery,
credit balance refresh, cloud consent, and notebook export on real iPhone and
iPad devices. Confirm daily counts and credit balances agree across two devices
signed into the same Apple Account. Disable sandbox JWS before making the
approved build publicly available.

The `deploy-cloudflare.yml` workflow runs on pushes to `main` that touch the
Worker or deployment configuration. It runs the backend checks and release
preflight before deploying the Worker. The GitHub deploy token cannot run D1
queries. Before pushing a Worker change that depends on a new migration,
apply it with a Cloudflare login that can manage the Penpal database:

```bash
uv run --locked pywrangler d1 migrations apply DB --remote
```

After the new app and Worker work together, remove the legacy
`PENPAL_TOKENS` Worker secret.

## Release gates still outside this repository

- Verify Gemini responds to a signed request using the production API key.
- Creating and localizing the three App Store Connect consumable products.
- Publishing the App Privacy answers, finalizing metadata, uploading a build,
  and adding app and in-app purchase review screenshots.
- TestFlight purchase, interrupted-purchase recovery, duplicate delivery, quota, privacy, accessibility,
  and iPhone/iPad device verification.
- App Store review approval.

Apple references: [App Store Server Library](https://github.com/apple/app-store-server-library-python),
[first in-app purchase submission](https://developer.apple.com/help/app-store-connect/manage-submissions-to-app-review/submit-an-in-app-purchase),
[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/).
