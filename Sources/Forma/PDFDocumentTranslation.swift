import AppKit
import CoreText
import PDFKit

struct PDFDocumentTranslation: Sendable {
    enum Failure: Error {
        case unreadableDocument
        case noText
        case invalidTranslations
        case outputFailed
    }

    private let source: Data
    private let pages: [PageLayout]
    let texts: [String]

    init(data: Data, sourceLanguage: String?) throws {
        guard let document = PDFDocument(data: data), !document.isLocked, document.pageCount > 0 else {
            throw Failure.unreadableDocument
        }

        var layouts: [PageLayout] = []
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            let layout = try autoreleasepool {
                guard let page = document.page(at: index), let pageRef = page.pageRef else {
                    throw Failure.unreadableDocument
                }

                let crop = page.bounds(for: .cropBox)
                let nativeToDisplay = page.transform(for: .cropBox)
                let display = crop.applying(nativeToDisplay).standardized
                guard display.width.isFinite, display.height.isFinite, display.width > 0, display.height > 0 else {
                    throw Failure.unreadableDocument
                }

                let native = Self.nativeLines(on: page, crop: crop)
                var blocks = Self.group(native, coordinates: .native)
                if native.isEmpty || Self.containsImages(in: pageRef.dictionary) {
                    do {
                        let bitmap = try PageBitmap(page: page, bounds: display)
                        guard bitmap.hasVisibleMarks else {
                            return PageLayout(bounds: display, nativeToDisplay: nativeToDisplay, blocks: blocks)
                        }
                        guard let image = bitmap.context.makeImage() else { throw Failure.unreadableDocument }
                        let recognized = try ImageDocumentTranslation.recognizeText(in: image, sourceLanguage: sourceLanguage)
                        let nativeBounds = native.map { $0.bounds.applying(nativeToDisplay) }
                        let scanned = recognized.compactMap { region -> Line? in
                            let bounds = CGRect(
                                x: display.minX + region.bounds.minX * display.width,
                                y: display.minY + region.bounds.minY * display.height,
                                width: region.bounds.width * display.width,
                                height: region.bounds.height * display.height
                            ).intersection(display)
                            guard !bounds.isEmpty, !nativeBounds.contains(where: { existing in
                                let overlap = existing.intersection(bounds)
                                return !overlap.isEmpty && overlap.width * overlap.height >= bounds.width * bounds.height * 0.45
                            }) else { return nil }
                            return Line(text: region.text, bounds: bounds, style: Style(size: bounds.height * 0.9))
                        }
                        blocks += Self.group(scanned, coordinates: .display)
                    } catch {
                        // A failed optional scan can still leave a usable native text layer.
                        try Task.checkCancellation()
                        if native.isEmpty { throw error }
                    }
                }
                if blocks.contains(where: { $0.coordinates == .display }) && !native.isEmpty {
                    // Merge the two sources in visual order when a page includes both types of text.
                    blocks.sort { first, second in
                        let lhs = first.displayBounds(nativeToDisplay)
                        let rhs = second.displayBounds(nativeToDisplay)
                        return lhs.midY == rhs.midY ? lhs.minX < rhs.minX : lhs.midY > rhs.midY
                    }
                }
                return PageLayout(bounds: display, nativeToDisplay: nativeToDisplay, blocks: blocks)
            }
            layouts.append(layout)
        }

