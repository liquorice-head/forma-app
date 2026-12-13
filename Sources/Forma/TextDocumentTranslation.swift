import Foundation

struct TextDocumentTranslation: Sendable {
    static let supportedExtensions: Set<String> = ["txt", "md", "markdown", "docx"]

    private enum Content: Sendable {
        case plain(PlainDocument)
        case word(WordDocument)
    }

    private let content: Content
    let texts: [String]

    init(data: Data, fileExtension: String) throws {
        switch fileExtension.lowercased() {
        case "txt", "md", "markdown":
            let document = try PlainDocument(data: data, markdown: fileExtension.lowercased() != "txt")
            content = .plain(document)
            texts = document.texts
        case "docx":
            let document = try WordDocument(data: data)
            content = .word(document)
            texts = document.texts
        default:
            throw TextDocumentError.unsupportedFormat
        }
    }

    func render(translations: [String]) throws -> Data {
        guard translations.count == texts.count else { throw TextDocumentError.invalidTranslations }
        switch content {
        case .plain(let document):
            return try document.render(translations: translations)
        case .word(let document):
            return try document.render(translations: translations)
        }
    }
}

private enum TextDocumentError: Error {
    case unsupportedFormat
    case invalidText
    case invalidTranslations
    case invalidWordDocument
    case archiveFailed
    case archiveLimitExceeded
}

private struct DocumentText: Sendable {
    let value: String
    let prefix: String
    let suffix: String

    init?(_ source: String) {
        guard source.unicodeScalars.contains(where: CharacterSet.letters.contains),
              let start = source.firstIndex(where: { !$0.isWhitespace }),
              let last = source.lastIndex(where: { !$0.isWhitespace }) else { return nil }
        let end = source.index(after: last)
        value = String(source[start..<end])
        prefix = String(source[..<start])
        suffix = String(source[end...])
    }

    func replacing(with translation: String) -> String {
        prefix + translation.trimmingCharacters(in: .whitespacesAndNewlines) + suffix
    }
}

private struct DocumentEncoding: Sendable {
    private let encoding: String.Encoding
    private let byteOrderMark: Data
    let text: String

    init(data: Data) throws {
        let knownEncodings: [([UInt8], String.Encoding)] = [
            ([0x00, 0x00, 0xFE, 0xFF], .utf32BigEndian),
            ([0xFF, 0xFE, 0x00, 0x00], .utf32LittleEndian),
            ([0xEF, 0xBB, 0xBF], .utf8),
            ([0xFE, 0xFF], .utf16BigEndian),
            ([0xFF, 0xFE], .utf16LittleEndian)
        ]
        let format = knownEncodings.first { data.starts(with: $0.0) } ?? ([], .utf8)
        guard let decoded = String(data: data.dropFirst(format.0.count), encoding: format.1),
              !decoded.contains("\0") else { throw TextDocumentError.invalidText }
        encoding = format.1
        byteOrderMark = Data(format.0)
        text = decoded
    }

    func encode(_ text: String) throws -> Data {
        guard let bytes = text.data(using: encoding) else { throw TextDocumentError.invalidText }
        return byteOrderMark + bytes
    }
}

private struct PlainDocument: Sendable {
    private enum Piece: Sendable {
        case literal(String)
        case text(DocumentText)
    }

    private let encoding: DocumentEncoding
    private let pieces: [Piece]
    let texts: [String]

    // Inline URLs, code, and delimiters stay local even with a promptless translator.
    private static let markdownTokens = #"(?<!`)(`+)(?!`).*?(?<!`)\1(?!`)|\[[^\]]+\]\[\]|(?<=\])\((?:\\.|[^()\\]|\([^()]*\))*\)|(?<=\])\[[^\]]*\]|<[^>]*>|(?i:\b(?:https?://|mailto:|www\.)[^\s<>\]\)]+)|&(?:#[0-9]+|#x[0-9a-fA-F]+|[A-Za-z][A-Za-z0-9]+);|\\[[:punct:]]|\b[\p{L}\p{N}]+(?:_[\p{L}\p{N}]+)+\b|[\[\]]|[*_~|]+|!(?=\[)"#
    private static let markdownPrefix = #"^[ \t]*(?:(?:#{1,6}|>|[-+*]|[0-9]+[.)])[ \t]+)+"#
    private static let markdownReference = #"^[ ]{0,3}\[[^\]]+\]:"#

