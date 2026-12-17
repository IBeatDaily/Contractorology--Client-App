# Contractorology Client App: Handoff

This document is for a developer who is merging this app into a different app. It was written from the code on `main` (last commit `2a0838b`, 2026-12-14). Names in `code` are real type, file, key and endpoint names. The portal's own API reference is in `API.md` in this folder. That file also documents endpoints this app does **not** call. Section 6 lists which ones this app actually uses.

---

## 1. Identity and build basics

| Item | Value |
|---|---|
| Display name (home screen) | `Contractorology` (`INFOPLIST_KEY_CFBundleDisplayName`) |
| Target / product name | `Contractorology- Client App` |
| Bundle ID | `com.brandonkoch.Contractorology` |
| Team | `KT52FBB6RV`, automatic signing |
| Version | `MARKETING_VERSION` 1.3, `CURRENT_PROJECT_VERSION` 3 |
| Deployment target | iOS 17.0 (target setting; the project-level value of 27.2 is overridden) |
| Devices | iPhone (portrait only) and iPad (all four orientations). No Mac Catalyst, no "Designed for iPad" on Mac, no visionOS. |
| App category | `public.app-category.business` |
| Swift settings | `SWIFT_VERSION` 5.0, `SWIFT_DEFAULT_ACTOR_ISOLATION` = `MainActor`, `SWIFT_APPROACHABLE_CONCURRENCY` = YES, `SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY` = YES |
| Project format | `Contractorology- Client App.xcodeproj/project.xcproj`, the newer JSON-style project file, not `project.pbxproj`. The source folder is a folder reference with target membership, so every file in `Contractorology- Client App/` is compiled. |
| Xcode Cloud | `xcshareddata/xcodecloud/manifest.json` has one workflow target |
| Entry point | `MyApp.swift` (`@main struct MyApp`) |

**Important for merging: default MainActor isolation.** Every type is `@MainActor` unless marked otherwise. The Codable models in `APIClient.swift` are explicitly `nonisolated`. `APIClient`, `ClientStore`, `InviteRequestStore`, `ImageLoader`, `AppLock` and `AppSession` all rely on being main-actor isolated. `ImageLoader` especially has no lock of its own. If the target app does not use `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, add `@MainActor` to those classes or you will get concurrency errors or data races.

---

## 2. What the app is

This is the customer-facing app for Contractorology, a delivery and hauling business in the Portland, OR area run by Brandon, who is the driver and the only admin. All data lives on the portal at `https://portal.contractorology.co`. The app is a thin client: it stores almost nothing locally (see section 5).

`RootView` (`ContentView.swift`) chooses which side to show based on the logged-in user's `role`:

- `customer` (staff) and `customer_admin` (the account owner) get `CustomerTabView`.
- `admin` (Brandon) gets `AdminTabView`. This is a full back-office mode in the same binary.

Separate apps exist that this one does **not** include: a driver app (takes photos, collects signatures, sends GPS, runs the work day and mileage) and an invoice app (creates and edits invoices). They share the same portal. This app only opens the driver app with the `contractorologydriver://delivery/{id}` URL (see section 13).

---

## 3. Screens

### 3.1 App shell and session (all users)

| Screen | File | What it does |
|---|---|---|
| `RootView` | `ContentView.swift` | Switches on `AppSession.phase`: `.launching`, then `SplashView`; `.offline(message)`, then `OfflineView`; `.loggedOut`, then `LoginView`; `.loggedIn(user)`, then the admin or customer tabs. It is keyed by `user.id`, so switching accounts rebuilds every tab. It calls `session.start()` on appear. |
| `SplashView` | `ContentView.swift` | A navy screen with `LaunchLogo` and a spinner. It matches the launch screen. |
| `OfflineView` | `ContentView.swift` | Shown when a token is saved but `GET /me` could not reach the server. It has **Try again** (`session.start()`) and **Log out** (`signOutLocally()`). |
| Lock cover (`LockCoverView`) | `AppLock.swift` | A separate `UIWindow` at `.alert + 1` level for each scene. It covers the app in the app switcher and when locked, and has an **Unlock** button that runs Face ID with the passcode as fallback. See section 7.4. |

### 3.2 Logged out

| Screen | File | What it does |
|---|---|---|
| `LoginView` | `AuthViews.swift` | Email and password. If the server answers `401` with `needs_code: true`, a **Login code** field appears: a 6-digit authenticator code, or a 10-character backup code after tapping "Use a backup code". Changing the email resets the code step. It shows `session.signedOutNotice` after a forced sign-out. Links: **Forgot password?**, **Have an invite?**, and **Request access**. |
| `ForgotPasswordView` (sheet) | `AuthViews.swift` | `POST /auth/forgot`, then shows the server's message. |
| `InviteSignupView` (sheet) | `AuthViews.swift` | Step 1: paste an invite code or link. `extractInviteCode(from:)` accepts a bare code of 4 to 20 letters and digits, or any text containing `code=`. It calls `GET /invites/{code}`. Step 2: for `type == "new_company"` it asks for company name, phone and address (`AddressField`) plus your name, phone, email and password (8 or more characters). For `join_company` it shows "Joining {company}" and asks only for the personal fields. Then it calls `POST /auth/signup` and logs the user in right away. |
| Request access | `AuthViews.swift`, `Theme.swift` | Opens `SafariView` (`SFSafariViewController`) at `https://portal.contractorology.co/#/request`. This form is web-only because it uses a Cloudflare Turnstile human check. |

### 3.3 Customer side: `CustomerTabView` (`TabViews.swift`)

Tabs: **Deliveries**, **New Delivery**, **Live map**, **Team** (only for `customer_admin`), **Account**.

