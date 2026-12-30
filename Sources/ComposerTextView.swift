import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ComposerDroppedImage {
    let data: Data
    let mimeType: String
    let filename: String
}

/// Plain-text editor for the skeet composer. Drops go to attachments instead
/// of into the text, and the default bottom inset is turned off.
struct ComposerTextView: NSViewRepresentable {
    @Binding var text: String
    let focusRequest: UUID
    @Binding var isDropTargeted: Bool
    let onDropURLs: ([URL]) -> Void
    let onDropImages: ([ComposerDroppedImage]) -> Void
    let onCommandReturn: () -> Void
    var onCursorChange: ((Int) -> Void)? = nil
    var selectedLocation: Int? = nil
    var mentionRange: NSRange? = nil
    var isMentionMenuVisible: Bool = false
    var onMentionMove: ((Int) -> Void)? = nil
    var onMentionSelect: (() -> Void)? = nil
    var onMentionDismiss: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> ComposerScrollView {
        let scrollView = ComposerScrollView()
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        let textView = ComposerNSTextView()
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 5, height: 4)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: scrollView.contentSize.width,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = true
        textView.registerForDraggedTypes([
            .fileURL,
            .png,
            .tiff,
            .pdf,
            NSPasteboard.PasteboardType("public.image"),
            NSPasteboard.PasteboardType("public.file-url")
        ])
        textView.delegate = context.coordinator
        textView.string = text
        applyAppearance(to: textView)

        textView.onDropURLs = { urls in
            context.coordinator.onDropURLs?(urls)
        }
        textView.onDropImages = { images in
            context.coordinator.onDropImages?(images)
        }
        textView.onDragTargetChanged = { targeted in
            context.coordinator.onDragTargetChanged?(targeted)
        }
        textView.onCommandReturn = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onCommandReturn()
        }
        textView.isMentionMenuVisible = { [weak coordinator = context.coordinator] in
            coordinator?.parent.isMentionMenuVisible ?? false
        }
        textView.onMentionMove = { [weak coordinator = context.coordinator] delta in
            coordinator?.parent.onMentionMove?(delta)
        }
        textView.onMentionSelect = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onMentionSelect?()
        }
        textView.onMentionDismiss = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onMentionDismiss?()
        }

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.scrollView = scrollView
        context.coordinator.onDropURLs = onDropURLs
        context.coordinator.onDropImages = onDropImages
        context.coordinator.onDragTargetChanged = { targeted in
            isDropTargeted = targeted
        }

        DispatchQueue.main.async {
            context.coordinator.updateContentHeight()
            textView.window?.makeFirstResponder(textView)
        }
        return scrollView
    }

    func updateNSView(_ scrollView: ComposerScrollView, context: Context) {
        guard let textView = context.coordinator.textView else { return }
        context.coordinator.parent = self
        context.coordinator.scrollView = scrollView
        context.coordinator.onDropURLs = onDropURLs
        context.coordinator.onDropImages = onDropImages
        context.coordinator.onDragTargetChanged = { targeted in
            isDropTargeted = targeted
        }
        textView.onCommandReturn = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onCommandReturn()
        }

        // Appearance is set once in makeNSView. Reapplying it here resets
        // NSTextView character attributes on every SwiftUI update.

        let width = scrollView.contentSize.width
        if width > 0, let container = textView.textContainer,
           container.containerSize.width != width {
            container.containerSize = NSSize(
                width: width,
                height: CGFloat.greatestFiniteMagnitude
            )
        }

        if textView.string != text {
            textView.string = text
            let location = selectedLocation ?? (text as NSString).length
            let clamped = min(max(0, location), (text as NSString).length)
            textView.setSelectedRange(NSRange(location: clamped, length: 0))
        }

        context.coordinator.applyMentionStyling(range: mentionRange)
        context.coordinator.updateContentHeight()

        if focusRequest != context.coordinator.lastFocusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }
    }

    private func applyAppearance(to textView: NSTextView) {
        textView.font = NSFont(name: "Inter-Regular", size: 18)
            ?? NSFont.systemFont(ofSize: 18)
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        weak var textView: ComposerNSTextView?
        weak var scrollView: ComposerScrollView?
        var onDropURLs: (([URL]) -> Void)?
        var onDropImages: (([ComposerDroppedImage]) -> Void)?
        var onDragTargetChanged: ((Bool) -> Void)?
        var lastFocusRequest: UUID?
        var lastStyledText: String?
        var lastStyledRangeLocation: Int?
        var lastStyledRangeLength: Int?
        var lastReportedCursor: Int?

        init(parent: ComposerTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            if parent.text != textView.string {
                parent.text = textView.string
            }
            updateContentHeight()
            applyMentionStyling(range: parent.mentionRange)
            let cursor = textView.selectedRange().location
            lastReportedCursor = cursor
            parent.onCursorChange?(cursor)
        }

        func applyMentionStyling(range: NSRange?) {
            guard let textView, let storage = textView.textStorage else { return }
            let full = NSRange(location: 0, length: storage.length)
            guard full.length > 0 else {
                lastStyledText = ""
                lastStyledRangeLocation = nil
                lastStyledRangeLength = nil
                return
            }
            // updateNSView runs on every parent state change. Editing text
            // storage here restarts the mention search in a loop.
            if lastStyledText == storage.string,
               lastStyledRangeLocation == range?.location,
               lastStyledRangeLength == range?.length {
                return
            }
            lastStyledText = storage.string
            lastStyledRangeLocation = range?.location
            lastStyledRangeLength = range?.length

            // Do not read the color back from the text view. With the cursor
            // inside a mention, textColor reports the accent instead of the body color.
            let normal = NSColor.labelColor
            let accent = NSColor(Theme.accent)
            storage.beginEditing()
            storage.addAttribute(.foregroundColor, value: normal, range: full)

            let text = storage.string as NSString
            let pattern = "(^|[\\s\\(>])@[A-Za-z0-9_-]+(?:\\.[A-Za-z0-9_-]+)*"
            if let regex = try? NSRegularExpression(pattern: pattern) {
                for match in regex.matches(in: storage.string, range: full) {
                    var matchRange = match.range
                    if matchRange.length > 0,
                       text.substring(with: NSRange(location: matchRange.location, length: 1)) != "@" {
                        matchRange = NSRange(
                            location: matchRange.location + 1,
                            length: matchRange.length - 1
                        )
                    }
                    if matchRange.length > 1, NSMaxRange(matchRange) <= storage.length {
                        storage.addAttribute(.foregroundColor, value: accent, range: matchRange)
                    }
                }
            }
            if let range, range.location >= 0, range.length > 0,
               NSMaxRange(range) <= storage.length {
                storage.addAttribute(.foregroundColor, value: accent, range: range)
            }
            storage.endEditing()
            textView.typingAttributes[.foregroundColor] = normal
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            let cursor = textView.selectedRange().location
            guard cursor != lastReportedCursor else { return }
            lastReportedCursor = cursor
            parent.onCursorChange?(cursor)
        }

        func updateContentHeight() {
            guard let textView = textView,
                  let scrollView = scrollView,
                  let layoutManager = textView.layoutManager,
                  let container = textView.textContainer else { return }

            let width = scrollView.contentSize.width
            if width > 0, container.containerSize.width != width {
                container.containerSize = NSSize(
                    width: width,
                    height: CGFloat.greatestFiniteMagnitude
                )
            }

            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container).height
            let insets = textView.textContainerInset.height * 2
            let measured = ceil(used + insets)

            // Starts around 2 lines, grows with content up to a cap.
            let minHeight: CGFloat = 56
            let maxHeight: CGFloat = 320
            let target = max(minHeight, min(maxHeight, measured + 2))

            if abs(scrollView.contentHeight - target) > 0.5 {
                scrollView.contentHeight = target
                scrollView.invalidateIntrinsicContentSize()
            }

            scrollView.hasVerticalScroller = measured + insets > maxHeight
        }
    }
}

