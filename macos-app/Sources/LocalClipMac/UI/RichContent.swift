// 本地富格式与系统文件预览；HTML不执行脚本、不加载资源，by AI.Coding。
import AppKit
import SwiftUI
import Quartz
import ImageIO
import LocalClipCore
public enum RichContent {
    // 与纯文本解码共用标签边界，不把带引号属性中的图片数据当作正文。
    private static let tokenPattern = try? NSRegularExpression(pattern: "(?s)<!--.*?-->|" + HTMLText.tagPattern + "|[^<]+")
    private static let hrefPattern = try? NSRegularExpression(pattern: "(?i)href\\s*=\\s*[\"']([^\"']+)[\"']")
    private static let fontSizePattern = try? NSRegularExpression(pattern: "(?i)font-size\\s*:\\s*([0-9]+)(px|pt)")
    private static let colorPattern = try? NSRegularExpression(pattern: "(?i)(?:color\\s*:\\s*|color=[\"']?)(#[0-9a-f]{6})")
    /// RTF使用原生解码；HTML仅处理本地样式文字，不调用Web或HTML导入器。
    public static func attributed(_ item: PasteboardItemValue) -> NSAttributedString {
        // 来源可能同时提供空白RTF/HTML和有效纯文本；空格式不能盖掉真实正文，原始表示保持不变。
        let plain = item.plainText ?? item.representations.first(where: { [SupportedType.string, SupportedType.url].contains($0.type) }).flatMap(BasicTextDecoder.extract) ?? ""
        let fallback = NSAttributedString(string: plain)
        if let rtf = item.representations.first(where: { $0.type == SupportedType.rtf }), let value = NSAttributedString(rtf: rtf.data, documentAttributes: nil), !value.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return value }
        guard let html = item.representations.first(where: { $0.type == SupportedType.html }), let source = String(data: html.data, encoding: .utf8) else { return fallback }
        let safe = HTMLText.body(source)
        guard let regex = tokenPattern else { return fallback }
        let result = NSMutableAttributedString(string: "")
        var stack: [(String, [NSAttributedString.Key: Any])] = []
        var attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14)]
        for match in regex.matches(in: safe, range: NSRange(safe.startIndex..., in: safe)) {
            guard let range = Range(match.range, in: safe) else { continue }
            let token = String(safe[range])
            if token.hasPrefix("<!--") { continue }
            if token.hasPrefix("<") {
                let tag = token.lowercased().replacingOccurrences(of: "[<>/]", with: "", options: .regularExpression).split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
                if ["br", "p", "div", "li"].contains(tag), result.length > 0, !result.string.hasSuffix("\n") { result.append(NSAttributedString(string: "\n", attributes: attributes)) }
                if token.hasPrefix("</") {
                    if let index = stack.lastIndex(where: { $0.0 == tag }) { attributes = stack[index].1; stack.removeSubrange(index...) }
                } else {
                    stack.append((tag, attributes))
                    var traits: NSFontTraitMask = []
                    if ["b", "strong"].contains(tag) || token.contains("font-weight: bold") || token.contains("font-weight: 700") { traits.insert(.boldFontMask) }
                    if ["i", "em"].contains(tag) || token.contains("font-style: italic") { traits.insert(.italicFontMask) }
                    if tag == "u" { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                    let font = attributes[.font] as? NSFont ?? .systemFont(ofSize: 14)
                    if !traits.isEmpty { attributes[.font] = NSFontManager.shared.convert(font, toHaveTrait: traits) }
                    if tag == "a", let expression = hrefPattern, let match = expression.firstMatch(in: token, range: NSRange(token.startIndex...,in: token)), let range = Range(match.range(at:1),in: token), let url = URL(string: HTMLText.extract(String(token[range]))), ["http","https","mailto"].contains(url.scheme?.lowercased() ?? "") { attributes[.link] = url }
                    if let expression = fontSizePattern, let match = expression.firstMatch(in: token, range: NSRange(token.startIndex...,in: token)), let range = Range(match.range(at:1),in: token), let size = Double(token[range]), (6...96).contains(size) { attributes[.font] = NSFontManager.shared.convert(attributes[.font] as? NSFont ?? font, toSize: size) }
                    if tag == "code" || tag == "pre" { attributes[.font] = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular) }
                    if let expression = colorPattern, let color = expression.firstMatch(in: token, range: NSRange(token.startIndex..., in: token)), let r = Range(color.range(at: 1), in: token) { attributes[.foregroundColor] = colorValue(String(token[r])) }
                }
            } else {
                let text = BasicTextDecoder.extract(.init(SupportedType.html, Data(token.utf8))) ?? token
                result.append(NSAttributedString(string: text, attributes: attributes))
            }
        }
        return result.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallback : result
    }
    /// 颜色字段仅接受本地RGB，不解析URL或可执行样式。
    public static func colorValue(_ hex: String) -> NSColor {
        let value = UInt32(hex.replacingOccurrences(of: "#", with: ""), radix: 16) ?? 0x34C759
        return NSColor(srgbRed: CGFloat((value >> 16) & 255)/255, green: CGFloat((value >> 8) & 255)/255, blue: CGFloat(value & 255)/255, alpha: 1)
    }
    /// 原图按需解码，超过像素上限不分配巨大位图；与缩略图一致按顺序尝试，某一格式损坏不遮蔽其它有效格式，by AI.Coding。
    public static func fullImage(_ payload: ClipboardPayload) -> Data? {
        guard case .image(let data) = embeddedImage(payload) else { return nil }
        return data
    }
    enum PreviewImage: Sendable {
        case image(Data), tooManyPixels(PixelSize), notImage, unavailable
    }
    static func embeddedImage(_ payload: ClipboardPayload) -> PreviewImage {
        var failure = PreviewImage.unavailable
        for item in payload.items {
            for rep in item.representations where [SupportedType.png, SupportedType.jpeg, SupportedType.tiff].contains(rep.type) {
                guard !Task.isCancelled else { return .unavailable }
                switch inspect(rep.data) {
                case .image: return .image(rep.data)
                case .tooManyPixels(let size): failure = .tooManyPixels(size)
                case .notImage, .unavailable: continue
                }
            }
        }
        return failure
    }
    private static func inspect(_ data: Data) -> PreviewImage {
        guard !Task.isCancelled,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              ThumbnailRenderer.isImageFileSource(source) else { return .notImage }
        guard let size = ThumbnailRenderer.pixelSize(source) else { return .unavailable }
        return size.exceedsPreviewLimit ? .tooManyPixels(size) : .image(data)
    }

    /// 列表缩略图经过缩放和重编码。只有原件或已校验的副本能提供预览中的实际尺寸与字节数。
    static func previewImageFile(_ url: URL, savedCopy: ClipExportAccess?) -> Data? {
        guard case .image(let data) = readImageFile(url, savedCopy: savedCopy, index: 0) else { return nil }
        return data
    }
    static func readImageFile(_ url: URL, savedCopy: ClipExportAccess?, index: Int,
                              imageFallback: PasteboardItemValue? = nil) -> PreviewImage {
        guard !Task.isCancelled else { return .unavailable }
        if let version = FileReferencePreviewVersion.read([url]) {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
                  ThumbnailRenderer.isImageFileSource(source) else { return .notImage }
            guard let pixels = ThumbnailRenderer.pixelSize(source) else { return .unavailable }
            guard !pixels.exceedsPreviewLimit else { return .tooManyPixels(pixels) }
            guard let size = version.files.first?.size, size > 0, size <= 50 * MiB,
                  let handle = try? FileHandle(forReadingFrom: url) else { return .unavailable }
            defer { try? handle.close() }
            var data = Data()
            data.reserveCapacity(Int(size))
            while data.count < size {
                guard !Task.isCancelled,
                      let block = try? handle.read(upToCount: min(256 * 1024, Int(size) - data.count)),
                      !block.isEmpty else { return .unavailable }
                data.append(block)
            }
            guard !Task.isCancelled, version.isCurrent() else { return .unavailable }
            return inspect(data)
        }
        guard !Task.isCancelled else { return .unavailable }
        if let data = try? savedCopy?.savedFileData(index: index) {
            let result = inspect(data)
            switch result {
            case .tooManyPixels, .image: return result
            case .notImage, .unavailable: break
            }
        }
        guard let imageFallback else { return .unavailable }
        return embeddedImage(.init([imageFallback]))
    }
}
struct RichTextPreview: NSViewRepresentable {
    let content: NSAttributedString
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView(); scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        let text = NSTextView(); text.isEditable = false; text.isSelectable = true; text.drawsBackground = false; text.isRichText = true
        text.textContainerInset = NSSize(width: 8, height: 8); text.autoresizingMask = [.width]; text.isVerticallyResizable = true; text.textContainer?.widthTracksTextView = true
        scroll.documentView = text; return scroll
    }
    final class Coordinator { var content: NSAttributedString? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    /// 未声明颜色的文字使用系统文本色，深色外观下不再画成黑字；内容未变不重设，避免父视图刷新时重绘闪烁并丢失选区，by AI.Coding。
    func updateNSView(_ view: NSScrollView, context: Context) {
        if let last = context.coordinator.content, last.isEqual(to: content) { return }
        context.coordinator.content = content
        let text = NSMutableAttributedString(attributedString: content)
        text.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if value == nil { text.addAttribute(.foregroundColor, value: NSColor.textColor, range: range) }
        }
        (view.documentView as? NSTextView)?.textStorage?.setAttributedString(text)
    }
}
/// 文件预览方式按内容而非仅凭扩展名决定：可读文本直接显示正文并高亮，其余交给系统Quick Look；失败给出原因，by AI.Coding。
enum FilePreviewContent: Equatable, Sendable {
    case text(String, language: String?, truncated: Bool)
    case quickLook
    case image(Data, failure: String)
    case failure(String)

