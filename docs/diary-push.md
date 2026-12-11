# Diary changes → silent iPhone push

Bocado keeps its 30-minute requested background refresh and WidgetKit timeline refresh as fallbacks. iOS controls delivery and execution time; neither pushes nor scheduled refreshes guarantee an exact interval. No visible alert, sound, badge or nutrition data is sent through APNs.

## Server

Migration 6 adds session-owned APNs device registrations and a coalesced pending diary revision per user. Successful tracking transactions enqueue their revision atomically. Only after commit does the server attempt a bounded HTTP/2 APNs delivery. Failed writes, unchanged revisions and idempotent replays do not send another push. APNs errors never change a successful save receipt.

Delivery uses `content-available: 1`, push type `background`, priority `5` and collapse ID `diary-changed`. The app's normal session authenticates `PUT /v1/push/device` with a hexadecimal APNs token and `sandbox` or `production` environment. Tokens are never logged. Registration transfers atomically on account changes, is replaced on token rotation and is deleted when its associated session is revoked. Expired sessions cannot receive pushes. APNs-invalidated tokens are removed.

Configure these environment variables on the existing Cloud Run service:

- `APNS_TEAM_ID`: Apple Developer team ID (`2KHYMP6SN7`).
- `APNS_KEY_ID`: ID of an Apple key enabled for APNs for Bocado.
- `APNS_PRIVATE_KEY`: the `.p8` key, supplied by Secret Manager.
- `APNS_TOPIC`: `com.pedrozunino.bocado` (the default).

Use a dedicated APNs key scoped to Bocado where supported. The development installation needs sandbox access; TestFlight/App Store needs production access. Do not commit the key or include it in an iOS target. Incomplete credentials disable sending while retaining device registration and pending revisions.

A failed attempt leaves the latest revision pending. The server retries on a later committed change, device registration or authenticated `/v1/state` fetch. This is intentionally not a continuously running delivery worker: the normal app fetch remains the fallback if APNs is unavailable. Registration responses distinguish `registered` from `push_enabled`.

## iOS

The app registers with APNs on launch and forwards token changes using the current account. The actual embedded provisioning profile selects sandbox versus production; a Release build installed directly from Xcode can still be sandbox. Exported App Store apps use production.

A recognized diary push fetches the server diary with the current session, updates the same account cache used at startup, publishes daily widget totals and completes the system background callback. A 25-second cancellation timer bounds the work. The existing 30-minute scheduling remains enabled. Locked Health data is never replaced by fabricated zeros.

## Verification

Backend tests cover the real MCP food-write route, post-commit visibility, rollback, replay, retry/coalescing, token rotation, ownership changes, logout, invalid tokens and signed APNs requests. They run against SQLite and an isolated UTF-8 PostgreSQL database when `TEST_POSTGRES_URL` is set. Never point that test variable at production: the existing test suite resets the public schema.

iOS tests cover silent-push filtering, sandbox/production selection and authenticated registration, including expired-session handling. A signed build or successful APNs response alone does not prove a device received and handled a push: verify a real save, APNs acceptance and a later authenticated diary fetch separately, without inventing consumption to test it.
