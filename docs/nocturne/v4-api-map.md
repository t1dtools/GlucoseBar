# Nocturne v4 API map

Probed against the operator's tenant, whose host is shown here as the placeholder
`https://<tenant>.nocturne.run`, on 2026-11-15. Every claim below carries an
excerpt of a response actually received from that tenant. Token, refresh-token,
device-code and client-id values are redacted; device and app names are
placeholders; glucose numbers and timestamps are as they came back.

## Probe status

Two items could not be established, both because the second device authorization
expired before it was approved (`expires_at` 2026-11-15T01:14:15Z, the token
endpoint answered `expired_token` at 01:14:18Z):

* **Q4 (second half):** whether a refresh token that has already been rotated
  away is rejected, and with which error. Rotation itself *was* observed.
* **Q5:** the exact scope of `POST /api/oauth/revoke`.

Everything else below is backed by recorded responses.

---

## 1. Anonymous client registration is open

`POST /api/oauth/register` answered **200** with no authentication, and issued a
client id.

```
POST /api/oauth/register
{"client_name":"GlucoseBar","software_id":"tools.t1d.glucosebar",
 "client_uri":"https://github.com/t1dtools/GlucoseBar",
 "scope":"glucose.read devices.read treatments.read"}

HTTP/2 200
{"client_name":"GlucoseBar",
 "software_id":"tools.t1d.glucosebar",
 "scope":"glucose.read devices.read treatments.read",
 "client_id":"<client-id redacted>",
 "client_id_issued_at":1794703447,
 "token_endpoint_auth_method":"none",
 "grant_types":["authorization_code","refresh_token"],
 "response_types":["code"],
 "redirect_uris":[]}
```

Key facts: `token_endpoint_auth_method` is `none` (public client, no secret),
`redirect_uris` is an empty array even though none were sent, and the grant list
the server advertises is `authorization_code` + `refresh_token` (the device grant
is *not* listed there, but works — see §2).

## 2. Device authorization and the verification URL

`POST /api/oauth/device` (form fields `client_id`, `scope`) answered **200**:

```
{"device_code":"<redacted>",
 "user_code":"XXXX-XXXX",
 "verification_uri":"https://<tenant>.nocturne.run/oauth/device",
 "verification_uri_complete":"https://<tenant>.nocturne.run/oauth/device?user_code=XXXX-XXXX",
 "expires_in":1800,
 "interval":5}
```

`verification_uri` resolves **on the tenant host** with a 303 to the tenant's own
login page, and the result is identical with and without an `Origin` header:

```
GET https://<tenant>.nocturne.run/oauth/device
HTTP/2 303
location: /auth/login?returnUrl=%2Foauth%2Fdevice

GET …/oauth/device  Origin: https://evil.example
HTTP/2 303
location: /auth/login?returnUrl=%2Foauth%2Fdevice
```

Following the redirect lands on `https://<tenant>.nocturne.run/auth/login?…`
(200). **But the URL is built from `Origin` at the device endpoint itself**, so a
native client must not send one:

```
POST /api/oauth/device  Origin: https://evil.example
{"device_code":"<redacted>","user_code":"XXXX-XXXX",
 "verification_uri":"https://evil.example/oauth/device",
 "verification_uri_complete":"https://evil.example/oauth/device?user_code=XXXX-XXXX",
 "expires_in":1800,"interval":5}
```

**Never send `Origin`.**

## 3. Device poll cadence and `slow_down`

`interval` is **5 s**, `expires_in` is **1800 s** (30 minutes). Polling at the
advertised interval returns `authorization_pending` indefinitely; polling faster
returns `slow_down` (400) with an explicit instruction:

```
00:44:35 attempt=1 status=400 error=authorization_pending
00:44:37 attempt=2 status=400 error=slow_down
  {"error":"slow_down","error_description":"Polling too frequently. Increase interval."}
00:44:39 attempt=3 status=400 error=slow_down
00:44:40 attempt=4 status=400 error=slow_down
```

Widening the interval by 5 s per `slow_down` clears it. When the deadline passed
the endpoint switched to a terminal error without further waiting:

```
01:14:18 attempt=296 status=400 error=expired_token
```

Poll body: `grant_type=urn:ietf:params:oauth:grant-type:device_code`,
`device_code`, `client_id`, form-encoded. Approval yields the token response in
§4.

## 4. Token lifetimes and refresh rotation

A successful device poll returns (approved 2026-11-14T23:49Z):

```
{"access_token":"<redacted, JWT, 764 bytes>",
 "refresh_token":"<redacted, opaque, 86 bytes>",
 "token_type":"Bearer",
 "expires_in":900,
 "scope":"devices.read glucose.read treatments.read"}
```

* Access token is a **JWT**, lifetime **900 s (15 minutes)**.
* Scope in the response is reordered but equal to what was requested.

Refresh (`grant_type=refresh_token`, `refresh_token`, `client_id`) answered 200
with a **new access token and a new refresh token** — rotation is real:

