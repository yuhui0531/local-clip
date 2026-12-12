// 快速切换分页只持有轻量索引。每次翻页和放大都复查当前记录，关闭后不保留原图。
import AppKit
import ImageIO
import LocalClipCore

struct QuickSwitcherPreview: Sendable {
    enum Page: Sendable { case image(Int), file(Int), text(Int) }
    let store: HistoryStore
    let clock: any ClipClock
    let index: ClipPreviewIndex
    let pages: [Page]

    init(store: HistoryStore, clock: any ClipClock, id: ClipID) async throws {
        self.store = store
        self.clock = clock
        let index = try await store.previewIndex(id: id, at: clock.now())
        self.index = index
        var pages: [Page] = []
        for (item, types) in index.types.enumerated() {
            try Task.checkCancellation()
            if index.metadata.summary.kind == .file {
                pages.append(.file(item))
                continue
            }
            if types.contains(where: { [SupportedType.jpeg, SupportedType.png, SupportedType.tiff].contains($0) }) {
                pages.append(.image(item))
            }
            if index.metadata.summary.kind == .mixed,
               types.contains(where: { [SupportedType.fileURL, SupportedType.string, SupportedType.url, SupportedType.html, SupportedType.rtf].contains($0) }) {
                pages.append(.text(item))
            }
        }
        self.pages = pages
    }

    func validate() async throws -> SettingsSnapshot {
        let summary = index.metadata.summary
        let current = try await store.metadata(id: summary.id, at: clock.now())
        let settings = try await store.settings()
        try Task.checkCancellation()
        guard current.summary.outputFingerprint == summary.outputFingerprint,
              !settings.hideContents else { throw StoreError.stalePreview }
        return settings
    }

    /// 显式位图表示与逻辑尺寸分开，避免高分屏把源图或下采样结果的像素数翻倍。
    @MainActor static func bitmap(_ image: CGImage, originalSize size: PixelSize) -> NSImage {
        let original = NSSize(width: size.width, height: size.height)
        let bitmap = NSBitmapImageRep(cgImage: image)
        bitmap.size = original
        let preview = NSImage(size: original)
        preview.addRepresentation(bitmap)
        return preview
    }

    @MainActor func load(_ offset: Int, maxPixelSize: Int) async throws -> QuickPreview.Item {
        guard pages.indices.contains(offset) else { throw StoreError.notFound }
        try Task.checkCancellation()
        let summary = index.metadata.summary
        let item: Int
        switch pages[offset] {
        case .image(let position), .file(let position), .text(let position): item = position
        }
        let value = try await store.previewItem(index, item: item, at: clock.now())
        try Task.checkCancellation()
        if case .text = pages[offset] {
            let text = value.plainText ?? RichContent.attributed(value).string
            let subtitle = [HistoryView.sourceName(summary.source), HistoryViewModel.bytes(index.metadata.outputByteCount)]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            return .text(title: summary.title ?? HistoryView.kindName(summary.kind), subtitle: subtitle, content: text)
        }
        let hasCopy = index.savedFileCopyIndexes.contains(item)
        let copy = hasCopy ? try? await store.exportAccess(id: summary.id) : nil
        let result = try await PreviewReader.shared.image(value, file: summary.kind == .file, copy: copy,
                                                         index: item, maxPixelSize: maxPixelSize)
        try Task.checkCancellation()
        switch result {
        case let .pixels(image, size, bytes):
            return .image(Self.bitmap(image, originalSize: size), bytes: bytes)
        case .tooManyPixels(let size):
            return .text(title: value.fileURL?.lastPathComponent ?? "图片", subtitle: size.label, content: size.previewLimitMessage)
        case .unavailable:
            if let url = value.fileURL { return .file(url, hasSavedCopy: hasCopy, imageFallback: value) }
            return .text(title: "图片", subtitle: "", content: "无法读取图片，仍可复制原件。")
        }
    }
}

/// 只在后台串行执行 ImageIO、文件读取和分类，沿用调用方的取消状态。
actor PreviewReader {
    static let shared = PreviewReader()
    enum Image: Sendable {
        case pixels(CGImage, PixelSize, Int), tooManyPixels(PixelSize), unavailable
    }
    func image(_ item: PasteboardItemValue, file: Bool, copy: ClipExportAccess?, index: Int, maxPixelSize: Int) throws -> Image {
        try Task.checkCancellation()
        let result: RichContent.PreviewImage
        if file, let url = item.fileURL {
            result = RichContent.readImageFile(url, savedCopy: copy, index: index, imageFallback: item)
        } else {
            result = RichContent.embeddedImage(.init([item]))
        }
        try Task.checkCancellation()
        switch result {
        case .image(let data):
            guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let size = ThumbnailRenderer.pixelSize(source),
                  let image = ThumbnailRenderer.decode(source, maxPixelSize: maxPixelSize) else { return .unavailable }
            return .pixels(image, size, data.count)
        case .tooManyPixels(let size): return .tooManyPixels(size)
        case .notImage, .unavailable: return .unavailable
        }
    }
    func originalImages(_ payload: ClipboardPayload) -> [Data?] {
        var images: [Data?] = []
        for item in payload.items {
            guard !Task.isCancelled else { return [] }
            images.append(RichContent.fullImage(.init([item])))
        }
        return images
    }
    func classify(_ url: URL, hasSavedCopy: Bool, allowsSaveAs: Bool, fallback: PasteboardItemValue?) -> (FilePreviewContent, String?) {
        let result = FilePreviewContent.classify(url, hasSavedCopy: hasSavedCopy, allowsSaveAs: allowsSaveAs, imageFallback: fallback)
        guard !Task.isCancelled else { return (result, nil) }
        return (result, (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { HistoryViewModel.bytes(Int64($0)) })
    }
}