    init(data: Data, markdown: Bool) throws {
        let encoding = try DocumentEncoding(data: data)
        self.encoding = encoding
        var source = encoding.text[...]
        var pieces: [Piece] = []
        let patterns = try markdown ? [NSRegularExpression(pattern: Self.markdownPrefix), NSRegularExpression(pattern: Self.markdownTokens)] : []

        func appendText(_ value: String) {
            if let text = DocumentText(value) {
                pieces.append(.text(text))
            } else if !value.isEmpty {
                pieces.append(.literal(value))
            }
        }

        if markdown, let end = Self.frontMatterEnd(in: source) {
            pieces.append(.literal(String(source[..<end])))
            source = source[end...]
        }

        var fence: (character: Character, count: Int)?
        while !source.isEmpty {
            try Task.checkCancellation()
            let end = source.firstIndex(where: \.isNewline) ?? source.endIndex
            let line = String(source[..<end])
            let next = end == source.endIndex ? end : source.index(after: end)
            let lineBreak = String(source[end..<next])
            source = source[next...]

            if markdown {
                if let activeFence = fence {
                    if let marker = Self.fenceMarker(in: line), marker.character == activeFence.character,
                       marker.count >= activeFence.count, marker.tail.allSatisfy(\.isWhitespace) {
                        fence = nil
                    }
                    pieces.append(.literal(line))
                } else if let marker = Self.fenceMarker(in: line) {
                    fence = (marker.character, marker.count)
                    pieces.append(.literal(line))
                } else if line.hasPrefix("    ") || line.hasPrefix("\t") ||
                            line.range(of: Self.markdownReference, options: .regularExpression) != nil {
                    pieces.append(.literal(line))
                } else {
                    let lineRange = NSRange(line.startIndex..<line.endIndex, in: line)
                    let prefixEnd = patterns[0].firstMatch(in: line, range: lineRange)
                        .flatMap { Range($0.range, in: line)?.upperBound } ?? line.startIndex
                    if prefixEnd != line.startIndex { pieces.append(.literal(String(line[..<prefixEnd]))) }
                    let contentRange = NSRange(prefixEnd..<line.endIndex, in: line)
                    var offset = prefixEnd
                    for match in patterns[1].matches(in: line, range: contentRange) {
                        guard let range = Range(match.range, in: line) else { continue }
                        appendText(String(line[offset..<range.lowerBound]))
                        pieces.append(.literal(String(line[range])))
                        offset = range.upperBound
                    }
                    appendText(String(line[offset...]))
                }
            } else {
                appendText(line)
            }
            if !lineBreak.isEmpty { pieces.append(.literal(lineBreak)) }
        }

        self.pieces = pieces
        texts = pieces.compactMap { piece in
            if case .text(let text) = piece { return text.value }
            return nil
        }
    }

    func render(translations: [String]) throws -> Data {
        var index = 0
        var result = ""
        for piece in pieces {
            switch piece {
            case .literal(let value):
                result.append(value)
            case .text(let source):
                result.append(source.replacing(with: translations[index]))
                index += 1
            }
        }
        return try encoding.encode(result)
    }

    private static func frontMatterEnd(in source: Substring) -> String.Index? {
        guard let frontLineEnd = source.firstIndex(where: \.isNewline), source[..<frontLineEnd] == "---" else { return nil }
        var rest = source[source.index(after: frontLineEnd)...]
        while !rest.isEmpty {
            let end = rest.firstIndex(where: \.isNewline) ?? rest.endIndex
            let next = end == rest.endIndex ? end : rest.index(after: end)
            if rest[..<end] == "---" || rest[..<end] == "..." { return next }
            rest = rest[next...]
        }
        return nil
    }

    private static func fenceMarker(in line: String) -> (character: Character, count: Int, tail: Substring)? {
        let indentation = line.prefix { $0 == " " }
        let rest = line[indentation.endIndex...]
        guard indentation.count <= 3, let first = rest.first, first == "`" || first == "~" else { return nil }
        let marker = rest.prefix { $0 == first }
        guard marker.count >= 3 else { return nil }
        return (first, marker.count, rest[marker.endIndex...])
    }
}

