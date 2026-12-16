#if ADMIN
// Admin build only (the "Contractorology Admin" scheme). Not compiled into the customer app.
// Brought over from the invoice app (ReceiptReader.swift): shrinks receipt photos and scans, reads the
// merchant, total, date and category with on-device text recognition, and lets Apple Intelligence (when
// the iPhone has it) fill in or correct them. Nothing leaves the phone.

import Foundation
import CoreTransferable
import UniformTypeIdentifiers
import ImageIO
import PDFKit
import Vision
import FoundationModels
import UIKit

nonisolated struct ReceiptDetails: Sendable {
    var title: String?
    var amount: Double?
    var date: Date?
    var category: ExpenseCategory?
    var reviewHints: [String] = []
    var qualityWarning: String?
}

nonisolated enum ReceiptOptimizer {
    static func isPDF(data: Data) -> Bool {
        data.prefix(4) == Data([0x25, 0x50, 0x44, 0x46]) // "%PDF"
    }

    /// Receipts are tall and narrow, so size limits go by width: shrinking by the long side
    /// would leave a long receipt's text too small to read.
    static let maxReceiptWidth = 1400
    static let maxReceiptHeight = 6000
    static let jpegQuality = 0.75

    /// The largest side, in pixels, an image should be scaled to so its width stays readable.
    static func maxPixelSize(width: Int, height: Int) -> Int {
        let scale = min(1, Double(maxReceiptWidth) / Double(width), Double(maxReceiptHeight) / Double(height))
        return Int((Double(max(width, height)) * scale).rounded())
    }

    /// Compresses and downscales large camera or photo library images to an optimal size
    /// for fast OCR, low storage, and quick uploads.
    static func optimize(data: Data, originalFileName: String? = nil) -> (data: Data, fileName: String) {
        if isPDF(data: data) {
            let name = originalFileName ?? "Receipt-\(Date().formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())).pdf"
            return (data, name)
        }

        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            let name = originalFileName ?? "Receipt-\(Date().formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())).jpg"
            return (data, name)
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let pixelWidth = properties?[kCGImagePropertyPixelWidth] as? Int ?? 1800
        let pixelHeight = properties?[kCGImagePropertyPixelHeight] as? Int ?? 1800
        // EXIF orientations 5–8 are rotated 90°, so width and height swap once upright.
        let rotated = (properties?[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: rotated
                ? maxPixelSize(width: pixelHeight, height: pixelWidth)
                : maxPixelSize(width: pixelWidth, height: pixelHeight)
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            let name = originalFileName ?? "Receipt-\(Date().formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())).jpg"
            return (data, name)
        }

        let jpegData = jpeg(cgImage) ?? data

        var finalName = originalFileName ?? "Receipt-\(Date().formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())).jpg"
        let ext = URL(fileURLWithPath: finalName).pathExtension.lowercased()
        if ext != "jpg" && ext != "jpeg" && ext != "pdf" {
            finalName = (finalName as NSString).deletingPathExtension + ".jpg"
        }

        return (jpegData, finalName)
    }

    static func jpeg(_ image: CGImage, quality: Double = jpegQuality) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// Scales an image down (never up) so its width and height fit the receipt limits.
    static func downscaled(_ image: CGImage) -> CGImage {
        let scale = min(1, Double(maxReceiptWidth) / Double(image.width), Double(maxReceiptHeight) / Double(image.height))
        guard scale < 1 else { return image }
        let width = Int((Double(image.width) * scale).rounded())
        let height = Int((Double(image.height) * scale).rounded())
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return image }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }

    /// Builds a compact PDF from scanned pages. Each page is compressed to JPEG and sits on a
    /// page shaped like the receipt, instead of being shrunk onto letter-size paper.
    static func makeScanPDF(pages: [CGImage]) -> Data? {
        let data = NSMutableData()
        guard !pages.isEmpty, let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: nil, nil) else { return nil }
        for page in pages {
            let small = downscaled(page)
            // Drawing an image decoded from JPEG data keeps it JPEG-compressed inside the PDF.
            guard let jpegData = jpeg(small),
                  let provider = CGDataProvider(data: jpegData as CFData),
                  let compressed = CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            else { continue }
            // 612 points is letter width; the height follows the receipt's shape.
            var box = CGRect(x: 0, y: 0, width: 612, height: 612 * Double(small.height) / Double(small.width))
            context.beginPage(mediaBox: &box)
            context.draw(compressed, in: box)
            context.endPage()
        }
        context.closePDF()
        return data.length > 0 ? data as Data : nil
    }
}