    static let textLimit = 2 * 1024 * 1024

    /// 必须在后台调用；原件缺失或不可读时，尝试同一剪贴板项已保存的图片，by AI.Coding。
    static func classify(_ url: URL, hasSavedCopy: Bool = false, allowsSaveAs: Bool = false,
                         imageFallback: PasteboardItemValue? = nil) -> Self {
        func unavailable(_ message: String) -> Self {
            if let imageFallback {
                switch RichContent.embeddedImage(.init([imageFallback])) {
                case .image(let data): return .image(data, failure: message)
                case .tooManyPixels(let pixels): return .failure(pixels.previewLimitMessage)
                case .notImage, .unavailable: break
                }
            }
            return .failure(message)
        }
        guard !Task.isCancelled else { return .failure("已取消预览") }
        guard url.isFileURL else { return .failure("不是本地文件引用，无法预览") }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) else {
            let recovery = hasSavedCopy
                ? "历史已保存副本，\(allowsSaveAs ? "可从记录复制或另存" : "可从记录复制或拖到访达")。"
                : "这项没有历史副本，请找到原文件后重新复制。"
            return unavailable("原文件不存在：已被移动、重命名或删除。\(recovery)")
        }
        if directory.boolValue { return .quickLook }
        // 其他应用的数据目录、受保护文件夹会被系统拒绝读取；提示原因而不是显示空白或只显示文件信息。
        guard FileManager.default.isReadableFile(atPath: url.path), let handle = try? FileHandle(forReadingFrom: url), (try? handle.close()) != nil else {
            return unavailable("没有读取权限：macOS 阻止 LocalClip 读取此位置（例如其他应用的数据目录）。可在“系统设置 › 隐私与安全性”中授权后重试。")
        }
        // 文件可能被替换，或只有文件分支可用。交给系统预览前必须按实际格式再检查一次。
        guard !Task.isCancelled else { return .failure("已取消预览") }
        if let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
           ThumbnailRenderer.isImageFileSource(source) {
            guard let pixels = ThumbnailRenderer.pixelSize(source) else { return .failure("无法读取图片尺寸，无法预览。") }
            if pixels.exceedsPreviewLimit { return .failure(pixels.previewLimitMessage) }
        }
        guard !Task.isCancelled else { return .failure("已取消预览") }
        // PDF按内容识别（含全ASCII的PDF），SVG显示图形；与卡片预览规则一致，不把它们当源码显示。
        if url.pathExtension.lowercased() == "svg" || CGPDFDocument(url as CFURL) != nil { return .quickLook }
        guard TextFilePreview.isCandidate(url.path), let text = TextFilePreview.read(url, limit: textLimit) else { return .quickLook }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return .text(text, language: SyntaxHighlighter.language(forFile: url), truncated: size > textLimit)
    }
}

