#if DEBUG
import Foundation

/// Debug-only screenshot mode. Launch with `-DemoMode YES -DemoScreen <screen>` to fill the app with
/// made-up sample data (no server calls, no real accounts). Screens: login, deliveries, tracking,
/// newDelivery, team, liveMap, and `admin` (the admin side with sample clients and invite requests, for
/// trying out the client picker without touching real data). None of this is compiled into
/// Release / App Store builds.
enum DemoMode {
    static var isOn: Bool { UserDefaults.standard.bool(forKey: "DemoMode") }
    static var screen: String { UserDefaults.standard.string(forKey: "DemoScreen") ?? "deliveries" }
    #if ADMIN
    static var isAdmin: Bool { screen == "admin" }

    static var user: User { isAdmin ? adminUser : customerUser }
    #else
    /// The customer build has no admin side, so the `admin` screen is not available there.
    static var user: User { customerUser }
    #endif

    private static let customerUser = User(id: "u1", name: "Dana Ruiz", email: "dana@cascadesupply.example",
                                           phone: "(503) 555-0142", role: "customer_admin",
                                           companyId: "c1", companyName: "Cascade Supply Co.")
    #if ADMIN
    private static let adminUser = User(id: "a1", name: "Demo Admin", email: "admin@example.com", phone: nil,
                                        role: "admin", companyId: nil, companyName: nil)
    #endif

    // MARK: Fake server

    /// Returns the response body and status code, or nil for "not available in screenshot mode".
    static func response(method: String, path: String, query: [String: String?], body: JSONBody?) -> (Data, Int)? {
        #if ADMIN
        if isAdmin, let admin = adminResponse(method: method, path: path, query: query, body: body ?? [:]) {
            guard let data = try? JSONSerialization.data(withJSONObject: admin.object) else { return nil }
            return (data, admin.status)
        }
        #endif
        guard let data = response(method: method, path: path, query: query) else { return nil }
        return (data, 200)
    }

    private static func response(method: String, path: String, query: [String: String?]) -> Data? {
        let object: Any
        switch (method, path) {
        case ("GET", "/deliveries"):
            let status = (query["status"] ?? nil) ?? "all"
            let list = deliveries.filter { d in
                let s = d["status"] as? String ?? ""
                switch status {
                case "active": return ["new", "accepted", "picked_up"].contains(s)
                case "all": return true
                default: return s == status
                }
            }
            object = ["deliveries": list]
        case ("GET", "/deliveries/d1"):
            object = ["delivery": deliveries[0], "photos": [], "events": events]
        case ("GET", "/deliveries/d1/tracking"):
            object = tracking
        case ("GET", "/company/live-driver"):
            object = liveDriver
        case ("GET", "/company"):
            object = ["company": company, "users": users]
        case ("GET", "/company/invites"):
            object = ["invites": invites]
        case ("GET", "/rates"):
            object = ["rates": rates]
        default:
            return nil
        }
        return try? JSONSerialization.data(withJSONObject: object)
    }

    // MARK: Sample data

    private static let company: [String: Any] = [
        "id": "c1", "name": "Cascade Supply Co.", "phone": "(503) 555-0100",
        "address": "2400 NW Front Ave, Portland, OR 97209", "billing": "per_delivery",
        "terms_days": 10, "created_at": "2026-10-01T16:00:00.000Z",
    ]

    private static func delivery(
        id: String, number: Int, status: String, label: String, dropoffName: String, dropoffAddress: String,
        date: String, window: String, po: String?, items: String, loadType: String, loadLabel: String,
        miles: Double, estimate: Double, tracking: Bool = false, stage: String? = nil,
        dropoffLat: Double = 45.4987, dropoffLng: Double = -122.4302
    ) -> [String: Any] {
        [
            "id": id, "number": number, "ref": "CTR48\(number)", "title": "Delivery CTR48\(number)",
            "status": status, "status_label": label, "stage": stage ?? status,
            "client_call": ["name": "Dana", "phone": "(503) 555-0142"],
            "late_cancel_fee": status == "new" ? NSNull() : estimate,
            "wait": ["pickup": ["arrived_at": NSNull(), "ended_at": NSNull()],
                     "dropoff": ["arrived_at": NSNull(), "ended_at": NSNull()]],
            "company_id": "c1", "company_name": "Cascade Supply Co.",
            "created_by": "u1", "created_by_name": "Dana Ruiz",
            "po_number": po ?? NSNull(),
            "pickup_name": "Cascade Supply Co.", "pickup_address": "2400 NW Front Ave, Portland, OR 97209",
            "pickup_contact": "Will at the counter", "pickup_phone": "(503) 555-0100",
            "dropoff_name": dropoffName, "dropoff_address": dropoffAddress,
            "dropoff_contact": "Joe (foreman)", "dropoff_phone": "(503) 555-0187",
            "requested_date": date, "requested_window": window,
            "items": items, "notes": "Gate code 4512. Drop by the blue container.",
            "signature_required": true, "has_signature": false, "signature_url": NSNull(),
            "photo_count": 0, "load_type": loadType, "load_type_label": loadLabel,
            "miles": miles, "miles_source": "route",
            "pickup_lat": 45.5401, "pickup_lng": -122.6964, "dropoff_lat": dropoffLat, "dropoff_lng": dropoffLng,
            "rush": false, "after_hours": false, "extra_stops": 0,
            "show_price": true, "price_estimate": estimate, "final_price": NSNull(),
            "company_billing": "per_delivery", "invoice": NSNull(), "share_url": NSNull(), "source": "app",
            "tracking": tracking,
            "created_at": "2026-12-12T15:20:00.000Z", "updated_at": "2026-12-12T17:05:00.000Z",
        ]
    }