nonisolated enum ReceiptFileSharing {
    /// Writes receipt data to a temporary file on disk suitable for AirDrop and system sharing.
    static func shareURL(for data: Data, fileName: String?) -> URL? {
        let cleanName: String
        let cleanExt: String

        if let fileName, !fileName.isEmpty {
            let original = URL(fileURLWithPath: fileName)
            cleanName = original.deletingPathExtension().lastPathComponent
            cleanExt = original.pathExtension.isEmpty ? (ReceiptOptimizer.isPDF(data: data) ? "pdf" : "jpg") : original.pathExtension
        } else {
            cleanName = "Receipt-\(Date().formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day()))"
            cleanExt = ReceiptOptimizer.isPDF(data: data) ? "pdf" : "jpg"
        }

        let safeName = cleanName
            .components(separatedBy: CharacterSet(charactersIn: "/\\?%*|\"<>:"))
            .joined(separator: "_")

        let tempFolder = FileManager.default.temporaryDirectory.appendingPathComponent("AirDropReceipts", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempFolder, withIntermediateDirectories: true)
        let fileURL = tempFolder.appendingPathComponent("\(safeName).\(cleanExt)")

        do {
            try data.write(to: fileURL, options: .atomic)
            return fileURL
        } catch {
            return nil
        }
    }
}

/// A receipt that writes its temporary file only when the person actually shares it,
/// so views can show a ShareLink without touching the disk on every redraw.
nonisolated struct ReceiptShareItem: Transferable {
    let data: Data
    let fileName: String?

    var isPDF: Bool { ReceiptOptimizer.isPDF(data: data) }

    var displayName: String {
        fileName ?? (isPDF ? "Receipt.pdf" : "Receipt.jpg")
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .pdf) { item in
            try item.exportedFile()
        }
        .exportingCondition { $0.isPDF }

        FileRepresentation(exportedContentType: .jpeg) { item in
            try item.exportedFile()
        }
        .exportingCondition { !$0.isPDF }
    }

    private func exportedFile() throws -> SentTransferredFile {
        guard let url = ReceiptFileSharing.shareURL(for: data, fileName: fileName) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return SentTransferredFile(url)
    }
}

