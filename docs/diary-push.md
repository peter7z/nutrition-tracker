# Diary changes → silent iPhone push

Bocado sends both app background pushes and direct WidgetKit pushes on iOS 26+. Bocado keeps its 30-minute requested background refresh and WidgetKit timeline refresh as fallbacks. iOS controls delivery and execution time; neither pushes nor scheduled refreshes guarantee an exact interval. No visible alert, sound, badge or nutrition data is sent through APNs.

## Server

Migration 6 adds session-owned APNs device registrations and a coalesced pending diary revision per user. Successful tracking transactions enqueue their revision atomically. Only after commit does the server attempt a bounded HTTP/2 APNs delivery. Failed writes, unchanged revisions and idempotent replays do not send another push. APNs errors never change a successful save receipt.

App delivery uses `content-available: 1`, push type `background`, priority `5` and collapse ID `diary-changed`. Direct widget delivery uses `content-changed: true`, push type `widgets`, topic `com.pedrozunino.bocado.push-type.widgets` and priority `10`. App and widget registrations are independent, including when their token bytes happen to match. The app's normal session authenticates `PUT /v1/push/device` with a hexadecimal APNs token and `sandbox` or `production` environment. Tokens are never logged. Registration transfers atomically on account changes, is replaced on token rotation and is deleted when its associated session is revoked. Expired sessions cannot receive pushes. APNs-invalidated tokens are removed.

Configure these environment variables on the existing Cloud Run service:

- `APNS_TEAM_ID`: Apple Developer team ID (`2KHYMP6SN7`).
- `APNS_KEY_ID`: ID of an Apple key enabled for APNs for Bocado.
- `APNS_PRIVATE_KEY`: the `.p8` key, supplied by Secret Manager.
- `APNS_TOPIC`: `com.pedrozunino.bocado` (the default).

Use a dedicated APNs key scoped to Bocado where supported. The development installation needs sandbox access; TestFlight/App Store needs production access. Do not commit the key or include it in an iOS target. Incomplete credentials disable sending while retaining device registration and pending revisions.

A failed attempt leaves the latest revision pending. The server retries on a later committed change, device registration or authenticated `/v1/state` fetch. This is intentionally not a continuously running delivery worker: the normal app fetch remains the fallback if APNs is unavailable. Registration responses distinguish `registered` from `push_enabled`.

## Independent widget refresh

Migration 7 preserves the existing app registrations while adding a separate widget registration kind and private, revocable widget credentials. The full app session can issue a widget credential with `POST /v1/widget/session`. This credential is bound to the originating session, so logout/expiry revokes access automatically. It grants only `GET /v1/widget/today` and widget token registration/removal at `/v1/widget/push`; it cannot read `/v1/state`, log food, access messages or issue other credentials.

The app keeps this limited credential in a shared Keychain access group, protected until first unlock and restricted to the device. The full app session remains in the app's original private Keychain group. Both targets retain their original default access groups. The shared App Group JSON still contains only displayed daily values and metadata, never authentication tokens.

On iOS 26+, `.pushHandler(DailyWidgetPushHandler.self)` subscribes the existing widget kind to native pushes. Both the handler and timeline provider register current push information. Each real timeline refresh fetches current totals from the minimal endpoint, independently of whether the app is running, then saves the shared snapshot. Older iOS versions retain the same widget kind and use timeline refreshes without native push.

Snapshots carry account ownership and a server revision. Coordinated writes prevent an old foreground diary cache from overwriting a newer independent widget response. Missing network access retains the last valid account cache. A revoked credential clears its data; cross-account responses are rejected. Server goals honor captured goal versions, and local-day boundaries honor profile timezone and DST. Selected Health totals remain local and are preserved only for the same account, day and Health source.

`widget_credentials.last_fetch_at` and `last_revision` record a successful independent widget fetch for operational verification. They are not user-facing counters or an assertion that SpringBoard rendered the result. Tables remain private to the backend with RLS and public/anon/authenticated grants revoked.

## iOS

The app registers with APNs on launch and forwards token changes using the current account. The actual embedded provisioning profile selects sandbox versus production; a Release build installed directly from Xcode can still be sandbox. Exported App Store apps use production.

A recognized diary push fetches the server diary with the current session, updates the same account cache used at startup, publishes daily widget totals and completes the system background callback. A 25-second cancellation timer bounds the work. The existing 30-minute scheduling remains enabled. Locked Health data is never replaced by fabricated zeros.

## Verification

Backend tests cover the real MCP food-write route, post-commit visibility, rollback, replay, retry/coalescing, token rotation, ownership changes, logout, invalid tokens and signed APNs requests. They run against SQLite and an isolated UTF-8 PostgreSQL database when `TEST_POSTGRES_URL` is set. Never point that test variable at production: the existing test suite resets the public schema.

iOS tests cover silent-push filtering, sandbox/production selection and authenticated registration, including expired-session handling. A signed build or successful APNs response alone does not prove a device received and handled a push: verify a real save, APNs acceptance and a later authenticated diary fetch separately, without inventing consumption to test it.