final class ComposerScrollView: NSScrollView {
    var contentHeight: CGFloat = 56 {
        didSet { invalidateIntrinsicContentSize() }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: contentHeight)
    }
}

final class ComposerNSTextView: NSTextView {
    var onDropURLs: (([URL]) -> Void)?
    var onDropImages: (([ComposerDroppedImage]) -> Void)?
    var onDragTargetChanged: ((Bool) -> Void)?
    var onCommandReturn: (() -> Void)?
    var isMentionMenuVisible: (() -> Bool)?
    var onMentionMove: ((Int) -> Void)?
    var onMentionSelect: (() -> Void)?
    var onMentionDismiss: (() -> Void)?

    private var isDropTargeted = false

    /// Keep the system's text items (suggestions, formatting) and add the
    /// composer's own buttons, Skeet (send) and Save as Draft, after them. They
    /// are added directly instead of through `.otherItemsProxy`, which did
    /// not bring in the app bar's Skeet button.
    override func makeTouchBar() -> NSTouchBar? {
        let touchBar = super.makeTouchBar() ?? NSTouchBar()
        var identifiers = touchBar.defaultItemIdentifiers.filter { $0 != .otherItemsProxy }
        // Items given as templates need no delegate, so this works whatever
        // delegate AppKit gave the text view's bar.
        for identifier in TouchBarController.composerIdentifiers {
            if let item = TouchBarController.shared?.makeComposerItem(identifier) {
                touchBar.templateItems.insert(item)
            }
            identifiers.append(identifier)
        }
        touchBar.defaultItemIdentifiers = identifiers
        return touchBar
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isCommand = flags.contains(.command)
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        if isReturn, isCommand {
            onCommandReturn?()
            return
        }

        if isCommand,
           event.charactersIgnoringModifiers?.lowercased() == "v",
           handlePasteboardAttachments(NSPasteboard.general) {
            return
        }

        if isMentionMenuVisible?() == true,
           !isCommand, !flags.contains(.option), !flags.contains(.control) {
            switch event.keyCode {
            case 125: // down arrow
                onMentionMove?(1)
                return
            case 126: // up arrow
                onMentionMove?(-1)
                return
            case 48, 36, 76: // tab, return, keypad enter
                onMentionSelect?()
                return
            case 53: // escape
                onMentionDismiss?()
                return
            default:
                break
            }
        }

        super.keyDown(with: event)
    }

