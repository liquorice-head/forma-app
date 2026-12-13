import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SourceDocumentEditor: NSViewRepresentable {
    @Binding var text: String
    var onTargeted: (Bool) -> Void
    var onFiles: ([URL]) -> Void
    var onImage: (Data, UTType) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = SourceEditorScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        let editor = SourceDocumentTextView(usingTextLayoutManager: true)
        editor.delegate = context.coordinator
        editor.isRichText = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.isHorizontallyResizable = false
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.heightTracksTextView = false
        editor.setAccessibilityLabel(tr("Исходный текст"))

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 8
        editor.font = .systemFont(ofSize: 19)
        editor.defaultParagraphStyle = paragraph
        editor.typingAttributes = [
            .font: NSFont.systemFont(ofSize: 19),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph
        ]
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? SourceDocumentTextView else { return }
        context.coordinator.text = $text
        editor.onTargeted = onTargeted
        editor.onFiles = onFiles
        editor.onImage = onImage
        if !editor.string.utf16.elementsEqual(text.utf16) {
            editor.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: editor.typingAttributes))
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            if let editor = notification.object as? NSTextView { text.wrappedValue = editor.string }
        }
    }
}

private final class SourceEditorScrollView: NSScrollView {
    override func tile() {
        super.tile()
        guard let editor = documentView as? NSTextView else { return }
        let height = contentView.bounds.height
        if editor.minSize.height != height { editor.minSize = NSSize(width: 0, height: height) }
        if editor.frame.size.height < height || editor.frame.size.width != contentSize.width {
            editor.setFrameSize(NSSize(width: contentSize.width, height: max(editor.frame.size.height, height)))
        }
    }
}

private final class SourceDocumentTextView: NSTextView {
    var onTargeted: ((Bool) -> Void)?
    var onFiles: (([URL]) -> Void)?
    var onImage: ((Data, UTType) -> Void)?

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        super.acceptableDragTypes + [.fileURL, .png, .tiff, .init(UTType.jpeg.identifier), .init(UTType.heic.identifier)]
    }

    private func imageType(in pasteboard: NSPasteboard) -> NSPasteboard.PasteboardType? {
        pasteboard.types?.first { UTType($0.rawValue)?.conforms(to: .image) == true }
    }

    private func accepts(_ sender: any NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        return pasteboard.types?.contains(.fileURL) == true || imageType(in: pasteboard) != nil
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard accepts(sender) else { return super.draggingEntered(sender) }
        onTargeted?(true)
        return .copy
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        accepts(sender) ? .copy : super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onTargeted?(false)
        if sender.map(accepts) != true { super.draggingExited(sender) }
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        accepts(sender) || super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard accepts(sender) else { return super.performDragOperation(sender) }
        onTargeted?(false)
        let pasteboard = sender.draggingPasteboard
        if pasteboard.types?.contains(.fileURL) == true {
            let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            onFiles?(urls)
            return !urls.isEmpty
        }
        guard let type = imageType(in: pasteboard), let contentType = UTType(type.rawValue),
              let data = pasteboard.data(forType: type) else { return false }
        onImage?(data, contentType)
        return true
    }
}