/// 管理窗口与快速切换浮层复用卡片的原生预览器；测试替身只记录呈现意图，不创建可见窗口，by AI.Coding。
@MainActor protocol ClipPreviewPresenting: AnyObject {
    var isVisible: Bool { get }
    var previewWindow: NSWindow? { get }
    func show(_ values: [QuickPreview.Item], parent: NSWindow?, excludeFromSharing: Bool)
    func show(_ values: [QuickPreview.Item], clipID: ClipID?, parent: NSWindow?, excludeFromSharing: Bool)
    func show(_ first: QuickPreview.Item, source: QuickSwitcherPreview, parent: NSWindow?, excludeFromSharing: Bool)
    func previewPixelSize(parent: NSWindow?) -> Int
    func close()
    func setSharing(excluded: Bool)
}
extension ClipPreviewPresenting {
    var previewWindow: NSWindow? { nil }
    func previewPixelSize(parent: NSWindow?) -> Int { Int.max }
    func show(_ first: QuickPreview.Item, source: QuickSwitcherPreview, parent: NSWindow?, excludeFromSharing: Bool) {
        show([first], clipID: source.index.metadata.summary.id, parent: parent, excludeFromSharing: excludeFromSharing)
    }
    func show(_ values: [QuickPreview.Item], clipID: ClipID?, parent: NSWindow?, excludeFromSharing: Bool) {
        show(values, parent: parent, excludeFromSharing: excludeFromSharing)
    }
}

