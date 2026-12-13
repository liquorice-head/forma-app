import Foundation
import Testing
@testable import Forma

struct DocumentTranslationTests {
    @Test func reassemblesChunksAndPreservesSeparators() throws {
        let large = String(repeating: "Hello world. ", count: 1_000)
        let originals = ["  First paragraph\r\n", large, "\n\n", "Last paragraph"]
        let document = DocumentTranslationBlocks(originals)
        #expect(document.batches.count > 1)
        let replies = document.batches.flatMap { $0 }.reversed().map { block in
            DocumentTranslationBlocks.Block(id: block.id, text: block.text)
        }
        #expect(try document.assemble(replies) == originals)
    }

    @Test func rejectsMissingDuplicateAndBlankTranslations() {
        let document = DocumentTranslationBlocks(["Before", "After"])
        let first = DocumentTranslationBlocks.Block(id: 0, text: "Avant")
        let blank = DocumentTranslationBlocks.Block(id: 1, text: " \n ")
        for replies in [[first], [first, first], [first, blank]] {
            #expect(throws: DocumentFailure.incomplete) { try document.assemble(replies) }
        }
    }

    @Test func readsAndRebuildsFileInItsOriginalFormat() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".TXT")
        try Data("Hello world.\n\nSecond paragraph.\n".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try DocumentSource(url: url)
        #expect(source.format == .text("txt"))
        let document = try source.read(sourceLanguage: nil)
        let translations = ["Bonjour le monde.", "Deuxième paragraphe."]
        guard case .file(let data) = try document.render(translations) else {
            Issue.record("File input did not produce a file")
            return
        }
        #expect(String(decoding: data, as: UTF8.self) == "Bonjour le monde.\n\nDeuxième paragraphe.\n")
    }

    @Test func classifiesImagesAndRejectsUnsupportedInputs() throws {
        let image = try DocumentSource(url: URL(fileURLWithPath: "/tmp/screenshot.PNG"))
        #expect(image.format == .image)
        #expect(!image.format.keepsFileFormat)
        #expect(throws: DocumentFailure.unsupported) { try DocumentSource(url: URL(fileURLWithPath: "/tmp/sheet.xlsx")) }
        #expect(throws: DocumentFailure.unsupported) { try DocumentSource(url: URL(string: "https://example.com/report.pdf")!) }
    }
}
