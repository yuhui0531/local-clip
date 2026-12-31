// 钉在屏幕上的独立悬浮卡片窗口：非激活浮动面板，复用卡片正文高亮、图片缩放与系统文件预览，by AI.Coding。
import AppKit
import SwiftUI
import Quartz
import LocalClipCore

@MainActor final class PinnedClipWindow: NSPanel {
    enum ContentMode: Equatable {
        case empty, loading, text, image, quickLook, fileText, mixed, message
    }

    static let defaultTextSize = NSSize(width: 380, height: 320)
    static let defaultFileSize = NSSize(width: 460, height: 380)
    private static let textDisplayLimit = 32_000

    let clipID: ClipID
    var onCopy: () -> Void = {}
    var onPaste: () -> Void = {}
    var onDismiss: () -> Void = {}

    private(set) var contentMode: ContentMode = .empty
    private(set) var displayedText: String?
    private(set) var displayedKind: ClipKind?
    private(set) var currentItemIndex = 0
    var itemCount: Int { items.count }
    var titleText: String { titleLabel.stringValue }
    var hasDisplayedContent: Bool { contentMode != .empty && contentMode != .loading }
    var usesImageScrollView: Bool { imageView != nil && imageView?.superview === bodyContainer }
    #if DEBUG
    var imageForTesting: NSImage? { imageView?.image }
    #endif

    private var tearingDown = false
    private var items: [QuickPreview.Item] = []
    private var outputItemCount = 0
    private var baseSubtitle = ""
    private var fileTask: Task<Void, Never>?
    private var appearanceObservation: NSKeyValueObservation?
    private var hostingView: NSHostingView<AnyView>?
    private var imageView: ImageScrollView?
    private var quickLookView: QLPreviewView?

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let previousButton = NSButton(title: "上一项", target: nil, action: nil)
    private let nextButton = NSButton(title: "下一项", target: nil, action: nil)
    private let bodyContainer = NSView()
    private let closeButton = NSButton(title: "关闭", target: nil, action: nil)
    private let copyButton = NSButton(title: "复制", target: nil, action: nil)
    private let pasteButton = NSButton(title: "粘贴", target: nil, action: nil)

    init(clipID: ClipID, contentRect: NSRect = NSRect(origin: .zero, size: defaultTextSize)) {
        self.clipID = clipID
        super.init(contentRect: contentRect,
                   styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
                   backing: .buffered,
                   defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        minSize = NSSize(width: 280, height: 190)
        title = "钉住的卡片"
        buildLayout()
    }

    override func cancelOperation(_ sender: Any?) {
        guard (firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
        onDismiss()
    }

    override func performClose(_ sender: Any?) {
        onDismiss()
    }

    override func close() {
        if tearingDown { super.close(); return }
        onDismiss()
    }

    /// 成为 key 窗口时支持 Esc 与 ⌘W 关闭；不拦截文字选择、⌘C 复制或输入法组字，by AI.Coding。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if Self.isCloseShortcut(event, responder: firstResponder) {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if Self.isEscapeKey(event, responder: firstResponder) {
            cancelOperation(nil)
            return
        }
        if Self.isCloseShortcut(event, responder: firstResponder) {
            performClose(nil)
            return
        }
        super.keyDown(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if Self.isEscapeKey(event, responder: firstResponder) {
            cancelOperation(nil)
            return
        }
        super.sendEvent(event)
    }

    private static func isEscapeKey(_ event: NSEvent, responder: NSResponder?) -> Bool {
        guard event.type == .keyDown,
              event.keyCode == 53,
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
              (responder as? NSTextView)?.hasMarkedText() != true else { return false }
        return true
    }

    private static func isCloseShortcut(_ event: NSEvent, responder: NSResponder?) -> Bool {
        guard event.type == .keyDown,
              event.keyCode == 13,
              event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command],
              (responder as? NSTextView)?.hasMarkedText() != true else { return false }
        return true
    }