        let extracted = layouts.flatMap { $0.blocks.map(\.text) }
        guard !extracted.isEmpty else { throw Failure.noText }
        source = data
        pages = layouts
        texts = extracted
    }

    func render(translations: [String]) throws -> Data {
        guard translations.count == texts.count,
              !translations.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { throw Failure.invalidTranslations }

        let data = NSMutableData()
        guard let document = PDFDocument(data: source),
              let consumer = CGDataConsumer(data: data as CFMutableData),
              let pdf = CGContext(consumer: consumer, mediaBox: nil, nil)
        else { throw Failure.outputFailed }

        var offset = 0
        for (index, layout) in pages.enumerated() {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let page = document.page(at: index) else { throw Failure.outputFailed }
                var box = CGRect(origin: .zero, size: layout.bounds.size)
                let mediaBox = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
                pdf.beginPDFPage([kCGPDFContextMediaBox: mediaBox] as CFDictionary)
                defer { pdf.endPDFPage() }
                pdf.translateBy(x: -layout.bounds.minX, y: -layout.bounds.minY)

                guard !layout.blocks.isEmpty else {
                    page.draw(with: .cropBox, to: pdf)
                    return
                }

                // Paint over source glyphs in the bitmap before writing it so there is no hidden
                // source text or image under the selectable translations in the finished PDF.
                let bitmap = try PageBitmap(page: page, bounds: layout.bounds)
                let paints = layout.blocks.map { block in
                    block.lines.map { line in
                        let bounds = block.coordinates == .native ? line.bounds.applying(layout.nativeToDisplay) : line.bounds
                        return bitmap.paint(around: bounds)
                    }
                }
                for row in paints {
                    for paint in row { bitmap.cover(paint) }
                }
                guard let background = bitmap.context.makeImage() else { throw Failure.outputFailed }
                pdf.draw(background, in: layout.bounds)

                for (block, linePaints) in zip(layout.blocks, paints) {
                    let style = block.lines[0].style
                    let color = style.foreground ?? linePaints[0].textColor
                    pdf.saveGState()
                    if block.coordinates == .native { pdf.concatenate(layout.nativeToDisplay) }
                    let success = Self.draw(
                        translations[offset], in: block.bounds, style: style, foreground: color, context: pdf
                    )
                    pdf.restoreGState()
                    guard success else { throw Failure.outputFailed }
                    offset += 1
                }
            }
        }
        pdf.closePDF()
        guard data.length > 0 else { throw Failure.outputFailed }
        return data as Data
    }

    private static func nativeLines(on page: PDFPage, crop: CGRect) -> [Line] {
        let length = page.numberOfCharacters
        guard length > 0, let selection = page.selection(for: NSRange(location: 0, length: length)) else { return [] }
        return selection.selectionsByLine().compactMap { selection in
            let bounds = selection.bounds(for: page).intersection(crop)
            guard !bounds.isEmpty,
                  let text = selection.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }

            let attributed = selection.attributedString
            let attributes = attributed.flatMap { $0.length > 0 ? $0.attributes(at: 0, effectiveRange: nil) : nil }
            let font = attributes?[.font] as? NSFont
            let color = (attributes?[.foregroundColor] as? NSColor)?.usingColorSpace(.sRGB)
            let style = Style(
                size: font?.pointSize ?? bounds.height * 0.9,
                fontName: font?.fontName,
                foreground: color.map { Color(red: $0.redComponent, green: $0.greenComponent, blue: $0.blueComponent) }
            )
            return Line(text: text, bounds: bounds, style: style)
        }
    }

    private static func group(_ lines: [Line], coordinates: Coordinates) -> [Block] {
        var blocks: [Block] = []
        var pending: [Line] = []
        for line in lines {
            if let previous = pending.last, !line.continues(previous) {
                blocks.append(Block(lines: pending, coordinates: coordinates))
                pending.removeAll(keepingCapacity: true)
            }
            pending.append(line)
        }
        if !pending.isEmpty { blocks.append(Block(lines: pending, coordinates: coordinates)) }
        return blocks
    }

    private static func containsImages(in dictionary: CGPDFDictionaryRef?, depth: Int = 0) -> Bool {
        guard let dictionary, depth < 8 else { return false }
        var resources: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources else {
            var parent: CGPDFDictionaryRef?
            CGPDFDictionaryGetDictionary(dictionary, "Parent", &parent)
            return containsImages(in: parent, depth: depth + 1)
        }

        var objects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &objects), let objects else { return false }
        var found = false
        CGPDFDictionaryApplyBlock(objects, { _, object, _ in
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(object, .stream, &stream), let stream,
                  let contents = CGPDFStreamGetDictionary(stream) else { return true }
            var subtype: UnsafePointer<CChar>?
            guard CGPDFDictionaryGetName(contents, "Subtype", &subtype), let subtype else { return true }
            switch String(cString: subtype) {
            case "Image":
                var width: CGPDFInteger = 0
                var height: CGPDFInteger = 0
                CGPDFDictionaryGetInteger(contents, "Width", &width)
                CGPDFDictionaryGetInteger(contents, "Height", &height)
                found = width >= 96 && height >= 48
            case "Form":
                found = containsImages(in: contents, depth: depth + 1)
            default:
                break
            }
            return !found
        }, nil)
        return found
    }

    private static func draw(
        _ text: String, in bounds: CGRect, style: Style, foreground: Color, context: CGContext
    ) -> Bool {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let path = CGPath(rect: bounds, transform: nil)
        var size = max(0.5, min(style.size, bounds.height))
        for _ in 0..<32 {
            let font = style.fontName.flatMap { $0.hasPrefix(".") ? nil : NSFont(name: $0, size: size) }
                ?? NSFont.systemFont(ofSize: size)
            let attributed = NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: foreground.nsColor,
                .paragraphStyle: paragraph
            ])
            let setter = CTFramesetterCreateWithAttributedString(attributed)
            let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), path, nil)
            if CTFrameGetVisibleStringRange(frame).length == attributed.length {
                context.textMatrix = .identity
                CTFrameDraw(frame, context)
                return true
            }
            size *= 0.85
        }
        return false
    }
}