    private static let deliveries: [[String: Any]] = [
        delivery(id: "d1", number: 1042, status: "picked_up", label: "On the way to drop off",
                 dropoffName: "Riverside Apartments job", dropoffAddress: "1800 SE Main St, Gresham, OR 97030",
                 date: "2026-12-12", window: "Before 10am", po: "PO 7731",
                 items: "20 sticks 2 in PVC, 4 boxes fittings", loadType: "pipe_rack", loadLabel: "Pipe rack",
                 miles: 17.6, estimate: 190, tracking: true, stage: "to_dropoff"),
        delivery(id: "d2", number: 1043, status: "accepted", label: "Accepted",
                 dropoffName: "Lake Oswego remodel", dropoffAddress: "455 2nd St, Lake Oswego, OR 97034",
                 date: "2026-12-12", window: "Afternoon", po: "PO 7735",
                 items: "Water heater, 50 gal", loadType: "bed", loadLabel: "Pickup bed",
                 miles: 9.8, estimate: 110),
        delivery(id: "d3", number: 1044, status: "new", label: "New",
                 dropoffName: "Hillsboro tenant improvement", dropoffAddress: "3200 NE Cornell Rd, Hillsboro, OR 97124",
                 date: "2026-12-14", window: "Morning", po: "PO 7740",
                 items: "Pallet of copper fittings", loadType: "trailer", loadLabel: "Trailer",
                 miles: 16.2, estimate: 260),
        delivery(id: "d4", number: 1045, status: "new", label: "New",
                 dropoffName: "Vancouver service call", dropoffAddress: "1100 Main St, Vancouver, WA 98660",
                 date: "2026-12-15", window: "Anytime", po: nil,
                 items: "Ladder rack and 10 ft conduit", loadType: "pipe_rack", loadLabel: "Pipe rack",
                 miles: 8.4, estimate: 140),
        delivery(id: "d5", number: 1039, status: "delivered", label: "Delivered",
                 dropoffName: "Beaverton school project", dropoffAddress: "12500 SW Allen Blvd, Beaverton, OR 97005",
                 date: "2026-12-10", window: "Before 10am", po: "PO 7702",
                 items: "Backflow preventers (3)", loadType: "bed", loadLabel: "Pickup bed",
                 miles: 9.1, estimate: 110),
    ]

    private static let events: [[String: Any]] = [
        ["id": 1, "type": "created", "message": "Delivery CTR481042 created by Dana Ruiz", "user_name": "Dana Ruiz",
         "created_at": "2026-12-12T15:20:00.000Z"],
        ["id": 2, "type": "accepted", "message": "Accepted", "user_name": "Brandon",
         "created_at": "2026-12-12T15:31:00.000Z"],
        ["id": 3, "type": "picked_up", "message": "Picked up", "user_name": "Brandon",
         "created_at": "2026-12-12T16:48:00.000Z"],
    ]

    private static let tracking: [String: Any] = [
        "status": "picked_up", "active": true, "phase": "to_dropoff",
        "pickup": ["lat": 45.5401, "lng": -122.6964, "address": "2400 NW Front Ave, Portland, OR 97209", "name": "Cascade Supply Co."],
        "dropoff": ["lat": 45.4987, "lng": -122.4302, "address": "1800 SE Main St, Gresham, OR 97030", "name": "Riverside Apartments job"],
        "driver": ["lat": 45.5122, "lng": -122.5470, "heading": 95, "speed": 18.2,
                   "recorded_at": "2026-12-12T17:04:40.000Z", "age_seconds": 12],
    ]