| Screen | File | What it does |
|---|---|---|
| `DeliveriesListView(isAdmin: false)` | `DeliveriesListView.swift` | Filters: Active, Delivered, All. The search box (350 ms debounce) sends `q`. Pull to refresh. Every 30 s it reloads quietly while any delivery in the list is `picked_up`. It reloads on returning to the foreground and on reappear. Rows are `DeliveryRow`. |
| `DeliveryDetailView(isAdmin: false)` | `DeliveryDetailView.swift` | Sections: header (number, status pill, drop-off title, date and window, PO); **Live map** (`TrackingMapView`, shown only while `delivery.tracking == true`); **Proof of delivery** (received by, signed, delivered times, signature image, photo grid; tapping a photo opens `PhotoViewer` full screen); **Pickup** and **Drop off** (address opens Apple Maps, phone dials); **Details**; **Price** (only if `pricesVisible`: final price, or estimate, or a "will be set" note); **Timeline** (events). Actions: **Edit** (only when `new`), **Cancel delivery** (when `new` or `accepted`; a `409` shows "Can't cancel" with a **Call Brandon** button), **Share tracking link**, **Call Brandon**, **Text Brandon**. Every 30 s it reloads quietly while the delivery is `accepted` or `picked_up`. |
| `PhotoViewer` / `ZoomablePhoto` | `DeliveryMedia.swift` | Paged photos with pinch to zoom, drag to pan and double tap. The Share button shares the in-memory `UIImage`. |
| `TrackingMapView` | `DeliveryMedia.swift` | A map with markers for Pickup and Drop off, plus a truck annotation that glides between positions (`TruckGlide`). It polls `GET /deliveries/{id}/tracking` every 15 s, but only while it is on screen and the app is in the foreground (`livePolling`). It shows "On the way to pickup" or "On the way to you" and an "Updated N seconds ago" label that counts up. |
| `NewDeliveryTab` → `DeliveryFormView(mode: .create)` | `DeliveryFormView.swift` | Booking form. Fields: PO, pickup (name, `AddressField`, contact, phone), drop-off (name, `AddressField` (required), contact, phone), requested date, window (with quick picks "Before 10am", "Morning", "Afternoon", "Anytime"), load type (Bed, Pipe rack, Trailer), items, notes, signature required, Rush, After hours, extra stops (0 to 10). It prefills the pickup from `RememberedPickup`, or else from the company. If the company is not day rate, it shows route miles and a live price estimate (`Rates.estimate`). After booking it shows `DeliverySuccessView` with **View delivery**, **Share tracking link** and **Book another delivery** (which keeps the pickup). |
| `DeliveryFormView(mode: .edit(...))` (sheet) | `DeliveryFormView.swift` | The same form, prefilled from the delivery. Saves with `PATCH /deliveries/{id}`. |
| `LiveMapView` | `LiveMapView.swift` | Brandon's truck during a work day that is shared with this customer's company. It polls `GET /company/live-driver` every 20 s while on screen and in the foreground. It follows the truck until the user pans, then shows a **Recenter** button. The status is On the road, Stopped, or No signal right now. If no day is active it shows "Not on the road". It **never** asks for the user's own location. |
| `TeamView` | `TeamView.swift` | Owner only. You can edit company name, phone and address (`PATCH /company`). **People**: swipe or long-press someone for **Send reset link** (shared through the share sheet) or **Remove**. **Open invites**: swipe for **Share** or **Delete**. **Invite someone** (`InviteSomeoneView`) takes a note and a role (Staff `customer` or Account owner `customer_admin`), then opens the share sheet with `TeamView.inviteMessage(link)`. |
| `AccountView` | `AccountView.swift` | Profile name and phone (`PATCH /me`), change password (`POST /me/password`), **Require Face ID** toggle, Help (call or text Brandon, Privacy Policy), **Log out**, **Delete account** (customers only, `DELETE /me`; a `404` or `405` falls back to an "Email Brandon" alert), and the version string. |

### 3.4 Admin side: `AdminTabView` (`TabViews.swift`)

Tabs: **Deliveries** (badge = number of `new` deliveries), **Customers** (badge = number of open invite requests), **Invoices**, **More**. When the tab view appears and each time the app returns to the foreground, it refreshes `session.clients` and `session.inviteRequests`.

| Screen | File | What it does |
|---|---|---|
| `DeliveriesListView(isAdmin: true)` | `DeliveriesListView.swift` | Filters: Active, New, Delivered, Cancelled, All. Adds a customer filter (`ClientFilterMenu` in the toolbar and a `ClientFilterChip` under the picker) and a **+** button that opens `DeliveryFormView(mode: .adminCreate)`. It updates the New badge, using a separate `GET /deliveries?status=new&limit=500` when the current view isn't the unfiltered New list. |
| `DeliveryDetailView(isAdmin: true)` | `DeliveryDetailView.swift` | Everything customers see, plus company name, a **Price** section (estimate plus an editable **Final price**; an empty value sends `null`) and an **Admin** section (source, billing type, driver notes, link to the invoice with a "Needs a price" warning). Actions follow the status flow: **Accept** (new), **Mark picked up** (accepted), **Mark delivered** (picked up). If the server returns `409` because a signature is missing, an alert asks for a reason and resends with `force: true` and `note`. Also **Open in Driver app**, **Edit**, **Cancel delivery**, and in the toolbar a **Share** menu with **Share tracking link** and **Reset link**. |
| `DeliveryFormView(mode: .adminCreate)` | `DeliveryFormView.swift` | Same form plus a required **Customer** row (`ClientPickerField`). Picking a client fills the pickup name and address unless the admin already typed over them. Prices are always shown. It can be opened with `presetCompanyId` from a customer's page. |
| `CustomersView` | `CustomersViews.swift` | **Invite requests** section (`InviteRequestRow` with Approve and Dismiss), a link to **Invites**, a **Show archived** toggle, **Add new client**, and the client list sorted most recently used first, then A to Z. Search is done on the device. Archived clients have **Restore**. |
| `ApproveInviteRequestSheet` | `InviteRequestsView.swift` | Choose "New client: {name}" or an existing client (`ClientPickerField`), then `POST /admin/invite-requests/{id}/approve`. A `409` duplicate opens `DuplicateClientsSheet`. The result screen shows whether the invite was emailed. If not, it offers **Copy link** and **Share**. |
| `CustomerDetailView` | `CustomersViews.swift` | Edit the client (name, phone, address, billing `per_delivery`/`day_rate`, billing email, billing attention, terms days). Shows the last 50 deliveries and **New delivery for this customer**. **People** has swipe actions for reset link, remove and restore. **Invite to the portal** appears when there are no active logins. **Archive client** / **Restore client**. |
| `ClientFormView` (sheet) | `ClientFormView.swift` | Add or edit a client. On a `409` duplicate it opens `DuplicateClientsSheet` ("Use this client" / "Add anyway"). Network errors show "You need signal…": it **never** adds a client offline. It also has **Archive client**. |
| `ClientPickerSheet` / `ClientPickerField` | `ClientPickerView.swift` | A searchable picker over the cached client list. Works offline from the saved list. Swipe a client to edit it. **Add new client** picks the new client right away. |
| `AdminInvitesView` | `CustomersViews.swift` | Lists `GET /admin/invites`. **+** creates a new-company invite with a note and shares it. Unused invites can be swiped to Share or Delete. |
| `InvoicesView` | `InvoiceViews.swift` | Filters: Open, Draft, Sent, Paid, Void, All. Customer filter. Search by number or bill-to, applied on the device to the loaded list. Rows turn red when past due. |
| `InvoiceDetailView` | `InvoiceViews.swift` | Header, **View PDF**, Bill to, Dates, Lines, Totals, Notes. Actions: **Mark sent** (asks who it was sent to), **Mark paid** (`MarkPaidView`: amount and date), **Back to draft**, **Void**. Invoices can't be created or line-edited here: the footer says "Create and edit invoices in the invoice app." |
| `InvoicePDFView` | `InvoiceViews.swift` | Downloads `GET /invoices/{id}/pdf` to a temporary file and shows it in `PDFKitView`. The toolbar has a `ShareLink`. |
| `MoreView` | `MoreViews.swift` | Links to Mileage, Backups, Send test notification, and Account. |
| `MileageView` | `MoreViews.swift` | This year's total miles, days, and miles by month (`GET /mileage`). **Export CSV** shares the file. Read-only: trips are recorded by the driver app. |
| `BackupsView` | `MoreViews.swift` | Lists server backups. **Back up now** (`POST /admin/backups`) and **Download everything** (`GET /admin/export`, a JSON file that is shared). |
| `TestNotificationView` | `MoreViews.swift` | `POST /admin/test-notification` and shows the server's JSON reply. It tests pushes to the **driver** app. This app does not receive pushes. |
| `AccountView` | `AccountView.swift` | Same as for customers, but **Delete account** is hidden (the server answers `400` for the admin). |