// 空格与“预览”菜单共用的类Quick Look窗口：作为历史面板的子窗口，打开时不抢key，面板不会因失焦被收起，by AI.Coding。
@MainActor final class QuickPreview: NSObject, NSWindowDelegate, ClipPreviewPresenting {
    enum Item {
        case file(URL, hasSavedCopy: Bool, imageFallback: PasteboardItemValue? = nil)
        case image(NSImage, bytes: Int)
        case text(title: String, subtitle: String, content: String)
    }
    /// 保持与原项目相同的下标，混合记录中的文字项不能导致后续图片错位。
    private static func originalImages(_ payload: ClipboardPayload) async -> [Data?] {
        let bytes = await PreviewReader.shared.originalImages(payload)
        return Task.isCancelled ? [] : bytes
    }

    /// 两处入口共享文件/纯图片规则、40MP限制及多图顺序；后台只返回可发送的图片字节。
    static func loadItems(_ detail: ClipDetail) async -> [Item] {
        if let urls = detail.payload.fileURLs {
            return urls.enumerated().map { index, url in
                .file(url, hasSavedCopy: detail.savedFileCopyIndexes.contains(index), imageFallback: detail.payload.items[index])
            }
        }
        guard detail.summary.kind == .image else { return [] }
        let bytes = await originalImages(detail.payload)
        return bytes.compactMap { data in
            guard !Task.isCancelled, let data, let image = NSImage(data: data) else { return nil }
            return .image(image, bytes: data.count)
        }
    }
    /// 快速切换的自动和空格预览使用相同内容。原件不可用时直接读副本，不生成恢复文件。
    static func loadPreviewItems(_ detail: ClipDetail, savedCopy: ClipExportAccess? = nil) async -> [Item] {
        guard !Task.isCancelled else { return [] }
        if detail.payload.items.count == 1, let item = detail.payload.items.first, let url = item.fileURL {
            let result = try? await PreviewReader.shared.image(item, file: true, copy: savedCopy, index: 0, maxPixelSize: .max)
            guard !Task.isCancelled else { return [] }
            switch result {
            case .pixels(let image, let size, let bytes):
                return [.image(QuickSwitcherPreview.bitmap(image, originalSize: size), bytes: bytes)]
            case .tooManyPixels(let pixels):
                return [.text(title: url.lastPathComponent, subtitle: pixels.label, content: pixels.previewLimitMessage)]
            case .unavailable, nil: break
            }
        }
        let media = await loadItems(detail)
        if !media.isEmpty { return media }
        let title = detail.summary.title ?? HistoryView.kindName(detail.summary.kind)
        let subtitle = [HistoryView.sourceName(detail.summary.source), HistoryViewModel.bytes(detail.payload.byteCount)]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        if detail.summary.kind == .mixed {
            // 图文可在同一项，也可分属多项。每项按原顺序保留原图和非空正文。
            let images = await originalImages(detail.payload)
            guard !Task.isCancelled else { return [] }
            var result: [Item] = []
            for (item, data) in zip(detail.payload.items, images) {
                guard !Task.isCancelled else { return [] }
                if let data, let image = NSImage(data: data) { result.append(.image(image, bytes: data.count)) }
                let text = item.plainText ?? RichContent.attributed(item).string
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    result.append(.text(title: title, subtitle: subtitle, content: text))
                }
            }
            if !result.isEmpty { return result }
        }
        guard !Task.isCancelled else { return [] }
        let plain = detail.payload.plainText
            ?? detail.payload.items.map { RichContent.attributed($0).string }.joined(separator: "\n")
        let content = plain.isEmpty ? detail.summary.preview : plain
        guard !content.isEmpty else { return [] }
        return [.text(title: title, subtitle: subtitle, content: content)]
    }
    /// 正文与编辑器共用的着色范围上限；超出部分保持纯文字，长文件滚动与选择不受影响。
    static let highlightLimit = 200_000
    /// 预览窗口内点击“钉住”后交由控制器钉在屏幕上，不占用空格键，by AI.Coding。
    var onPin: ((ClipID) -> Void)?
    private var currentClipID: ClipID?
    private var items: [Item] = []
    private var source: QuickSwitcherPreview?
    private var itemCount: Int { source?.pages.count ?? items.count }
    private var prefetch: Task<Void, Never>?
    private var neighbor: (offset: Int, item: Item)?
    private var index = 0
    private var window: PreviewWindow?
    private var loading: Task<Void, Never>?
    private let caption = NSTextField(labelWithString: "")
    private let info = NSTextField(labelWithString: "")
    private let previous = NSButton(title: "上一项", target: nil, action: nil)
    private let next = NSButton(title: "下一项", target: nil, action: nil)
    private let pinButton = NSButton(title: "钉住", target: nil, action: nil)
    private let body = NSView()
    private var quickLook: QLPreviewView?
    private var imageView: ImageScrollView?
    private var appearance: NSKeyValueObservation?
    private let presentsWindow: Bool
    var isVisible: Bool { presentsWindow ? window?.isVisible == true : window != nil && itemCount > 0 }
    var previewWindow: NSWindow? { window }

    /// 测试由同一窗口构造与预览逻辑运行，隐藏呈现器永远不加入父窗口或调用置前。
    init(presentsWindow: Bool = true) {
        self.presentsWindow = presentsWindow
        super.init()
    }
    /// 打开期间切换“共享时隐藏”也立即生效，不等下次打开。
    func setSharing(excluded: Bool) { window?.sharingType = excluded ? .none : .readOnly }

    func show(_ values: [Item], parent: NSWindow?, excludeFromSharing: Bool) {
        show(values, clipID: nil, parent: parent, excludeFromSharing: excludeFromSharing)
    }
    func previewPixelSize(parent: NSWindow?) -> Int {
        let frame: NSRect
        if let window, isVisible { frame = window.frame }
        else if let parent, let screen = parent.screen {
            frame = QuickSwitcherPositioner.previewFrame(beside: parent.frame, in: screen.visibleFrame)
        } else { frame = NSRect(x: 0, y: 0, width: 760, height: 560) }
        let scale = parent?.backingScaleFactor ?? window?.backingScaleFactor ?? 2
        return max(1, Int(ceil(max(frame.width, frame.height) * scale)))
    }
    func show(_ first: Item, source: QuickSwitcherPreview, parent: NSWindow?, excludeFromSharing: Bool) {
        self.source = source
        present([first], clipID: source.index.metadata.summary.id, parent: parent, excludeFromSharing: excludeFromSharing)
    }
    func show(_ values: [Item], clipID: ClipID?, parent: NSWindow?, excludeFromSharing: Bool) {
        guard !values.isEmpty else { return }
        source = nil
        present(values, clipID: clipID, parent: parent, excludeFromSharing: excludeFromSharing)
    }
    private func present(_ values: [Item], clipID: ClipID?, parent: NSWindow?, excludeFromSharing: Bool) {
        let reopening = !isVisible
        items = values; index = 0; currentClipID = clipID
        let window = self.window ?? makeWindow()
        window.sharingType = excludeFromSharing ? .none : .readOnly
        if presentsWindow {
            if reopening, !place(window, parent: parent) { close(); return }
            if let parent, window.parent !== parent {
                window.parent?.removeChildWindow(window)
                window.level = parent.level; window.collectionBehavior = parent.collectionBehavior
                parent.addChildWindow(window, ordered: .above)
            }
        }
        displayItem(values[0])
        if source != nil { items.removeAll() }
        if presentsWindow { window.orderFront(nil) }
    }
    /// 关闭后若预览曾是key窗口，把键盘交还历史面板，避免焦点落空触发面板收起。
    func close() {
        clearBody()
        source = nil; items.removeAll(); index = 0; currentClipID = nil
        guard presentsWindow, let window else { return }
        let parent = window.parent, wasKey = window.isKeyWindow
        parent?.removeChildWindow(window)
        window.orderOut(nil)
        if wasKey, let parent, parent.isVisible { parent.makeKey() }
    }
    private func makeWindow() -> PreviewWindow {
        let window = PreviewWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 560), styleMask: [.titled, .closable, .resizable, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = "LocalClip 预览"; window.isReleasedWhenClosed = false; window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = true
        window.onDismiss = { [weak self] in self?.close() }
        caption.lineBreakMode = .byTruncatingMiddle; caption.font = .systemFont(ofSize: 13, weight: .medium)
        info.lineBreakMode = .byTruncatingMiddle; info.font = .systemFont(ofSize: 11); info.textColor = .secondaryLabelColor
        for label in [caption, info] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        previous.target = self; previous.action = #selector(previousItem); next.target = self; next.action = #selector(nextItem)
        pinButton.image = NSImage(systemSymbolName: "pin", accessibilityDescription: "钉在屏幕上")
        pinButton.imagePosition = .imageLeading
        pinButton.toolTip = "钉在屏幕上"
        pinButton.target = self; pinButton.action = #selector(pinCurrentItem)
        let titles = NSStackView(views: [caption, info]); titles.orientation = .vertical; titles.alignment = .leading; titles.spacing = 2
        let controls = NSStackView(views: [previous, titles, pinButton, next]); controls.orientation = .horizontal; controls.spacing = 12
        let stack = NSStackView(views: [controls, body]); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 12, right: 12)
        window.contentView = stack
        body.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([body.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24), controls.widthAnchor.constraint(equalTo: body.widthAnchor)])
        self.window = window; return window
    }
    /// 放在面板上方的可见区域；空间不足时整屏居中，图片按原始比例取合适大小。
    private func place(_ window: NSWindow, parent: NSWindow?) -> Bool {
        let minimum = QuickSwitcherPositioner.preferredMinimumPreview
        window.minSize = minimum
        guard let screen = parent?.screen ?? NSScreen.main else { window.center(); return true }
        if let parent = parent as? QuickSwitcherPanel {
            let frame = QuickSwitcherPositioner.previewFrame(beside: parent.frame, in: screen.visibleFrame)
            guard !frame.isEmpty else { return false }
            window.minSize = NSSize(width: min(frame.width, minimum.width), height: min(frame.height, minimum.height))
            window.setFrame(frame, display: false)
            return true
        }
        var area = screen.visibleFrame
        if let parent, parent.isVisible, area.maxY - parent.frame.maxY - 16 >= 300 { area.origin.y = parent.frame.maxY + 8; area.size.height = screen.visibleFrame.maxY - area.minY }
        var size = NSSize(width: 760, height: 560)
        if case .image(let image, _)? = items.first {
            size = NSSize(width: max(360, image.size.width + 24), height: max(260, image.size.height + 70))
        }
        size.width = min(size.width, area.width - 40); size.height = min(size.height, area.height - 20)
        window.setFrame(NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height), display: false)
        return true
    }
    private func setBody(_ view: NSView) {
        guard view.superview !== body else { return }
        body.subviews.forEach { $0.removeFromSuperview() }
        view.frame = body.bounds; view.autoresizingMask = [.width, .height]; body.addSubview(view)
    }
    private func clearBody() {
        loading?.cancel(); loading = nil
        prefetch?.cancel(); prefetch = nil; neighbor = nil
        appearance?.invalidate(); appearance = nil
        imageView?.onZoom = nil; imageView?.image = nil; imageView = nil
        quickLook?.previewItem = nil; quickLook?.close(); quickLook = nil
        body.subviews.forEach { $0.removeFromSuperview() }
        caption.stringValue = ""; info.stringValue = ""
    }
    private func displayItem(_ page: Item? = nil, direction: Int = 0) {
        guard (0..<itemCount).contains(index) else { return }
        let cached = neighbor?.offset == index ? neighbor?.item : nil
        clearBody()
        previous.isHidden = itemCount < 2; next.isHidden = itemCount < 2
        previous.isEnabled = index > 0; next.isEnabled = index < itemCount - 1
        pinButton.isHidden = currentClipID == nil || onPin == nil
        let prefix = itemCount > 1 ? "\(index + 1)/\(itemCount) · " : ""
        if let source, page == nil {
            setBody(message("正在读取…"))
            loadPage(source, zooming: nil, cached: cached, direction: direction)
            return
        }
        switch page ?? items[index] {
        case .image(let image, let bytes):
            let pixels = source != nil ? "\(Int(image.size.width))×\(Int(image.size.height)) 像素"
                : image.representations.first.map { "\($0.pixelsWide)×\($0.pixelsHigh) 像素" } ?? ""
            caption.stringValue = prefix + "图片"; info.stringValue = [pixels, HistoryViewModel.bytes(Int64(bytes)), "双击切换适应窗口/实际大小，触控板捏合缩放"].filter { !$0.isEmpty }.joined(separator: " · ")
            let view = imageView ?? ImageScrollView(); imageView = view
            setBody(view); view.image = image
            if let source, let rep = image.representations.first,
               rep.pixelsWide < Int(image.size.width) || rep.pixelsHigh < Int(image.size.height) {
                view.onZoom = { [weak self, weak view] in
                    guard let self, let view else { return }
                    view.onZoom = nil
                    self.prefetch?.cancel(); self.prefetch = nil; self.neighbor = nil
                    self.loadPage(source, zooming: view)
                }
            }
        case .file(let url, let hasSavedCopy, let imageFallback):
            caption.stringValue = prefix + url.lastPathComponent
            info.stringValue = url.deletingLastPathComponent().path
            setBody(message("正在读取…"))
            let current = index
            let allowsSaveAs = itemCount == 1
            loading = Task { [weak self] in
                // 文件状态与大小在后台读取，慢卷不阻塞主线程。
                let (content, size) = await PreviewReader.shared.classify(url, hasSavedCopy: hasSavedCopy, allowsSaveAs: allowsSaveAs, fallback: imageFallback)
                guard let self, !Task.isCancelled, self.index == current else { return }
                if let source = self.source {
                    guard let settings = try? await source.validate() else {
                        if !Task.isCancelled { self.close() }
                        return
                    }
                    guard !Task.isCancelled else { return }
                    if settings.excludeFromSharing { self.setSharing(excluded: true) }
                }
                if let size { self.info.stringValue = size + " · " + self.info.stringValue }
                switch content {
                case .quickLook:
                    guard let quickLook = QLPreviewView(frame: .zero, style: .normal) else {
                        self.setBody(self.message("系统文件预览不可用")); return
                    }
                    self.quickLook = quickLook; self.setBody(quickLook); quickLook.previewItem = url as NSURL
                case .failure(let text): self.setBody(self.message(text))
                case .image(let data, let failure):
                    guard let image = NSImage(data: data) else { self.setBody(self.message(failure)); return }
                    let view = self.imageView ?? ImageScrollView(); self.imageView = view
                    self.setBody(view); view.image = image
                case .text(let text, let language, let truncated):
                    if truncated { self.info.stringValue += " · 仅显示前 \(HistoryViewModel.bytes(Int64(FilePreviewContent.textLimit)))" }
                    self.displayText(text, language: language)
                }
            }
        case .text(let title, let subtitle, let content):
            caption.stringValue = prefix + title
            info.stringValue = subtitle
            displayText(content, language: nil)
        }
    }
    private func displayText(_ text: String, language: String?) {
        let view = CodeTextView.make(text: text, editable: false)
        setBody(view)
        let current = index
        loading = Task { [weak self, weak view] in
            guard !Task.isCancelled,
                  let highlight = await SyntaxHighlighter.detail.highlight(text, languageHint: language, limit: Self.highlightLimit),
                  let self, !Task.isCancelled, self.index == current, let textView = view?.documentView as? NSTextView else { return }
            CodeTextView.apply(highlight, to: textView)
            self.appearance = textView.observe(\.effectiveAppearance) { textView, _ in
                MainActor.assumeIsolated { CodeTextView.apply(highlight, to: textView) }
            }
        }
    }
    private func loadPage(_ source: QuickSwitcherPreview, zooming view: ImageScrollView?, cached: Item? = nil, direction: Int = 0) {
        let current = index
        let maxPixels = view == nil ? previewPixelSize(parent: window?.parent) : Int.max
        loading = Task { [weak self, weak view] in
            do {
                let item: Item
                if let cached { item = cached }
                else { item = try await source.load(current, maxPixelSize: maxPixels) }
                let settings = try await source.validate()
                guard let self, !Task.isCancelled, self.index == current else { return }
                if settings.excludeFromSharing { self.setSharing(excluded: true) }
                self.loading = nil
                if let view, case .image(let image, _) = item, image.size == view.image?.size {
                    view.replaceResolution(image)
                } else {
                    self.displayItem(item)
                    // 发生实际翻页后才按方向预取一张内嵌图片。外部文件随时可变，不预取。
                    let next = current + direction
                    if direction != 0, source.pages.indices.contains(next), case .image = source.pages[next] {
                        self.prefetch = Task(priority: .utility) { [weak self] in
                            defer { if !Task.isCancelled { self?.prefetch = nil } }
                            guard let adjacent = try? await source.load(next, maxPixelSize: maxPixels),
                                  case .image = adjacent, !Task.isCancelled, self?.index == current else { return }
                            self?.neighbor = (next, adjacent)
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self?.close()
            }
        }
    }
    private func message(_ text: String) -> NSView {
        let label = NSTextField(wrappingLabelWithString: text); label.alignment = .center; label.textColor = .secondaryLabelColor
        let box = NSView(); label.translatesAutoresizingMaskIntoConstraints = false; box.addSubview(label)
        NSLayoutConstraint.activate([label.centerXAnchor.constraint(equalTo: box.centerXAnchor), label.centerYAnchor.constraint(equalTo: box.centerYAnchor),
                                     label.widthAnchor.constraint(lessThanOrEqualTo: box.widthAnchor, constant: -40)])
        return box
    }
    @objc private func previousItem() { index = max(0, index - 1); displayItem(direction: -1) }
    @objc private func nextItem() { index = min(itemCount - 1, index + 1); displayItem(direction: 1) }
    @objc func pinCurrentItem() {
        guard let id = currentClipID, let onPin else { return }
        onPin(id)
        close()
    }
    /// 供静默测试触发钉住按钮逻辑而不弹窗，by AI.Coding。
    func configureForPinTesting(clipID: ClipID?) {
        currentClipID = clipID
        pinButton.isHidden = currentClipID == nil || onPin == nil
    }
    var pinButtonHiddenForTesting: Bool { pinButton.isHidden }
    #if DEBUG
    /// 只装载正文，不创建窗口、注册事件监听或调用系统展示端。
    func displayForTesting(_ item: Item) -> NSView? {
        source = nil; items = [item]; index = 0
        displayItem(item)
        return body.subviews.first
    }
    var hasContentForTesting: Bool {
        !body.subviews.isEmpty || !caption.stringValue.isEmpty || !info.stringValue.isEmpty ||
        appearance != nil || imageView != nil || quickLook != nil || source != nil || !items.isEmpty ||
        loading != nil || prefetch != nil || neighbor != nil
    }
    var imageForTesting: NSImage? { imageView?.image }
    var imagePageForTesting: Int? { imageView?.image == nil ? nil : index }
    var heldImagesForTesting: Int { items.count + (imageView?.image == nil ? 0 : 1) + (neighbor == nil ? 0 : 1) }
    var pendingImageTasksForTesting: Int { (loading == nil ? 0 : 1) + (prefetch == nil ? 0 : 1) }
    func nextImageForTesting() { nextItem() }
    #endif
    /// Space/Esc/关闭按钮统一走owner的关闭，文本视图获得焦点时也不吞掉Space，by AI.Coding。
    final class PreviewWindow: NSPanel {
        var onDismiss: () -> Void = {}
        override func cancelOperation(_ sender: Any?) { onDismiss() }
        override func close() { onDismiss() }
        override func sendEvent(_ event: NSEvent) {
            if event.type == .keyDown, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
               event.keyCode == 49 || event.keyCode == 53, (firstResponder as? NSTextView)?.hasMarkedText() != true { onDismiss(); return }
            super.sendEvent(event)
        }
    }
}

/// 只读代码视图与编辑器共用：等宽字体、非连续布局保证大文件滚动流畅，高亮只改颜色不改文字，by AI.Coding。
@MainActor enum CodeTextView {
    static let fontSize: CGFloat = 12.5
    static func make(text: String, editable: Bool) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.hasVerticalScroller = true; scroll.borderType = .noBorder; scroll.drawsBackground = false
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = editable; view.isSelectable = true; view.isRichText = false; view.importsGraphics = false; view.allowsUndo = editable
        view.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular); view.textColor = .labelColor; view.drawsBackground = false
        view.textContainerInset = NSSize(width: 6, height: 8)
        view.isAutomaticQuoteSubstitutionEnabled = false; view.isAutomaticDashSubstitutionEnabled = false; view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false; view.isContinuousSpellCheckingEnabled = false; view.isAutomaticLinkDetectionEnabled = false
        view.layoutManager?.allowsNonContiguousLayout = true
        view.string = text
        return scroll
    }
    /// 只在文字未变时着色；颜色写入textStorage但不经过撤销管理器，撤销/重做只记录用户输入。
    static func apply(_ highlight: SyntaxHighlight, to view: NSTextView) {
        guard let storage = view.textStorage else { return }
        let dark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let length = storage.length
        storage.beginEditing()
        storage.addAttribute(.foregroundColor, value: NSColor.labelColor, range: NSRange(location: 0, length: min(length, highlight.analyzedUTF16Count)))
        for span in highlight.spans where NSMaxRange(span.range) <= length {
            storage.addAttribute(.foregroundColor, value: SyntaxStyle.color(span.style, dark: dark), range: span.range)
        }
        storage.endEditing()
    }
}