```
before: {"access_token":"<A1>","refresh_token":"<R1>","expires_in":900}
        ↓ POST /api/oauth/token grant_type=refresh_token token=<R1>
after:  {"access_token":"<A2>","refresh_token":"<R2>","expires_in":900}
```

Refresh tokens outlive the 900 s access token: a refresh token issued at 23:49Z
still refreshed successfully at 00:30Z (~41 minutes later).

**Not established:** reusing `<R1>` after that rotation, and the error it
returns. The probe that would have answered it was cut short by the expiry in
§3. Treat the server as rotating and assume reuse returns `invalid_grant` (the
standard) until a later probe proves otherwise — this is the one place below
that is assumption rather than evidence.

## 5. Revocation

**Not established.** `POST /api/oauth/revoke` was not exercised: the only tokens
this probe ended up holding were needed for §6–§9, and the second authorization
expired before it could supply a throwaway grant to revoke.

Client-side consequence: revoke must be treated as best effort. The OAuth client
already revokes with `token=<refresh_token>`, `token_type_hint=refresh_token`,
`client_id`, and clears the local record whatever the answer.

## 6. Sensor glucose: direction is a string, `trend` duplicates it

`GET /api/v4/glucose/sensor?limit=5` → 200.

```
{"data":[{
  "id":"01a1dc9a-…",
  "mgdl":210,
  "mmol":11.654882285688915,
  "direction":"Flat",
  "trend":"Flat",
  "trendRate":null,
  "delta":null,
  "timestamp":"2026-11-15T00:23:52.223Z",
  "mills":1794702232223,
  "utcOffset":0,
  "dataSource":"<source>"
 }],
 "pagination":{"limit":5,"offset":0}}
```

* `direction` is a **string in Nightscout casing** — `"Flat"`, not an int and not
  `"flat"`. Decoding must be case-insensitive anyway; every value seen was
  `"Flat"`.
* `trend` is present and carries the **same string** as `direction`.
* `trendRate` and `delta` were **null** on every record, so a change rate cannot
  be taken from the wire.
* `mgdl` is an int and `mmol` a float on the same record.
* Records come newest-first by default (`00:23:52`, `00:18:51`, `00:13:52`, …).

## 7. Timestamps: RFC 3339 strings plus epoch milliseconds

* `timestamp` is RFC 3339 in UTC with **variable fractional precision**:
  `"2026-11-15T00:23:52.223Z"`, `"2026-11-14T19:19:04.59Z"`,
  `"2026-11-15T00:24:10.8Z"`, and whole seconds on some fields
  (`"2026-11-15T00:24:04Z"` style is accepted in queries).
* `mills` is **epoch milliseconds** and equals the same instant:
  `"mills":1794702232223` ↔ `2026-11-15T00:23:52.223Z`. Temperature-basal style
  records carry `startMills`/`endMills` instead of `mills`.
* `utcOffset` is an int (0 observed).

Parsers must accept 0–3 fractional digits; `mills` is the reliable field.

## 8. APS and pump snapshots both return data; `aidAlgorithm` is `"Trio"`

`GET /api/v4/device-status/aps?limit=5` → 200, five records.

```
{"aidAlgorithm":"Trio",
 "aidVersion":"1.0.2",
 "iob":2.693, "basalIob":0.48, "bolusIob":2.214,
 "cob":0, "currentBg":211, "eventualBg":107, "targetBg":null,
 "enacted":true, "enactedRate":0.75, "enactedDuration":30,
 "predictedDefaultJson":null,
 "predictedIobJson":"[211, 214, 216, …]",
 "predictedZtJson":"[211, 205, 198, …]",
 "predictedCobJson":null,
 "predictedUamJson":"[211, 212, 211, …]",
 "predictedStartTimestamp":"2026-11-15T00:24:10.8Z",
 "predictedStartMills":1794702250800,
 "loopJson":null}
```

`GET /api/v4/device-status/pump?limit=5` → 200, five records.

```
{"reservoir":26.4, "batteryPercent":100,
 "bolusing":false, "suspended":false, "pumpStatus":"normal",
 "clock":"2026-11-15T00:25:02.372Z",
 "timestamp":"2026-11-15T00:23:58.916Z", "mills":1794702238916}
```

* Both endpoints returned data; `aidAlgorithm` is **`"Trio"`**.
* `targetBg` was **null** on every APS record.
* **The pump snapshot carries no basal rate.** `enactedRate` (0.75) on the APS
  snapshot and the temp-basal `rate` are the only basal sources.

## 9. Forecasts are JSON-encoded strings, not arrays

`predicted*Json` fields are **strings containing a bare JSON array of mg/dL
integers** — they have to be parsed a second time:

```
"predictedIobJson":"[211, 214, 216, 217, 217, 217, 216, 214, 212, 210, …]"
```