### 3.5 Shared building blocks

- `AddressField` and `AddressCompleter` (`AddressSearch.swift`): a text field with up to 5 `MKLocalSearchCompleter` suggestions (addresses and points of interest), biased to an 80 km region around downtown Portland. Picking a suggestion resolves it with `MKLocalSearch` and stores the coordinates. Editing the text by hand afterwards clears the coordinates.
- `RouteMiles.drivingMiles(from:to:)`: one-way driving miles from `MKDirections`, rounded to 0.1. Only runs when both addresses have coordinates.
- `Theme.swift`: `Brand` colors, `Contact` (phone, SMS, email and URLs), `Fmt` (date, money and miles formatting), `StatusPill`, `InvoiceStatusPill`, loading, empty and error views, `PrimaryButtonStyle`, `LimeButtonStyle`, `ActivityView` and `.shareSheet`, `SafariView`, `.errorAlert`, `.brandNavigationBar()`, `.brandListBackground()`, `.brandRow()`, `DetailRow`.
- `livePolling(every:id:_:)` (`LiveMapView.swift`): a view modifier that repeats work only while the view is visible and `scenePhase == .active`.
- Navigation routes (`TabViews.swift`): `DeliveryRoute(id:)`, `InvoiceRoute(id:)`, `CompanyRoute(company:)`, registered by `.appDestinations(isAdmin:)`.

---

## 4. Data models

All API models are in `APIClient.swift`. They are `Codable` structs decoded with `.convertFromSnakeCase`, so `dropoff_address` becomes `dropoffAddress`. Almost every field is optional, and statuses are kept as raw `String`s with an enum view on top, so a new server value never breaks decoding. **Dates are kept as `String`s** (ISO 8601 timestamps or plain `YYYY-MM-DD`) and parsed only for display (`Fmt.parseISO`, `Fmt.parseYMD`).

### 4.1 Helpers and enums

- `FlexBool { value: Bool }` decodes `true`/`false`, `0`/`1`, or `"1"`/`"true"`/`"yes"`. It is used where the server sends SQLite integers.
- `UserRole`: `admin`, `customerAdmin` (`"customer_admin"`), `customer`, `unknown`.
- `DeliveryStatus`: `new`, `accepted`, `pickedUp` (`"picked_up"`), `delivered`, `cancelled`, `unknown`.
- `LoadType`: `bed`, `pipeRack` (`"pipe_rack"`), `trailer`. `label` gives "Bed", "Pipe rack" or "Trailer".
- `InvoiceStatus`: `draft`, `sent`, `paid`, `void`, `unknown`.
- `LiveDriver.Status`: `onTheRoad` (`"on_the_road"`), `stopped`, `noSignal` (`"no_signal"`). Any unknown value is treated as no signal.

### 4.2 Auth and people

- `User`: `id`, `name?`, `email?`, `phone?`, `role?`, `companyId?`, `companyName?`, `twoStep: FlexBool?`. Computed: `roleKind`.
- `AuthResponse`: `token`, `user`.
- `CompanyUser`: `id`, `name?`, `email?`, `phone?`, `role?`, `active: FlexBool?`, `createdAt?`, `lastLoginAt?`. Computed: `isActive` (defaults to true), `isDeleted` (email ends with `@deleted.invalid`), `roleLabel`.
- `Invite`: `code` (also used as `id`), `role?`, `note?`, `companyName?`, `createdAt?`, `expiresAt?`, `usedAt?`, `usedByName?`, `link?`.
- `InviteCreated`: `code`, `link`.
- `InviteCheck`: `code?`, `type?`, `companyName?`, `role?`. Computed: `isNewCompany` (`type != "join_company"`).
- `InviteRequest`: `id`, `name?`, `company?`, `email?`, `phone?`, `message?`, `source?`, `status?`, `companyId?`, `companyName?`, `inviteCode?`, `hasLogin: FlexBool?`, `createdAt?`, `handledAt?`. Computed: `alreadyHasLogin`.
- `InviteApproval`: `code?`, `link?`, `company: Company?`, `role?`, `emailed: Emailed?` (`sent`, `skipped`, `error`). Computed: `wasEmailed`.
- `ResetLink`: `link`, `hours?`.
- `MessageResponse`: `ok?`, `message?`.

### 4.3 Companies (clients)

- `Company`: `id`, `name?`, `phone?`, `address?`, `billing?` (`"day_rate"` or `"per_delivery"`), `billingEmail?`, `billingAttn?`, `termsDays?`, `userCount?`, `deliveryCount?`, `activeCount?`, `createdAt?`, `archived: FlexBool?`, `updatedAt?`, `lastDeliveryAt?`, `lastInvoiceDate?`. Computed: `isDayRate`, `billingLabel`, `isArchived`. In `ClientStore.swift`: `lastUsed` (the newer of last delivery and last invoice) and `contactLine`.
- `CompanyResponse`: `company?`, `users?`.
- `CompaniesPage`: `companies`, `serverTime?`.

### 4.4 Deliveries