    /// 彻底取消内部异步加载、释放正文并关闭窗口，不回调 onDismiss，by AI.Coding。
    func tearDown() {
        tearingDown = true
        onDismiss = {}
        onCopy = {}
        onPaste = {}
        clearContent()
        orderOut(nil)
        super.close()
        contentView = nil
    }

    func showLoading() {
        clearContent()
        contentMode = .loading
        titleLabel.stringValue = "正在读取…"
        subtitleLabel.stringValue = ""
        title = "正在读取…"
        setBodyView(makeMessageView("正在读取…"))
    }

    func updateHeader(summary: ClipSummary) {
        let displayTitle = summary.title ?? HistoryView.kindName(summary.kind)
        title = displayTitle
        titleLabel.stringValue = displayTitle
        baseSubtitle = HistoryView.sourceName(summary.source)
        if items.count <= 1 && contentMode != .image && contentMode != .quickLook && contentMode != .fileText {
            subtitleLabel.stringValue = baseSubtitle
        }
        if let bundleID = summary.source.bundleID, let appIcon = SourceApplicationObserver.icon(for: bundleID) {
            iconView.image = appIcon
            iconView.contentTintColor = nil
        } else {
            iconView.image = NSImage(systemSymbolName: HistoryView.kindSymbol(summary.kind), accessibilityDescription: HistoryView.kindName(summary.kind))
            iconView.contentTintColor = .secondaryLabelColor
        }
    }

    func display(detail: ClipDetail, previewItems: [QuickPreview.Item], mixedImage: NSImage?) {
        cancelInternalTasks()
        clearBodySubviews()
        items = []
        currentItemIndex = 0
        displayedText = nil
        displayedKind = detail.summary.kind
        updateOutputButtons(itemCount: detail.payload.items.count)
        updateHeader(summary: detail.summary)
        updateNavigationButtons()

        if detail.payload.fileURLs != nil {
            items = previewItems
            updateNavigationButtons()
            if items.isEmpty {
                showMessage("文件预览不可用")
            } else {
                displayCurrentMediaItem()
            }
            return
        }

        if detail.summary.kind == .image {
            items = previewItems
            updateNavigationButtons()
            if items.isEmpty {
                showMessage("图片预览不可用：数据无法解码或超过40MP，原始数据已保留")
            } else {
                displayCurrentMediaItem()
            }
            return
        }

        let fullText = Self.extractDisplayText(detail)
        let shownText = Self.cappedText(fullText)
        if detail.summary.kind == .mixed, let mixedImage {
            if shownText.isEmpty {
                items = [.image(mixedImage, bytes: Int(detail.payload.byteCount))]
                updateNavigationButtons()
                displayCurrentMediaItem()
            } else {
                displayedText = shownText
                contentMode = .mixed
                let host = NSHostingView(rootView: AnyView(PinnedMixedBodyView(image: mixedImage, text: shownText)))
                host.sizingOptions = []
                hostingView = host
                setBodyView(host)
            }
            return
        }

        displayedText = shownText
        contentMode = .text
        let host = NSHostingView(rootView: AnyView(PinnedTextBodyView(text: shownText)))
        host.sizingOptions = []
        hostingView = host
        setBodyView(host)
    }

    /// 隐藏内容、删除或到期时取消所有加载并清空正文与元数据，by AI.Coding。
    func clearContent() {
        cancelInternalTasks()
        clearBodySubviews()
        items.removeAll()
        currentItemIndex = 0
        displayedText = nil
        displayedKind = nil
        contentMode = .empty
        baseSubtitle = ""
        titleLabel.stringValue = ""
        subtitleLabel.stringValue = ""
        iconView.image = nil
        title = ""
        updateOutputButtons(itemCount: 0)
        updateNavigationButtons()
    }