    override func paste(_ sender: Any?) {
        if handlePasteboardAttachments(NSPasteboard.general) {
            return
        }
        super.paste(sender)
    }

    override func pasteAsPlainText(_ sender: Any?) {
        if handlePasteboardAttachments(NSPasteboard.general) {
            return
        }
        super.pasteAsPlainText(sender)
    }

    private func handlePasteboardAttachments(_ pasteboard: NSPasteboard) -> Bool {
        let urls = (pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) ?? [])
            .compactMap { $0 as? URL }
            .filter { $0.isFileURL }

        if !urls.isEmpty {
            onDropURLs?(urls)
            return true
        }

        let images = imagePayloads(from: pasteboard)
        if !images.isEmpty {
            onDropImages?(images)
            return true
        }

        return false
    }

    private func imagePayloads(from pasteboard: NSPasteboard) -> [ComposerDroppedImage] {
        var images: [ComposerDroppedImage] = []

        for item in pasteboard.pasteboardItems ?? [] {
            for type in item.types {
                guard let utType = UTType(type.rawValue),
                      utType.conforms(to: .image),
                      let data = item.data(forType: type) else {
                    continue
                }

                let mimeType = utType.preferredMIMEType
                    ?? ComposeMedia.mimeType(for: data)
                    ?? "image/jpeg"
                let ext = utType.preferredFilenameExtension ?? "png"
                images.append(
                    ComposerDroppedImage(
                        data: data,
                        mimeType: mimeType,
                        filename: "Pasted image.\(ext)"
                    )
                )
                break
            }
        }

        if !images.isEmpty {
            return images
        }

        if let image = NSImage(pasteboard: pasteboard),
           let tiff = image.tiffRepresentation {
            return [
                ComposerDroppedImage(
                    data: tiff,
                    mimeType: "image/tiff",
                    filename: "Pasted image.tiff"
                )
            ]
        }

        return []
    }

    private func setDropTargeted(_ targeted: Bool) {
        guard isDropTargeted != targeted else { return }
        isDropTargeted = targeted
        onDragTargetChanged?(targeted)
    }

    private func canAcceptDrop(_ sender: NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        if pasteboard.canReadObject(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) {
            return true
        }
        if pasteboard.availableType(from: [.png, .tiff, .pdf]) != nil {
            return true
        }
        return pasteboard.canReadObject(forClasses: [NSImage.self], options: nil)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if canAcceptDrop(sender) {
            setDropTargeted(true)
            return .copy
        }
        setDropTargeted(false)
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if canAcceptDrop(sender) {
            setDropTargeted(true)
            return .copy
        }
        setDropTargeted(false)
        return super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        setDropTargeted(false)
        super.draggingExited(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if canAcceptDrop(sender) {
            return true
        }
        return super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        let urls = (pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) ?? [])
            .compactMap { $0 as? URL }
            .filter { $0.isFileURL }

        if !urls.isEmpty {
            onDropURLs?(urls)
            setDropTargeted(false)
            return true
        }

        if let png = pasteboard.data(forType: .png) {
            onDropImages?([
                ComposerDroppedImage(
                    data: png,
                    mimeType: "image/png",
                    filename: "Dropped image"
                )
            ])
            setDropTargeted(false)
            return true
        }

        if let tiff = pasteboard.data(forType: .tiff) {
            onDropImages?([
                ComposerDroppedImage(
                    data: tiff,
                    mimeType: "image/tiff",
                    filename: "Dropped image"
                )
            ])
            setDropTargeted(false)
            return true
        }

        if let image = NSImage(pasteboard: pasteboard),
           let tiff = image.tiffRepresentation {
            onDropImages?([
                ComposerDroppedImage(
                    data: tiff,
                    mimeType: "image/tiff",
                    filename: "Dropped image"
                )
            ])
            setDropTargeted(false)
            return true
        }

        setDropTargeted(false)
        return super.performDragOperation(sender)
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        setDropTargeted(false)
        super.concludeDragOperation(sender)
    }
}