- `Delivery` (`Identifiable`, `Hashable`): `id`, `number?`, `status?`, `statusLabel?`, `companyId?`, `companyName?`, `createdBy?`, `createdByName?`, `poNumber?`, `pickupName?`, `pickupAddress?`, `pickupContact?`, `pickupPhone?`, `dropoffName?`, `dropoffAddress?`, `dropoffContact?`, `dropoffPhone?`, `requestedDate?` (YYYY-MM-DD), `requestedWindow?`, `items?`, `notes?`, `signatureRequired?`, `hasSignature?`, `signatureUrl?`, `receivedBy?`, `signedAt?`, `driverNotes?`, `photoCount?`, `loadType?`, `loadTypeLabel?`, `miles?`, `milesSource?`, `pickupLat?`, `pickupLng?`, `dropoffLat?`, `dropoffLng?`, `rush?`, `afterHours?`, `extraStops?`, `showPrice?`, `priceEstimate?`, `finalPrice?`, `companyBilling?`, `invoice: DeliveryInvoiceSummary?`, `shareUrl?`, `source?`, `tracking?`, `acceptedAt?`, `pickedUpAt?`, `deliveredAt?`, `cancelledAt?`, `createdAt?`, `updatedAt?`. Computed: `statusKind`, `pricesVisible` (`showPrice`, or else whether any price field is present), `displayTitle`, `numberText` ("#1001").
- `DeliveryInvoiceSummary`: `id`, `number?`, `status?`, `total?`, `needsPrice?`, `pdfUrl?`.
- `DeliveryPhoto`: `id`, `kind?` (`pickup`/`delivery`/`other`), `caption?`, `takenAt?`, `createdAt?`, `contentType?`, `url?`. (The server also sends `lat`/`lng`, which are not decoded.)
- `DeliveryEvent`: `id: Int?`, `type?`, `message?`, `userName?`, `createdAt?`.
- `DeliveryDetail`: `delivery`, `photos?`, `events?`.
- `ShareLinkResponse`: `url`, `token?`.

### 4.5 Tracking

- `TrackingInfo`: `status?`, `active?`, `phase?` (`to_pickup`/`to_dropoff`), `pickup: TrackPoint?`, `dropoff: TrackPoint?`, `driver: DriverLocation?`.
- `TrackPoint`: `lat?`, `lng?`, `address?`, `name?`.
- `DriverLocation`: `lat`, `lng`, `heading?`, `speed?`, `recordedAt?`, `ageSeconds?`.
- `LiveDriver`: `active?`, `driverName?`, `status?`, `lat?`, `lng?`, `heading?`, `recordedAt?`, `ageSeconds?`. Computed: `isActive`, `statusKind`.

### 4.6 Rates (price estimate)

- `Rates`: `zones: [RateZone]?`, `longDistance: LongDistance?`, `addons: RateAddons?`, `notes: [String]?`, `rateSheetUrl?`. `estimate(miles:loadType:rush:afterHours:extraStops:)` reproduces the server's formula: the first zone whose `max` ≥ miles; past the last zone, the last zone's price plus `(miles − afterMiles) × perMile`; plus the add-ons; extra stops capped at 0 to 10; rounded to cents.
- `RateZone`: `name?`, `label?`, `max`, `bed`, `pipeRack`, `trailer`.
- `LongDistance`: `afterMiles`, `perMile: LoadPrices`.
- `LoadPrices`: `bed`, `pipeRack`, `trailer`.
- `RateAddons`: `rush?`, `afterHours?`, `extraStop?`, each a `RateAddon` (`label?`, `price`).

### 4.7 Invoices, mileage, backups (admin)

- `Invoice`: `id`, `number?`, `kind?` (`delivery`/`weekly`/`manual`), `status?`, `companyId?`, `deliveryId?`, `billToName?`, `billToAttn?`, `billToAddress?`, `billToEmail?`, `invoiceDate?`, `periodStart?`, `periodEnd?`, `dueDate?`, `extraColLabel?`, `lines: [InvoiceLine]?`, `subtotal?`, `credits?`, `total?`, `summary?`, `footer?`, `notes?`, `needsPrice?`, `sentAt?`, `sentTo?`, `paidAt?`, `paidAmount?`, `voidedAt?`, `source?`, `pdfUrl?`, `filename?`, `createdAt?`, `updatedAt?`. Computed: `statusKind`, `numberText`, `isPastDue(today:)`.
- `InvoiceLine`: `date?`, `description?`, `miles?`, `extra?`, `amount?`.
- `MileageSummary`: `from?`, `to?`, `totalMiles?`, `days?`, `byMonth: [String: Double]?`. (The server also returns `trips`, which are not decoded.)
- `Backup`: `date` (the `id`), `bytes?`, `savedAt?`, `counts: [String: Double]?`. `BackupList`: `backups?`, `keepDays?`.

### 4.8 Private wrappers and errors

Private response wrappers: `UserEnvelope`, `DeliveriesEnvelope`, `DeliveryEnvelope`, `RatesEnvelope`, `CompanyEnvelope`, `UsersEnvelope`, `InvitesEnvelope`, `InvoicesEnvelope`, `InvoiceEnvelope`, `InviteRequestsEnvelope`, `ErrorEnvelope { error }`, `LoginErrorEnvelope { needsCode }`, `DuplicateEnvelope { duplicate, matches }`, `Empty`.

`APIError` cases:

- `.server(status:message:)`
- `.unauthorized(String)`
- `.network(String)` (`isOffline == true`)
- `.decoding(String)`
- `.duplicate(message:matches:)` (409)
- `.needsCode(String)` (401 with two-step login)

`userMessage(for:)` returns `nil` for cancellations.

### 4.9 Local, non-API types

- `AppSession.Phase`: `.launching`, `.loggedOut`, `.loggedIn(User)`, `.offline(String)`.
- `AddressValue` (`AddressSearch.swift`): `text`, `latitude?`, `longitude?`, `pickedText?`, `mapItem: MKMapItem?`.
- `RememberedPickup` (`DeliveryFormView.swift`): `name`, `address`, `contact`, `phone`, `latitude?`, `longitude?`.
- `ClientStore.CacheFile`: `version` (= 1), `serverTime?`, `clients: [Company]`.
- UI-only: `ShareItem`, `DuplicateMatches`, `DeliveriesListView.Filter`, `InvoicesView.Filter`, `ClientFormView.Mode`, `DeliveryFormView.Mode`.

---

## 5. Where data is stored

There is **no SwiftData, no Core Data, no CloudKit/iCloud and no iCloud key-value store.** The portal is the single source of truth, shared with the driver app, the invoice app and the website.