/// 图片按适应窗口显示并居中；双击在适应/实际大小间切换，窗口缩放时未手动缩放则继续适应，by AI.Coding。
@MainActor final class ImageScrollView: NSScrollView {
    private let imageView = NSImageView()
    private var fitting = true
    var onZoom: (() -> Void)?
    private var replacing = false
    func replaceResolution(_ original: NSImage) {
        replacing = true
        image = original
        replacing = false
    }
    var image: NSImage? {
        didSet {
            imageView.image = image
            guard !replacing else { return }
            imageView.frame = NSRect(origin: .zero, size: image?.size ?? .zero)
            fitting = true; fit()
        }
    }
    init() {
        super.init(frame: .zero)
        contentView = CenteringClipView(); drawsBackground = false
        hasVerticalScroller = true; hasHorizontalScroller = true; autohidesScrollers = true
        allowsMagnification = true; minMagnification = 0.02; maxMagnification = 16
        imageView.imageScaling = .scaleAxesIndependently; documentView = imageView
        let doubleClick = NSClickGestureRecognizer(target: self, action: #selector(toggleZoom)); doubleClick.numberOfClicksRequired = 2
        addGestureRecognizer(doubleClick)
    }
    required init?(coder: NSCoder) { nil }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); if fitting { fit() } }
    override func magnify(with event: NSEvent) {
        fitting = false
        super.magnify(with: event)
        if magnification > fitScale { onZoom?() }
    }
    private var fitScale: CGFloat {
        guard let size = image?.size, size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return 1 }
        return min(1, bounds.width / size.width, bounds.height / size.height)
    }
    private func fit() { magnification = fitScale }
    @objc private func toggleZoom() {
        fitting.toggle()
        if fitting || abs(fitScale - 1) < 0.01 { fitting = true; fit() } else { magnification = 1; onZoom?() }
    }
    private final class CenteringClipView: NSClipView {
        override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
            var rect = super.constrainBoundsRect(proposed)
            guard let document = documentView else { return rect }
            if rect.width > document.frame.width { rect.origin.x = (document.frame.width - rect.width) / 2 }
            if rect.height > document.frame.height { rect.origin.y = (document.frame.height - rect.height) / 2 }
            return rect
        }
    }
}