* `predictedDefaultJson` and `predictedCobJson` were **null** in the recorded
  snapshot (Trio emitted IOB, ZT and UAM only).
* `predictedStartTimestamp` is RFC 3339 with fractional seconds
  (`"2026-11-15T00:24:10.8Z"`) and is duplicated as `predictedStartMills` epoch ms
  (`1794702250800`). It is the origin for every curve; curves step in 5-minute
  increments.
* `loopJson` was null.

## 10. Treatment field names

`GET /api/v4/insulin/boluses?limit=5` → 200.

```
{"insulin":0.05, "programmed":null, "delivered":null,
 "bolusType":null, "automatic":true, "kind":"Algorithm",
 "duration":0,
 "timestamp":"2026-11-15T00:24:06.382Z", "mills":1794702246382}
```

`GET /api/v4/insulin/temp-basals?limit=5` → 200.

```
{"startTimestamp":"2026-11-15T00:24:04.535Z",
 "endTimestamp":"2026-11-15T00:54:04.535Z",
 "startMills":1794702244535, "endMills":1794704044535,
 "rate":0.75, "scheduledRate":null, "percent":null,
 "rateFromSchedule":false,
 "origin":0, "originEvidence":1}
```

`GET /api/v4/nutrition/carbs?limit=5` → 200 (see §11 for the bare path).

```
{"carbs":55, "absorptionTime":null,
 "timestamp":"2026-11-14T19:35:15.029Z", "mills":1794684915029,
 "utcOffset":0, "device":"<device>", "dataSource":"<source>"}
```

* Bolus amount is **`insulin`**; `programmed` and `delivered` were null. `kind`
  is `"Algorithm"` for loop-generated boluses, `automatic:true`.
* Temp basal rate is **`rate`**; `scheduledRate` and `percent` were null;
  `origin` is an **int** (`0` observed); duration is derived from
  `startMills`/`endMills` (30 minutes here).
* Carbs are **`carbs`** (int); `absorptionTime` was null.

## 11. Envelope, query parameters and errors

Envelope on every list endpoint — `data` plus `pagination{limit, offset}` and
**no total**:

```
{"data":[…5 records…],"pagination":{"limit":5,"offset":0}}
```

Query parameters (all verified against `/api/v4/glucose/sensor`):

| parameter | accepted | notes |
|---|---|---|
| `limit` | any int | `0`, `200`, `1001` all returned 200; absent works too |
| `offset` | any int | pagination reported it back |
| `sort` | `timestamp_asc` \| `timestamp_desc` | anything else → 400 |
| `from` | RFC 3339 date-time | epoch millis → 400 |
| `to` | RFC 3339 date-time | ditto |

```
?limit=3&sort=bogus ->
400 {"type":"https://tools.ietf.org/html/rfc9110#section-15.5.1",
     "title":"Bad Request","status":400,
     "detail":"Invalid sort value 'bogus'. Must be 'timestamp_asc' or 'timestamp_desc'."}

?limit=3&from=not-a-date ->
400 {"title":"One or more validation errors occurred.","status":400,
     "errors":{"from":["The value 'not-a-date' is not valid."]}}
```

Errors are `application/problem+json` (`type`, `title`, `status`, optional
`detail`, `traceId`); an unauthenticated request is a bare 401:

```
GET /api/v4/glucose/sensor  (bad bearer)
401 {"type":"https://tools.ietf.org/html/rfc9110#section-15.5.2",
     "title":"Unauthorized","status":401}
```

## 12. Endpoint inventory

| GET | status | payload |
|---|---|---|
| `/api/v4/glucose/sensor` | 200 | sensor glucose records |
| `/api/v4/device-status/aps` | 200 | loop snapshots |
| `/api/v4/device-status/pump` | 200 | pump snapshots |
| `/api/v4/insulin/boluses` | 200 | bolus records |
| `/api/v4/insulin/temp-basals` | 200 | temp-basal records |
| `/api/v4/nutrition` | **404** | problem+json `Not Found` |
| `/api/v4/nutrition/carbs` | 200 | carb records |

`/api/v4/nutrition` is **not** an endpoint; the carb collection is
`/api/v4/nutrition/carbs`.

## 13. Client requirements this map settles

* `Authorization: Bearer <access token>` on every v4 read.
* **No `Origin` header anywhere** — the device endpoint derives the verification
  URL from it (§2).
* Registration is anonymous and returns a public client (`token_endpoint_auth_method: none`).
* Poll the device grant no faster than `interval`, widen by 5 s on `slow_down`,
  stop at `expires_at` (§3).
* Rotate refresh tokens on every refresh; the access token lasts 900 s (§4).
* Treat `predicted*Json` as a JSON string and parse it again (§9).
* Parse `direction` as a case-insensitive string and prefer `mills` (§6, §7).
* The pump snapshot has no basal rate; take it from temp basals or the APS
  `enactedRate` (§8).

NOCTURNE-MAP-COMPLETE