| Data | Where | Syncs? | Cleared on sign-out? |
|---|---|---|---|
| Login token | **Keychain**, generic password. Service `com.brandonkoch.Contractorology`, account `authToken`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, `kSecAttrSynchronizable = false` (`KeychainStore.swift`). Mirrored in memory as `APIClient.shared.token`. | No. This device only, not in iCloud Keychain, and not restored to a new device. | Yes (`setToken(nil)`) |
| Require Face ID setting | **UserDefaults** key `requireFaceID` (`AppLock.settingKey`, `@AppStorage`). It defaults to `true` when the key is missing. | No | **No.** It stays on the device across accounts. |
| Last pickup used (customer booking) | **UserDefaults** key `lastPickup`, JSON-encoded `RememberedPickup` | No | Yes (`RememberedPickup.clear()`) |
| Admin client list cache | **File**: `Application Support/ClientCache/clients.json` (`ClientCache/` is excluded from backup; the file is written with `.completeFileProtectionUntilFirstUserAuthentication`) | It is a cache of `GET /admin/companies`, refreshed incrementally with `updated_since = serverTime` and merged by `id` | Yes (`ClientStore.clear()` deletes the file) |
| Downloaded invoice PDFs, mileage CSV, full JSON export | **Files** in `NSTemporaryDirectory()/Downloads/`. The file name comes from `Content-Disposition`, or else a fallback name. | No | Yes (`APIClient.clearDownloads()`) |
| Photo and signature images | Memory only: `ImageLoader.shared` `NSCache` (150 images) | No | Yes (`ImageLoader.shared.clear()`) |
| Rate sheet | Memory only: `APIClient.cachedRates`, kept for the life of the process | No | Yes |
| Invite requests (admin) | Memory only: `InviteRequestStore` | No | Yes |
| Debug screenshot flags | **UserDefaults** `DemoMode`, `DemoScreen`, set by launch arguments; **DEBUG builds only** | No | n/a |
| Everything else (deliveries, invoices, users, invites, tracking, mileage, backups) | **Portal**, fetched live and not saved on the device | Server-side | n/a |

The `URLSession` has `urlCache = nil` and `.reloadIgnoringLocalCacheData`, so no response is ever written to disk. This keeps the token out of HTTP cache files.

The app does not work offline, except for the admin client picker. If the server is unreachable at launch with a saved token, the user sees `OfflineView`.

---

## 6. Portal API endpoints this app calls

- Base: `APIClient.baseURL = https://portal.contractorology.co/api`. `APIClient.host = https://portal.contractorology.co` is used for server paths that start with `/api/` (photo, signature and PDF URLs).
- Requests are JSON (`Accept: application/json`). A body-less POST, PATCH or PUT sends `{}`.
- If authorized, the request sends `Authorization: Bearer <token>`, **but only when the host is the portal host**. Plain `http://` URLs are refused.
- Timeout is 30 s.
- Errors are read from `{ "error": "..." }`.

All functions below are on `APIClient` (`APIClient.swift`).

### 6.1 Auth and account

| Function | Method and path | Auth | Sends | Receives |
|---|---|---|---|---|
| `login(email:password:code:)` | `POST /auth/login` | no | `{ email, password, client: "app", code? }` | `{ token, user }`. On `401` with `needs_code: true` it throws `.needsCode`. `429` means too many tries and is never retried. |
| `me()` | `GET /me` | yes | — | `{ user }` |
| `logout()` | `POST /auth/logout` | yes | `{}` | ignored |
| `forgotPassword(email:)` | `POST /auth/forgot` | no | `{ email }` | `{ ok, message }` |
| `checkInvite(code:)` | `GET /invites/{code}` | no | — | `{ code, type, company_name, role }`. `404` if the code is bad. |
| `signup(_:)` | `POST /auth/signup` | no | `{ invite_code, name, phone, email, password, client: "app", company_name?, company_phone?, company_address? }` | `201 { token, user }`. `409` if the email already exists. |
| `updateMe(name:phone:)` | `PATCH /me` | yes | `{ name, phone }` | `{ user }` |
| `changePassword(current:new:)` | `POST /me/password` | yes | `{ current_password, new_password }` | `{ ok }`. `400` if the current password is wrong. |
| `deleteAccount()` | `DELETE /me` | yes | — | `{ ok, deleted }`. The admin gets `400`. A `404` or `405` makes the app fall back to an email request. |

### 6.2 Deliveries

| Function | Method and path | Auth | Sends | Receives |
|---|---|---|---|---|
| `deliveries(status:search:companyId:limit:)` | `GET /deliveries` | yes | query `status` (`active`/`new`/`accepted`/`picked_up`/`delivered`/`cancelled`/`all`), `q`, `company_id`, `limit` | `{ deliveries: [Delivery] }` |
| `delivery(id:)` | `GET /deliveries/{id}` | yes | — | `{ delivery, photos, events }` |
| `createDelivery(_:)` | `POST /deliveries` | yes | See the delivery body below. Admin adds `company_id`. | `201 { delivery }` |
| `updateDelivery(id:_:)` | `PATCH /deliveries/{id}` | yes | The same body. Admin can also send `final_price` (number or `null`). | `{ delivery }` |
| `setStatus(id:status:note:force:)` | `POST /deliveries/{id}/status` | yes | `{ status, note?, force? }` (no `lat`/`lng`/`at` from this app) | `{ delivery }`. `409` means a signature is required (admin) or the delivery can't be cancelled (customer). |
| `tracking(id:)` | `GET /deliveries/{id}/tracking` | yes | — | `TrackingInfo` |
| `shareLink(id:reset:)` | `POST /deliveries/{id}/share` | yes | `{}` or `{ reset: true }` (admin) | `{ url, token }` |
| `rates()` | `GET /rates` | no | — | `{ rates }` (cached in memory) |
| `ImageLoader.image(for:)` via `data("GET", path)` | `GET /api/photos/{id}`, `GET /api/deliveries/{id}/signature` (paths come from `photo.url` and `signatureUrl`) | yes | — | image bytes |

**Delivery body** (`DeliveryFormView.buildBody()`):

- Always sent: `po_number`, `pickup_name`, `pickup_address`, `pickup_contact`, `pickup_phone`, `dropoff_name`, `dropoff_address`, `dropoff_contact`, `dropoff_phone`, `requested_date` (YYYY-MM-DD), `requested_window`, `items`, `notes`, `signature_required`, `load_type`, `rush`, `after_hours`, `extra_stops`.
- When both addresses were picked from suggestions: also `miles`, `miles_source: "route"`, `pickup_lat`, `pickup_lng`, `dropoff_lat`, `dropoff_lng`.
- When editing, if the addresses changed but were typed by hand: those five keys are sent as `null`.
- When editing with unchanged addresses and existing miles: the miles keys are left out entirely.

### 6.3 Company (customer side)

| Function | Method and path | Auth | Sends | Receives |
|---|---|---|---|---|
| `company()` | `GET /company` | yes | — | `{ company, users }` (`users` is empty for staff) |
| `liveDriver()` | `GET /company/live-driver` | yes | — | `LiveDriver` |
| `updateCompany(_:)` | `PATCH /company` | owner | `{ name, phone, address }` | `{ company }` |
| `companyInvites()` | `GET /company/invites` | owner | — | `{ invites }` |
| `createCompanyInvite(note:role:)` | `POST /company/invites` | owner | `{ role, note? }` | `201 { code, link }` |
| `deleteCompanyInvite(code:)` | `DELETE /company/invites/{code}` | owner | — | `{ ok }` |
| `removeCompanyUser(id:)` | `DELETE /company/users/{id}` | owner | — | `{ ok }` |
| `companyResetLink(userId:)` | `POST /company/users/{id}/reset-link` | owner | `{}` | `{ link, hours }` |