    /// 按钮作用于整条记录；默认格式和目标应用仍决定如何交付。
    private func updateOutputButtons(itemCount: Int) {
        outputItemCount = itemCount
        copyButton.title = Self.outputTitle(.copy, itemCount: itemCount)
        copyButton.toolTip = "\(copyButton.title)到剪贴板"
        pasteButton.title = Self.outputTitle(.directPaste, itemCount: itemCount)
        pasteButton.toolTip = "\(pasteButton.title)到当前前台应用"
        let scope = itemCount > 1 ? "，记录含 \(itemCount) 项" : ""
        copyButton.setAccessibilityLabel(copyButton.title + scope)
        pasteButton.setAccessibilityLabel(pasteButton.title + scope)
        if !scope.isEmpty {
            copyButton.toolTip = (copyButton.toolTip ?? "") + scope
            pasteButton.toolTip = (pasteButton.toolTip ?? "") + scope
        }
    }

    /// 单项目保留短标题；多项目明确作用于整条记录。
    static func outputTitle(_ action: PasteAction, itemCount: Int) -> String {
        action.historyOutputVerb + (itemCount > 1 ? "整条" : "")
    }

    func setBusy(_ busy: Bool) {
        copyButton.isEnabled = !busy
        pasteButton.isEnabled = !busy
    }

    func recommendedSize(for detail: ClipDetail, previewItems: [QuickPreview.Item]) -> NSSize {
        if detail.payload.fileURLs != nil { return Self.defaultFileSize }
        if case .image(let image, _)? = previewItems.first, image.size.width > 0, image.size.height > 0 {
            let width = min(560, max(300, image.size.width + 2 * LCStyle.Spacing.m))
            let height = min(460, max(240, image.size.height + 116))
            return NSSize(width: width, height: height)
        }
        return Self.defaultTextSize
    }

    @objc func performCopyAction() { onCopy() }
    @objc func performPasteAction() { onPaste() }
    @objc func performCloseAction() { onDismiss() }
    @objc func showPreviousItem() {
        guard currentItemIndex > 0 else { return }
        currentItemIndex -= 1
        displayCurrentMediaItem()
    }
    @objc func showNextItem() {
        guard currentItemIndex + 1 < items.count else { return }
        currentItemIndex += 1
        displayCurrentMediaItem()
    }