nonisolated enum ReceiptReader {
    /// Text recognized on a receipt, one printed line per entry.
    struct RecognizedText: Sendable {
        var lines: [String]
        var confidence: Float
        var text: String { lines.joined(separator: "\n") }
    }

    private static let customWords = [
        "subtotal", "total", "amount due", "tax", "receipt", "Visa", "Mastercard",
        "Chevron", "Shell", "Costco", "Home Depot", "Lowe's", "Safeway", "WinSupply"
    ]

    /// Reads a receipt image or PDF file.
    static func read(data: Data, fileName: String) async throws -> ReceiptDetails {
        let isPDF = URL(fileURLWithPath: fileName).pathExtension.lowercased() == "pdf" || ReceiptOptimizer.isPDF(data: data)
        let recognized: RecognizedText

        if isPDF {
            guard let document = PDFDocument(data: data) else { throw CocoaError(.fileReadCorruptFile) }
            let extractedText = document.string ?? ""
            if extractedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // A scanned PDF has no text layer, so read each page as an image.
                let pages = (0..<document.pageCount).compactMap { document.page(at: $0) }.compactMap(renderForReading)
                recognized = try await recognize(pages: pages)
            } else {
                let lines = extractedText.components(separatedBy: .newlines).map {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                }.filter { !$0.isEmpty }
                recognized = RecognizedText(lines: lines, confidence: 1)
            }
        } else {
            // Decode upright (applying the photo's orientation) before reading.
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: ReceiptOptimizer.maxReceiptHeight
            ]
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            recognized = try await recognize(pages: [image])
        }

        return await details(for: recognized)
    }

    /// Reads scanned pages straight from the camera images, at full resolution.
    static func read(images: [CGImage]) async throws -> ReceiptDetails {
        await details(for: try await recognize(pages: images))
    }

    /// Finds the receipt details with the text rules, then lets Apple Intelligence fill in or
    /// correct them when it's available on this device.
    static func details(for recognized: RecognizedText) async -> ReceiptDetails {
        var result = details(from: recognized.text, lines: recognized.lines, ocrConfidence: recognized.confidence)
        if #available(iOS 26.0, *) {
            if let fields = await ReceiptIntelligence.extract(from: recognized.lines) {
                ReceiptIntelligence.merge(fields, into: &result, text: recognized.text, ocrConfidence: recognized.confidence)
            }
        }
        return result
    }

    /// Renders a PDF page about 1800 pixels wide, keeping its shape, so a long receipt
    /// isn't squeezed into a fixed-size box before reading.
    private static func renderForReading(_ page: PDFPage) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(1800 / bounds.width, Double(ReceiptOptimizer.maxReceiptHeight) / bounds.height)
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        let thumbnail = page.thumbnail(of: size, for: .mediaBox)
        if let cgImage = thumbnail.cgImage { return cgImage }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rendered = UIGraphicsImageRenderer(size: thumbnail.size, format: format).image { _ in
            thumbnail.draw(in: CGRect(origin: .zero, size: thumbnail.size))
        }
        return rendered.cgImage
    }

    private static func recognize(pages: [CGImage]) async throws -> RecognizedText {
        var lines: [String] = []
        var totalConfidence: Float = 0
        for page in pages {
            let result = try await recognize(page)
            lines.append(contentsOf: result.lines)
            totalConfidence += result.confidence
        }
        return RecognizedText(lines: lines, confidence: pages.isEmpty ? 0 : totalConfidence / Float(pages.count))
    }

    /// Uses Apple's document reader on newer systems, falling back to the standard text reader.
    private static func recognize(_ image: CGImage) async throws -> RecognizedText {
        if #available(iOS 26.0, *) {
            if let result = try? await recognizeDocument(image), !result.lines.isEmpty {
                return result
            }
        }
        return try recognizeText(image)
    }

    @available(iOS 26.0, *)
    private static func recognizeDocument(_ image: CGImage) async throws -> RecognizedText {
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.recognitionLanguages = [Locale.Language(identifier: "en-US")]
        request.textRecognitionOptions.useLanguageCorrection = true
        request.textRecognitionOptions.customWords = customWords
        let observations = try await request.perform(on: image)
        let items: [LineItem] = observations.flatMap { observation in
            observation.document.text.lines.compactMap { line -> LineItem? in
                guard let candidate = line.topCandidates(1).first else { return nil }
                return LineItem(text: candidate.string, box: line.boundingBox.cgRect, confidence: candidate.confidence)
            }
        }
        return groupIntoLines(items)
    }

    private static func recognizeText(_ image: CGImage) throws -> RecognizedText {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["en-US"]
        request.customWords = customWords
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let items: [LineItem] = (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            return LineItem(text: candidate.string, box: observation.boundingBox, confidence: candidate.confidence)
        }
        return groupIntoLines(items)
    }

    private struct LineItem {
        var text: String
        var box: CGRect
        var confidence: Float
    }

    /// Joins pieces of text that sit at the same height into one printed line, so a label on
    /// the left and its price on the right ("TOTAL ...... 52.10") stay together.
    private static func groupIntoLines(_ rawItems: [LineItem]) -> RecognizedText {
        let items = rawItems.compactMap { item -> LineItem? in
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : LineItem(text: text, box: item.box, confidence: item.confidence)
        }

        // Vision coordinates run from 0 at the bottom to 1 at the top.
        var lines: [String] = []
        var remaining = items.sorted { $0.box.midY > $1.box.midY }
        while !remaining.isEmpty {
            let current = remaining.removeFirst()
            let threshold: CGFloat = max(0.015, current.box.height * 0.6)
            var lineItems = [current]
            var otherItems: [LineItem] = []
            for item in remaining {
                if abs(item.box.midY - current.box.midY) < threshold {
                    lineItems.append(item)
                } else {
                    otherItems.append(item)
                }
            }
            remaining = otherItems
            lineItems.sort { $0.box.minX < $1.box.minX }
            lines.append(lineItems.map(\.text).joined(separator: " "))
        }

        let confidence = items.isEmpty ? 0 : items.map(\.confidence).reduce(0, +) / Float(items.count)
        return RecognizedText(lines: lines, confidence: confidence)
    }

    /// Pulls the total, merchant, category and date out of recognized receipt text.
    static func details(from text: String, lines: [String], ocrConfidence: Float) -> ReceiptDetails {
        // 1. Amount
        // High confidence patterns for total lines:
        let totalExplicitPattern = #"(?i)(?:grand\s+total|total\s+due|amount\s+due|balance\s+due|total\s+usd)\s*:?\s*\$?\s*(\d[\d,]*\.\d{2})"#
        let totalExplicitRegex = try? NSRegularExpression(pattern: totalExplicitPattern)

        // General total pattern (word boundary on total to avoid subtotal):
        let totalGeneralPattern = #"(?i)\btotal\b\s*:?\s*\$?\s*(\d[\d,]*\.\d{2})"#
        let totalGeneralRegex = try? NSRegularExpression(pattern: totalGeneralPattern)

        var totalAmount: Double?
        var amountNeedsReview = false

        // Check high-confidence explicit total first from bottom of receipt
        for line in lines.reversed() {
            if let regex = totalExplicitRegex,
               let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let range = Range(match.range(at: 1), in: line),
               let val = Double(line[range].replacingOccurrences(of: ",", with: "")) {
                totalAmount = val
                break
            }
        }

        // Check general total keyword (excluding lines that contain "subtotal" or "sub total")
        if totalAmount == nil {
            for (index, line) in lines.enumerated().reversed() {
                let lower = line.lowercased()
                guard lower.contains("total"), !lower.contains("subtotal"), !lower.contains("sub total") else { continue }

                // Try to find price on the same line
                if let regex = totalGeneralRegex,
                   let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                   let range = Range(match.range(at: 1), in: line),
                   let val = Double(line[range].replacingOccurrences(of: ",", with: "")) {
                    totalAmount = val
                    break
                }

                // If "TOTAL" was on its own line, check the next line for a price
                if index + 1 < lines.count {
                    let nextLine = lines[index + 1]
                    if let range = nextLine.range(of: #"\$?\s*(\d[\d,]*\.\d{2})"#, options: .regularExpression) {
                        let numStr = nextLine[range]
                            .replacingOccurrences(of: "$", with: "")
                            .replacingOccurrences(of: " ", with: "")
                            .replacingOccurrences(of: ",", with: "")
                        if let val = Double(numStr) {
                            totalAmount = val
                            break
                        }
                    }
                }
            }
        }

        // Fallback: look for amount near bottom, avoiding subtotal/tax/change/cash lines
        if totalAmount == nil {
            let prices = lines.reversed().compactMap { line -> Double? in
                let lower = line.lowercased()
                if lower.contains("subtotal") || lower.contains("sub total") || lower.contains("tax") || lower.contains("change") || lower.contains("cash") {
                    return nil
                }
                guard let range = line.range(of: #"\$?\s*(\d[\d,]*\.\d{2})"#, options: .regularExpression) else { return nil }
                let numStr = line[range]
                    .replacingOccurrences(of: "$", with: "")
                    .replacingOccurrences(of: " ", with: "")
                    .replacingOccurrences(of: ",", with: "")
                return Double(numStr)
            }
            totalAmount = prices.first ?? prices.max()
            amountNeedsReview = totalAmount != nil
        }

        // 2. Merchant
        let ignoredWords = [
            "welcome", "receipt", "invoice", "customer copy", "merchant copy", "store copy",
            "thank you", "thanks for", "order", "transaction", "sale", "cashier", "register",
            "terminal", "duplicate", "check #", "card", "visa", "mastercard", "amex", "debit",
            "tax invoice", "phone", "tel:", "fax"
        ]

        var merchant: String?
        for line in lines.prefix(8) {
            var trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            // Strip a greeting first so "Welcome to Fred's Hardware" isn't skipped as a "welcome" line.
            if trimmed.lowercased().hasPrefix("welcome to ") {
                trimmed = String(trimmed.dropFirst(11)).trimmingCharacters(in: .whitespaces)
            }
            let lower = trimmed.lowercased()

            guard trimmed.count >= 2 else { continue }

            if lower.contains("www.") || lower.contains(".com") || lower.contains(".net") || lower.contains(".org") || lower.contains("@") {
                continue
            }
            if trimmed.range(of: #"\b\d{3}[-.)]\s*\d{3}[-.]\s*\d{4}\b"#, options: .regularExpression) != nil {
                continue
            }
            if ignoredWords.contains(where: { lower.contains($0) }) {
                continue
            }
            guard trimmed.contains(where: { $0.isLetter }) else { continue }
            if trimmed.range(of: #"\b\d{1,2}[/-]\d{1,2}[/-]\d{2,4}\b"#, options: .regularExpression) != nil {
                continue
            }

            merchant = trimmed
            break
        }

        // 3. Category
        // Keywords must match whole words so short ones like "76" or "bp" don't match prices or addresses.
        let lower = text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        func mentions(_ keywords: [String]) -> Bool {
            keywords.contains { keyword in
                // Not preceded by a letter, digit, "$", "." or ","; not followed by a letter,
                // digit, or a decimal part. So "76" matches "Station 76" but not "$12.76" or "76.50".
                let pattern = #"(?<![a-z0-9$.,])"# + NSRegularExpression.escapedPattern(for: keyword) + #"(?![a-z0-9]|[.,]\d)"#
                return lower.range(of: pattern, options: .regularExpression) != nil
            }
        }
        let category: ExpenseCategory?
        if mentions(["gas", "fuel", "shell", "chevron", "exxon", "mobil", "76", "arco", "costco gas", "safeway fuel", "fred meyer fuel", "speedway", "valero", "circle k", "pilot", "flying j", "sunoco", "marathon", "bp", "pump", "diesel", "unleaded", "gallons"]) {
            category = .fuel
        } else if mentions(["restaurant", "cafe", "coffee", "grill", "diner", "food", "mcdonald's", "mcdonalds", "starbucks", "subway", "wendy's", "wendys", "burger", "taco", "deli", "bakery", "pizza", "chipotle", "panera", "breakfast", "lunch", "dinner", "kitchen", "bar & grill", "catering"]) {
            category = .meals
        } else if mentions(["auto parts", "repair", "service center", "tire", "tires", "oil change", "jiffy lube", "les schwab", "discount tire", "autozone", "oreilly", "o'reilly", "pep boys", "mechanic", "dealership", "brake", "brakes", "napa"]) {
            category = .maintenance
        } else if mentions(["hardware", "supply", "supplies", "tools", "lumber", "home depot", "lowe's", "lowes", "platt", "winsupply", "ace hardware", "grainger", "fastenal", "menards", "ferguson", "harbor freight"]) {
            category = .supplies
        } else {
            category = nil
        }

        // 4. Date
        let datePatterns = [
            #"\b(\d{1,2}[/-]\d{1,2}[/-]\d{2,4})\b"#,
            #"\b(\d{4}[/-]\d{1,2}[/-]\d{1,2})\b"#,
            #"\b((?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\.?\s+\d{1,2},?\s+\d{4})\b"#,
            #"\b(\d{1,2}\s+(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\.?,?\s+\d{4})\b"#
        ]

        var parsedDate: Date?
        let dateFormats = [
            "M/d/yyyy", "MM/dd/yyyy",
            "MM-dd-yyyy", "M-d-yyyy",
            "yyyy-MM-dd", "yyyy/MM/dd",
            "MMM d, yyyy", "MMMM d, yyyy", "MMM dd, yyyy", "MMMM dd, yyyy",
            "d MMM yyyy", "d MMMM yyyy", "dd MMM yyyy", "dd MMMM yyyy"
        ]

        for pattern in datePatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) {
                let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
                for match in matches {
                    guard let range = Range(match.range(at: 1), in: text) else { continue }
                    let candidate = String(text[range])
                    parsedDate = parseReceiptDate(candidate, formats: dateFormats)
                    if parsedDate != nil { break }
                }
            }
            if parsedDate != nil { break }
        }

        var reviewHints: [String] = []
        if totalAmount == nil || amountNeedsReview { reviewHints.append("Amount") }
        if merchant == nil { reviewHints.append("Merchant") }
        if parsedDate == nil { reviewHints.append("Date") }
        if ocrConfidence < 0.60 {
            for field in ["Merchant", "Amount", "Date"] where !reviewHints.contains(field) {
                reviewHints.append(field)
            }
        }

        let readableCharacterCount = text.reduce(into: 0) { count, character in
            if character.isLetter || character.isNumber { count += 1 }
        }
        let qualityWarning = readableCharacterCount < 20 || ocrConfidence < 0.40
            ? "Very little text was readable. Check the receipt preview or retake the scan."
            : nil

        return ReceiptDetails(
            title: merchant,
            amount: totalAmount,
            date: parsedDate,
            category: category,
            reviewHints: reviewHints,
            qualityWarning: qualityWarning
        )
    }

    private static func parseReceiptDate(_ candidate: String, formats: [String]) -> Date? {
        // Parse numeric dates explicitly so DateFormatter cannot interpret "26"
        // against a yyyy format as the year 26 AD.
        let separator = candidate.contains("/") ? "/" : (candidate.contains("-") ? "-" : nil)
        if let separator {
            let parts = candidate.split(separator: Character(separator), omittingEmptySubsequences: false)
            if parts.count == 3,
               let first = Int(parts[0]), let second = Int(parts[1]), let third = Int(parts[2]) {
                let yearFirst = parts[0].count == 4
                var year = yearFirst ? first : third
                let month = yearFirst ? second : first
                let day = yearFirst ? third : second
                if !yearFirst && parts[2].count == 2 {
                    year += year <= 49 ? 2000 : 1900
                }
                if let date = makeValidatedDate(year: year, month: month, day: day) {
                    return date
                }
            }
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.isLenient = false
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: candidate) {
                return date
            }
        }
        return nil
    }

    private static func makeValidatedDate(year: Int, month: Int, day: Int) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        guard let date = calendar.date(from: components) else { return nil }
        let validated = calendar.dateComponents([.year, .month, .day], from: date)
        guard validated.year == year, validated.month == month, validated.day == day else { return nil }
        return date
    }
}

