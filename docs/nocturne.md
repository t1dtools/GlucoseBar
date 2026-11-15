# Nocturne

The Nocturne provider reads a Nocturne tenant through Nocturne's native **v4 API**, authenticated with Nocturne's own OAuth rather than a pasted token. This is the developer-facing map of what it talks to, how it signs in, and where the current limits are. Setting it up in the app is described in the [readme](../readme.md#readings-from-nocturne).

Nightscout is a separate provider in the same app: Nocturne's v2/v3 compatibility layer and a `noc_*` token are deliberately not used here.

## Tenancy

A Nocturne instance serves one tenant at a host. There is no path prefix and no instance identifier in a query string, so the settings screen stores a bare origin such as `https://dev.example.com` and every URL is built from it. A stored URL that carries a path is treated as a configuration error rather than silently trimmed.

The client id issued by the registration step is persisted per tenant host, not globally: signing in to a second tenant registers a client there too, and signing in again to a known tenant reuses the stored client id instead of registering another one.

## Endpoints

Every data request carries `Authorization: Bearer <access token>` and the query `?from=&to=&limit=&sort=timestamp_desc`, and every response uses the v4 paginated envelope: a `data` array plus a `pagination` object. Only these endpoints are ever called.

Endpoint | Scope | Used for
----|----|----
`GET /api/v4/glucose/sensor` | `glucose.read` | Sensor glucose readings, their trend arrow and rate of change: the menu bar number and the main chart.
`GET /api/v4/device-status/aps` | `devices.read` | The loop's snapshot: insulin on board, carbs on board, eventual glucose, target, enacted basal and the forecast curves behind the AID panel.
`GET /api/v4/device-status/pump` | `devices.read` | The pump's snapshot: the basal rate currently being delivered.
`GET /api/v4/insulin/boluses` | `treatments.read` | Boluses, for the treatment overlays in the popover.
`GET /api/v4/insulin/temp-basals` | `treatments.read` | Temp basals, for the same overlays.
`GET /api/v4/nutrition` | `treatments.read` | Carb entries, likewise.

The OAuth side is four more endpoints, in the next section:

Endpoint | Purpose
----|----
`POST /api/oauth/register` | Register a public client with no redirect URIs, once per tenant host.
`POST /api/oauth/device` | Start a device authorization grant; returns the user code and verification URLs.
`POST /api/oauth/token` | Poll for tokens with the device code, and later exchange a refresh token.
`POST /api/oauth/revoke` | Revoke the grant on sign-out, best effort.

No `Origin` header is ever sent. The device flow builds its verification URL from the request's origin, so sending one makes Nocturne hand back a URL that points at the caller instead of at the tenant.

## OAuth

The grant is RFC 8628 device authorization with a dynamically registered public client. There is no redirect URI, no custom URL scheme and no local listener in the app, and consent happens in the user's own browser in Nocturne's own consent page.

### 1. Register the client

`POST /api/oauth/register` with a JSON body:

```json
{
  "client_name": "GlucoseBar",
  "software_id": "tools.t1d.glucosebar",
  "client_uri": "https://github.com/t1dtools/GlucoseBar",
  "scope": "glucose.read devices.read treatments.read"
}
```

No `redirect_uris`. The returned client id is stored per tenant host, so this happens once per tenant rather than on every sign-in.

### 2. Start the device grant

`POST /api/oauth/device` as form fields with the client id and the same scope. The response carries a `user_code`, a `verification_uri` (and a `verification_uri_complete` that embeds the code), plus `expires_in` and a polling `interval`. The settings screen shows the user code and offers a button that opens the verification URL.

### 3. Approve it in Nocturne

The user approves the code in Nocturne's consent page, which is where the tenant checks who is being granted what. GlucoseBar keeps polling while this happens, showing that it is waiting for approval.

### 4. Exchange the code, then keep refreshing

`POST /api/oauth/token` with

```
grant_type=urn:ietf:params:oauth:grant-type:device_code
```

`authorization_pending` means "keep waiting", `slow_down` means "widen the interval before the next poll", and `expired_token` / `access_denied` end the attempt. A successful exchange returns an access token and a refresh token.

Nocturne **rotates** refresh tokens: the refresh token returned by a refresh replaces the stored one, atomically, or the session is lost. Only one refresh is ever in flight at a time, so concurrent callers wait on the same exchange instead of racing two of them.

## Token storage and redaction

Access and refresh tokens live in the macOS keychain through the app's credential store, never in `UserDefaults`, and are renewed ahead of expiry with a safety margin rather than after a failed request. A rejected refresh means the grant is gone: it is reported as a credential problem for the user to fix in settings, not retried as a transient failure. Sign-out revokes the grant on the tenant and clears the keychain item even when the revoke call itself fails.

No token, refresh token, device code or client id appears in a log line, an error message or the diagnostics export. URLs and errors go through the app's existing redaction conventions.

## Known gaps

- **No realtime.** Nocturne can push snapshots over SignalR; this provider does not connect to it. It polls at the app's existing cadence, so a reading appears at the next poll rather than the moment it is measured.
- **Read-only.** Only read scopes are requested and no write path exists: no bolus, no temp basal, no carb entry, no profile or device changes.
- **Device flow only.** PKCE with a loopback listener or a custom URL scheme would give a slightly smoother sign-in, at the cost of a registered redirect URI, a local HTTP listener, `CFBundleURLTypes` and a second launch path. The device grant needs none of that, so it is what ships. This is revisitable if the UX ever matters more than the plumbing.
- **Generic entry in the grant list.** Until Nocturne's known-client directory (which lists Trio, Loop, xDrip+ and AAPS) includes `tools.t1d.glucosebar`, the grant appears in the user's list of authorized apps as a self-registered client rather than a curated one. That is an upstream change, not something this repository can fix.
- **Wire shapes are not asserted here.** Field-level details — how the trend direction is encoded, whether `mills` is epoch milliseconds, the exact forecast JSON shape — live in two places instead. What the operator's tenant actually sends is recorded in the [v4 API map](nocturne/v4-api-map.md), taken from a probe of received responses; what this app accepts is settled by the decoding tests, which remain the citation for the shapes the parser relies on.