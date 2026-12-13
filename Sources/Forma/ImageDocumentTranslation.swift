import Foundation
import ImageIO
import Vision

struct ImageDocumentTranslation: Sendable {
    enum Failure: Error {
        case invalidImage
        case noRecognizedText
    }

    struct TextRegion: Sendable {
        let text: String
        // Vision uses normalized coordinates with the origin at the lower left.
        let bounds: CGRect
    }

    let texts: [String]
    var text: String { texts.joined(separator: "\n") }

    init(data: Data, sourceLanguage: String?) throws {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else { throw Failure.invalidImage }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double,
              width > 0, height > 0 else { throw Failure.invalidImage }

        // Bound the decoded bitmap while retaining the detail in ordinary screenshots.
        let largestSide = max(width, height)
        let pixelLimit = 32_000_000.0
        let scale = min(1, 12_000 / largestSide, sqrt(pixelLimit / (width * height)))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(largestSide * scale))
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else {
            throw Failure.invalidImage
        }
        texts = try Self.recognizeText(in: image, sourceLanguage: sourceLanguage).map(\.text)
        guard !texts.isEmpty else { throw Failure.noRecognizedText }
    }

    static func recognizeText(in image: CGImage, sourceLanguage: String?) throws -> [TextRegion] {
        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        if let sourceLanguage {
            let code = LanguageCatalog.canonical(LanguageCatalog.code(sourceLanguage))
            let supported = try request.supportedRecognitionLanguages()
            if let match = supported.first(where: { LanguageCatalog.canonical($0) == code }) {
                request.recognitionLanguages = [match]
                request.automaticallyDetectsLanguage = false
            }
        }

        try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
        try Task.checkCancellation()
        let regions = (request.results ?? []).compactMap { observation -> TextRegion? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return TextRegion(text: text, bounds: observation.boundingBox)
        }
        let language = sourceLanguage.map(LanguageCatalog.code) ?? LanguageCatalog.detect(regions.map(\.text).joined(separator: " "))
        let rightToLeft = language.map { Locale.Language(identifier: $0).characterDirection == .rightToLeft } ?? false
        return readingOrder(regions, rightToLeft: rightToLeft)
    }

    private static func readingOrder(_ regions: [TextRegion], rightToLeft: Bool) -> [TextRegion] {
        let topToBottom = regions.sorted { $0.bounds.midY > $1.bounds.midY }
        var result: [TextRegion] = []
        var row: [TextRegion] = []

        func sortedRow() -> [TextRegion] {
            row.sorted { left, right in
                rightToLeft ? left.bounds.maxX > right.bounds.maxX : left.bounds.minX < right.bounds.minX
            }
        }

        for region in topToBottom {
            if let first = row.first {
                let overlap = min(first.bounds.maxY, region.bounds.maxY) - max(first.bounds.minY, region.bounds.minY)
                if overlap < min(first.bounds.height, region.bounds.height) / 2 {
                    result.append(contentsOf: sortedRow())
                    row.removeAll(keepingCapacity: true)
                }
            }
            row.append(region)
        }
        result.append(contentsOf: sortedRow())
        return result
    }
}