private struct WordDocument: Sendable {
    private struct Part: Sendable {
        let path: String
        let data: Data
        let translationRange: Range<Int>
    }

    private struct Group {
        let runs: [XMLElement]
        let text: DocumentText
    }

    private static let mainPart = "word/document.xml"
    private static let wordNamespaces: Set<String> = [
        "http://schemas.openxmlformats.org/wordprocessingml/2006/main",
        "http://purl.oclc.org/ooxml/wordprocessingml/main"
    ]
    private static let archiveDirectoryLimit = 1_000_000
    private static let combinedXMLLimit = 24_000_000

    private let original: Data
    private let parts: [Part]
    let texts: [String]

    init(data: Data) throws {
        original = data
        (parts, texts) = try Self.withArchive(data) { archive, directory in
            let catalog = try Self.archiveCommand(
                "/usr/bin/unzip", arguments: ["-Z", "-1", archive.path], in: directory, outputLimit: Self.archiveDirectoryLimit
            )
            let parts = String(decoding: catalog, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
            let otherPart = #"^word/(?:header[0-9]+|footer[0-9]+|footnotes|endnotes)\.xml$"#
            let mainParts = parts.filter { $0 == Self.mainPart }
            let otherParts = parts.filter { $0.range(of: otherPart, options: .regularExpression) != nil }.sorted()
            guard mainParts.count == 1, Set(otherParts).count == otherParts.count, otherParts.count <= 128 else {
                throw TextDocumentError.invalidWordDocument
            }

            var totalBytes = 0
            var documentParts: [Part] = []
            var texts: [String] = []
            for path in mainParts + otherParts {
                try Task.checkCancellation()
                let xml = try Self.archiveCommand(
                    "/usr/bin/unzip", arguments: ["-p", archive.path, path], in: directory,
                    outputLimit: Self.combinedXMLLimit - totalBytes
                )
                totalBytes += xml.count
                let document = try Self.xmlDocument(from: xml)
                let translated = Self.translatableGroups(in: document).map(\.text.value)
                if !translated.isEmpty {
                    documentParts.append(Part(path: path, data: xml, translationRange: texts.count..<(texts.count + translated.count)))
                    texts.append(contentsOf: translated)
                }
            }
            return (documentParts, texts)
        }
    }

    func render(translations: [String]) throws -> Data {
        guard !parts.isEmpty else { return original }
        return try Self.withArchive(original) { archive, directory in
            let wordDirectory = directory.appending(path: "word", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: wordDirectory, withIntermediateDirectories: false)
            for part in parts {
                try Task.checkCancellation()
                let document = try Self.xmlDocument(from: part.data)
                let groups = Self.translatableGroups(in: document)
                for (group, translation) in zip(groups, translations[part.translationRange]) {
                    let sourceRuns = group.runs.map { $0.stringValue ?? "" }
                    let replacement = group.text.replacing(with: translation)
                    if replacement == sourceRuns.joined() { continue }
                    let values = Self.divide(replacement, across: sourceRuns)
                    for (run, value) in zip(group.runs, values) {
                        run.stringValue = value
                        if value.first?.isWhitespace == true || value.last?.isWhitespace == true {
                            if let xmlSpace = run.attribute(forName: "xml:space") {
                                xmlSpace.stringValue = "preserve"
                            } else {
                                run.addAttribute(XMLNode.attribute(withName: "xml:space", stringValue: "preserve") as! XMLNode)
                            }
                        }
                    }
                }
                try document.xmlData.write(to: directory.appending(path: part.path))
            }
            _ = try Self.archiveCommand(
                "/usr/bin/zip", arguments: ["-q", "-X", archive.path] + parts.map(\.path), in: directory, outputLimit: 1024
            )
            return try Data(contentsOf: archive)
        }
    }

    private static func xmlDocument(from data: Data) throws -> XMLDocument {
        // Reject DTDs before parsing, including in documents with a Unicode byte-order mark.
        let text = try DocumentEncoding(data: data).text
        guard !text.contains("<!DOCTYPE") else { throw TextDocumentError.invalidWordDocument }
        return try XMLDocument(data: data, options: [.nodePreserveAll, .nodeLoadExternalEntitiesNever])
    }

    private static func translatableGroups(in document: XMLDocument) -> [Group] {
        guard let root = document.rootElement() else { return [] }
        var groups: [Group] = []

        func visit(_ element: XMLElement) {
            let name = wordName(of: element)
            if name == "del" || name == "moveFrom" { return }
            if name == "p" { groups.append(contentsOf: paragraphGroups(in: element)) }
            for case let child as XMLElement in element.children ?? [] { visit(child) }
        }

        visit(root)
        return groups
    }

    private static func paragraphGroups(in paragraph: XMLElement) -> [Group] {
        var groups: [Group] = []
        var runs: [XMLElement] = []
        let separators: Set<String> = ["tab", "br", "cr", "drawing", "object", "pict", "fldChar", "instrText", "sym"]

        func flush() {
            if let text = DocumentText(runs.compactMap(\.stringValue).joined()) {
                groups.append(Group(runs: runs, text: text))
            }
            runs.removeAll(keepingCapacity: true)
        }

        func collect(_ element: XMLElement) {
            if let name = wordName(of: element) {
                if name == "t" {
                    runs.append(element)
                    return
                }
                if name == "p" || name == "del" || name == "moveFrom" { return }
                if separators.contains(name) {
                    flush()
                    return
                }
                if name == "hyperlink" { flush() }
                for case let child as XMLElement in element.children ?? [] { collect(child) }
                if name == "hyperlink" { flush() }
            } else {
                for case let child as XMLElement in element.children ?? [] { collect(child) }
            }
        }

        for case let child as XMLElement in paragraph.children ?? [] { collect(child) }
        flush()
        return groups
    }

    private static func wordName(of element: XMLElement) -> String? {
        guard let namespace = element.uri, wordNamespaces.contains(namespace) else { return nil }
        return element.localName
    }

    private static func divide(_ translation: String, across source: [String]) -> [String] {
        guard source.count > 1 else { return [translation] }
        let lengths = source.map(\.count)
        let sourceLength = lengths.reduce(0, +)
        let translated = Array(translation)
        var breaks = [0]
        for index in translated.indices where index > 0 && (translated[index - 1].isWhitespace || translated[index].isWhitespace) {
            breaks.append(index)
        }
        breaks.append(translated.count)
        let hasInteriorBreaks = breaks.count > 2
        var sourceOffset = 0
        var previous = 0
        var breakIndex = 0
        var values: [String] = []

        for length in lengths.dropLast() {
            sourceOffset += length
            let approximate = Int((Double(sourceOffset) / Double(sourceLength) * Double(translated.count)).rounded())
            if hasInteriorBreaks {
                while breakIndex + 1 < breaks.count && breaks[breakIndex + 1] <= approximate { breakIndex += 1 }
            }
            let nearby = hasInteriorBreaks && breakIndex + 1 < breaks.count ? breaks[breakIndex + 1] : approximate
            let offset = hasInteriorBreaks && approximate - breaks[breakIndex] <= nearby - approximate ? breaks[breakIndex] : nearby
            let end = max(previous, offset)
            values.append(String(translated[previous..<end]))
            previous = end
        }
        values.append(String(translated[previous...]))
        return values
    }

    private static func withArchive<Result>(_ data: Data, work: (URL, URL) throws -> Result) throws -> Result {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appending(path: "Forma-\(UUID().uuidString)", directoryHint: .isDirectory)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let archive = directory.appending(path: "document.docx")
        try data.write(to: archive)
        return try work(archive, directory)
    }

    private static func archiveCommand(_ executable: String, arguments: [String], in directory: URL, outputLimit: Int) throws -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.environment = ["LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()

        defer {
            try? pipe.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }

        var output = Data()
        while let chunk = try pipe.fileHandleForReading.read(upToCount: 65_536), !chunk.isEmpty {
            try Task.checkCancellation()
            guard chunk.count <= outputLimit - output.count else { throw TextDocumentError.archiveLimitExceeded }
            output.append(chunk)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw TextDocumentError.archiveFailed }
        return output
    }
}