    private static let liveDriver: [String: Any] = [
        "active": true, "driver_name": "Brandon", "status": "on_the_road",
        "lat": 45.5122, "lng": -122.5470, "heading": 95,
        "recorded_at": "2026-12-12T17:04:40.000Z", "age_seconds": 12,
    ]

    private static let users: [[String: Any]] = [
        ["id": "u1", "name": "Dana Ruiz", "email": "dana@cascadesupply.example", "phone": "(503) 555-0142",
         "role": "customer_admin", "active": 1, "created_at": "2026-10-01T16:00:00.000Z",
         "last_login_at": "2026-12-12T15:10:00.000Z"],
        ["id": "u2", "name": "Marcus Lee", "email": "marcus@cascadesupply.example", "phone": NSNull(),
         "role": "customer", "active": 1, "created_at": "2026-10-03T16:00:00.000Z",
         "last_login_at": "2026-12-11T22:40:00.000Z"],
        ["id": "u3", "name": "Priya Shah", "email": "priya@cascadesupply.example", "phone": NSNull(),
         "role": "customer", "active": 1, "created_at": "2026-11-02T16:00:00.000Z",
         "last_login_at": "2026-12-09T18:05:00.000Z"],
    ]

    private static let invites: [[String: Any]] = [
        ["code": "K7RM2QXA", "role": "customer", "note": "Kate in accounts payable",
         "created_at": "2026-12-10T18:00:00.000Z", "expires_at": "2026-12-24T18:00:00.000Z",
         "link": "https://portal.contractorology.co/#/signup?code=K7RM2QXA"],
    ]

    #if ADMIN
    // MARK: Admin sample data (screen "admin")

    private static let now = "2026-12-13T16:00:00.000Z"

    private static func client(
        _ id: String, _ name: String, attn: String?, phone: String?, email: String?, address: String,
        billing: String = "per_delivery", users: Int = 0, active: Int = 0, total: Int = 0,
        lastDelivery: String? = nil, lastInvoice: String? = nil, archived: Bool = false
    ) -> [String: Any] {
        [
            "id": id, "name": name, "billing_attn": attn ?? NSNull(), "phone": phone ?? NSNull(),
            "billing_email": email ?? NSNull(), "address": address, "billing": billing, "terms_days": 10,
            "archived": archived, "created_at": "2026-10-01T16:00:00.000Z", "updated_at": "2026-12-01T16:00:00.000Z",
            "user_count": users, "delivery_count": total, "active_count": active,
            "last_delivery_at": lastDelivery ?? NSNull(), "last_invoice_date": lastInvoice ?? NSNull(),
        ]
    }

    private static var clients: [[String: Any]] = [
        client("c1", "Cascade Supply Co.", attn: "Dana Ruiz", phone: "(503) 555-0100",
               email: "ap@cascadesupply.example", address: "2400 NW Front Ave, Portland, OR 97209",
               users: 3, active: 4, total: 5, lastDelivery: "2026-12-12T15:20:00.000Z"),
        client("c2", "Winsupply Portland OR Co.", attn: "Mark Wager", phone: "(503) 555-0120",
               email: "mark@winsupply.example", address: "1600 SE 8th Ave, Portland, OR 97214",
               billing: "day_rate", users: 1, lastDelivery: "2026-12-11T14:10:00.000Z"),
        client("c3", "United Rentals Portland", attn: "Jessica", phone: "(503) 555-0133",
               email: "jessica@ur.example", address: "10011 SE Division St, Portland, OR 97266",
               lastInvoice: "2026-12-05"),
        client("c4", "Alder Street Plumbing", attn: nil, phone: "(503) 555-0177", email: nil,
               address: "820 SW Alder St, Portland, OR 97205"),
        client("c5", "Old Town Electric", attn: "Rosa", phone: "(503) 555-0190", email: nil,
               address: "35 NW 3rd Ave, Portland, OR 97209", archived: true),
    ]

    private static var inviteRequests: [[String: Any]] = [
        ["id": "r1", "name": "Sam Patel", "company": "Riverbend Mechanical", "email": "sam@riverbend.example",
         "phone": "(503) 555-0150", "message": "We'd like to book deliveries from our Gresham yard.",
         "source": "website", "status": "new", "has_login": false, "created_at": "2026-12-13T15:12:00.000Z"],
        ["id": "r2", "name": "Mark Wager", "company": "Winsupply Portland", "email": "mark@winsupply.example",
         "phone": NSNull(), "message": NSNull(), "source": "portal", "status": "new", "has_login": true,
         "created_at": "2026-12-12T22:40:00.000Z"],
    ]