    private func buildLayout() {
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18)
        ])

        titleLabel.font = .systemFont(ofSize: LCStyle.FontSize.body, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleLabel.font = .systemFont(ofSize: LCStyle.FontSize.meta)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingMiddle
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        previousButton.bezelStyle = .rounded
        previousButton.controlSize = .small
        previousButton.target = self
        previousButton.action = #selector(showPreviousItem)
        previousButton.isHidden = true

        nextButton.bezelStyle = .rounded
        nextButton.controlSize = .small
        nextButton.target = self
        nextButton.action = #selector(showNextItem)
        nextButton.isHidden = true

        let titles = NSStackView(views: [titleLabel, subtitleLabel])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 2
        titles.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let header = NSStackView(views: [iconView, titles, previousButton, nextButton])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = LCStyle.Spacing.s

        bodyContainer.wantsLayer = true
        bodyContainer.layer?.cornerRadius = LCStyle.Radius.control
        bodyContainer.layer?.borderWidth = 0.7
        bodyContainer.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.5).cgColor
        bodyContainer.layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
        bodyContainer.layer?.masksToBounds = true
        bodyContainer.translatesAutoresizingMaskIntoConstraints = false

        closeButton.bezelStyle = .rounded
        closeButton.target = self
        closeButton.action = #selector(performCloseAction)
        closeButton.toolTip = "关闭钉住的卡片"

        copyButton.bezelStyle = .rounded
        copyButton.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "复制")
        copyButton.imagePosition = .imageLeading
        copyButton.target = self
        copyButton.action = #selector(performCopyAction)
        copyButton.toolTip = "复制到剪贴板"

        pasteButton.bezelStyle = .rounded
        pasteButton.bezelColor = .controlAccentColor
        pasteButton.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "粘贴")
        pasteButton.imagePosition = .imageLeading
        pasteButton.target = self
        pasteButton.action = #selector(performPasteAction)
        pasteButton.toolTip = "粘贴到当前前台应用"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [closeButton, spacer, copyButton, pasteButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = LCStyle.Spacing.s

        let topDivider = NSBox()
        topDivider.boxType = .separator
        let bottomDivider = NSBox()
        bottomDivider.boxType = .separator

        let root = NSStackView(views: [header, topDivider, bodyContainer, bottomDivider, footer])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = LCStyle.Spacing.s
        root.edgeInsets = NSEdgeInsets(top: LCStyle.Spacing.s, left: LCStyle.Spacing.m, bottom: LCStyle.Spacing.s, right: LCStyle.Spacing.m)
        contentView = root

        NSLayoutConstraint.activate([
            header.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -2 * LCStyle.Spacing.m),
            topDivider.widthAnchor.constraint(equalTo: header.widthAnchor),
            bodyContainer.widthAnchor.constraint(equalTo: header.widthAnchor),
            bodyContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 80),
            bottomDivider.widthAnchor.constraint(equalTo: header.widthAnchor),
            footer.widthAnchor.constraint(equalTo: header.widthAnchor)
        ])
    }

    private func updateNavigationButtons() {
        let multiple = items.count > 1
        previousButton.isHidden = !multiple
        nextButton.isHidden = !multiple
        previousButton.isEnabled = currentItemIndex > 0
        nextButton.isEnabled = currentItemIndex + 1 < items.count
    }

    private func displayCurrentMediaItem() {
        guard items.indices.contains(currentItemIndex) else { return }
        cancelInternalTasks()
        clearBodySubviews()
        updateNavigationButtons()
        let page = items.count > 1 ? "预览 \(currentItemIndex + 1)/\(items.count)" : nil
        let recordScope = outputItemCount > 1 ? "整条记录含 \(outputItemCount) 项" : nil

        switch items[currentItemIndex] {
        case .image(let image, let bytes):
            let pixels = image.representations.first.map { "\($0.pixelsWide)×\($0.pixelsHigh) 像素" } ?? ""
            subtitleLabel.stringValue = [page, recordScope, pixels, HistoryViewModel.bytes(Int64(bytes)), baseSubtitle]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            let view = imageView ?? ImageScrollView()
            imageView = view
            contentMode = .image
            setBodyView(view)
            view.image = image

        case .file(let url, let hasSavedCopy, let imageFallback):
            titleLabel.stringValue = (page.map { "\($0) · " } ?? "") + url.lastPathComponent
            subtitleLabel.stringValue = [recordScope, url.deletingLastPathComponent().path].compactMap { $0 }.joined(separator: " · ")
            contentMode = .loading
            setBodyView(makeMessageView("正在读取…"))
            let targetIndex = currentItemIndex
            let allowsSaveAs = items.count == 1
            fileTask = Task { [weak self] in
                let (classified, size) = await Task.detached(priority: .userInitiated) {
                    (FilePreviewContent.classify(url, hasSavedCopy: hasSavedCopy, allowsSaveAs: allowsSaveAs, imageFallback: imageFallback),
                     (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { HistoryViewModel.bytes(Int64($0)) })
                }.value
                guard let self, !Task.isCancelled, self.currentItemIndex == targetIndex, self.items.indices.contains(targetIndex) else { return }
                if let size { self.subtitleLabel.stringValue = size + " · " + url.deletingLastPathComponent().path }
                switch classified {
                case .quickLook:
                    let ql = self.quickLookView ?? QLPreviewView(frame: .zero, style: .normal)
                    self.quickLookView = ql
                    if let ql {
                        self.contentMode = .quickLook
                        self.setBodyView(ql)
                        ql.previewItem = url as NSURL
                    } else {
                        self.showMessage("系统文件预览不可用")
                    }
                case .failure(let text):
                    self.showMessage(text)
                case .image(let data, let failure):
                    guard let image = NSImage(data: data) else { self.showMessage(failure); return }
                    // 使用图片视图展示剪贴板表示，保留当前文件的标题和操作，by AI.Coding。
                    let view = self.imageView ?? ImageScrollView(); self.imageView = view
                    self.contentMode = .image
                    self.setBodyView(view); view.image = image
                case .text(let text, let language, let truncated):
                    let scroll = CodeTextView.make(text: text, editable: false)
                    self.displayedText = text
                    self.contentMode = .fileText
                    self.setBodyView(scroll)
                    if truncated { self.subtitleLabel.stringValue += " · 仅显示前 \(HistoryViewModel.bytes(Int64(FilePreviewContent.textLimit)))" }
                    guard let highlight = await SyntaxHighlighter.detail.highlight(text, languageHint: language, limit: QuickPreview.highlightLimit),
                          !Task.isCancelled, self.currentItemIndex == targetIndex,
                          let textView = scroll.documentView as? NSTextView else { return }
                    CodeTextView.apply(highlight, to: textView)
                    self.appearanceObservation = textView.observe(\.effectiveAppearance) { textView, _ in
                        MainActor.assumeIsolated { CodeTextView.apply(highlight, to: textView) }
                    }
                }
            }

        case .text:
            break
        }
    }

    private func showMessage(_ text: String) {
        contentMode = .message
        setBodyView(makeMessageView(text))
    }

    private func makeMessageView(_ text: String) -> NSView {
        let label = NSTextField(wrappingLabelWithString: text)
        label.alignment = .center
        label.font = .systemFont(ofSize: LCStyle.FontSize.body)
        label.textColor = .secondaryLabelColor
        let box = NSView()
        label.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: box.widthAnchor, constant: -2 * LCStyle.Spacing.l)
        ])
        return box
    }

    private func setBodyView(_ view: NSView) {
        if view.superview !== bodyContainer {
            bodyContainer.subviews.forEach { $0.removeFromSuperview() }
            view.frame = bodyContainer.bounds
            view.autoresizingMask = [.width, .height]
            bodyContainer.addSubview(view)
        }
    }

    private func clearBodySubviews() {
        quickLookView?.previewItem = nil
        imageView?.image = nil
        hostingView?.rootView = AnyView(EmptyView())
        hostingView = nil
        bodyContainer.subviews.forEach { $0.removeFromSuperview() }
    }

    private func cancelInternalTasks() {
        fileTask?.cancel()
        fileTask = nil
        appearanceObservation = nil
    }

    private static func extractDisplayText(_ detail: ClipDetail) -> String {
        if let plain = detail.payload.plainText, !plain.isEmpty { return plain }
        let combined = detail.payload.items.map { RichContent.attributed($0).string }.joined(separator: "\n")
        return combined.isEmpty ? detail.summary.preview : combined
    }

    private static func cappedText(_ text: String) -> String {
        guard text.count > textDisplayLimit else { return text }
        return String(text.prefix(textDisplayLimit)) + "\n…（已截断显示，复制与粘贴仍保留完整内容）"
    }
}

/// 复用卡片正文的 SyntaxText，支持在钉住窗口内滚动阅读，by AI.Coding。
private struct PinnedTextBodyView: View {
    let text: String
    var body: some View {
        ScrollView {
            SyntaxText(text: text, size: LCStyle.FontSize.codeMax, spacing: 3)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(LCStyle.Spacing.m)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }
}

/// 混合内容同时展示原图与高亮正文，by AI.Coding。
private struct PinnedMixedBodyView: View {
    let image: NSImage
    let text: String
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LCStyle.Spacing.s) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 180)
                    .clipShape(RoundedRectangle(cornerRadius: LCStyle.Radius.control, style: .continuous))
                SyntaxText(text: text, size: LCStyle.FontSize.codeMax, spacing: 3)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .padding(LCStyle.Spacing.m)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }
}
