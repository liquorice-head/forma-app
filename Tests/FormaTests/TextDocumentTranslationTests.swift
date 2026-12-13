import Foundation
import Testing
@testable import Forma

struct TextDocumentTranslationTests {
    @Test func plainTextPreservesEncodingWhitespaceAndOriginalLineEndings() throws {
        let mark = Data([0xFF, 0xFE])
        let source = "  Hello\r\n\r\nWorld\t\n123"
        let original = try mark + #require(source.data(using: .utf16LittleEndian))
        let document = try TextDocumentTranslation(data: original, fileExtension: "TXT")
        #expect(document.texts == ["Hello", "World"])

        let rendered = try document.render(translations: ["Привет", "Мир"])
        #expect(rendered.starts(with: mark))
        #expect(String(data: rendered.dropFirst(2), encoding: .utf16LittleEndian) == "  Привет\r\n\r\nМир\t\n123")
        #expect(throws: (any Error).self) { try document.render(translations: ["Привет"]) }
    }

    @Test func markdownKeepsSyntaxTargetsAndCodeOutsideTranslation() throws {
        let source = """
        ---
        title: Keep original metadata
        ---
        # Heading
        - [Account](https://example.com/form?a=1) and **settings** with `run(code)`
        [Reference][alias]
        [alias]: https://example.org

        ```swift
        print("Keep this source")
        ```
        See <https://example.net> or https://example.com/help
        """
        let document = try TextDocumentTranslation(data: Data(source.utf8), fileExtension: "md")
        #expect(document.texts == ["Heading", "Account", "and", "settings", "with", "Reference", "See", "or"])

        let rendered = try document.render(translations: ["Titre", "Compte", "et", "réglages", "avec", "Référence", "Voir", "ou"])
        #expect(String(decoding: rendered, as: UTF8.self) == """
        ---
        title: Keep original metadata
        ---
        # Titre
        - [Compte](https://example.com/form?a=1) et **réglages** avec `run(code)`
        [Référence][alias]
        [alias]: https://example.org

        ```swift
        print("Keep this source")
        ```
        Voir <https://example.net> ou https://example.com/help
        """)
    }

    @Test func wordUpdatesTextAndKeepsFormattingLinksTablesAndPackageMembers() throws {
        try withFixtureDirectory { directory in
            let main = """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"
              xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
              <w:body>
                <w:p><w:pPr><w:pStyle w:val="Title"/></w:pPr><w:r><w:rPr><w:b/></w:rPr><w:t>Hello</w:t></w:r><w:r><w:t xml:space="preserve"> world</w:t></w:r></w:p>
                <w:p><w:r><w:t xml:space="preserve">Learn more </w:t></w:r><w:hyperlink r:id="rId5"><w:r><w:t>here</w:t></w:r></w:hyperlink></w:p>
                <w:tbl><w:tr><w:tc><w:p><w:r><w:t>Table cell</w:t></w:r></w:p></w:tc></w:tr></w:tbl>
              </w:body>
            </w:document>
            """
            let header = #"<w:hdr xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:p><w:r><w:t>Page header</w:t></w:r></w:p></w:hdr>"#
            let media = Data([0x89, 0x50, 0x4E, 0x47])
            let styles = Data(#"<w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"/>"#.utf8)
            let archive = try fixture([
                "word/document.xml": Data(main.utf8),
                "word/header1.xml": Data(header.utf8),
                "word/media/image.png": media,
                "word/styles.xml": styles
            ], in: directory)
            let document = try TextDocumentTranslation(data: archive, fileExtension: "docx")
            #expect(document.texts == ["Hello world", "Learn more", "here", "Table cell", "Page header"])

            let output = try document.render(translations: ["Salut monde", "Lire la suite", "ici", "Cellule", "En-tête"])
            let reloaded = try TextDocumentTranslation(data: output, fileExtension: "docx")
            #expect(reloaded.texts == ["Salut monde", "Lire la suite", "ici", "Cellule", "En-tête"])
            let url = directory.appending(path: "output.docx")
            try output.write(to: url)
            let xml = try unzip("word/document.xml", from: url)
            let rendered = try XMLDocument(data: xml, options: [])
            let title = try rendered.nodes(forXPath: "//*[local-name()='pStyle']")
            let bold = try rendered.nodes(forXPath: "//*[local-name()='b']")
            let hyperlink = try rendered.nodes(forXPath: "//*[local-name()='hyperlink']")
            #expect(title.count == 1)
            #expect(bold.count == 1)
            #expect(hyperlink.first?.stringValue == "ici")
            #expect((hyperlink.first as? XMLElement)?.attribute(forName: "r:id")?.stringValue == "rId5")
            #expect(try unzip("word/media/image.png", from: url) == media)
            #expect(try unzip("word/styles.xml", from: url) == styles)
        }
    }

    @Test func wordRejectsDTDBeforeParsing() throws {
        try withFixtureDirectory { directory in
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE w:document [<!ENTITY secret SYSTEM "file:///etc/hosts">]>
            <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:p><w:r><w:t>&secret;</w:t></w:r></w:p></w:document>
            """
            let archive = try fixture(["word/document.xml": Data(xml.utf8)], in: directory)
            #expect(throws: (any Error).self) { try TextDocumentTranslation(data: archive, fileExtension: "docx") }
        }
    }

    private func withFixtureDirectory(_ test: (URL) throws -> Void) throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appending(path: "Forma-Word-Test-\(UUID().uuidString)")
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: directory) }
        try test(directory)
    }

    private func fixture(_ parts: [String: Data], in directory: URL) throws -> Data {
        for (path, data) in parts {
            let url = directory.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        let archive = directory.appending(path: "fixture.docx")
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-q", archive.path] + parts.keys.sorted()
        zip.currentDirectoryURL = directory
        try zip.run()
        zip.waitUntilExit()
        try #require(zip.terminationStatus == 0)
        return try Data(contentsOf: archive)
    }

    private func unzip(_ member: String, from archive: URL) throws -> Data {
        let unzip = Process()
        let pipe = Pipe()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-p", archive.path, member]
        unzip.standardOutput = pipe
        try unzip.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        unzip.waitUntilExit()
        try #require(unzip.terminationStatus == 0)
        return output
    }
}
