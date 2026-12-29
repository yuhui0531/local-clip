// 文件详情与管理检查器共享同一批后台路径检查，避免慢卷阻塞主线程，by AI.Coding。
import AppKit
import LocalClipCore

struct FileDetailStatus {
    /// 同一 URL 重新采集时路径指纹不变，副本内容和可用性却可能已改变。
    static func sameContent(_ old: ClipSummary, _ latest: ClipSummary) -> Bool {
        if old.kind == .file || latest.kind == .file { return Key(old) == Key(latest) }
        return old.id == latest.id && old.outputFingerprint == latest.outputFingerprint
    }

    /// 标题、收藏、分类变化不重新查盘；重采同一路径或替换副本后必须刷新。
    struct Key: Equatable, Sendable {
        let id: ClipID
        let fingerprint: String?
        let copiedAt: Instant
        let copies: Int
        let urls: [URL]
        init(_ row: ClipSummary, urls: [URL] = []) {
            id = row.id; fingerprint = row.outputFingerprint
            copiedAt = row.lastCopiedAt; copies = row.copyCount; self.urls = urls
        }
    }
    let key: Key
    let unavailable: Set<Int>
    let icons: [Int: NSImage]
    var existingURLs: [URL] { key.urls.indices.compactMap { unavailable.contains($0) ? nil : key.urls[$0] } }

    /// 仅在后台取图标，跨线程传输编码数据，视图使用时才创建 NSImage。
    static func iconData(_ url: URL) -> Data? { NSWorkspace.shared.icon(forFile: url.path).tiffRepresentation }

    /// 只为实际展示的前四项读取图标。取消时即使当前系统调用不能中止，也不再探测后续路径。
    @MainActor static func load(_ key: Key,
                                exists: @escaping @Sendable (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
                                icon: @escaping @Sendable (URL) -> Data? = iconData) async -> FileDetailStatus? {
        guard !Task.isCancelled, !key.urls.isEmpty else { return nil }
        let task = Task.detached(priority: .utility) {
            var missing: Set<Int> = [], data: [Int: Data] = [:]
            for (index, url) in key.urls.enumerated() {
                if Task.isCancelled { break }
                if !exists(url) { missing.insert(index) }
                if index < 4, !Task.isCancelled { data[index] = icon(url) }
            }
            return (missing, data)
        }
        let (missing, data) = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        guard !Task.isCancelled else { return nil }
        return .init(key: key, unavailable: missing, icons: data.compactMapValues { NSImage(data: $0) })
    }

    /// 原件可能在文档缩略图生成时被替换，只有读取前后文件身份一致才能展示。
    static func verifiedPreview(_ url: URL, render: @Sendable (URL) async -> FileCardPreview = { await FileCardPreview.render(fileAt: $0) }) async -> FileCardPreview {
        guard !Task.isCancelled,
              let version = await Task.detached(priority: .utility, operation: { FileReferencePreviewVersion.read([url]) }).value,
              !Task.isCancelled else { return .unavailable }
        let result = await render(url)
        guard !Task.isCancelled, await Task.detached(priority: .utility, operation: { version.isCurrent() }).value,
              !Task.isCancelled else { return .unavailable }
        return result
    }
}