/// What Apple Intelligence reads off a receipt.
@available(iOS 26.0, *)
@Generable
nonisolated struct ReceiptFields {
    // Fields are required: the small on-device model tends to leave optional fields empty.
    // Answers that aren't actually on the receipt are thrown out by `ReceiptIntelligence`.
    @Guide(description: "The store or business name, usually near the top, e.g. Chevron or Home Depot")
    var merchant: String

    @Guide(description: "The final amount the customer paid, including tax and any tip. If a tip was added after the total, use the amount after the tip. Not the subtotal, tax, cash tendered, or change. 0 if none.")
    var total: Double

    @Guide(description: "The purchase date as yyyy-MM-dd, or an empty string if none")
    var date: String

    var category: Category

    @Generable
    enum Category {
        case fuel, supplies, meals, maintenance, other
    }
}

/// Uses the on-device Apple Intelligence model to read receipts the text rules find hard,
/// like restaurant receipts with a tip or unusual layouts. Nothing leaves the device, and
/// every answer is checked against the receipt text before it's used.
@available(iOS 26.0, *)
nonisolated enum ReceiptIntelligence {
    private static let instructions = """
        You read text from a printed receipt that was scanned with OCR and fill in its details. \
        Copy the merchant name and amounts as printed. Category: fuel for gas stations, meals \
        for restaurants and food, maintenance for vehicle repair, parts and tires, supplies for \
        hardware, tools and building supplies, otherwise other.
        """

    /// Returns nil when Apple Intelligence isn't available or the model can't answer.
    static func extract(from lines: [String]) async -> ReceiptFields? {
        guard SystemLanguageModel.default.isAvailable, !lines.isEmpty else { return nil }
        // The merchant is near the top and the total near the bottom; keep both ends of a long receipt.
        let kept = lines.count > 90 ? Array(lines.prefix(30)) + ["…"] + Array(lines.suffix(60)) : lines
        let session = LanguageModelSession(instructions: instructions)
        do {
            let response = try await session.respond(
                to: kept.joined(separator: "\n"),
                generating: ReceiptFields.self,
                options: GenerationOptions(samplingMode: .greedy)
            )
            return response.content
        } catch {
            return nil
        }
    }

    /// Uses the model's answers only where they check out against the receipt text.
    static func merge(_ fields: ReceiptFields, into details: inout ReceiptDetails, text: String, ocrConfidence: Float) {
        // A low-quality scan keeps every field flagged for review, whatever the model says.
        func resolved(_ hint: String) {
            if ocrConfidence >= 0.60 { details.reviewHints.removeAll { $0 == hint } }
        }

        if let total = verifiedTotal(fields.total, in: text) {
            details.amount = total
            resolved("Amount")
        }
        if let merchant = verifiedMerchant(fields.merchant, in: text) {
            details.title = merchant
            resolved("Merchant")
        }
        if let date = verifiedDate(fields.date) {
            details.date = date
            resolved("Date")
        }
        let category: ExpenseCategory? = switch fields.category {
        case .fuel: .fuel
        case .supplies: .supplies
        case .meals: .meals
        case .maintenance: .maintenance
        case .other: nil
        }
        if let category { details.category = category }
    }

    /// The total must actually be printed on the receipt, with or without a thousands comma.
    static func verifiedTotal(_ total: Double?, in text: String) -> Double? {
        guard let total, total > 0, total < 100_000 else { return nil }
        let plain = String(format: "%.2f", total)
        let grouped = total.formatted(.number.grouping(.automatic).precision(.fractionLength(2)).locale(Locale(identifier: "en_US")))
        return text.contains(plain) || text.contains(grouped) ? total : nil
    }

    /// The merchant's first word must appear on the receipt, so the model can tidy up a name
    /// ("HOME DEPOT #4402" → "Home Depot") but can't invent one.
    static func verifiedMerchant(_ merchant: String?, in text: String) -> String? {
        guard let name = merchant?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty, name.count <= 60,
              let firstWord = name.split(separator: " ").first,
              text.range(of: firstWord, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        else { return nil }
        return name
    }

    /// Accepts dates from the last three years up to a week ahead, which rules out misreads.
    static func verifiedDate(_ value: String?, now: Date = Date()) -> Date? {
        guard let value else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: value),
              let earliest = Calendar.current.date(byAdding: .year, value: -3, to: now),
              let latest = Calendar.current.date(byAdding: .day, value: 7, to: now),
              date >= earliest, date <= latest
        else { return nil }
        return date
    }
}
#endif
