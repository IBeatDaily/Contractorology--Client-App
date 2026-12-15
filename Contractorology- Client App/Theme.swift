import SwiftUI
import UIKit
import SafariServices

// MARK: - Brand colors

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }

    /// A color that switches between light and dark appearance.
    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1
            )
        })
    }
}

enum Brand {
    static let navy = Color(hex: 0x0F1E36)
    static let navyDark = Color(hex: 0x182B4A)
    static let lime = Color(hex: 0xA6D22E)
    static let limeDark = Color(hex: 0x84AA1C)
    static let steel = Color(hex: 0x8B97A6)
    static let danger = Color(hex: 0xC0392B)
    /// Brandon's truck marker on the Live map.
    static let truckLime = Color(hex: 0x84CC16)

    /// Screen background: light gray in light mode, navy in dark mode.
    static let background = Color(light: 0xF3F5F8, dark: 0x0F1E36)
    /// Card and row background: white in light mode, darker navy in dark mode.
    static let card = Color(light: 0xFFFFFF, dark: 0x182B4A)
    /// Main text in brand color: navy in light mode, white in dark mode.
    static let ink = Color(light: 0x0F1E36, dark: 0xFFFFFF)
    /// Interactive tint: navy in light mode (readable on white), lime in dark mode.
    static let tint = Color(light: 0x0F1E36, dark: 0xA6D22E)
    /// Lime text that stays readable on white.
    static let limeText = Color(light: 0x5E7A12, dark: 0xA6D22E)
    /// Primary button: navy with white text in light mode, lime with navy text in dark mode.
    static let primaryFill = Color(light: 0x0F1E36, dark: 0xA6D22E)
    static let primaryText = Color(light: 0xFFFFFF, dark: 0x0F1E36)
    /// Delivered pill: navy, lifted a little in dark mode so it shows on navy.
    static let deliveredFill = Color(light: 0x0F1E36, dark: 0x3A5A8C)
    static let secondaryText = Color(light: 0x5F6B7A, dark: 0xB4BECB)
}

// MARK: - Contact

enum Contact {
    static let brandonPhoneDisplay = "(503) 503-0019"
    static let callURL = URL(string: "tel:5035030019")!
    static let textURL = URL(string: "sms:5035030019")!
    static let deleteEmail = "brandon@contractorology.co"
    static let deleteMailURL = URL(string: "mailto:brandon@contractorology.co?subject=Delete%20my%20Contractorology%20account")!
    static let privacyURL = URL(string: "https://contractorology.co/privacy")!
    /// The portal's Request access form (it has a browser-only human check).
    static let requestAccessURL = URL(string: "https://portal.contractorology.co/#/request")!

    static func phoneURL(_ phone: String?) -> URL? {
        guard let phone else { return nil }
        let digits = phone.filter { $0.isNumber || $0 == "+" }
        guard digits.count >= 7 else { return nil }
        return URL(string: "tel:\(digits)")
    }

    static func mapsURL(address: String?, name: String? = nil, lat: Double? = nil, lng: Double? = nil) -> URL? {
        var comps = URLComponents(string: "https://maps.apple.com/")
        var items: [URLQueryItem] = []
        if let lat, let lng {
            items.append(URLQueryItem(name: "ll", value: "\(lat),\(lng)"))
            items.append(URLQueryItem(name: "q", value: name ?? address ?? "Drop off"))
        } else if let address, !address.isEmpty {
            items.append(URLQueryItem(name: "address", value: address))
        } else {
            return nil
        }
        comps?.queryItems = items
        return comps?.url
    }
}

// MARK: - Formatting

enum Fmt {
    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoPlain = ISO8601DateFormatter()