### 6.4 Admin

| Function | Method and path | Sends | Receives |
|---|---|---|---|
| `adminCompanies(updatedSince:includeArchived:)` | `GET /admin/companies` | query `updated_since`, `include_archived=1` | `{ companies, server_time }` |
| `adminCompany(id:)` | `GET /admin/companies/{id}` | — | `{ company }` |
| `createAdminCompany(_:)` | `POST /admin/companies` | `{ name, billing_attn, phone, billing_email, address, billing, terms_days, allow_duplicate? }` | `201 { company }`, or `409 { error, duplicate: true, matches }` |
| `updateAdminCompany(id:_:)` | `PATCH /admin/companies/{id}` | any of the fields above, or `{ archived: true/false }` | `{ company }` |
| `adminCompanyUsers(companyId:)` | `GET /admin/companies/{id}/users` | — | `{ users }` |
| `adminResetLink(userId:)` | `POST /admin/users/{id}/reset-link` | `{}` | `{ link, hours }` |
| `adminRemoveUser(id:)` | `DELETE /admin/users/{id}` | — | `{ ok }` |
| `adminRestoreUser(id:)` | `POST /admin/users/{id}/restore` | `{}` | `{ ok }`. `404` for accounts that deleted themselves. |
| `adminInvites()` | `GET /admin/invites` | — | `{ invites }` |
| `createAdminInvite(note:companyId:)` | `POST /admin/invites` | `{ note?, company_id? }` | `201 { code, link }` |
| `deleteAdminInvite(code:)` | `DELETE /admin/invites/{code}` | — | `{ ok }` |
| `inviteRequests(status:)` | `GET /admin/invite-requests` | query `status` (not sent, so the server default `new` applies) | `{ requests }` |
| `approveInviteRequest(id:companyId:allowDuplicate:)` | `POST /admin/invite-requests/{id}/approve` | `{ company_id?, allow_duplicate? }` | `{ ok, code, link, company, role, emailed }`, or a `409` duplicate |
| `dismissInviteRequest(id:)` | `POST /admin/invite-requests/{id}/dismiss` | `{}` | `{ ok }` |
| `sendTestNotification()` | `POST /admin/test-notification` | `{}` | free-form JSON, shown pretty-printed |
| `invoices(status:companyId:)` | `GET /invoices` | query `status` (`open`/`draft`/`sent`/`paid`/`void`, left out for All), `company_id` | `{ invoices, ... }` (`next_number` and `server_time` are ignored) |
| `invoice(id:)` | `GET /invoices/{id}` | — | `{ invoice }` |
| `updateInvoice(id:_:)` | `PATCH /invoices/{id}` | `{ status: "sent", sent_to }`, `{ status: "paid", paid_amount, paid_at }`, `{ status: "void" }` or `{ status: "draft" }` | `{ invoice }` |
| `invoicePDF(id:number:)` | `GET /invoices/{id}/pdf` | — | `application/pdf`, saved as `Invoice-{number}.pdf` |
| `mileage()` | `GET /mileage` | — (server default: this year) | `MileageSummary` |
| `mileageCSV()` | `GET /mileage/export.csv` | — | CSV, saved as `Contractorology-mileage.csv` |
| `backups()` | `GET /admin/backups` | — | `{ backups, keep_days }` |
| `backupNow()` | `POST /admin/backups` | `{}` | ignored |
| `exportEverything()` | `GET /admin/export` | — | JSON, saved as `contractorology-portal-backup.json` |

### 6.5 Documented in `API.md` but **not** called by this app

- Push: `POST /devices`, `DELETE /devices/{token}`
- Password reset: `GET /auth/reset/{token}`, `POST /auth/reset`
- Uploads: `POST /deliveries/{id}/photos`, `POST /deliveries/{id}/signature`, `DELETE /photos/{id}`
- Tracking and location: `POST /deliveries/{id}/tracking`, `POST /location`
- Live work day: all of `/admin/live-day*`
- Mileage writes: `POST /mileage`, `PATCH /mileage/{id}`, `DELETE /mileage/{id}`
- Invoice creation and settings: `POST /invoices`, `POST /deliveries/{id}/invoice`, `/admin/invoice-settings`
- Backups: `GET /admin/backups/{date}`
- Public endpoints: `GET /share/{token}`, `/public/*`
- The `updated_since` parameter on `/deliveries` and `/invoices`

Those belong to the driver app, the invoice app and the website.

---

## 7. Login, tokens and session

### 7.1 Login and signup

`LoginView` calls `login(...)` with `client: "app"`. The server issues a long-lived token (365 days according to `API.md`).

Two-step login works in two passes:

1. The first try returns `401 { needs_code: true }`. The app throws `APIError.needsCode` and shows the code field.
2. The second try sends `code`. A wrong code returns `.needsCode` again with the server's error text.

Signup goes through an invite (`InviteSignupView`) and returns a token the same way. Both paths call `AppSession.didAuthenticate(_:)`, which saves the token and sets the phase to `.loggedIn(user)`.

### 7.2 Token storage

The token is kept in the Keychain (section 5) and mirrored in `APIClient.shared.token`. It is never put in UserDefaults or on disk, and responses are never cached.

### 7.3 Launch and sign-out

- **On launch**, `AppSession.start()` runs:
  - No token: `.loggedOut`.
  - Otherwise it calls `GET /me`. Success: `.loggedIn(user)`. A `401`: `.loggedOut`. Any other error: `.offline(message)`.
- **Global 401 handling.** In `APIClient.data(...)`, any `401` on a request that sent a token calls `setToken(nil)` and then `onUnauthorized`. `AppSession` wires this up to show "You've been signed out. Please log in again." and to clear all local data.
- **Log out** (`AppSession.logout()`) calls `POST /auth/logout` (errors are ignored), then `signOutLocally()`. That clears the token, the client cache file, invite requests, the image cache, the temp downloads, and `lastPickup`.
- **Change password** logs out the user's other devices on the server, but keeps this one logged in.

### 7.4 App lock

`AppLock` (`AppLock.swift`) is started in `MyApp.init()`. It is active when `requireFaceID` is on (the default) **and** a token exists.

- It locks at launch and after more than 5 minutes in the background (`relockAfter`).
- It covers the app whenever the scene isn't in front, so the app switcher never shows data.
- It uses `LAContext.evaluatePolicy(.deviceOwnerAuthentication)`, which is Face ID or Touch ID with the passcode as fallback.
- If the device has no passcode, it unlocks instead of locking the user out.
- After the user cancels, it stops prompting automatically until the next background trip. The **Unlock** button always works.
- Nothing underneath is paused: polling continues behind the cover.

---

