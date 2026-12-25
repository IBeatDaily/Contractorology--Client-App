# Contractorology Portal API

Base URL: `https://portal.contractorology.co/api`

All requests and responses are JSON unless noted. Errors return a non 2xx status with `{ "error": "message" }` that is safe to show the user.

## Auth

The iPhone app logs in with `"client": "app"` and gets a long lived token (365 days). Send it on every request:

```
Authorization: Bearer <token>
```

`401` means the token is expired or revoked: send the user back to the login screen.

### POST /auth/login
```json
{ "email": "brandon@contractorology.co", "password": "...", "client": "app" }
```
Response `200`:
```json
{ "token": "abc...", "user": { "id": "...", "name": "Brandon Koch", "email": "...", "phone": null,
  "role": "admin", "company_id": null, "company_name": null } }
```
Roles: `admin` (Brandon, the driver), `customer_admin` (a customer's account owner), `customer` (customer staff). The driver app should only allow `admin`.

`user.two_step` is `true` when the account has two step login on (admin account only for now).

**Two step login.** If the account has it on and the email and password are right, login answers `401` with
```json
{ "error": "Enter the 6 digit code from your authenticator app", "needs_code": true }
```
Show a code field and send the same request again with the code added:
```json
{ "email": "...", "password": "...", "client": "app", "code": "123456" }
```
`code` takes the 6 digit authenticator code or a one time backup code (10 letters and numbers, spaces ignored). A wrong code answers `401` again with `needs_code: true` and a message to show. A wrong password never includes `needs_code`.

**Limits.** `429` means too many wrong tries: 10 on one account locks it for 15 minutes, and 8 wrong tries from one internet address blocks that address for 15 minutes. Show the `error` text.

**Admin device approval.** The admin account can only log in from devices Brandon has approved. Every app and the portal should send a device id and a name with the login (and with `POST /auth/reset`):
```json
{ "email": "...", "password": "...", "client": "app", "code": "123456",
  "device_id": "random string, at least 16 characters, made once and kept in the Keychain",
  "device_name": "Brandon's iPhone" }
```
Make `device_id` once (for example two UUIDs joined) and keep it in the Keychain with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so it survives app updates and logouts but never moves to another phone. From a device that isn't approved yet, after the password and code are right, login answers `403`:
```json
{ "error": "This device isn't approved for the admin account yet. We emailed you a link ...", "needs_approval": true }
```
Brandon gets an email and a push with a link. Show the `error` text and a **Try again** button that sends the same login again (the code can be left out on that try). After he taps Approve in the email (within 30 minutes), that login goes through and the device is remembered. `429` with `needs_approval` means too many new device requests in an hour. Customer logins are never affected.

**Approving from the app.** The push about a waiting login looks like
```json
{ "aps": { "alert": { "title": "Approve a new device for your admin login?", "body": "iPhone 15, Admin app near Portland is trying to log in..." },
           "category": "DEVICE_APPROVAL", "thread-id": "security" },
  "type": "device_approval", "approval_id": "uuid", "delivery_id": null }
```
When a notification with `type` `device_approval` is tapped (or the app opens), show the waiting request with **Approve** and **This wasn't me**. Only a login on an already approved device can answer (`can_approve`); otherwise show "Use the link in the email".

### GET /me/device-approvals  (admin)
`{ approvals: [{ id, device_name, place, ip, created_at, expires_at }], can_approve }`. Only requests still waiting (not answered, not expired).

### POST /me/device-approvals/{id}/approve  and  POST /me/device-approvals/{id}/deny  (admin)
`{ ok, approved, message }`. Show `message`. `403` with `needs_trusted_device` if this login isn't on an approved device, `409` already answered, `410` expired.

### GET /me/trusted-devices  (admin)
`{ approval_on, devices: [{ id, name, approved_at, last_seen_at, last_ip, this_device }] }`

### DELETE /me/trusted-devices/{id}  (admin)
Removes an approved device and logs it out. Its next login needs a new approval.

### POST /auth/logout
Ends the session for the current token.

### GET /me
Returns `{ "user": {...} }`. Use on launch to check the saved token.

### PATCH /me
`{ "name": "Joe Smith", "phone": "503..." }` (either one). `name` can't be empty. Returns `{ "user": {...} }`.

### POST /me/password
`{ "current_password": "...", "new_password": "..." }`. `400` if the current password is wrong. Logs out every other device but keeps this one. Returns `{ "ok": true }`.

### DELETE /me
Deletes the logged in person's account (the in app Delete account button). Their name, email, phone and password are wiped, every device is logged out, and their push tokens and reset links are removed. Deliveries, photos and invoices they made stay, because they're the company's business records, and show "Deleted user" as who made them. The email can be used to sign up again later with a new invite. It can't be undone: the admin can't restore a deleted account.

Returns `{ "ok": true, "deleted": true }`. After that, clear the saved token and go to the login screen (the old token already gets `401`). The admin account gets `400` (it can't be deleted from the app).

## Invites and signup

New customers join only with an invite code. An invite link looks like `https://portal.contractorology.co/#/signup?code=PQQJC8VY`; the app should accept either the whole link or just the 8 character code.

### GET /invites/{code}  (no login)
Checks a code before showing the signup form.
```json
{ "code": "PQQJC8VY", "type": "new_company", "company_name": null, "role": "customer_admin" }
```
- `type: "new_company"`: an invite from Brandon. The person makes a new customer account and becomes its owner (`customer_admin`). Ask for company name, phone and address.
- `type: "join_company"`: an invite from a customer's account owner. The person joins `company_name` with the given `role` (`customer` or `customer_admin`). Don't ask for company details.

`404` if the code is wrong, expired or already used.

### POST /auth/signup  (no login)
```json
{ "invite_code": "PQQJC8VY", "name": "Joe Smith", "email": "joe@example.com", "phone": "503...",
  "password": "...", "client": "app",
  "company_name": "Smith Plumbing", "company_phone": "503...", "company_address": "..." }
```
The `company_*` fields are only used (and `company_name` is required) for `new_company` invites. Passwords must be at least 8 characters. `409` if an account with that email already exists. Each code works once.

Returns `201` with the same body as `/auth/login` (`token` and `user`), so the person is logged in right away.

## Company (customer side)

For roles `customer` and `customer_admin`. Calls marked "owner" are `customer_admin` only (others get `403`).

### GET /company
```json
{ "company": { "id", "name", "phone", "address", "billing", "billing_email", "billing_attn", "terms_days", "created_at" },
  "users": [ { "id", "name", "email", "phone", "role", "active", "created_at", "last_login_at" } ] }
```
`users` is only filled in for the owner; staff get an empty list. `active` is `1` or `0` (removed or deleted).

### PATCH /company  (owner)
Any of `name`, `phone`, `address`. Returns `{ "company": {...} }`.

### GET /company/invites  (owner)
Open invites only: `{ "invites": [ { "code", "role", "note", "created_at", "expires_at", "used_at", "link" } ] }`

### POST /company/invites  (owner)
`{ "role": "customer", "note": "Kate in AP" }` (role `customer` or `customer_admin`, default `customer`). Good for 14 days. Returns `201 { "code", "link" }`.

### DELETE /company/invites/{code}  (owner)
Cancels an unused invite. Returns `{ "ok": true }`.

### DELETE /company/users/{id}  (owner)
Removes a person from the company and logs them out (not yourself; use DELETE /me for that). Returns `{ "ok": true }`.

### POST /company/users/{id}/reset-link  (owner)
See Passwords and people below.

## Deliveries

### Delivery object
```json
{
  "id": "uuid", "ref": "CTR482913", "title": "Delivery CTR482913", "stage": "new", "number": 1001, "status": "new", "status_label": "New",
  "company_id": "uuid", "company_name": "Winsupply Portland OR Co.",
  "created_by": "uuid", "created_by_name": "Mark Wager",
  "po_number": "PO 5521",
  "pickup_name": "...", "pickup_address": "...", "pickup_contact": "...", "pickup_phone": "...",
  "dropoff_name": "Smith Job", "dropoff_address": "123 Main St, Gresham OR",
  "dropoff_contact": "Joe", "dropoff_phone": "503...",
  "requested_date": "2026-12-14", "requested_window": "before 10am",
  "items": "20 sticks 2in PVC", "notes": "Gate code 1234",
  "signature_required": true, "has_signature": false, "signature_url": null,
  "received_by": null, "signed_at": null, "driver_notes": null,
  "photo_count": 0,
  "load_type": "pipe_rack", "load_type_label": "Pipe rack",
  "miles": 12.4, "miles_source": "route",
  "pickup_lat": 45.488, "pickup_lng": -122.556, "dropoff_lat": 45.49, "dropoff_lng": -122.55,
  "rush": false, "after_hours": false, "extra_stops": 0,
  "show_price": true, "price_estimate": 140, "final_price": null,
  "company_billing": "per_delivery",
  "invoice": { "id": "uuid", "number": 1005, "status": "draft", "total": 300, "needs_price": false,
               "pdf_url": "/api/invoices/uuid/pdf" },
  "share_url": "https://portal.contractorology.co/#/t/abc123...", "source": "portal",
  "accepted_at": null, "picked_up_at": null, "delivered_at": null, "cancelled_at": null,
  "created_at": "2026-12-11T14:10:00.000Z", "updated_at": "2026-12-11T14:10:00.000Z"
}
```
`share_url` is the public tracking and proof of delivery link, or null until someone makes one (see Share links). `source` is `portal`, `app` or `website` (booked on contractorology.co).

**Show `title` as the delivery's name** ("Delivery CTR482913", or "Delivery to Smith job"). `ref` is the ID alone and is `null` for day rate customers, whose deliveries don't get IDs. `number` is only a background count now: never show it. `stage` and `status_label` say exactly where the job is (see "The job, step by step"). Search (`?q=`) matches `ref`. See also `wait`, `wait_charge`, `attachment_count` and `open_issues` under "Order files, job sites, waiting and problem reports".

All timestamps are ISO 8601 UTC. `requested_date` is a plain `YYYY-MM-DD` date with no time zone. Any text field can be null.

Statuses, in order: `new` → `accepted` → `picked_up` → `delivered`. Also `cancelled`.

### GET /deliveries
Query params (all optional):
- `status`: `active` (new, accepted, picked_up), `new`, `accepted`, `picked_up`, `delivered`, `cancelled`, or `all` (default)
- `q`: search text (number, PO, job site, address, items, receiver)
- `company_id`: filter to one customer
- `updated_since`: ISO timestamp, returns only deliveries changed after it
- `limit`: default 100, max 500

Returns `{ "deliveries": [Delivery, ...] }` newest first.

### GET /deliveries/{id}
```json
{
  "delivery": { ... },
  "photos": [ { "id": "uuid", "kind": "delivery", "caption": null, "lat": 45.5, "lng": -122.6,
                "taken_at": "...", "created_at": "...", "content_type": "image/jpeg",
                "url": "/api/photos/uuid" } ],
  "events": [ { "id": 1, "type": "created", "message": "Delivery #1001 created by Mark Wager",
                "user_name": "Mark Wager", "lat": null, "lng": null, "created_at": "..." } ]
}
```
Photo and signature `url` values are paths on the same host and need the same `Authorization` header to load (so use an authenticated image loader, not a plain AsyncImage URL).

`load_type` is `bed`, `pipe_rack`, or `trailer`. `miles` is one way driving miles from pickup to drop off. `price_estimate` is calculated by the server from the rate sheet whenever miles, load type, or options change. `final_price` is set by the admin. For day rate customers (`company_billing: "day_rate"`), customers don't receive the price fields at all, but the admin does.

### GET /rates
No login needed. Returns `{ "rates": { zones, long_distance, load_types, addons, waiting, notes, rate_sheet_url } }` (the same numbers as the rate sheet on contractorology.co).

### POST /deliveries
Admin must include `company_id`. Body is any of the delivery text fields plus `signature_required` (bool), `load_type`, `miles`, `miles_source` (`route` or `manual`), `pickup_lat`, `pickup_lng`, `dropoff_lat`, `dropoff_lng`, `rush` (bool), `after_hours` (bool), `extra_stops` (number). `dropoff_address` is required. Returns `201 { "delivery": {...} }`.

Send `client_id` (one UUID made when the form opens, kept for every try). If the same login sends it again, for example after a dropped connection, no second delivery is made: the answer is `200 { "delivery": {...}, "duplicate": true }` with the one already booked. Make a new `client_id` after a booking goes through.

### PATCH /deliveries/{id}
Any subset of the fields above, plus (admin only) `driver_notes` and `final_price`. Returns `{ "delivery": {...} }`.

### POST /deliveries/{id}/status
```json
{ "status": "picked_up", "note": "optional", "lat": 45.52, "lng": -122.68,
  "received_by": "optional, used with delivered", "force": false,
  "at": "2026-12-12T17:05:00Z" }
```
Returns `{ "delivery": {...} }`.

`at` (admin, optional) is when it really happened. Send it when the action was queued while the phone had no signal, so the timeline shows the real time. It's accepted if it's within the last 7 days and not in the future; otherwise the server uses its own time.

Sending the status the delivery already has is safe: nothing changes, no duplicate history line, and the response includes `"unchanged": true`. So a queued action can be retried as many times as needed.

If the delivery has `signature_required: true` and no signature yet, marking `delivered` returns `409`. To deliver anyway, resend with `"force": true` and a `note` explaining why (for example "Not signed: nobody on site, left at gate per Mark").

When a delivery for a **per delivery** customer is marked `delivered`, the server creates its invoice right away, so the response's `delivery.invoice` is already filled in. Day rate customers (Winsupply) get no per delivery invoice: those days go on the weekly invoice. `invoice` is only sent to the admin; customers always get `null`.

### POST /deliveries/{id}/photos  (multipart/form-data)
Fields:
- `file`: one or more JPEG images (repeat the field for several). Max 15 MB each. Resize to about 2000 px on the long side, JPEG quality 0.8.
- `kind`: `pickup`, `delivery`, or `other` (default `delivery`)
- `caption`: optional
- `lat`, `lng`: optional
- `taken_at`: optional ISO timestamp
- `client_id`: optional but the driver app should always send it: a UUID the app makes when the photo is taken. If the upload is retried with the same `client_id`, the server doesn't save it twice and returns `200 { "photos": [...], "duplicate": true }`.

Returns `201 { "photos": [ { "id", "kind", "caption", "url" } ] }`.

### DELETE /photos/{id}
Removes a photo.

### POST /deliveries/{id}/signature  (multipart/form-data)
Fields:
- `file`: JPEG of the signature on a white background (quality 0.9). JPEG goes into the invoice PDF as is; PNG with transparency still works but costs the server more.
- `signer_name`: printed name, required
- `lat`, `lng`: optional
- `signed_at`: optional ISO timestamp of when they signed (send it always; it's what makes a retry safe). Same 7 day rule as `at` above. If the delivery already has a signature with the same `signed_at` and `signer_name`, the server keeps it and returns `"unchanged": true`.

Sets `received_by` and `signed_at`, replaces any earlier signature. Returns `201 { "delivery": {...} }`.

### GET /photos/{id}  and  GET /deliveries/{id}/signature
Return the image bytes (needs the Authorization header).

## Live tracking

Customers can see Brandon on a map for a delivery only while that delivery's `tracking` is true. The delivery object has `"tracking": true|false`.

- Tracking turns **on** when Brandon taps Start driving (POST `/deliveries/{id}/tracking` with `{"on": true}`), and automatically when the status becomes `picked_up`.
- Tracking turns **off** automatically when the status becomes `delivered`, `cancelled`, or `new`, or with `{"on": false}`.
- Accepting a delivery does NOT start tracking by itself (so accepting tonight for tomorrow doesn't show where Brandon lives).

### POST /deliveries/{id}/tracking  (admin)
`{ "on": true }` or `{ "on": false }`. Only allowed when status is `accepted` or `picked_up`. Returns `{ "delivery": {...} }`.

### POST /location  (admin)
Send the phone's current location while any delivery is being tracked.
```json
{ "lat": 45.52, "lng": -122.45, "heading": 90, "speed": 12.5, "accuracy": 8, "recorded_at": "2026-12-11T18:00:00Z" }
```
`heading` in degrees, `speed` in meters per second, `accuracy` in meters (all optional). Returns `{ "ok": true, "tracking_deliveries": 1 }`. When `tracking_deliveries` is `0`, stop sending locations and end the background location session.

### GET /deliveries/{id}/tracking
What the customer's map uses:
```json
{ "status": "picked_up", "active": true, "phase": "to_dropoff",
  "pickup": { "lat": 45.48, "lng": -122.55, "address": "...", "name": "..." },
  "dropoff": { "lat": 45.49, "lng": -122.55, "address": "...", "name": "..." },
  "driver": { "lat": 45.52, "lng": -122.45, "heading": 90, "speed": 12.5,
              "recorded_at": "...", "age_seconds": 14 } }
```
`phase` is `to_pickup` (accepted) or `to_dropoff` (picked up). `driver` is null when tracking is off or the last location is older than 15 minutes.

## Live work day (admin starts it, customers see it)

Brandon picks who each work day is for. If it's a customer with portal users, everyone in that company can see the truck on a map (GET `/company/live-driver`) until he switches customers or ends the day. Picking Contractorology (`company_id: null`) shares with nobody. Each part of the day is one mileage trip (see Mileage log), so a day with a Switch has two trips. Per delivery tracking links work exactly as before.

Sharing stops on its own at 7:00 PM Pacific (`share_until`), or 3 hours after starting if the day started later than that. The trip stays open for mileage until End day.

### GET /admin/live-day
`{ "live_day": LiveDay, "options": [ { "id": null, "name": "Contractorology (just me)" }, { "id": "uuid", "name": "Winsupply Portland" } ] }`. `options` lists Contractorology first, then every non archived customer with at least one active portal user.

LiveDay is `{ "active": false }` or:
```json
{ "active": true, "company_id": "uuid or null", "company_name": "Winsupply Portland",
  "trip_id": "uuid", "started_at": "...", "share_until": "2026-12-16T03:00:00.000Z", "sharing": true }
```

### POST /admin/live-day/start
`{ "company_id": "uuid or null", "odometer": 365010, "client_id": "uuid from the app", "at": "ISO time (optional)" }` → `201 { "live_day": LiveDay }`. Opens the first trip. Sending the same `client_id` again returns the running day (safe retry). Starting while a day is already running with a different `client_id` is `409`.

### POST /admin/live-day/switch
`{ "company_id": "uuid or null", "odometer": 365080, "client_id": "uuid for the new trip", "at": "..." }` → `{ "live_day": LiveDay, "ended_trip": Trip }`. Closes the open trip at that odometer reading and opens the next one. Show the Confirm miles sheet for `ended_trip`. A retry with the same `client_id` returns `"ended_trip": null`.

### POST /admin/live-day/end
`{ "odometer": 365161.5, "at": "..." }` → `{ "live_day": { "active": false }, "ended_trip": Trip }`. Closes the last trip and stops sharing. If no day is running it returns `"ended_trip": null` (safe retry). An odometer lower than the trip's starting reading is `400`.

`at` on start, switch and end follows the 7 day rule above, so actions queued offline keep their real time.

### POST /admin/live-day/extend
`{ "minutes": 60 }` (15 to 180) → `{ "live_day": LiveDay }`. Pushes `share_until` later, for the "Keep going for an hour" button on the 6:30 PM reminder.

### Location while a day is running
Keep sending POST `/location` as usual. Its response now has `"live_day": true|false`. Keep sending while `tracking_deliveries` is above 0 or `live_day` is true, and stop at the 7:00 PM cutoff (or the extended time) if no delivery is being tracked.

Moving or stopped: a location with `speed` over 2 m/s, or more than 75 meters from where the truck was last still, counts as moving. After 3 minutes without moving the status is `stopped`, so red lights and traffic still show as on the road.

### One phone at a time (iPhone, Android, Mac)
The phone that taps Start day holds the day. LiveDay also has `holder_name` ("iPhone 14, Admin app"), `holder_since`, `this_device_holds` (false on every other phone) and `gps_carry`.

- On a phone where `this_device_holds` is false: show "Day running on {holder_name} since {time}", don't start GPS, location sharing or the GPS mile count, and offer **Move the day here** (POST `/admin/live-day/take-over` → `{ live_day }`). After that this phone holds the day and starts tracking; the other phone is refused on its next location.
- The holding phone sends its running GPS mile count for the open trip as `day_gps_miles` with every POST `/location`.
- A phone that doesn't hold the day gets `409` from POST `/location` with `{ not_holder: true, error, live_day }`: stop GPS, location sharing and the mile count right away, keep showing the day, and don't retry.
- Starting a day while one runs on another phone is `409` with `day_on_other_phone: true`: show the message and the Move the day here button.
- Any phone can Switch or End. Their responses have `gps_carry`: GPS miles other phones counted for the trip that just ended. Add it to this phone's own GPS count in the Confirm miles sheet.
- The Mac never holds a day (it has no GPS), so it only shows it.

### Confirming a trip's miles
PATCH `/mileage/{id}` with `{ "miles": 139, "gps_miles": 139.2, "confirmed": true }`. With `confirmed: true`, the `miles` you send are kept even when both odometer readings are on the trip, so Brandon can pick the GPS number. Trips have `confirmed_at` (null until confirmed). Trips added by hand or with POST `/mileage` are confirmed right away.

### GET /company/live-driver  (any customer login)
`{ "active": false }` unless a day is running for **this user's company** and it's before `share_until`. When active:
```json
{ "active": true, "driver_name": "Brandon", "status": "on_the_road",
  "lat": 45.52, "lng": -122.45, "heading": 90, "recorded_at": "...", "age_seconds": 14 }
```
`status` is `on_the_road`, `stopped`, or `no_signal` (no location in the last 15 minutes, or none since the day started; then `lat` and `lng` are null). It never includes the route, the next stop, odometer readings or other customers. Ask every 20 seconds while the screen is open.

## Customers (the shared client list)

The companies table is the one client list for the portal and every app. Customer pickers in the invoice app, the driver app and the client app all read it, and a client added from any of them shows up in the others.

### GET /admin/companies
Query params (all optional): `q` (search name, phone, billing email, contact and address), `include_archived=1`, `updated_since` (ISO timestamp; returns only clients changed since then, archived ones included, so apps learn about archiving).
```
{ "companies": [ { "id", "name", "phone", "address", "billing", "billing_email", "billing_attn", "terms_days",
                   "archived": false, "created_at", "updated_at", "user_count", "delivery_count", "active_count",
                   "last_delivery_at", "last_invoice_date" } ],
  "server_time": "..." }
```
Archived clients are left out unless `include_archived=1` or `updated_since` is sent. Save `server_time` as the next `updated_since`. `user_count` above 0 means the client has portal logins.

### GET /admin/companies/{id}
`{ "company": {...} }`, archived or not.

### POST /admin/companies
Adds a client with no portal login (single delivery customers, or anyone you bill). You can still send them an invite later.
`{ "name": "United Rentals Portland", "address": "10011 SE Division St, Portland, OR 97266", "phone": "...", "billing_email": "jessica@ur.com", "billing_attn": "Jessica", "billing": "per_delivery", "terms_days": 10 }` → `201 { "company": {...} }`

Duplicate check: if an active client already has the same name (ignoring case, punctuation and words like Inc, LLC, Co), the same 10 digit phone, or the same billing email, the server answers `409 { "error": "Looks like Winsupply Portland OR Co. is already in your clients", "duplicate": true, "matches": [ {...} ] }` and saves nothing. Show the match and offer **Use this client** (pick the match) or **Add anyway** (send the same body again with `"allow_duplicate": true`).

### PATCH /admin/companies/{id}
Any of `name`, `address`, `phone`, `billing` (`day_rate` or `per_delivery`), `billing_email`, `billing_attn`, `terms_days` (invoice due date = invoice date + terms_days), `archived` (true hides the client from pickers; nothing is deleted; false restores). Returns `{ "company": {...} }`.

### How invoices link to clients
- POST `/invoices` with `company_id` fills Bill To from the client (any bill_to fields you send win).
- POST `/invoices` with only `bill_to_name` links to the client whose name matches exactly (ignoring case), keeping the typed Bill To.
- PATCH `/invoices/{id}` accepts `company_id` (or `null` to unlink). Bill To fields you don't send are filled from the client.
- Website bookings reuse a client with the same email or phone (if it has no portal logins) and bring an archived one back.

### POST /admin/invites
New customer: `{ "note": "Mark at Winsupply" }` → `201 { "code": "PQQJC8VY", "link": "https://portal.contractorology.co/#/signup?code=PQQJC8VY" }`. They create a brand new company when they sign up.

Existing client (the **Invite to the portal** button on a client): send `{ "company_id": "<client id>", "note": "<client name>" }`. The person joins that client when they sign up, so no second company is made, and all of that client's deliveries and invoices are already there for them. The invite's `type` is `join_company`. If the client has no logins yet, the person becomes the owner (`customer_admin`, gets the Team page); otherwise a regular member. Send `"role": "customer"` or `"customer_admin"` to choose. `400` if the client doesn't exist. Inviting an archived client brings it back.

### GET /admin/invites
`{ "invites": [ { "code", "role", "note", "company_name", "created_at", "expires_at", "used_at", "used_by_name", "link" } ] }`

## Push notifications

### POST /devices
Any logged in user (admin or customer). Register the push token after the user allows notifications and after every launch (tokens can change).
```json
{ "token": "hex string from didRegisterForRemoteNotificationsWithDeviceToken", "environment": "sandbox" }
```
Android apps send their Firebase (FCM) registration token instead, with `"platform": "android"` (no `environment` or `bundle_id` needed):
```json
{ "token": "FCM registration token", "platform": "android" }
```
Android pushes need the `FCM_SERVICE_ACCOUNT` secret on the portal. Android notifications carry the same fields as `data` (all strings): `delivery_id` (empty when none), `thread`, and `type` when there is one.
Use `sandbox` for builds run from Xcode (Debug), `production` for TestFlight and App Store builds.

Also send `"bundle_id"` with the app's bundle ID (for example `"com.brandonkoch.Contractorology"`), so pushes are addressed to the right app. It must be one of the apps listed in `APNS_BUNDLE_IDS`, or the server answers `400`. Apps that leave it out are treated as `APNS_BUNDLE_ID` (the customer app). The old driver and invoice apps are retired and no longer accepted. Pick the environment from the build's provisioning (an app installed from Xcode is `sandbox` even in Release), not from `#if DEBUG`.

### DELETE /devices/{token}
Call on logout.

### Customer pickup and delivery alerts
When Brandon marks a delivery Picked up or Delivered, everyone on that customer's team with the app gets a push (payload `type: "delivery_status"`, `status`, `delivery_id`; tapping should open that delivery). The person who booked it also gets an email with the tracking or proof of delivery link; website bookings email the address they booked with. Day rate customers (Winsupply) get pushes only, no emails.

Each login has a switch: `delivery_alerts` (true or false) in the user object from `/auth/me` and login, changed with `PATCH /me` `{ "delivery_alerts": false }`. Off means no pushes and no emails for that person.

### POST /admin/test-notification
Sends a test push and email. The response shows Apple's reply for each registered device.

### Push payload the app receives
```json
{ "aps": { "alert": { "title": "New delivery #1002 from Winsupply Portland OR Co.",
                      "body": "Smith Job on 2026-12-14 (signature required)" },
           "sound": "default", "thread-id": "deliveries" },
  "delivery_id": "uuid" }
```
Tapping the notification should open that delivery.

## Invoices (admin only)

The portal is the **only** place invoice numbers come from. Apps never pick a number themselves: they create the invoice here and use the number the server returns. The database refuses to save two invoices with the same number, and numbering is done inside the save, so two apps saving at the same moment still get different numbers. New numbers are one past the highest invoice ever saved, and never below the `invoice_next_number` setting (1005 to start, because 1004 was the last invoice made before the portal).

Invoices are never deleted. Use `"status": "void"` instead, so a number is never reused.

### Invoice object
```json
{
  "id": "uuid", "number": 1005,
  "kind": "delivery",                 // delivery, weekly or manual
  "status": "draft",                  // draft, sent, paid or void
  "company_id": "uuid or null", "delivery_id": "uuid or null", "client_ref": "your id or null",
  "bill_to_name": "United Rentals Portland", "bill_to_attn": "Jessica",
  "bill_to_address": "10011 SE Division St, Portland, OR 97266", "bill_to_email": "jessica@ur.com",
  "invoice_date": "2026-12-11", "period_start": "2026-12-11", "period_end": "2026-12-11", "due_date": "2026-12-21",
  "extra_col_label": null,            // "Over 300" on weekly invoices; that column only shows when set
  "lines": [ { "date": "2026-12-11", "description": "Delivery #1001 (PO 5521): United Rentals SE 101st to Smith Job\nZone 4, Trailer",
               "miles": 22.4, "extra": null, "amount": 260 },
             { "date": null, "description": "Rush (pickup within 1 hour)", "miles": null, "extra": null, "amount": 40 } ],
  "subtotal": 300, "credits": 0, "total": 300,
  "summary": null,                    // optional lines under the total; null = automatic
  "footer": "Prices follow the Contractorology delivery rate sheet...",
  "notes": null,
  "needs_price": false,               // true when the delivery had no miles and no price: total is 0
  "sent_at": null, "sent_to": null, "paid_at": null, "paid_amount": null, "voided_at": null,
  "source": "portal",                 // portal, invoice_app or import
  "pdf_url": "/api/invoices/uuid/pdf", "filename": "Invoice-1005.pdf",
  "paid_via": null,                   // "square" when paid through the pay link, "card" when charged to a card on file, null otherwise
  "pay_online": true,                 // the pay link switch for this invoice; false = no pay link on it or its PDF
  "pay_url": null,                    // customer pay link; only set when online payment is LIVE and the invoice can be paid
  "pay_url_test": null,               // the same link while Square is in sandbox mode (for Brandon to try, never for customers)
  "created_at": "...", "updated_at": "..."
}
```
`GET /invoices` also returns `"online_payments": "off" | "test" | "live"`. Apps can show a Copy pay link button when `pay_url` is set. The invoice PDF already prints the pay link once online payment is live, so emailing the PDF is enough.

**Pay link switch.** Send `"pay_online": true` or `false` with `POST /invoices` or `PATCH /invoices/{id}` to turn the pay link on or off for that one invoice. Leave it out on a new invoice and it follows the client's own `pay_online` setting. Changing the client's setting (`PATCH /admin/companies/{id}`) also changes all their draft and sent invoices, and switching a client to day rate turns it off unless the request includes `pay_online`.
Dates are plain `YYYY-MM-DD`. Totals are worked out by the server from the lines (negative amounts are credits/discounts). `extra` is a short text column, for example `"+0"` or `"+25"` miles over 300.

### GET /invoices
Query params (all optional): `status` (`draft`, `sent`, `paid`, `void`, or `open` = draft and sent), `company_id`, `updated_since` (ISO timestamp), `limit` (default 200, max 1000).

**Paging.** Add `offset` to get the next page. Every answer has `more` (true when there are more invoices after this page) and `next_offset`. Keep asking with `offset=next_offset` until `more` is false. With `updated_since` the list comes oldest change first (so paging never skips anything); without it, newest number first. When syncing, save the `server_time` from the **first** page as the next cursor.

Returns `{ "invoices": [Invoice...], "next_number": 1006, "server_time": "2026-12-12T03:30:00.000Z" }`, highest number first, each with its `lines`. For syncing, save `server_time` and send it as `updated_since` next time.

### GET /invoices/{id}
`{ "invoice": Invoice }`

### GET /invoices/{id}/pdf
The invoice as a PDF (`application/pdf`), in the same layout as the invoice app's invoice 1004. Delivery invoices add a Delivery details section and a second page with the signature and up to 4 photos. Needs the Authorization header. Add `?download=1` to get it as a download, or `?pod=0` to leave out the delivery details and proof of delivery page.

### POST /deliveries/{id}/invoice
Creates the invoice for a delivered job, or returns the one it already has (calling it twice never makes two). Body `{}`, or `{ "rebuild": true }` to redo a **draft** invoice's lines from the delivery's current price. Returns `{ "invoice": Invoice, "created": true|false }`. `409` if the delivery isn't delivered yet, or if `rebuild` is asked for an invoice that was already sent.

Setting `final_price` on a delivery (PATCH /deliveries/{id}) automatically redoes its invoice while the invoice is still a draft. This is how to fix an invoice with `needs_price: true`.

### POST /invoices
Creates an invoice and gives it the next number.
```json
{
  "client_ref": "the invoice app's own UUID for this invoice",
  "company_id": "uuid (optional: fills in bill_to from the customer)",
  "bill_to_name": "Winsupply Portland OR Co.", "bill_to_attn": "Mark Wager, President/Owner",
  "bill_to_address": "3615 NW Saint Helens Rd.\nPortland, OR 97210", "bill_to_email": "...",
  "kind": "weekly",
  "invoice_date": "2026-12-18", "period_start": "2026-12-14", "period_end": "2026-12-18", "due_date": "2026-12-21",
  "lines": [ { "date": "2026-12-14", "description": "Service day", "miles": 176, "extra": "+0", "amount": 450 },
             { "description": "Discount applied to first time setup fee", "amount": -500 } ],
  "status": "draft",
  "source": "invoice_app"
}
```
- `lines` is required (at least one). Either `company_id` or `bill_to_name` is required.
- `client_ref` makes retries safe: sending the same `client_ref` again returns the invoice already made (`200` with `"existing": true`) instead of a second one. Always send it from the apps.
- Weekly invoices get the "Over 300" column and the service agreement footer automatically unless you send `extra_col_label` / `footer`.
- `due_date` defaults to invoice date + the customer's `terms_days` (10 if no customer).
- **Importing old invoices only:** send `"number": 1003` to save an invoice under a number it already had. `409` if that number is already used (it was imported before). Never send `number` for new invoices.

Returns `201 { "invoice": Invoice }`.

### PATCH /invoices/{id}
Any of the fields above. `lines`, if sent, replaces all lines and the totals are recalculated. The number can't be changed.

Status changes:
- `{ "status": "sent", "sent_to": "jessica@ur.com" }` sets `sent_at` (now, or send your own `sent_at`).
- `{ "status": "paid", "paid_at": "2026-12-20T18:00:00Z", "paid_amount": 300 }` (both optional; `paid_at` defaults to now).
- `{ "status": "void" }`. `{ "status": "draft" }` clears sent and paid.

Returns `{ "invoice": Invoice }`.

### GET /admin/invoice-settings, PATCH /admin/invoice-settings
`{ "settings": { "invoice_next_number": 1005, "highest_number": 1004, "next_number": 1005, "business": { "name", "tagline", "owner", "address", "phone", "email" }, "delivery_footer": "...", "weekly_footer": "... {days} ..." } }`

PATCH any of `invoice_next_number`, `business` (any of its keys), `delivery_footer`, `weekly_footer`. `{days}` in the weekly footer becomes the number of service days on the invoice.

## Share links (public tracking and proof of delivery)

A share link lets anyone follow one delivery without a login: live map while it's on the way, then the photos, signature and times once it's delivered. Prices, notes, phone numbers and driver notes are never shown. Links stop working 30 days after the delivery is delivered or cancelled.

Website bookings get a link automatically. For anything else, make one when it's needed.

### POST /deliveries/{id}/share
Any logged in user who can see the delivery. Body `{}`. Returns `{ "url": "https://portal.contractorology.co/#/t/<token>", "token": "..." }`. Calling it again returns the same link. Admin can send `{ "reset": true }` to make a new link; the old one stops working.

### GET /share/{token}  (no login)
What the public page shows: `number`, `company_name`, `status`, `status_label`, `po_number`, `requested_date`, `requested_window`, `load_type_label`, `items`, `pickup` and `dropoff` (`name`, `address`, `lat`, `lng`, `at`), `tracking` (`active`, `phase`, `driver`), `delivered_at`, `received_by`, `signed_at`, `signature_url`, `photos` (with public `url`s) and `events`.

## Website bookings

### POST /public/bookings  (no login, called by the contractorology.co booking form)
Allowed from contractorology.co and www.contractorology.co. Fields: `company`, `name`, `phone`, `email`, `pickup`, `dropoff`, `pickup_lat`, `pickup_lng`, `dropoff_lat`, `dropoff_lng`, `load_type`, `miles`, `miles_source`, `date`, `ready_at` (like `13:30`), `rush`, `after_hours`, `extra_stop`, `description`, `client_id` (one ID per booking, so sending it again returns the same booking). Limited to 6 per hour from one connection.

Creates a `new` delivery with `source: "website"` for a per delivery customer. A repeat customer with no portal login is matched by email, then phone; otherwise a new customer is made (payment due in 3 days, like the website says). Brandon gets the usual new delivery push and email. Returns `201 { "ok": true, "number": 1012, "track_url": "...", "estimate": 180 }`.

## Mileage log (admin only)

One entry per workday (or per trip, if that's easier). Miles come from the odometer readings when both are given, otherwise from GPS miles, otherwise from `miles`.

### Trip object
```json
{ "id": "uuid", "client_id": "uuid from the app", "date": "2026-12-12",
  "started_at": "2026-12-12T13:02:00Z", "ended_at": "2026-12-12T23:40:00Z",
  "start_odometer": 365010, "end_odometer": 365161.5, "gps_miles": 148.2, "miles": 151.5,
  "purpose": "Winsupply deliveries", "company_id": null, "delivery_ids": ["uuid"],
  "notes": null, "source": "app_gps", "confirmed_at": "2026-12-12T23:41:00Z" }
```
`source` is `app_gps` (driver app) or `manual`. `date` is the Pacific date; if it's left out, the server works it out from `started_at`.

### GET /mileage?from=2026-01-01&to=2026-12-31
Defaults to this year. Returns `{ from, to, total_miles, days, by_month: { "2026-12": 151.5 }, trips: [Trip] }`.

### POST /mileage
Create a trip. If `client_id` matches a trip already saved, that trip is updated instead, so the app can send the same day again (for example at Start day and again at End day, or after a retry). Returns the trip (`201` when new).

### PATCH /mileage/{id} and DELETE /mileage/{id}
Edit or remove a trip.

### GET /mileage/export.csv?from=...&to=...
A spreadsheet of the log with a total row.

## Backups (admin only)

The server saves a copy of the database to R2 every night (`backups/YYYY-MM-DD.json`) and keeps 90 days.

- `GET /admin/backups`: list of saved backups, newest first, with row counts.
- `POST /admin/backups`: save one now.
- `GET /admin/backups/{date}`: download one.
- `GET /admin/export`: download everything as of right now.

## Passwords and people

- `POST /auth/forgot` (no login) `{ "email" }`: always returns `{ ok, message }`; emails a one hour reset link if the account exists.
- `GET /auth/reset/{token}` (no login): `{ name, email }` if the link is still good.
- `POST /auth/reset` (no login) `{ token, password, client }`: sets the password, logs out every other device, and logs in (same response as `/auth/login`).
- `POST /company/users/{id}/reset-link` (company owner) and `POST /admin/users/{id}/reset-link` (admin): `{ link, hours }`, a one time link good for 24 hours.
- `GET /admin/companies/{id}/users` (admin): `{ users, invites }`. Each user has `id, name, email, phone, role, active, created_at, last_login_at, invited_by_name` ("You" when Brandon made the invite, the customer's name when their owner did, null if unknown). `invites` are the customer's invite links not used yet: `code, role, note, created_at, expires_at, created_by_name, link`. Cancel one with `DELETE /admin/invites/{code}`. Passwords are never returned.
- **Team notices.** Brandon gets an email and a push when someone accepts an invite and creates an account (a new customer, or someone joining a team), when a customer's owner makes a team invite, and when an owner removes someone. The push has `"type": "team"` and `"company_id"`, with `thread-id` `team`; tapping it should open that customer's people list. A new access request from the website or app sends a push with `"type": "invite_request"` and `"request_id"`; tapping it should open that request with Approve and Dismiss.
- `DELETE /admin/users/{id}` and `POST /admin/users/{id}/restore` (admin): remove or restore someone's access. Accounts deleted by their owner (DELETE /me) show as "Deleted user" and can't be restored (`404`).



## Human check and invite requests

### GET /public/config  (no login)
`{ "turnstile_site_key": "0x4AAA..." }` or `null` when the human check is off. Used by the website and the portal's public forms to show the Cloudflare Turnstile check.

### Human check on public forms
POST `/public/bookings` and POST `/public/invite-requests` take `"turnstile_token"` from the Turnstile widget. Once the TURNSTILE_SECRET secret is set, a missing or failed token gets `403` with a message to show. Before then, the check is skipped.

### POST /public/invite-requests  (no login)
`{ "name", "company", "email", "phone" (optional), "message" (optional), "source": "website" or "portal", "turnstile_token" }` → `201 { "ok": true }`. Always the same answer (so it can't be used to find out who has an account). Limited to 3 per hour from one connection. Brandon gets a push and an email.

**Apps:** iOS apps can't show the Turnstile check natively, so the client app's **Request access** button just opens `https://portal.contractorology.co/#/request` in Safari (or SFSafariViewController).

### GET /admin/invite-requests
`?status=new` (default), `approved`, `dismissed` or `all`. `{ "requests": [ { "id", "name", "company", "email", "phone", "message", "source", "status", "company_id", "company_name", "invite_code", "has_login", "created_at", "handled_at" } ] }`. `has_login: true` means that email already has a portal login.

### POST /admin/invite-requests/{id}/approve
`{}` makes a new client from the request (name, phone, email, contact) and an invite for it. Or `{ "company_id": "..." }` adds them to an existing client. Same duplicate check as POST /admin/companies: `409 { duplicate: true, matches }`, then send `company_id` of a match or `"allow_duplicate": true`. Emails them the invite link (through Resend) unless `"send_email": false`.
→ `{ "ok": true, "code", "link", "company": {...}, "role", "emailed": { "sent": true } or { "skipped"/"error" } }`. If `emailed.sent` isn't true, show the link so it can be texted.

### POST /admin/invite-requests/{id}/dismiss
`{ "ok": true }`. Nothing is sent to the person.

## Two step login (admin)

Authenticator app codes (TOTP, 6 digits, 30 seconds, SHA1) plus 8 one time backup codes. Turning it on does not log out devices that are already logged in.

- `GET /me/two-step`: `{ enabled, backup_codes_left }`.
- `POST /me/two-step/start` `{ current_password }`: `{ key, key_spaced, otpauth_url }`. Nothing is on yet.
- `POST /me/two-step/confirm` `{ code }`: turns it on, returns `{ enabled: true, backup_codes: [...] }` (shown once).
- `POST /me/two-step/backup-codes` `{ current_password, code }`: new set, old ones stop working.
- `POST /me/two-step/disable` `{ current_password, code }`: turns it off.
- `GET /auth/reset/{token}` now also returns `needs_code`, and `POST /auth/reset` needs `code` for an account with two step login on (`401` with `needs_code: true` if it's missing or wrong).

## Online payments (Square)

Customers pay through `pay_url` on an invoice. That link opens `/pay?t=...`, a page that needs no login. Pay now sends them to a Square hosted checkout page; Square notifies the portal at `/api/square/webhook`, and the portal marks the invoice paid (`status: "paid"`, `paid_via: "square"`) and sends Brandon a push and email. Apps don't need to do anything special: they'll see the new status the next time they load the invoice.

### GET /pay/{token}  (no login)
What the pay page shows: `state` is `payable`, `processing` (bank payment clearing), `paid`, `void`, `not_ready` (no price yet) or `unavailable` (online payment off), plus the invoice number, total and dates.

### GET /pay/{token}/checkout  (no login)
Redirects the browser to Square's checkout page, or back to the pay page when there's nothing to pay.

### GET /admin/payments-status  (admin)
`{ "mode": "off" | "test" | "live", "card_form_ready": true, "webhook_key_set": true, "webhook_url": "...", "last_notice_from_square": {...} }`

## Cards on file (Square)

Deliveries have `card_status`: `null` (no card involved), `needed` (website booking waiting for a card), `saved`, `held` (`hold_amount_cents` is on hold), `charged`, `released` or `failed` (declined when charging). `card_label` is like "Visa ending 1111". Admins also get `card_url` while it's `needed`, to resend to the customer.

### PATCH /invoices/{id} with `{ "status": "sent" }`
If the invoice's delivery has a card (`held` or `saved`), the card is charged right then. The response adds `card_charge`: `null` when no card was involved, or `{ "status": "succeeded" | "failed" | "processing", "error"?: "..." }`. On `succeeded` the invoice comes back `paid` with `paid_via: "card"`.

### POST /invoices/{id}/charge-card  (admin)
Charges now (also retries a declined card). Same `card_charge` in the response, plus `{ "status": "skipped", "reason" }` when there's nothing to charge. Safe to call twice.

### GET /invoices
Each invoice also has `card`: `null` or `{ "status": card_status, "label": "Visa ending 1111" }`. Show a Charge card button when `card.status` is `held`, `saved` or `failed` and the invoice is draft or sent.

### Clients (customer side)
`POST /deliveries` answers **402** with `{ "error", "needs_card": true }` when the client has to add a card first. `GET /company/card` → `{ available, test_mode, card_on_file, card_label, card_deliveries_left }`. `POST /company/card` → `{ "url" }`: a card page on the portal that works for 2 hours. Open it in a browser (SFSafariViewController on iPhone); the card is typed into Square's secure form there. When it's saved the page shows a Back to the portal button.

### The card page: GET /card/{token} and POST /card/{token}  (no login)
Used by `/card?t=...`. GET returns `kind` (`delivery` or `company`), `state`, `mode` (`hold` or `save`), `form` (`application_id`, `location_id`, `environment` for Square's Web Payments SDK) and, for deliveries, `estimate_cents`. POST takes `{ attempt_id, source_id }` where `source_id` is the token from Square's `card.tokenize()` and `attempt_id` is a random id kept for retries of the same click. Answers `{ state, card_label }`; 400 for a declined card, 410 for an expired link, 429 after 5 declines in a day.

### Admin clients
Client objects have `card_on_file`, `card_label` and `card_deliveries_left`. `PATCH /admin/companies/{id}` takes `card_deliveries_left` (0 to 50) and `remove_card: true`.

## Expenses and receipts (admin only)

Expenses used to live only in the invoice app's iCloud. They now live in the portal. Categories: `Fuel`, `Supplies`, `Meals`, `Maintenance`, `Insurance`, `Phone`, `Other` (any other short name is kept as typed; `Food` becomes `Meals`).

### Expense object
```json
{ "id": "uuid", "client_ref": "your id or null", "date": "2026-12-14", "title": "Chevron Troutdale",
  "category": "Fuel", "amount": 62.5, "notes": null, "source": "app",
  "receipt": { "name": "Scan-2026-12-14.pdf", "content_type": "application/pdf", "bytes": 48211,
               "url": "/api/expenses/uuid/receipt" },
  "created_at": "...", "updated_at": "...", "deleted_at": null }
```
`receipt` is `null` when there isn't one.

### GET /expenses
Query: `from`, `to` (YYYY-MM-DD), `category`, `q` (searches title and notes), `limit` (default 500, max 2000), `offset`. Newest first. Returns `{ expenses, categories, more, next_offset, server_time }`.
For keeping a copy on the device: `?updated_since=<server_time from the last call>` returns every expense changed since then, oldest change first, **including deleted ones** (with `deleted_at` set) so the app can remove them. Page with `offset` while `more` is true.

### GET /expenses/{id}

### POST /expenses
```json
{ "client_ref": "uuid made on the phone", "date": "2026-12-14", "title": "Chevron", "category": "Fuel", "amount": 62.5, "notes": null }
```
`201 { expense }`. Sending the same `client_ref` again answers `200 { expense, existing: true }` instead of saving twice, so retries are safe. Amounts are rounded to cents.

### PATCH /expenses/{id}
Any of `date`, `title`, `category`, `amount`, `notes`. Returns `{ expense }`.

### DELETE /expenses/{id}
Hides the expense. `POST /expenses/{id}/restore` brings it back (Undo). Deleted expenses and their receipts are removed for good after 30 days.

### PUT /expenses/{id}/receipt
Either `multipart/form-data` with the file in `file` (and optional `name`), or the raw file as the body with its `Content-Type` and `?name=Scan-2026-12-14.pdf`. JPEG, PNG, HEIC, WebP or PDF, 15 MB max. Replaces any earlier receipt. Returns `{ expense }`.

### GET /expenses/{id}/receipt
The file, with its content type. Add `?download=1` to get it as an attachment.

### DELETE /expenses/{id}/receipt
Removes the receipt. Returns `{ expense }`.

### GET /expenses/summary?year=2026
```json
{ "year": 2026,
  "expenses": { "total": 1840.22, "count": 41, "by_category": [{ "category": "Fuel", "count": 20, "total": 1210.5 }] },
  "income": { "total": 9450, "by_client": [{ "company_id": "...", "name": "Winsupply Portland OR Co.", "total": 9000, "invoices": 4 }] },
  "profit": 7609.78,
  "mileage": { "miles": 5120.4, "days": 21 } }
```
Income is every paid invoice, counted on the Pacific date it was paid (`paid_amount`, or `total` if none).

### GET /expenses/export.csv?from=&to=&category=
Tax summary: `Date,Description,Category,Amount,Receipt`, a Total row, then a Mileage section priced with the mileage rates below. Defaults to this year.

## App settings (admin only)

Settings that used to be stored on each device in the invoice app.

### GET /admin/app-settings
```json
{ "settings": {
  "mileage_rates": [{ "start": "2026-01-01", "cents_per_mile": 72.5 }, { "start": "2026-07-01", "cents_per_mile": 76 }],
  "day_rate": { "daily": 450, "included_miles": 300, "extra_per_mile": 1.5, "setup_fee": 2000 },
  "setup_fee_adjustment": 0,
  "business": { "name": "...", "tagline": "...", "owner": "...", "address": "...", "phone": "...", "email": "..." },
  "categories": ["Fuel", "Supplies", "Meals", "Maintenance", "Insurance", "Phone", "Other"] } }
```
`day_rate` is what weekly day rate invoices are built from. `setup_fee_adjustment` is the signed correction that makes the setup fee balance match (setup fee applied = sum of setup fee discount lines on invoices + this).

### PATCH /admin/app-settings
Send any of `mileage_rates` (the whole list), `day_rate` (any of its fields), `setup_fee_adjustment`. Business details are changed with `PATCH /admin/invoice-settings` as before.


## Customer invoices (customer owners only)

A customer's owners (`customer_admin`) can see the invoices sent to their company. Staff logins (`customer`) get `403` and should not see an Invoices screen at all. Drafts and voided invoices are never shown.

### GET /company/invoices[?status=open|paid]
`{ invoices: [CustomerInvoice], open_balance, overdue_count }`, newest first.

CustomerInvoice: `id, number, kind (weekly, delivery, manual), status (sent or paid), invoice_date, due_date, period_start, period_end, total, balance, paid_at, paid_date, paid_amount, overdue, delivery_id, pay_url (only when they can pay online and it's unpaid), pdf_url, lines`.

### GET /company/invoices/{id}
`{ invoice: CustomerInvoice }`. `404` for another company's invoice or a draft.

### GET /company/invoices/{id}/pdf
The invoice PDF, the same one Brandon sends (with proof of delivery photos for delivery invoices). Send the login token.

## Security update (December 2026)

**Logins.** Every failed login now gets the same answer: `401 {"error": "Email or password is incorrect. After several wrong tries an account pauses for 15 minutes, so you can also use Forgot your password."}`, whether the email has no account, the password is wrong or the account is paused. Apps should show the `error` text as is. The per connection limit still answers `429`.

**Session lengths.** Browser logins last 30 days (7 for the admin account), app logins a year. A login not used for 30 days (admin) or 90 days (everyone else) ends, and the next request gets `401`, so the app should send the person back to the login screen.

**`GET /api/me/sessions`** (any login) → `{ "sessions": [ { "created_at", "last_used_at", "device", "this_one" } ] }`

**`POST /api/me/logout-others`** (any login) → `{ "ok": true, "logged_out": 2 }`. Ends every other login on the account. This one stays.

**`POST /api/me/password`** now counts a wrong current password toward the same limit as the login page, and any reset link that's still out stops working once the password changes.

**`GET /api/admin/security-log`** (admin) `?q=` search, `?problems=1` only failed or blocked tries, `?before=<id>` older entries → `{ "entries": [ { "id", "created_at", "action", "email", "detail", "ip", "place", "device", "company_name" } ], "failed_last_24h": 3, "more": true }`. Actions: login, login_failed, login_blocked, logout, logout_others, password_changed, password_change_failed, password_reset, password_reset_failed, reset_requested, reset_link_made, account_deleted, two_step_on, two_step_off, backup_codes_new, signup, invite_made, user_removed, user_restored, device_approval_sent, device_approved, device_denied, device_removed, card_charged, backup_downloaded, export_downloaded.

**Uploads.** Photos, signatures and receipts are checked by their first bytes, not by the type the app says. Photos must be JPEG, PNG, HEIC or WebP, signatures PNG or JPEG, receipts one of those or a PDF. Anything else gets `400`.

**Backups.** Nightly backups and Download everything now are locked with the `BACKUP_KEY` secret (AES-256-GCM). `scripts/restore-from-backup.mjs` asks for the key when it opens one.

## Order files, job sites, waiting and problem reports

### Order attachments
`GET /deliveries/{id}` now also returns `"attachments": [ { "id", "kind", "kind_label", "filename", "content_type", "bytes", "created_at", "uploaded_by_name", "url" } ]` for customers and the admin. The delivery object has `attachment_count`.

`POST /deliveries/{id}/attachments` (multipart, any login on that company, or admin). Fields: `file` (repeat for several; JPEG, PNG, HEIC, WebP or PDF, 15 MB each, 20 per delivery), `kind` (`pick_ticket`, `purchase_order`, `material_list`, `instructions`, `material_photo`, `other`), `client_id` (a UUID per upload, so a retry is never saved twice). Returns `201 { "attachments": [...] }`, or `200` with `"duplicate": true` for a retry. Customers can add until the delivery is delivered or cancelled (then `409`). To attach while booking: POST `/deliveries` first, then upload to the new id. If an upload fails the delivery is still booked, so say that and offer to retry just the file.

`GET /attachments/{id}` returns the file (send the login; add `?download=1` to save it). `DELETE /attachments/{id}`: customers only while the delivery is `new`; admin any time. Attachments are never on the public share link.

### Saved job sites
One list per customer, shared by their whole team. `GET /sites` → `{ "sites": [ { "id", "company_id", "name", "address", "lat", "lng", "contact", "phone", "notes", "created_at", "updated_at" } ] }`. `POST /sites` `{ name, address, lat, lng, contact, phone, notes }` → `201 { "site" }`; the same name and address again updates the saved one (`200`, `"updated": true`). `PATCH /sites/{id}`, `DELETE /sites/{id}`. The admin must add `company_id` (`GET /sites?company_id=`, and in the POST body).

### Cargo coverage line (customer app)
On the New Delivery form, above the submit button, show customers who see prices (not day rate): "Cargo is covered up to $100,000 per load. If yours is worth more, tell Brandon in writing before pickup for a quote on higher coverage." with a link to https://contractorology.co/terms.

### Book again
No endpoint. Open the New Delivery form filled in from an old delivery. Copy: company (admin), pickup and drop off name, address, contact, phone, lat and lng, `load_type`, `miles`, `miles_source`, `extra_stops`, `items`, `notes`, `signature_required`. Leave empty: date, window, PO, `final_price`, files. Turn off: rush, after hours. Drop notes that start with "Booked on contractorology.co by".

### The job, step by step
`status` is unchanged. `stage` is the detailed version, worked out by the server: `new` → `accepted` → `to_pickup` → `at_pickup` → `loading` → `to_dropoff` → `at_dropoff` → `unloading` → `delivered` (or `cancelled`).

| Stage | Button | Call |
|---|---|---|
| new | Accept | POST status `accepted` |
| accepted | Start driving to pickup | POST tracking `{ "on": true }` |
| to_pickup | Arrived at pickup | POST wait `pickup` / `arrived` |
| at_pickup | Loading started | POST wait `pickup` / `started` |
| loading | Loaded, head to drop off | POST status `picked_up` |
| to_dropoff | Arrived at drop off | POST wait `dropoff` / `arrived` |
| at_dropoff | Unloading started | POST wait `dropoff` / `started` |
| unloading | Complete delivery | POST status `delivered` |

Day rate customers aren't timed: skip Loading started and Unloading started (at_pickup goes straight to Loaded, at_dropoff to Complete delivery).

**Arrived and the radius.** `rates.arrival.radius_feet` (1000) around `pickup_lat`/`pickup_lng` or `dropoff_lat`/`dropoff_lng`. Inside it, one tap. Outside it, or with no location or no coordinates, ask "You look about X miles away. Mark arrived anyway?" and let it through. The server never refuses, so queued taps always work.

**What the customer gets.** Push when Brandon first starts driving to the pickup, when he arrives at each stop, and at picked up and delivered. Emails only for picked up and delivered. The tracking page shows every step.

### Arrived and waiting time
Waiting runs from Arrived until loading (or unloading) starts. The rule is `rates.waiting`: `{ "free_minutes": 30, "block_minutes": 15, "price": 15 }`, per stop. Charge = `ceil(max(0, minutes - 30) / 15) * 15`: 30 minutes is $0, 31 is $15, 46 is $30.

Delivery object: `"wait_charge": null` (not decided), `0` (no charge) or dollars, hidden from day rate customers, and
```json
"wait": {
  "pickup":  { "arrived_at": "...", "ended_at": "...", "estimated": false, "minutes": 46, "suggested_charge": 30, "billed_minutes": null },
  "dropoff": { "arrived_at": null, "ended_at": null, "estimated": false, "minutes": null, "suggested_charge": 0, "billed_minutes": null },
  "suggested_charge": 30, "decided": false
}
```
Customers only get `arrived_at`, `ended_at` and `billed_minutes`. `estimated: true` means loading started was never tapped, so the minutes run to Picked up or Delivered and include loading time.

`POST /deliveries/{id}/wait` (admin) `{ "stop": "pickup" | "dropoff", "action": "arrived" | "started" | "undo", "at": "ISO time" }` → `{ "delivery" }`. Safe to retry (`"unchanged": true`). `at` follows the 7 day rule, so it can be queued offline. `started` before `arrived` is `409`.

`POST /deliveries/{id}/wait-charge` (admin) `{ "pickup_minutes": 46, "dropoff_minutes": 0 }` → `{ "delivery" }`. **Nothing is billed until this is called.** Both 0 means no charge. It can be changed until the invoice is sent, and a draft invoice is updated right away. If it wasn't decided before the invoice went out it can still be added once (see Added charges). Changing it after that is `409`. Day rate customers: `409`.

### Added charges, balances and the card on file (admin)
`GET /deliveries/{id}` returns `"charges": [ { "id", "type", "label", "amount" } ]`.

`POST /deliveries/{id}/charges` → `201 { "delivery", "charges", "card_charge" }`:
- `{ "type": "overnight", "nights": 1, "redelivery": false, "client_id" }`. Price from `rates.overnight` for the load type. `redelivery: true` also bills the next day's drop off at the zone price (the site couldn't take the load).
- `{ "type": "other", "label": "Toll", "amount": 10, "charge_card": false, "client_id" }`.

`DELETE /charges/{id}` works until the invoice is sent.

**One invoice, only the rest is asked for.** On a draft the invoice is simply rebuilt. If the invoice was already sent or paid, the charge is added to the same invoice. A paid one goes back to `sent` and keeps `paid_amount`. Every invoice (and `delivery.invoice`) has `amount_due`. **Always show and collect `amount_due`, not `total`.** The pay link and the PDF ask only for `amount_due`. `delivery.invoice` also has `paid_amount` and `pay_url`.

**Automatic card charge.** If the invoice was paid by card and `card_for_extras` is true on the delivery (the customer accepted the card terms, and it's within 30 days of delivery), waiting and overnight charges added later are charged to that card right away. Send `"charge_card": false` to stop that. `other` charges only go on the card with `"charge_card": true`. `card_charge` is `null` (not charged, use the pay link) or `{ "status": "succeeded" | "failed" | "processing" | "error", "amount_cents", "error" }`. The customer is emailed when it goes through. `POST /invoices/{id}/charge-card` tries again and never charges more than the balance.

With a hold: approve waiting and added charges before sending the invoice. Sending captures the hold and charges anything above it to the same card as a second charge.

**Card terms.** The card page makes the customer type their name and accept a card authorization. The apps don't need to do anything: keep opening the card page in a browser.

### Cancelling, and the late cancellation charge
Customers can cancel for free (`POST /deliveries/{id}/status` `{ "status": "cancelled", "note" }`) only while `stage` is `new` or `accepted`. Once the truck is on the way it is `409` with a message to call Brandon. Hide their Cancel button then.

Admin: show **Cancel delivery** while `status` is `new`, `accepted` or `picked_up`, always with a confirm. `late_cancel_fee` on the delivery (admin only) is the price that can be charged (zone price, never more than Zone 3), or `null` when it doesn't apply (day rate, not accepted yet, or no miles). If it isn't null, ask every time: "No charge" (default) or "Charge $85 for a late cancellation". To charge, add `"charge_cancel_fee": true` to the same status call. If `stage` is still `accepted`, add "Only charge this if the truck had already left for the pickup."

Charging makes a **draft** invoice and sets `cancel_fee`. Nothing is charged until the invoice is sent, which uses the hold or the saved card when the customer accepted the card terms, or the pay link otherwise. Show the normal payment screen for a cancelled delivery with a `cancel_fee` above 0, without Set price or Add a charge.

`DELETE /deliveries/{id}/cancel-fee` (admin) → `{ "delivery" }`. Removes the charge while the invoice is a draft: the invoice is voided and any hold is released. `409` once sent. Customers see `cancel_fee` (dollars, `0` or `null`) on their delivery.

### Calling the client or the customer (admin)
The delivery object has `"client_call": { "name": "Mark", "phone": "503..." }` for the admin only: the person who booked it, or their company's number, or the pickup contact. It's `null` when there's no number. The customer (the person receiving it) is `dropoff_contact` and `dropoff_phone`.

### Damage and shortage reports
`GET /deliveries/{id}` also returns `"issues": [ { "id", "stage", "stage_label", "reason", "reason_label", "note", "created_at", "resolved_at", "resolution", "photos": [ { "id", "url", ... } ] } ]`, for customers too. `open_issues` on the delivery is the unresolved count.

`POST /deliveries/{id}/issues` (admin, multipart): `stage` (`pickup` or `dropoff`), `reason` (`damaged`, `short`, `wrong_item`, `refused`, `other`), `note` (required for `other`), `file` (photos, repeat), `client_id` (a UUID per report, always send it), `at`. Returns `201 { "issue" }`. The customer's team gets a push (`type: "delivery_issue"`, `delivery_id`; tapping opens the delivery) and the person who booked gets an email. Day rate customers get the push only.

`PATCH /issues/{id}` (admin) `{ "resolved": true, "resolution": "Sent the rest next day" }` → `{ "issue" }`. `{ "resolved": false }` reopens it.

## Today, expirations and PO search (December 2026)

Run migration 022 before deploying this one.

### GET /admin/today  (admin)
Everything for the Today screen in one call:
```json
{
  "date": "2026-12-24",
  "live_day": { "active": false },
  "attention": [ { "type": "invoice_overdue", "urgent": true, "title": "Invoice 1006 is 10 days past due", "detail": "Winsupply, $450.00",
                   "delivery_id": null, "invoice_id": "uuid", "company_id": null } ],
  "jobs": [ delivery objects ],
  "later_jobs": 2,
  "delivered_today": [ delivery objects ],
  "numbers": { "miles_today": 55, "miles_week": 560, "unpaid_count": 1, "unpaid_total": 450, "overdue_count": 0, "overdue_total": 0, "paid_month": 5400 },
  "expirations": [ expiration objects ]
}
```
`live_day` is the same object as `GET /admin/live-day`. `jobs` is every open job due today or earlier, with no date, or already picked up. `attention` is sorted, urgent first. Show `title` and `detail` as they are. `type` is one of `device_approval`, `day_open`, `problem`, `card_failed`, `late_job`, `invoice_overdue`, `expiration` (also has `expiration_id`), `new_job`, `waiting`, `invoice_draft`, `miles` (also has `trip_id`), `invite_request`. New types can be added later, so show an unknown type as a plain row.

What a tap opens: `delivery_id` first, then `invoice_id`, then by type (approvals, work day, mileage, customers, expirations).

### Expirations  (admin)
Expiration object: `{ "id", "name", "expires_on": "2027-01-23", "remind_days": 30, "notes", "days_left": 30, "state": "ok" | "soon" | "expired", "when_text": "Expires in 30 days", "created_at", "updated_at" }`

* `GET /admin/expirations` returns `{ "expirations": [...], "ideas": ["Commercial insurance", ...] }`, soonest first. `ideas` are suggested names.
* `POST /admin/expirations` with `name`, `expires_on`, and optionally `remind_days` (1 to 180, 30 if left out) and `notes`. Returns `201 { "expiration": {...} }`.
* `PATCH /admin/expirations/{id}` with any of those. A new `expires_on` starts the warnings over.
* `DELETE /admin/expirations/{id}`

Warnings go out about 5 PM Pacific (6 PM in summer) by push and email: `remind_days` ahead, then 14, 7 and 1 days, on the day, and weekly for four weeks after. The push has `"type": "expiration"` and no `delivery_id`. Tapping it should open Today.

### GET /deliveries: PO search and dates
`q` now finds a PO however it's typed: `PO 12-3456`, `po#123456` and `123456` all match. `from` and `to` (YYYY-MM-DD, Pacific) limit the list to the day delivered, or the day requested when it isn't delivered yet. Search with `status=all` or `status=delivered` to find finished jobs.

### GET /deliveries/{id}/pod  and  GET /share/{token}/pod
The proof of delivery as a PDF: customer, PO, addresses, times, who received it, the signature and up to 6 photos. Never a price. Add `?download=1` to save it instead of opening it. Answers `409` until the delivery is delivered. The first one needs the login like photos do, and customers only get their own.
