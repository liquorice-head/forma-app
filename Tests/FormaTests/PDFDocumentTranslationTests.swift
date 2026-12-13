import AppKit
import CoreText
import PDFKit
import XCTest
@testable import Forma

final class PDFDocumentTranslationTests: XCTestCase {
    func testRebuildsCroppedRotatedPDFWithSelectableTranslationAndKeepsBlankPage() throws {
        let original = try makePDF([
            (CGRect(x: 0, y: 0, width: 420, height: 320), { context in
                self.draw("Hello from a PDF", at: CGPoint(x: 50, y: 250), in: context)
                self.draw("Another line in the same paragraph", at: CGPoint(x: 50, y: 226), in: context)
                context.setFillColor(NSColor.red.cgColor)
                context.fill(CGRect(x: 290, y: 130, width: 90, height: 50))
            }),
            (CGRect(x: 0, y: 0, width: 500, height: 330), { _ in })
        ])
        let originalPDF = try XCTUnwrap(PDFDocument(data: original))
        let originalPage = try XCTUnwrap(originalPDF.page(at: 0))
        originalPage.setBounds(CGRect(x: 30, y: 25, width: 375, height: 270), for: .cropBox)
        originalPage.rotation = 90

        let document = try PDFDocumentTranslation(data: XCTUnwrap(originalPDF.dataRepresentation()), sourceLanguage: nil)
        XCTAssertEqual(document.texts, ["Hello from a PDF Another line in the same paragraph"])
        XCTAssertThrowsError(try document.render(translations: []))

        let data = try document.render(translations: ["Переведённый текст документа"])
        let translated = try XCTUnwrap(PDFDocument(data: data))
        let firstPage = try XCTUnwrap(translated.page(at: 0))
        let secondPage = try XCTUnwrap(translated.page(at: 1))
        XCTAssertEqual(translated.pageCount, 2)
        XCTAssertEqual(firstPage.bounds(for: .cropBox).size, CGSize(width: 270, height: 375))
        XCTAssertEqual(secondPage.bounds(for: .cropBox).size, CGSize(width: 500, height: 330))
        XCTAssertEqual(firstPage.string, "Переведённый текст документа")
        XCTAssertTrue(secondPage.string?.isEmpty ?? true)

        let pixel = try sample(firstPage, at: CGPoint(x: 120, y: 80))
        XCTAssertGreaterThan(pixel[0], 240)
        XCTAssertLessThan(pixel[1], 20)
        XCTAssertLessThan(pixel[2], 20)
    }

    func testRecognizesScanAndNativeTextOnTheSamePage() throws {
        let bounds = CGRect(x: 0, y: 0, width: 420, height: 320)
        let scan = try XCTUnwrap(CGContext(
            data: nil, width: 840, height: 640, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        scan.setFillColor(gray: 1, alpha: 1)
        scan.fill(CGRect(x: 0, y: 0, width: 840, height: 640))
        draw("Scanned text for translation", at: CGPoint(x: 75, y: 500), size: 54, in: scan)
        let scanImage = try XCTUnwrap(scan.makeImage())

        let original = try makePDF([(bounds, { context in
            context.draw(scanImage, in: bounds)
            self.draw("Native PDF footer", at: CGPoint(x: 45, y: 35), in: context)
        })])
        let document = try PDFDocumentTranslation(data: original, sourceLanguage: "English")
        XCTAssertEqual(document.texts, ["Scanned text for translation", "Native PDF footer"])

        let translated = try PDFDocumentTranslation(data: document.render(translations: ["Texte traduit", "Pied de page"]),
                                                    sourceLanguage: nil)
        XCTAssertEqual(translated.texts, ["Texte traduit", "Pied de page"])
    }

    func testEmptyPDFReportsNoText() throws {
        let blank = try makePDF([(CGRect(x: 0, y: 0, width: 200, height: 300), { _ in })])
        XCTAssertThrowsError(try PDFDocumentTranslation(data: blank, sourceLanguage: nil)) { error in
            guard case PDFDocumentTranslation.Failure.noText = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    private func makePDF(_ pages: [(CGRect, (CGContext) -> Void)]) throws -> Data {
        let data = NSMutableData()
        let consumer = try XCTUnwrap(CGDataConsumer(data: data as CFMutableData))
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: nil, nil))
        for (var bounds, draw) in pages {
            let mediaBox = Data(bytes: &bounds, count: MemoryLayout<CGRect>.size)
            context.beginPDFPage([kCGPDFContextMediaBox: mediaBox] as CFDictionary)
            draw(context)
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    private func draw(_ string: String, at point: CGPoint, size: CGFloat = 20, in context: CGContext) {
        let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let text = NSAttributedString(string: string, attributes: [.init(kCTFontAttributeName as String): font])
        context.textPosition = point
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
    }

    private func sample(_ page: PDFPage, at point: CGPoint) throws -> [UInt8] {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.translateBy(x: -point.x, y: -point.y)
        page.draw(with: .cropBox, to: context)
        let pixel = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        return [pixel[0], pixel[1], pixel[2]]
    }
}