## 8. Push notifications

**This app has no push notification support.** There is:

- no `UNUserNotificationCenter` code and no `registerForRemoteNotifications`
- no `aps-environment` entitlement
- no `POST /devices` call
- no handling of notification taps

The **Send test notification** screen (admin) only triggers pushes to the driver app's registered devices.

If the merged app should get customer pushes, here is what the portal expects (from `API.md`):

1. Register with `POST /devices { token: <hex>, environment: "sandbox" | "production" }` after permission is granted and on every launch.
2. Call `DELETE /devices/{token}` on logout.
3. The payload is `{ aps: { alert: { title, body }, sound, "thread-id": "deliveries" }, delivery_id }`. Tapping it should push `DeliveryRoute(id: delivery_id)`.

Check with the portal owner whether customer roles receive pushes at all. Today pushes go to Brandon.

---

## 9. Location

**The app never accesses the device's location.** There is:

- no `CLLocationManager` and no location permission request
- no `NSLocation*UsageDescription` key
- no background location and no `UIBackgroundModes`

`CLLocation` and `CLLocationCoordinate2D` are used only to do math on, and display, coordinates that come from the server or from MapKit address search.

Location-related features:

- **Address search and route miles** use MapKit (`MKLocalSearchCompleter`, `MKLocalSearch`, `MKDirections`). None of these needs a permission prompt or an API key. Coordinates of picked addresses are sent to the portal as `pickup_lat`/`pickup_lng`/`dropoff_lat`/`dropoff_lng`.
- **Per-delivery live tracking** (`TrackingMapView`) shows the driver position from `GET /deliveries/{id}/tracking`.
  - It appears only while `delivery.tracking == true`.
  - It polls every 15 s, only while the view is visible and the app is active.
  - The server controls when tracking runs: it turns on when the driver taps Start driving in the driver app or when the status becomes `picked_up`, and turns off at `delivered`, `cancelled` or `new`.
  - `driver` is `null` when tracking is off or the last fix is more than 15 minutes old. In that case the app shows "Location will show once Brandon is on the way."
- **Live work-day map** (`LiveMapView`) shows the truck during a work day the driver started in the driver app for this customer's company.
  - It polls `GET /company/live-driver` every 20 s, only while visible and active.
  - Sharing ends on the server at 7:00 PM Pacific (`share_until`, which can be extended) or when the driver switches customers or ends the day. Then `active` becomes `false`, and the app resets the map to Portland.
- Polling stops completely in the background (`LivePollingModifier` keys its task on `scenePhase == .active`) and restarts at once when the app returns to the foreground.

---

## 10. Camera, photos, signatures and PDFs

- **Camera and photo picking: none.** No `PhotosPicker`, `UIImagePickerController` or AVFoundation, and no camera or photo library usage strings. Photos are taken and uploaded by the driver app.
- **Viewing photos and signatures:** `AuthImage` loads `photo.url` and `delivery.signatureUrl`, which are paths on the portal host such as `/api/photos/{id}`, using the bearer token. Images are kept **only in memory** (`ImageLoader`, an `NSCache` limited to 150) and are never written to disk. `PhotoViewer` can share the in-memory image through the share sheet, and the user can save it to Photos from there. That needs no permission string, because it is the system share sheet's own "Save Image".
- **Signature capture: none.** This app only displays signatures. If a delivery requires a signature and has none, the admin's **Mark delivered** sends `force: true` with a typed reason.
- **PDFs:** only invoice PDFs, downloaded from the server (`invoicePDF`). They are saved to `tmp/Downloads/Invoice-{n}.pdf`, shown with PDFKit (`PDFKitView`), and shared with `ShareLink`. The app never generates PDFs.

---

## 11. Export and import

| Feature | Who | Format | How |
|---|---|---|---|
| Invoice PDF | admin | `application/pdf` | `GET /invoices/{id}/pdf`, then a temp file, then PDFKit viewer and `ShareLink` |
| Mileage export | admin | CSV (the server builds it, with a total row) | `GET /mileage/export.csv`, then a temp file, then the share sheet |
| Download everything | admin | JSON (full portal export) | `GET /admin/export`, then a temp file, then the share sheet |
| Tracking link | everyone | URL `https://portal.contractorology.co/#/t/<token>` | `POST /deliveries/{id}/share`, then the share sheet |
| Invite link | owner and admin | text: `TeamView.inviteMessage(link)` | the share sheet, or **Copy link** to the pasteboard |
| Password reset link | owner and admin | text with the link | the share sheet |

**Import: none.** There is no `fileImporter`, no document types and no URL handling. Invite codes are pasted as text; there is a **Paste** button that reads `UIPasteboard`.

---

## 12. Capabilities, entitlements, Info.plist and background modes

- **Entitlements file: none.** No capabilities are turned on: no Push, App Groups, iCloud, Associated Domains, Keychain Sharing or Background Modes. The build setting `REGISTER_APP_GROUPS = YES` is present, but no group is defined. The Keychain item uses the app's default access group, which is the team ID plus the bundle ID.
- **Info.plist.** Most keys are generated (`GENERATE_INFOPLIST_FILE = YES`). The physical file `Contractorology--Client-App-Info.plist` only adds `UILaunchScreen` (`UIColorName` = `LaunchBackground`, `UIImageName` = `LaunchLogo`, `UIImageRespectsSafeAreaInsets` = true).

  Generated keys:
  - `CFBundleDisplayName` = `Contractorology`
  - `ITSAppUsesNonExemptEncryption` = `NO`
  - `LSApplicationCategoryType` = `public.app-category.business`
  - `UIApplicationSceneManifest_Generation` = YES
  - `UIApplicationSupportsIndirectInputEvents` = YES
  - `UIStatusBarStyle` = default
  - Orientations: iPhone portrait only; iPad all four.
- **Permission strings:** only `NSFaceIDUsageDescription` = "Face ID keeps your deliveries and invoices private if someone else picks up your phone." There are no location, camera, photo library, contacts or notification strings.
- **Background modes: none.**
- **URL schemes:** the app declares none and handles none (no `onOpenURL`, no universal links). It **opens** `contractorologydriver://delivery/{id}`, plus `tel:`, `sms:`, `mailto:`, `https://maps.apple.com/` and web links. `LSApplicationQueriesSchemes` isn't needed because `canOpenURL` is never called.
- **Privacy manifest** (`PrivacyInfo.xcprivacy`): tracking is false. Collected data types (all linked to the user, used for app functionality): Name, Email Address, Phone Number, Physical Address. Required-reason API: UserDefaults with reason `CA92.1`.
- **Assets** (`Assets.xcassets`): `AppIcon` with light, dark and tinted PNGs, `AccentColor`, `LaunchBackground` (color) and `LaunchLogo` (image). The navy, lime and steel colors in code live in `Brand` (`Theme.swift`), not in the asset catalog.