    private static let invoices: [[String: Any]] = [
        ["id": "i1", "number": 1012, "kind": "delivery", "status": "sent", "company_id": "c3",
         "bill_to_name": "United Rentals Portland", "invoice_date": "2026-12-05", "due_date": "2026-12-15",
         "total": 260, "lines": []],
        ["id": "i2", "number": 1003, "kind": "manual", "status": "sent", "company_id": NSNull(),
         "bill_to_name": "Alder Street Plumbing", "invoice_date": "2026-11-20", "due_date": "2026-11-30",
         "total": 140, "lines": []],
        ["id": "i3", "number": 1011, "kind": "delivery", "status": "draft", "company_id": "c1",
         "bill_to_name": "Cascade Supply Co.", "invoice_date": "2026-12-10", "due_date": "2026-12-20",
         "total": 110, "lines": []],
    ]

    /// Name match like the server's duplicate check, loosely: ignores case, punctuation, Inc/LLC/Co.
    private static func sameName(_ a: String, _ b: String) -> Bool {
        func key(_ s: String) -> String {
            s.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty && !["inc", "llc", "co", "company"].contains($0) }
                .joined()
        }
        let ka = key(a), kb = key(b)
        return !ka.isEmpty && !kb.isEmpty && (ka.hasPrefix(kb) || kb.hasPrefix(ka))
    }

    private static func duplicates(name: String) -> [[String: Any]] {
        clients.filter { ($0["archived"] as? Bool) != true && sameName($0["name"] as? String ?? "", name) }
    }

    private static func addClient(_ fields: JSONBody) -> [String: Any] {
        var new = client("c\(clients.count + 1)", fields["name"] as? String ?? "New client",
                         attn: fields["billing_attn"] as? String, phone: fields["phone"] as? String,
                         email: fields["billing_email"] as? String, address: fields["address"] as? String ?? "")
        if let billing = fields["billing"] as? String { new["billing"] = billing }
        if let terms = fields["terms_days"] as? Int { new["terms_days"] = terms }
        new["updated_at"] = now
        clients.append(new)
        return new
    }

    // MARK: Invoice server (-DemoInvoices YES)

    /// `-DemoScreen admin -DemoInvoices YES` adds weekly invoices, saving and editing them through the
    /// outbox, the mileage log (and Add miles from invoices), saved backups, and two step login, so these
    /// screens can be tried without the portal. Its login token turns the app lock on, so also pass
    /// `-requireFaceID "<false/>"` on a simulator.
    /// `-DemoInvoiceCount 120` sets how many weekly invoices there are (60 if not set) and
    /// `-DemoLatencyMs 4000` how long each answer takes.
    static var hasInvoiceServer: Bool {
        isOn && isAdmin && UserDefaults.standard.bool(forKey: "DemoInvoices")
    }

    private static var demoInvoices: [[String: Any]] = makeDemoInvoices()
    private static var nextInvoiceNumber = 1009
    private static var demoTwoStepOn = false
    private static var demoBackupCodesLeft = 0
    private static var demoMileageImported = false

    /// Weekly invoices one week apart, newest (#1008, sent, Dec 14 to 18) first.
    private static func makeDemoInvoices() -> [[String: Any]] {
        let setCount = UserDefaults.standard.integer(forKey: "DemoInvoiceCount")
        let count = setCount > 0 ? setCount : 60
        guard let firstMonday = PortalDay.date("2026-12-14") else { return [] }
        return (0..<count).map { index in
            let monday = PortalDay.addingDays(-7 * index, to: firstMonday)
            var draft = InvoiceDraft(
                serverID: nil, clientRef: "demo-ref-\(index)", number: nil, kind: "weekly",
                status: index == 0 ? .sent : .paid,
                invoiceDate: PortalDay.addingDays(5, to: monday), dueDate: PortalDay.addingDays(15, to: monday))
            draft.days = (0..<5).map { offset in
                WeeklyDay(date: PortalDay.addingDays(offset, to: monday), miles: 290 + offset * 9,
                          reference: offset == 2 ? "PO 4471" : "")
            }
            var invoice = draft.createBody(.standard, clientEmail: nil)
            invoice["id"] = "demo-inv-\(index)"
            invoice["number"] = 1008 - index
            invoice["pay_online"] = true
            invoice["pay_url"] = "https://portal.contractorology.co/pay/demo-\(index)"
            if index > 0 {
                invoice["paid_at"] = APIClient.isoString(from: PortalDay.addingDays(12, to: monday))
                invoice["paid_amount"] = draft.total(.standard)
            } else {
                invoice["sent_at"] = now
            }
            return withTotals(invoice)
        }
    }

    private static func withTotals(_ invoice: [String: Any]) -> [String: Any] {
        var result = invoice
        let amounts = (invoice["lines"] as? [[String: Any]] ?? []).map { ($0["amount"] as? Double) ?? 0 }
        result["subtotal"] = amounts.filter { $0 > 0 }.reduce(0, +)
        result["credits"] = amounts.filter { $0 < 0 }.reduce(0, +)
        result["total"] = InvoiceDraft.cents(amounts.reduce(0, +))
        result["updated_at"] = APIClient.isoString(from: .now)
        return result
    }

    /// Confirmed trips for the Winsupply weekdays up to today, and an unconfirmed one tomorrow.
    private static func demoMileage(from: String, to: String) -> [String: Any] {
        var trips: [[String: Any]] = []
        guard var day = PortalDay.date(from), let end = PortalDay.date(to) else { return ["trips": trips] }
        let today = Calendar.current.startOfDay(for: .now)
        while day <= end {
            if !Calendar.current.isDateInWeekend(day) && day <= PortalDay.addingDays(1, to: today) {
                let key = PortalDay.string(day)
                trips.append([
                    "id": "demo-trip-\(key)", "date": key, "miles": 300 + Calendar.current.component(.day, from: day),
                    "purpose": "Deliveries", "company_id": NSNull(), "company_name": InvoiceDefaults.clientName,
                    "source": "app_gps", "confirmed_at": day <= today ? now : NSNull(),
                ])
            }
            day = PortalDay.addingDays(1, to: day)
        }
        return ["from": from, "to": to, "trips": trips]
    }

    private static func invoiceResponse(method: String, parts: [String], query: [String: String?],
                                        body: JSONBody) -> (object: Any, status: Int)? {
        // Like the portal: an invoice saved with an empty list of lines is refused.
        if (method == "POST" || method == "PATCH"), parts.first == "invoices",
           let lines = body["lines"] as? [Any], lines.isEmpty {
            return (["error": "An invoice needs at least one line"], 422)
        }
        switch (method, parts.first ?? "", parts.count) {
        case ("GET", "invoices", 1):
            return (["invoices": demoInvoices, "server_time": APIClient.isoString(from: .now)], 200)
        case ("GET", "invoices", 2):
            guard let invoice = demoInvoices.first(where: { $0["id"] as? String == parts[1] }) else { return nil }
            return (["invoice": invoice], 200)
        case ("POST", "invoices", 1):
            // Same client_ref twice (a retry) answers with the invoice already made, like the portal.
            if let ref = body["client_ref"] as? String,
               let existing = demoInvoices.first(where: { $0["client_ref"] as? String == ref }) {
                return (["invoice": existing], 200)
            }
            var invoice = body
            // A fresh id every time: the app keeps invoices from earlier runs, and this list starts over.
            invoice["id"] = "demo-inv-new-\(UUID().uuidString.lowercased())"
            invoice["number"] = nextInvoiceNumber
            invoice["created_at"] = APIClient.isoString(from: .now)
            invoice["pay_online"] = invoice["pay_online"] ?? true
            if invoice["pay_online"] as? Bool == true {
                invoice["pay_url"] = "https://portal.contractorology.co/pay/demo-\(nextInvoiceNumber)"
            }
            nextInvoiceNumber += 1
            let saved = withTotals(invoice)
            demoInvoices.insert(saved, at: 0)
            return (["invoice": saved], 201)
        case ("PATCH", "invoices", 2):
            guard let index = demoInvoices.firstIndex(where: { $0["id"] as? String == parts[1] }) else { return nil }
            for (key, value) in body { demoInvoices[index][key] = value }
            if let payOnline = body["pay_online"] as? Bool {
                demoInvoices[index]["pay_url"] = payOnline
                    ? "https://portal.contractorology.co/pay/\(parts[1])" as Any : NSNull()
            }
            demoInvoices[index] = withTotals(demoInvoices[index])
            return (["invoice": demoInvoices[index]], 200)
        // Two step login. Any password works except "wrong"; any code works except 000000.
        case ("GET", "me", 2) where parts[1] == "two-step":
            return (["enabled": demoTwoStepOn, "backup_codes_left": demoTwoStepOn ? demoBackupCodesLeft : 0], 200)
        case ("POST", "me", 3) where parts[1] == "two-step":
            if parts[2] != "confirm", body["current_password"] as? String == "wrong" {
                return (["error": "Current password is incorrect"], 400)
            }
            if parts[2] != "start", (body["code"] as? String ?? "").filter({ !$0.isWhitespace }) == "000000" {
                return (["error": "That code isn't right. Enter the newest 6 digit code from your authenticator app, or one of your backup codes."], 400)
            }
            let codes = (1...8).map { _ in String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10)).lowercased() }
            switch parts[2] {
            case "start":
                let key = "JBSWY3DPEHPK3PXPJBSWY3DPEHPK3PXP"
                return (["key": key, "key_spaced": "JBSW Y3DP EHPK 3PXP JBSW Y3DP EHPK 3PXP",
                         "otpauth_url": "otpauth://totp/Contractorology%20Portal:admin%40example.com?secret=\(key)&issuer=Contractorology%20Portal&algorithm=SHA1&digits=6&period=30"], 200)
            case "confirm":
                demoTwoStepOn = true
                demoBackupCodesLeft = 2
                return (["enabled": true, "backup_codes": codes], 200)
            case "backup-codes":
                demoBackupCodesLeft = 8
                return (["backup_codes": codes], 200)
            case "disable":
                demoTwoStepOn = false
                return (["enabled": false], 200)
            default:
                return nil
            }
        // Backups and the mileage import.
        case ("GET", "admin", 2) where parts[1] == "backups":
            return (["keep_days": 90, "backups": ["2026-12-22", "2026-12-21", "2026-12-20"].map {
                ["date": $0, "bytes": 1_843_200, "saved_at": "\($0)T10:00:00.000Z", "counts": ["invoices": 121, "deliveries": 340]]
            }], 200)
        case ("GET", "admin", 3) where parts[1] == "backups":
            return (["date": parts[2], "tables": ["invoices": demoInvoices.count]], 200)
        case ("POST", "mileage", 2) where parts[1] == "import-from-invoices":
            defer { demoMileageImported = true }
            return demoMileageImported
                ? (["added": 0, "miles": 0, "skipped_existing": 5], 200)
                : (["added": 3, "miles": 351, "skipped_existing": 2], 200)
        case ("GET", "mileage", 1):
            let from = (query["from"] ?? nil) ?? "2026-12-01"
            let to = (query["to"] ?? nil) ?? PortalDay.string(.now)
            return (demoMileage(from: from, to: to), 200)
        default:
            return nil
        }
    }

    private static var demoExpirations: [[String: Any]] = [
        ["id": "exp1", "name": "Commercial insurance", "expires_on": "2027-01-23", "remind_days": 30, "notes": "Policy 4471",
         "days_left": 30, "state": "soon", "when_text": "Expires in 30 days"],
        ["id": "exp2", "name": "Truck registration", "expires_on": "2026-12-20", "remind_days": 14, "notes": NSNull(),
         "days_left": -4, "state": "expired", "when_text": "Expired 4 days ago"],
        ["id": "exp3", "name": "Business license", "expires_on": "2027-06-30", "remind_days": 60, "notes": NSNull(),
         "days_left": 188, "state": "ok", "when_text": "Expires in 188 days"],
    ]

    private static func adminResponse(method: String, path: String, query: [String: String?],
                                      body: JSONBody) -> (object: Any, status: Int)? {
        let parts = path.split(separator: "/").map(String.init)
        if hasInvoiceServer, let answer = invoiceResponse(method: method, parts: parts, query: query, body: body) {
            return answer
        }
        switch (method, parts.first ?? "", parts.count) {
        case ("GET", "admin", 2) where parts[1] == "companies":
            let all = query["include_archived"] != nil || query["updated_since"] != nil
            return (["companies": clients.filter { all || ($0["archived"] as? Bool) != true },
                     "server_time": now], 200)
        case ("GET", "admin", 3) where parts[1] == "companies":
            guard let c = clients.first(where: { $0["id"] as? String == parts[2] }) else { return nil }
            return (["company": c], 200)
        case ("GET", "admin", 4) where parts[1] == "companies" && parts[3] == "users":
            return (["users": parts[2] == "c1" ? users : []], 200)
        case ("POST", "admin", 2) where parts[1] == "companies":
            let name = body["name"] as? String ?? ""
            let matches = duplicates(name: name)
            if body["allow_duplicate"] as? Bool != true, !matches.isEmpty {
                return (["error": "Looks like \(matches[0]["name"] ?? name) is already in your clients",
                         "duplicate": true, "matches": matches], 409)
            }
            return (["company": addClient(body)], 201)
        case ("PATCH", "admin", 3) where parts[1] == "companies":
            guard let i = clients.firstIndex(where: { $0["id"] as? String == parts[2] }) else { return nil }
            for (key, value) in body { clients[i][key] = value }
            clients[i]["updated_at"] = now
            return (["company": clients[i]], 200)
        case ("POST", "admin", 2) where parts[1] == "invites":
            return (["code": "DEMO1234", "link": "https://portal.contractorology.co/#/signup?code=DEMO1234"], 201)
        case ("GET", "admin", 2) where parts[1] == "invites":
            return (["invites": invites], 200)
        case ("GET", "admin", 2) where parts[1] == "invite-requests":
            return (["requests": inviteRequests], 200)
        case ("POST", "admin", 4) where parts[1] == "invite-requests":
            guard let i = inviteRequests.firstIndex(where: { $0["id"] as? String == parts[2] }) else { return nil }
            let request = inviteRequests[i]
            if parts[3] == "dismiss" {
                inviteRequests.remove(at: i)
                return (["ok": true], 200)
            }
            var company: [String: Any]
            if let id = body["company_id"] as? String,
               let existing = clients.first(where: { $0["id"] as? String == id }) {
                company = existing
            } else {
                let name = request["company"] as? String ?? ""
                let matches = duplicates(name: name)
                if body["allow_duplicate"] as? Bool != true, !matches.isEmpty {
                    return (["error": "Looks like \(matches[0]["name"] ?? name) is already in your clients",
                             "duplicate": true, "matches": matches], 409)
                }
                company = addClient(["name": name, "billing_attn": request["name"] as? String ?? "",
                                     "billing_email": request["email"] as? String ?? "",
                                     "phone": request["phone"] as? String ?? ""])
            }
            inviteRequests.remove(at: i)
            // r1 shows the "emailed" result; the others show the link to copy or share.
            let emailed: [String: Any] = parts[2] == "r1" ? ["sent": true] : ["skipped": true]
            return (["ok": true, "code": "DEMO5678", "link": "https://portal.contractorology.co/#/signup?code=DEMO5678",
                     "company": company, "role": "customer_admin", "emailed": emailed], 200)
        case ("GET", "invoices", 1):
            let status = (query["status"] ?? nil) ?? "all"
            let companyId = query["company_id"] ?? nil
            let list = invoices.filter { inv in
                let s = inv["status"] as? String ?? ""
                let statusOK = status == "all" || s == status || (status == "open" && ["draft", "sent"].contains(s))
                return statusOK && (companyId == nil || inv["company_id"] as? String == companyId)
            }
            return (["invoices": list, "server_time": now], 200)
        case ("GET", "deliveries", 1):
            let status = (query["status"] ?? nil) ?? "all"
            let companyId = query["company_id"] ?? nil
            let list = deliveries.filter { d in
                let s = d["status"] as? String ?? ""
                let statusOK = switch status {
                case "active": ["new", "accepted", "picked_up"].contains(s)
                case "all": true
                default: s == status
                }
                return statusOK && (companyId == nil || d["company_id"] as? String == companyId)
            }
            // Search: digits match the PO however it's typed; other text matches title, PO or drop off.
            let q = ((query["q"] ?? nil) ?? "").lowercased()
            let digits = q.filter(\.isNumber)
            let found = q.isEmpty ? list : list.filter { d in
                let po = (d["po_number"] as? String ?? "").lowercased()
                let text = [d["title"], d["po_number"], d["dropoff_name"], d["items"]]
                    .compactMap { $0 as? String }.joined(separator: " ").lowercased()
                return (!digits.isEmpty && po.filter(\.isNumber).contains(digits)) || text.contains(q)
            }
            return (["deliveries": found], 200)
        // Today and expirations (sample answers shaped like API.md).
        case ("GET", "admin", 2) where parts[1] == "today":
            let jobs = deliveries.filter { ["new", "accepted", "picked_up"].contains($0["status"] as? String ?? "") }
            return ([
                "date": PortalDay.string(.now),
                "live_day": ["active": false],
                "attention": [
                    ["type": "invoice_overdue", "urgent": true, "title": "Invoice 1006 is 10 days past due",
                     "detail": "Winsupply, $450.00", "delivery_id": NSNull(), "invoice_id": "inv-demo-1006", "company_id": NSNull()],
                    ["type": "day_open", "urgent": true, "title": "Yesterday's work day is still open",
                     "detail": "End it to confirm the miles", "delivery_id": NSNull(), "invoice_id": NSNull(), "company_id": NSNull()],
                    ["type": "new_job", "urgent": false, "title": "New job from Cascade Supply Co.",
                     "detail": "Hillsboro tenant improvement", "delivery_id": "d3", "invoice_id": NSNull(), "company_id": "c1"],
                    ["type": "miles", "urgent": false, "title": "Confirm miles for Monday",
                     "detail": "Cascade Supply Co., 42 GPS miles", "delivery_id": NSNull(), "invoice_id": NSNull(),
                     "company_id": NSNull(), "trip_id": "demo-trip-1"],
                    ["type": "expiration", "urgent": false, "title": "Commercial insurance expires in 30 days",
                     "detail": "Jan 23, 2027", "delivery_id": NSNull(), "invoice_id": NSNull(), "company_id": NSNull(),
                     "expiration_id": "exp1"],
                    ["type": "invite_request", "urgent": false, "title": "2 people asked for access",
                     "detail": "Approve or dismiss them in Customers", "delivery_id": NSNull(), "invoice_id": NSNull(), "company_id": NSNull()],
                    ["type": "something_new", "urgent": false, "title": "A row type this app doesn't know yet",
                     "detail": "Shown as plain text", "delivery_id": NSNull(), "invoice_id": NSNull(), "company_id": NSNull()],
                ],
                "jobs": jobs,
                "later_jobs": 2,
                "delivered_today": deliveries.filter { $0["status"] as? String == "delivered" }.prefix(1).map { $0 },
                "numbers": ["miles_today": 55, "miles_week": 560, "unpaid_count": 3, "unpaid_total": 1350,
                            "overdue_count": 1, "overdue_total": 450, "paid_month": 5400],
                "expirations": demoExpirations.prefix(3).map { $0 },
            ], 200)
        case ("GET", "admin", 2) where parts[1] == "expirations":
            return (["expirations": demoExpirations,
                     "ideas": ["Commercial insurance", "Truck registration", "Business license", "DOT medical card"]], 200)
        case ("POST", "admin", 2) where parts[1] == "expirations":
            var new = body
            new["id"] = "exp-\(UUID().uuidString.lowercased())"
            new["remind_days"] = body["remind_days"] ?? 30
            new["state"] = "ok"
            new["when_text"] = "Expires on \(body["expires_on"] as? String ?? "")"
            demoExpirations.append(new)
            return (["expiration": new], 201)
        case ("PATCH", "admin", 3) where parts[1] == "expirations":
            guard let i = demoExpirations.firstIndex(where: { $0["id"] as? String == parts[2] }) else { return nil }
            for (key, value) in body { demoExpirations[i][key] = value }
            return (["expiration": demoExpirations[i]], 200)
        case ("DELETE", "admin", 3) where parts[1] == "expirations":
            demoExpirations.removeAll { $0["id"] as? String == parts[2] }
            return (["ok": true], 200)
        case ("POST", "deliveries", 1):
            var new = deliveries[2]
            for (key, value) in body { new[key] = value }
            new["id"] = "d9"
            new["number"] = 1050
            return (["delivery": new], 201)
        default:
            return nil
        }
    }

    #endif

    /// Same numbers as the server's rate sheet.
    private static let rates: [String: Any] = [
        "zones": [
            ["name": "Zone 1", "label": "Up to 15 miles", "max": 15, "bed": 110, "pipe_rack": 140, "trailer": 185],
            ["name": "Zone 2", "label": "15 to 30 miles", "max": 30, "bed": 160, "pipe_rack": 190, "trailer": 260],
            ["name": "Zone 3", "label": "30 to 50 miles", "max": 50, "bed": 225, "pipe_rack": 255, "trailer": 350],
        ],
        "long_distance": ["after_miles": 50, "per_mile": ["bed": 2.5, "pipe_rack": 2.5, "trailer": 3.5]],
        "addons": [
            "rush": ["label": "Rush (pickup within 1 hour)", "price": 40],
            "after_hours": ["label": "Before 6 AM, after 6 PM, weekend or holiday", "price": 50],
            "extra_stop": ["label": "Extra stop on the same trip", "price": 35],
        ],
        "waiting": ["free_minutes": 30, "block_minutes": 15, "price": 15],
        "arrival": ["radius_feet": 1000],
        "notes": [],
        "rate_sheet_url": "https://contractorology.co/Contractorology-Delivery-Rates.pdf",
    ]
}
#endif
