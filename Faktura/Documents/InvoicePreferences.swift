import AppKit
import FakturaCore
import ImageIO

struct InvoicePreferences: Codable, Equatable, Sendable {
    var days = 14
    var unit = "ks"
    var symbol = ""
    var intro = ""
    var terms = ""
    var qr = true
    var rememberItems = false
    var appearance = DocumentAppearance()

    func dueDate(from date: Date) -> Date {
        Calendar.current.date(byAdding: .day, value: days, to: date) ?? date
    }

    func draft(company: Party, copying invoice: IssuedInvoice? = nil, now: Date = Date()) throws -> InvoiceDraft {
        try InvoiceDraft(
            supplier: company, customer: invoice?.customer ?? Party(),
            lines: invoice?.lines ?? [InvoiceLine(unit: unit)], issueDate: CalendarDate(date: now),
            dueDate: CalendarDate(date: dueDate(from: now)), note: invoice?.note ?? intro,
            adjustment: invoice?.adjustment, adjustmentDescription: invoice?.adjustmentDescription,
            discountAmount: invoice?.discountAmount, paymentTerms: invoice?.paymentTerms ?? terms,
            constantSymbol: invoice?.constantSymbol ?? symbol)
    }
}

struct DocumentAppearance: Codable, Equatable, Sendable {
    enum Ink: String, Codable, CaseIterable {
        case blue = "Modrá"
        case green = "Zelená"
        case black = "Černá"
        var color: NSColor {
            switch self {
            case .blue: Brand.documentAccent
            case .black: Brand.documentInk
            case .green: NSColor(srgbRed: 0.03, green: 0.40, blue: 0.32, alpha: 1)
            }
        }
    }
    var ink = Ink.blue
    var logo: Data?
    var footer = false
    static func image(_ data: Data) throws -> CGImage {
        guard data.count <= 2_000_000, let source = CGImageSourceCreateWithData(data as CFData, nil),
            let type = CGImageSourceGetType(source) as String?, ["public.png", "public.jpeg"].contains(type),
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
            (1...4096).contains(w), (1...4096).contains(h),
            let image = CGImageSourceCreateThumbnailAtIndex(
                source, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 512,
                ] as CFDictionary)
        else { throw StoreError.invalidLogo }
        return image
    }
}