---

## 13. Third-party packages and frameworks

**No third-party packages.** There is no Swift Package Manager, CocoaPods or Carthage. Apple frameworks used: SwiftUI, UIKit, Foundation, Observation, Security (Keychain), LocalAuthentication, MapKit, PDFKit and SafariServices.

---

## 14. Settings and secrets

**The app ships no secrets or API keys.** MapKit needs no key. Turnstile and email sending (Resend) are server-side. The only credential is the user's bearer token, kept in the Keychain.

Everything else is **hard-coded**. There is no `.xcconfig`, no build-configuration switch and no remote config. Change these when merging:

| What | Where | Value |
|---|---|---|
| Portal host and API base | `APIClient.host`, `APIClient.baseURL` | `https://portal.contractorology.co`, `…/api` (the same for Debug and Release) |
| Keychain service and account | `KeychainStore.service`, `.account` | `com.brandonkoch.Contractorology`, `authToken` |
| Brandon's phone | `Contact.brandonPhoneDisplay`, `callURL`, `textURL` | (503) 503-0019 |
| Account deletion email | `Contact.deleteEmail`, `deleteMailURL` | `brandon@contractorology.co` |
| Privacy policy | `Contact.privacyURL` | `https://contractorology.co/privacy` |
| Request access form | `Contact.requestAccessURL` | `https://portal.contractorology.co/#/request` |
| Driver app deep link | `DeliveryDetailView.actionsSection` | `contractorologydriver://delivery/{id}` |
| Map and search region | `AddressCompleter.portlandRegion`, `LiveMapView.portland` | 45.5152, −122.6784; 80 km search box; 3 km map span |
| Timing | various | relock 5 min; list and detail refresh 30 s; tracking 15 s; live map 20 s; search debounce 350 ms; request timeout 30 s |
| User-defaults keys | — | `requireFaceID`, `lastPickup`, `DemoMode`, `DemoScreen` |
| UI copy | many files | Many strings name "Brandon" directly ("Call Brandon", "Brandon isn't on the road for you right now", the truck annotation, and so on) |

**Debug-only screenshot mode** (`DemoMode.swift`, wrapped in `#if DEBUG`): launch with `-DemoMode YES -DemoScreen <screen>`. Screens are `login`, `deliveries`, `tracking`, `newDelivery`, `newDeliveryEstimate`, `team`, `liveMap` and `admin`. `APIClient.data` then answers from built-in sample data and never contacts the server, and `ClientStore` doesn't read or write its cache file. None of this is compiled into Release.

---

## 15. Unfinished, fragile or known issues

### Not built (left to other apps)

- Push notifications (section 8).
- Photo upload, signature capture, GPS sending, the work day, and mileage entry. These are driver app features.
- Creating invoices and editing invoice lines. This is the invoice app's job.
- Password reset in the app. The emailed link opens the web portal; `/auth/reset` isn't used.
- Deep links and universal links. Invite links can't open the app; users paste the code.
- Offline support beyond the admin client picker. No deliveries are cached.
- Pagination. Delivery lists use the server default `limit` of 100, a customer's delivery list on the admin side uses 50, and invoices use the default of 200. Anything older is invisible in the app.

### Fragile, or worth knowing before you merge

1. **Uncommitted scheme change.** The working tree changes the shared scheme's Run action from Debug to **Release** (`Contractorology- Client App.xcscheme`). While that stays, Run from Xcode can't use `DemoMode`, and `#if DEBUG` code is skipped. Decide whether to keep or revert it.
2. **Main-actor assumptions** (see section 1). `ImageLoader`'s `inFlight` dictionary and the `APIClient` state are only safe because everything runs on the main actor.
3. **Singletons.** `APIClient.shared`, `AppLock.shared` and `ImageLoader.shared` are used directly. `AppLock.isActive` reads `APIClient.shared.token`. If the host app has its own networking or session layer, these need to be connected to it.
4. **Global 401 means sign out.** *Any* `401` on an authorized request wipes the token and local data. If the merged app shares a token between features, one stray `401` from another feature will log the user out of everything.
5. **Keychain item won't carry over.** If the merged app has a different bundle ID or team, the default access group changes. Existing users will have to log in again unless you set up a shared access group.
6. **`requireFaceID` is not per account.** It stays in UserDefaults after logout and applies to the next account on that device.
7. **Price estimate is copied logic.** `Rates.estimate` duplicates the server's formula. It is only a preview, since the server recalculates `price_estimate`, but it will drift if the server's formula changes. Rates are also cached until logout, so a rate change made during a long session isn't seen.
8. **Route miles depend on MapKit's routing.** Miles are sent as `miles_source: "route"` only when **both** addresses were picked from suggestions. A typed address sends no miles, so the customer sees no estimate. Editing a picked address by hand clears its coordinates (`AddressField.onChange`). `AddressValue` uses `MKPlacemark` and `MKMapItem.placemark`, which may produce deprecation warnings on newer SDKs.
9. **Customer filter on Invoices does client-side matching.** `InvoicesView.load()` makes two requests: invoices linked by `company_id`, and *all* invoices in that status, keeping unlinked ones whose `bill_to_name` exactly matches the client name (ignoring case). The second request is capped by the server's default `limit` of 200, so older unlinked invoices can be missed. Invoice search only filters the loaded list.
10. **The admin "New" badge only updates when the Deliveries tab loads or refreshes.** It doesn't update in the background or from other tabs.
11. **Past due uses device dates.** `Invoice.isPastDue` compares the plain `due_date` string with `Fmt.today` in the device's time zone, while the server works in Pacific time. A device in another time zone can disagree near midnight.
12. **Mark paid date.** The `paid_at` date sent by `MarkPaidView` is the picked day with the *current* time of day, as ISO 8601 UTC. It is fine for display, but it is not midnight.
13. **Admin status changes send no extra data.** They never send `lat`, `lng`, `at` or `received_by`. That is intentional (the driver app owns those), but a delivery marked delivered from this app has no receiver or signature.
14. **Account deletion fallback.** It relies on the server returning `404` or `405` when `DELETE /me` isn't supported. Any other error just shows the error text.
15. **Invite code parsing is loose.** `extractInviteCode` accepts 4 to 20 letters and digits; real codes have 8 characters. A pasted link that doesn't contain `code=` is rejected because it contains `/`.
16. **Temporary files.** Downloads go in `tmp/`, which iOS can delete at any time. If a shared PDF or CSV is gone, the user has to tap again. That is harmless, but don't rely on those files.
17. **No tests.** There are no unit or UI test targets in the project.
18. **`API.md` is the contract.** Models are intentionally lenient (optional fields, string statuses, `FlexBool`). Keep that leniency when merging, because the same portal serves several apps and adds fields over time.