    private static let ymdFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func parseISO(_ text: String?) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        return isoFractional.date(from: text) ?? isoPlain.date(from: text)
    }

    /// "Dec 11, 2:10 PM" from an ISO timestamp.
    static func dateTime(_ iso: String?) -> String? {
        guard let date = parseISO(iso) else { return nil }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    /// "Dec 11, 2026" from an ISO timestamp.
    static func date(_ iso: String?) -> String? {
        guard let date = parseISO(iso) else { return nil }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    /// A plain YYYY-MM-DD date as a Date at local midnight.
    static func parseYMD(_ text: String?) -> Date? {
        guard let text, text.count >= 10 else { return nil }
        return ymdFormatter.date(from: String(text.prefix(10)))
    }

    /// "Mon, Dec 14" from a plain YYYY-MM-DD date.
    static func day(_ ymd: String?) -> String? {
        guard let date = parseYMD(ymd) else { return ymd }
        return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }

    /// "Dec 14, 2026" from a plain YYYY-MM-DD date.
    static func longDay(_ ymd: String?) -> String? {
        guard let date = parseYMD(ymd) else { return ymd }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    static func ymd(_ date: Date) -> String { ymdFormatter.string(from: date) }

    static var today: String { ymd(Date()) }

    static func money(_ value: Double?) -> String {
        guard let value else { return "—" }
        return value.formatted(.currency(code: "USD"))
    }

    static func miles(_ value: Double?) -> String {
        guard let value else { return "—" }
        return "\(value.formatted(.number.precision(.fractionLength(0...1)))) mi"
    }

    static func month(_ key: String) -> String {
        guard let date = parseYMD(key + "-01") else { return key }
        return date.formatted(.dateTime.month(.wide).year())
    }

    static func bytes(_ value: Double?) -> String {
        guard let value else { return "" }
        return ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .file)
    }
}

// MARK: - Status pills

struct StatusPill: View {
    let status: DeliveryStatus
    let label: String?

    init(delivery: Delivery) {
        status = delivery.statusKind
        label = delivery.statusLabel
    }

    init(status: DeliveryStatus, label: String? = nil) {
        self.status = status
        self.label = label
    }

    var body: some View {
        let style = Self.style(for: status)
        Text(label ?? Self.defaultLabel(for: status))
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .foregroundStyle(style.text)
            .background(Capsule().fill(style.fill))
            .overlay(Capsule().strokeBorder(style.stroke, lineWidth: 1.5))
            .accessibilityLabel("Status: \(label ?? Self.defaultLabel(for: status))")
    }

    static func defaultLabel(for status: DeliveryStatus) -> String {
        switch status {
        case .new: "New"
        case .accepted: "Accepted"
        case .pickedUp: "Picked up"
        case .delivered: "Delivered"
        case .cancelled: "Cancelled"
        case .unknown: "Updated"
        }
    }

    private static func style(for status: DeliveryStatus) -> (fill: Color, text: Color, stroke: Color) {
        switch status {
        case .new: (Color.gray.opacity(0.2), .primary, .clear)
        case .accepted: (Brand.steel, .white, .clear)
        case .pickedUp: (Brand.lime, Brand.navy, .clear)
        case .delivered: (Brand.deliveredFill, .white, .clear)
        case .cancelled: (.clear, Brand.danger, Brand.danger)
        case .unknown: (Color.gray.opacity(0.2), .primary, .clear)
        }
    }
}

#if ADMIN
struct InvoiceStatusPill: View {
    let invoice: Invoice
    var today: String = Fmt.today

    var body: some View {
        let pastDue = invoice.isPastDue(today: today)
        let (text, fill, fg, stroke): (String, Color, Color, Color) = {
            if pastDue { return ("Past due", Brand.danger, .white, .clear) }
            switch invoice.statusKind {
            case .draft: return ("Draft", Color.gray.opacity(0.2), .primary, .clear)
            case .sent: return ("Sent", Brand.steel, .white, .clear)
            case .paid: return ("Paid", Brand.lime, Brand.navy, .clear)
            case .void: return ("Void", .clear, Brand.danger, Brand.danger)
            case .unknown: return ((invoice.status ?? "—").capitalized, Color.gray.opacity(0.2), .primary, .clear)
            }
        }()
        Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .foregroundStyle(fg)
            .background(Capsule().fill(fill))
            .overlay(Capsule().strokeBorder(stroke, lineWidth: 1.5))
    }
}
#endif

// MARK: - Loading, empty and error states

struct LoadingStateView: View {
    var text: String = "Loading…"

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.large)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(Brand.secondaryText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

struct ErrorStateView: View {
    let message: String
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Couldn't load", systemImage: "exclamationmark.triangle")
        } description: {
            Text(message)
        } actions: {
            Button("Try again", action: retry)
                .buttonStyle(PrimaryButtonStyle(compact: true))
        }
    }
}

struct EmptyStateView: View {
    let title: String
    let systemImage: String
    var message: String?

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            if let message { Text(message) }
        }
    }
}

// MARK: - Buttons

struct PrimaryButtonStyle: ButtonStyle {
    var compact = false
    var fill: Color = Brand.primaryFill
    var text: Color = Brand.primaryText

    func makeBody(configuration: Configuration) -> some View {
        BrandButtonBody(configuration: configuration, compact: compact, fill: fill, text: text)
    }
}

/// The main call to action: lime with navy text.
struct LimeButtonStyle: ButtonStyle {
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        BrandButtonBody(configuration: configuration, compact: compact, fill: Brand.lime, text: Brand.navy)
    }
}

/// Shared look for the brand buttons. It's a View so it can read whether the button is enabled.
private struct BrandButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let compact: Bool
    let fill: Color
    let text: Color

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .font(.headline)
            .frame(maxWidth: compact ? nil : .infinity)
            .padding(.vertical, 14)
            .padding(.horizontal, compact ? 24 : 16)
            .foregroundStyle(text)
            .background(RoundedRectangle(cornerRadius: 12).fill(fill))
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.5)
    }
}

// MARK: - Share sheet

/// Something to hand to the iOS share sheet.
struct ShareItem: Identifiable {
    let id = UUID()
    let items: [Any]

    init(_ items: Any...) { self.items = items }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// An in-app Safari page (SFSafariViewController).
struct SafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.preferredControlTintColor = UIColor(Brand.navy)
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

extension View {
    /// Presents the share sheet whenever `item` is set.
    func shareSheet(_ item: Binding<ShareItem?>) -> some View {
        sheet(item: item) { share in
            ActivityView(items: share.items)
                .presentationDetents([.medium, .large])
                .ignoresSafeArea()
        }
    }
}

// MARK: - Errors

extension View {
    /// Shows the server's error text in an alert.
    func errorAlert(_ message: Binding<String?>) -> some View {
        alert(
            "Something went wrong",
            isPresented: Binding(
                get: { message.wrappedValue != nil },
                set: { if !$0 { message.wrappedValue = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }
}

// MARK: - Brand styling

extension View {
    /// Navy navigation bar with white titles.
    func brandNavigationBar() -> some View {
        self
            .toolbarBackground(Brand.navy, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
    }

    /// Brand background behind a List or Form.
    func brandListBackground() -> some View {
        self
            .scrollContentBackground(.hidden)
            .background(Brand.background)
    }

    func brandRow() -> some View {
        listRowBackground(Brand.card)
    }
}

/// A label and value row used on detail screens.
struct DetailRow: View {
    let title: String
    let value: String?

    var body: some View {
        if let value, !value.isEmpty {
            LabeledContent(title) {
                Text(value)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
            }
        }
    }
}