private extension PDFDocumentTranslation {
    enum Coordinates: Sendable {
        case native
        case display
    }

    struct PageLayout: Sendable {
        let bounds: CGRect
        let nativeToDisplay: CGAffineTransform
        let blocks: [Block]
    }

    struct Block: Sendable {
        let lines: [Line]
        let coordinates: Coordinates

        var text: String { lines.map(\.text).joined(separator: " ") }
        var bounds: CGRect { lines.reduce(.null) { $0.union($1.bounds) } }

        func displayBounds(_ nativeToDisplay: CGAffineTransform) -> CGRect {
            coordinates == .native ? bounds.applying(nativeToDisplay) : bounds
        }
    }

    struct Line: Sendable {
        let text: String
        let bounds: CGRect
        let style: Style

        func continues(_ previous: Line) -> Bool {
            let yStep = previous.bounds.midY - bounds.midY
            let leftOffset = abs(bounds.minX - previous.bounds.minX)
            let sizeRatio = style.size / previous.style.size
            return yStep >= previous.bounds.height * 0.65 && yStep <= previous.bounds.height * 1.65
                && leftOffset <= previous.bounds.height * 0.8 && sizeRatio >= 0.85 && sizeRatio <= 1.18
                && style.fontName == previous.style.fontName
        }
    }

    struct Style: Sendable {
        let size: CGFloat
        var fontName: String?
        var foreground: Color?
    }

    struct Color: Sendable {
        static let white = Color(red: 1, green: 1, blue: 1)
        static let black = Color(red: 0, green: 0, blue: 0)

        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat

        var lightness: CGFloat { red * 0.2126 + green * 0.7152 + blue * 0.0722 }
        var nsColor: NSColor { NSColor(srgbRed: red, green: green, blue: blue, alpha: 1) }
    }

    struct Paint {
        let bounds: CGRect
        let background: Color

        var textColor: Color { background.lightness > 0.48 ? .black : .white }
    }

    struct PageBitmap {
        let context: CGContext
        let width: Int
        let height: Int
        let bounds: CGRect

        init(page: PDFPage, bounds: CGRect) throws {
            self.bounds = bounds
            // Keep large-format pages within a predictable memory footprint.
            let scale = min(2.5, 3_500 / max(bounds.width, bounds.height))
            width = max(1, Int(ceil(bounds.width * scale)))
            height = max(1, Int(ceil(bounds.height * scale)))
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                    space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                  ) else { throw Failure.outputFailed }
            self.context = context
            context.scaleBy(x: CGFloat(width) / bounds.width, y: CGFloat(height) / bounds.height)
            context.translateBy(x: -bounds.minX, y: -bounds.minY)
            context.setFillColor(Color.white.nsColor.cgColor)
            context.fill(bounds)
            page.draw(with: .cropBox, to: context)
        }

        func paint(around rect: CGRect) -> Paint {
            let margin = min(1, min(rect.width, rect.height) * 0.13)
            let footprint = rect.insetBy(dx: -margin, dy: -margin).intersection(bounds)
            let colors = (1...9).flatMap { sample -> [Color] in
                let x = footprint.minX + CGFloat(sample) * footprint.width / 10
                return [CGPoint(x: x, y: footprint.minY - 0.75), CGPoint(x: x, y: footprint.maxY + 0.75)]
                    .compactMap(pixel(at:))
            }.sorted { $0.lightness < $1.lightness }
            let color = colors.isEmpty ? .white : colors[colors.count / 2]
            return Paint(bounds: footprint, background: color)
        }

        func cover(_ paint: Paint) {
            context.setFillColor(paint.background.nsColor.cgColor)
            context.fill(paint.bounds)
        }

        var hasVisibleMarks: Bool {
            guard let data = context.data else { return true }
            let firstRow = data.assumingMemoryBound(to: UInt32.self)
            if (1..<width).contains(where: { firstRow[$0] != firstRow[0] }) { return true }
            return (1..<height).contains { row in
                memcmp(data, data + context.bytesPerRow * row, width * MemoryLayout<UInt32>.size) != 0
            }
        }

        private func pixel(at point: CGPoint) -> Color? {
            guard bounds.contains(point), let data = context.data else { return nil }
            let x = Int((point.x - bounds.minX) * CGFloat(width) / bounds.width)
            let y = height - Int((point.y - bounds.minY) * CGFloat(height) / bounds.height) - 1
            guard x >= 0, x < width, y >= 0, y < height else { return nil }
            let color = data.assumingMemoryBound(to: UInt8.self) + y * context.bytesPerRow + x * 4
            return Color(red: CGFloat(color[0]) / 255, green: CGFloat(color[1]) / 255, blue: CGFloat(color[2]) / 255)
        }
    }
}
