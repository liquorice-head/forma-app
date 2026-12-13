import CoreText
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Forma

final class ImageDocumentTranslationTests: XCTestCase {
    func testRecognizesScreenshotInReadingOrder() throws {
        let data = try fixtureData(type: .png)
        let document = try ImageDocumentTranslation(data: data, sourceLanguage: nil)

        XCTAssertEqual(document.text, "First line\nSecond line")
    }

    func testRecognizesOrientedJPEGWithExplicitLanguage() throws {
        let data = try fixtureData(type: .jpeg, sideways: true)
        let document = try ImageDocumentTranslation(data: data, sourceLanguage: "English")

        XCTAssertEqual(document.texts, ["First line", "Second line"])
    }

    func testDistinguishesInvalidImageFromImageWithoutText() throws {
        XCTAssertThrowsError(try ImageDocumentTranslation(data: Data([0]), sourceLanguage: nil)) { error in
            guard case ImageDocumentTranslation.Failure.invalidImage = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        let data = try fixtureData(type: .png, showsText: false)
        XCTAssertThrowsError(try ImageDocumentTranslation(data: data, sourceLanguage: nil)) { error in
            guard case ImageDocumentTranslation.Failure.noRecognizedText = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    private func fixtureData(type: UTType, sideways: Bool = false, showsText: Bool = true) throws -> Data {
        let width = sideways ? 360 : 720
        let height = sideways ? 720 : 360
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height,
                                               bitsPerComponent: 8, bytesPerRow: 0,
                                               space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if sideways {
            context.translateBy(x: CGFloat(width), y: 0)
            context.rotate(by: .pi / 2)
        }

        if showsText {
            let font = CTFontCreateWithName("Helvetica" as CFString, 48, nil)
            for (label, baseline) in [("First line", 250.0), ("Second line", 150.0)] {
                let text = NSAttributedString(string: label, attributes: [.init(kCTFontAttributeName as String): font])
                context.textPosition = CGPoint(x: 55, y: baseline)
                CTLineDraw(CTLineCreateWithAttributedString(text), context)
            }
        }

        let image = try XCTUnwrap(context.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        let properties = [kCGImagePropertyOrientation: sideways ? 6 : 1] as CFDictionary
        CGImageDestinationAddImage(destination, image, properties)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
