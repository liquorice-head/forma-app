import Foundation
import UniformTypeIdentifiers

struct DocumentSource: Equatable, Sendable {
    enum Format: Equatable, Sendable {
        case image, pdf, text(String)

        var keepsFileFormat: Bool { self != .image }
    }

    private enum Input: Equatable, Sendable {
        case file(URL), image(Data)
    }

    private let input: Input
    let format: Format
    let contentType: UTType
    let name: String
    let outputName: String
    var symbol: String { format == .image ? "photo" : "doc.text" }

    static let importTypes: [UTType] = [.image, .pdf, .plainText]
        + TextDocumentTranslation.supportedExtensions.sorted().compactMap { UTType(filenameExtension: $0) }

    init(url: URL) throws {
        guard url.isFileURL else { throw DocumentFailure.unsupported }
        let fileExtension = url.pathExtension.lowercased()
        guard let type = UTType(filenameExtension: fileExtension) else { throw DocumentFailure.unsupported }
        if type.conforms(to: .image) { format = .image }
        else if type == .pdf { format = .pdf }
        else if TextDocumentTranslation.supportedExtensions.contains(fileExtension) { format = .text(fileExtension) }
        else { throw DocumentFailure.unsupported }
        input = .file(url)
        contentType = type
        name = url.lastPathComponent
        outputName = url.deletingPathExtension().lastPathComponent
    }

    init(image: Data, type: UTType) {
        input = .image(image)
        format = .image
        contentType = type
        name = "Изображение"
        outputName = name
    }

    private func readData(at url: URL) throws -> Data {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let file = url.resolvingSymlinksInPath()
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else { throw DocumentFailure.unreadable }
            if let size = values.fileSize, size > Self.maxBytes { throw DocumentFailure.tooLarge }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            return try handle.read(upToCount: Self.maxBytes + 1) ?? Data()
        } catch let error as DocumentFailure { throw error }
        catch { throw DocumentFailure.unreadable }
    }

    private static let maxBytes = 64 * 1024 * 1024

    func read(sourceLanguage: String?) throws -> PreparedDocument {
        let data: Data
        switch input {
        case .file(let url): data = try readData(at: url)
        case .image(let bytes): data = bytes
        }
        guard data.count <= Self.maxBytes else { throw DocumentFailure.tooLarge }
        try Task.checkCancellation()

        let document: PreparedDocument
        do {
            switch format {
            case .image: document = .image(try ImageDocumentTranslation(data: data, sourceLanguage: sourceLanguage))
            case .pdf: document = .pdf(try PDFDocumentTranslation(data: data, sourceLanguage: sourceLanguage))
            case .text(let ext): document = .text(try TextDocumentTranslation(data: data, fileExtension: ext))
            }
        } catch ImageDocumentTranslation.Failure.noRecognizedText { throw DocumentFailure.noText }
        catch PDFDocumentTranslation.Failure.noText { throw DocumentFailure.noText }
        catch is CancellationError { throw CancellationError() }
        catch { throw DocumentFailure.unreadable }
        guard document.texts.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw DocumentFailure.noText
        }
        return document
    }
}

enum DocumentFailure: String, LocalizedError {
    case unsupported = "Этот формат файла не поддерживается."
    case unreadable = "Не удалось прочитать файл. Проверьте, что он открывается и не защищён паролем."
    case tooLarge = "Файл превышает ограничение в 64 МиБ."
    case noText = "В файле не найден текст для перевода."
    case incomplete = "Не удалось перевести все фрагменты файла. Попробуйте ещё раз."
    case output = "Не удалось создать переведённый файл."

    var errorDescription: String? { rawValue }
}

enum PreparedDocument: Sendable {
    case image(ImageDocumentTranslation)
    case pdf(PDFDocumentTranslation)
    case text(TextDocumentTranslation)

    var texts: [String] {
        switch self {
        case .image(let image): [image.text]
        case .pdf(let pdf): pdf.texts
        case .text(let text): text.texts
        }
    }

    func detectLanguage(in texts: [String]) -> String? {
        let sample = texts.prefix(16).map { String($0.prefix(500)) }.joined(separator: "\n")
        return LanguageCatalog.detect(sample).map(LanguageCatalog.label)
    }

    func render(_ translations: [String]) throws -> DocumentResult {
        try Task.checkCancellation()
        do {
            switch self {
            case .image: return .text(translations.joined(separator: "\n\n"))
            case .pdf(let pdf): return .file(try pdf.render(translations: translations))
            case .text(let text): return .file(try text.render(translations: translations))
            }
        } catch is CancellationError { throw CancellationError() }
        catch { throw DocumentFailure.output }
    }
}

enum DocumentResult: Sendable {
    case text(String), file(Data)
}

struct DocumentTranslationBlocks: Sendable {
    struct Block: Codable, Equatable, Sendable {
        let id: Int
        let text: String
    }

    let batches: [[Block]]
    private let parts: [[String]]
    private let count: Int

    init(_ texts: [String]) {
        let parts = texts.map { Self.split($0) }
        var batches: [[Block]] = []
        var batch: [Block] = []
        var bytes = 0
        var id = 0
        for part in parts.joined() where !part.allSatisfy(\.isWhitespace) {
            let size = part.utf8.count
            if !batch.isEmpty && (batch.count == 40 || bytes + size > 9_000) {
                batches.append(batch)
                batch = []; bytes = 0
            }
            batch.append(Block(id: id, text: part.trimmingCharacters(in: .whitespacesAndNewlines)))
            bytes += size
            id += 1
        }
        if !batch.isEmpty { batches.append(batch) }
        self.batches = batches
        self.parts = parts
        count = id
    }

    private static func split(_ text: String) -> [String] {
        var remaining = text[...]
        var parts: [String] = []
        while !remaining.isEmpty {
            var end = remaining.startIndex
            var lastSpace: String.Index?
            var bytes = 0
            while end < remaining.endIndex && bytes < 3_000 {
                let character = remaining[end]
                bytes += String(character).utf8.count
                if character.isWhitespace && bytes >= 1_500 { lastSpace = remaining.index(after: end) }
                remaining.formIndex(after: &end)
            }
            let boundary = end == remaining.endIndex ? end : (lastSpace ?? end)
            parts.append(String(remaining[..<boundary]))
            remaining = remaining[boundary...]
        }
        return parts
    }

    func assemble(_ translations: [Block]) throws -> [String] {
        let ordered = translations.sorted { $0.id < $1.id }
        guard ordered.count == count, ordered.indices.allSatisfy({ index in
            ordered[index].id == index && !ordered[index].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else { throw DocumentFailure.incomplete }
        var index = 0
        return parts.map { segments in
            segments.map { part in
                guard !part.allSatisfy(\.isWhitespace) else { return part }
                let leading = part.prefix(while: \.isWhitespace)
                let trailing = String(part.reversed().prefix(while: \.isWhitespace).reversed())
                let text = ordered[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
                index += 1
                return String(leading) + text + trailing
            }.joined()
        }
    }
}

func runDocumentWork<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
    let work = Task.detached(priority: .userInitiated, operation: operation)
    return try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
}
