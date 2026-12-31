// 只读拖放载荷桥，任何读取前后检查当前版本和可见性，by AI.Coding。
import Foundation
import Synchronization
public final class ClipExportAccess: Sendable {
    public let id: ClipID
    public let revision: Int64
    public let types: [String]
    private let active = Mutex(true)
    private let clock: any ClipClock
    private let expires: Instant
    public func cancel() { active.withLock { $0 = false } }
    public func checkValid() throws { let db = try SQLiteConnection(database, readonly: true); defer { try? db.close() }; try validate(db) }
    private let database: URL
    private let contentHash: String
    private let fileCopies: [Int64: String]?
    /// 拖放租约和可见性共用存储时钟，虚拟时间不被系统时间穿透，by AI.Coding。
    init(database: URL, id: ClipID, revision: Int64, types: [String], contentHash: String, fileCopies: [Int64: String]? = nil, clock: any ClipClock = SystemClock()) {
        self.database = database; self.id = id; self.revision = revision; self.types = types; self.contentHash = contentHash
        self.fileCopies = fileCopies
        self.clock = clock; expires = clock.now() + 600_000
    }

    /// 路径探测和副本校验不占用存储 actor，也不在探测原件期间持有数据库快照。
    func fileOutput(at: Instant, useConfirmedCopy: Bool, using extractor: (Representation) -> String?,
                    beforeResolution: ((URL) -> Void)?) throws -> PreparedClipboardOutput {
        let original = try withFileSnapshot(at: at) { db in
            try HistoryStore.readPayload(db, id: id, using: extractor)
        }
        let root = database.deletingLastPathComponent().deletingLastPathComponent()
        let lease = FileOutputLease()
        var assembled = false
        defer { if !assembled { lease.discard() } }
        let items = try original.items.enumerated().map { index, item in
            try Task.checkCancellation()
            guard let url = item.fileURL else { return item }
            let digest = fileCopies?[Int64(index)]
            if !useConfirmedCopy || digest == nil {
                // 普通复制只在有副本可回退时查询原件。队列未保存副本时需要确认引用仍可用。
                guard digest != nil || useConfirmedCopy else { return item }
                beforeResolution?(url)
                try Task.checkCancellation()
                if FileManager.default.isReadableFile(atPath: url.path) { return item }
                guard digest != nil else { throw QueueFileUnavailable() }
            }
            let savedRow = try withFileSnapshot(at: max(at, clock.now())) { db in
                guard let row = try CachedFileCopy.row(db, id: id, index: index), row.text("digest") == digest else {
                    throw StoreError.corruptPayload
                }
                return row
            }
            let saved = try CachedFileCopy.verified(savedRow)
            try Task.checkCancellation()
            let restored = try DragFileStorage.stage(saved, root: root, fileName: url.lastPathComponent, lease: lease)
            return CachedFileCopy.replacingReference(in: item, original: url, with: restored)
        }
        try Task.checkCancellation()
        try withFileSnapshot(at: max(at, clock.now())) { _ in }
        assembled = true
        return PreparedClipboardOutput(ClipboardPayload(items), files: lease)
    }

    private func withFileSnapshot<T>(at: Instant, read: (SQLiteConnection) throws -> T) throws -> T {
        let db = try SQLiteConnection(database, readonly: true)
        defer { try? db.close() }
        try db.exec("PRAGMA mmap_size=201326592; BEGIN")
        try validate(db, at: at)
        return try read(db)
    }

    /// 每个项目独立延迟读取，版本复查后才向目标返回真实格式。
    public func itemData(index: Int, type: String) throws -> Data {
        let payload = try itemPayload(index: index, type: type)
        guard type == SupportedType.fileURL || (type == SupportedType.url && fileCopies?[Int64(index)] != nil),
              let candidate = PasteboardItemValue([.init(SupportedType.fileURL, payload.data)]).fileURL else { return payload.data }
        let url: URL
        if type == SupportedType.url {
            // 网页和同一剪贴板项目中的独立文件地址保持原始字节。
            let original = try itemPayload(index: index, type: SupportedType.fileURL)
            guard let originalURL = PasteboardItemValue([.init(SupportedType.fileURL, original.data)]).fileURL,
                  CachedFileCopy.referencesSameFile(candidate, as: originalURL) else { return payload.data }
            url = originalURL
        } else { url = candidate }
        // 拖放与普通复制使用相同的失效路径回退。
        let db = try SQLiteConnection(database, readonly: true); defer { try? db.close() }
        try validate(db)
        let root = database.deletingLastPathComponent().deletingLastPathComponent()
        let restored = try CachedFileCopy.restoreIfNeeded(url, db: db, id: id, index: index, root: root)
        try checkValid()
        return restored.map { Data($0.absoluteString.utf8) } ?? payload.data
    }
    /// 另存为保留原文件名，只读取副本是否存在，不提前加载正文。
    public func savedFileName(index: Int) throws -> String? {
        let db = try SQLiteConnection(database, readonly: true); defer { try? db.close() }; try validate(db)
        guard try db.scalarInt("SELECT COUNT(*) FROM file_copies WHERE clipID=? AND itemIndex=?", [.text(id), .integer(Int64(index))]) == 1 else { return nil }
        let original = try itemPayload(index: index, type: SupportedType.fileURL).data
        return PasteboardItemValue([.init(SupportedType.fileURL, original)]).fileURL?.lastPathComponent
    }
    /// 卡片预览用：原件被删或无权读取时，按摘要复用输出已保存副本；没有副本返回nil，by AI.Coding。
    public func savedFileURL(index: Int) throws -> URL? {
        guard let name = try savedFileName(index: index) else { return nil }
        let db = try SQLiteConnection(database, readonly: true); defer { try? db.close() }; try validate(db)
        guard let payload = try CachedFileCopy.read(db, id: id, index: index) else { return nil }
        let root = database.deletingLastPathComponent().deletingLastPathComponent()
        let url = try DragFileStorage.write(payload, root: root, fileName: name, isFileCopy: true).url
        try checkValid()
        return url
    }
    /// 另存为直接使用已验证的历史副本，不依赖原路径或生成临时文件。
    public func savedFileData(index: Int) throws -> Data {
        let db = try SQLiteConnection(database, readonly: true); defer { try? db.close() }; try validate(db)
        guard let payload = try CachedFileCopy.read(db, id: id, index: index) else { throw StoreError.notFound }
        try checkValid()
        return payload.data
    }
    private func itemPayload(index: Int, type: String) throws -> VerifiedExportPayload {
        let db = try SQLiteConnection(database, readonly: true); defer { try? db.close() }; try validate(db)
        // 与主存储连接使用相同的有界映射；不支持映射时SQLite继续使用普通读取，by AI.Coding。
        try db.exec("PRAGMA mmap_size=201326592")
        guard let row = try db.rows("SELECT payload,digest,byteCount FROM representations JOIN blobs ON digest=blobDigest WHERE clipID=? AND itemIndex=? AND type=?", [.text(id), .integer(Int64(index)), .text(type)]).first else { throw StoreError.notFound }
        let payload = try VerifiedExportPayload(row.data("payload"), expectedDigest: row.text("digest"), expectedByteCount: row.int("byteCount"))
        let current = try SQLiteConnection(database, readonly: true); defer { try? current.close() }; try validate(current)
        return payload
    }
    public func itemTypes() throws -> [[String]] {
        let db = try SQLiteConnection(database, readonly: true); defer { try? db.close() }; try validate(db)
        let rows = try db.rows("SELECT itemIndex,type FROM representations WHERE clipID=? ORDER BY itemIndex,type", [.text(id)])
        let groups = Dictionary(grouping: rows) { Int($0.int("itemIndex")) }
        return groups.keys.sorted().map { groups[$0]!.map { $0.text("type") } }
    }
    /// 目标请求文件URL时同步兑现；不等待actor/主线程任务，避免pasteboard回调死锁，by AI.Coding。
    public func materializeDragFile(index: Int, type: String, fileName: String) throws -> (url: URL, created: Bool) {
        let root = database.deletingLastPathComponent().deletingLastPathComponent()
        let payload = try itemPayload(index: index, type: type)
        let file = try DragFileStorage.write(payload, root: root, fileName: fileName)
        do { try checkValid(); return file }
        catch {
            // 写入中记录被删除/会话取消时，不发布路径，也不删此前已交给外部应用的文件。
            if file.created { try? DragFileStorage.remove([file.url], root: root) }
            throw error
        }
    }
    /// 延迟输出复用历史的采集期限，不能因应用内使用置前延长租约。
    private func validate(_ db: SQLiteConnection, at: Instant? = nil) throws {
        guard active.withLock({ $0 }), clock.now() < expires else { throw StoreError.notFound }
        // 拖放验证不可变内容身份；无关采集或设置提交不使当前记录失效。
        guard try db.scalarInt("PRAGMA user_version") == Schema.version else { throw StoreError.stalePreview }
        guard try db.scalarText("SELECT contentHash FROM clips WHERE id=?", [.text(id)]) == contentHash else { throw StoreError.notFound }
        if let fileCopies, try CachedFileCopy.versions(db, id: id) != fileCopies { throw StoreError.stalePreview }
        let settings = try Schema.readSettings(db)
        let cutoff = retentionCutoff(settings: settings, at: at ?? clock.now())
        guard try db.scalarInt("SELECT COUNT(*) FROM clips WHERE id=? AND (? IS NULL OR (\(protectedSQL)) OR \(captureTimeSQL)>?)",
                               [.text(id), cutoff.map(SQLValue.integer) ?? .null, cutoff.map(SQLValue.integer) ?? .null]) == 1 else { throw StoreError.notFound }
    }
}

// 校验结果与不可变字节一起传递；拖出文件不再重复哈希，也不接受未经校验的摘要，by AI.Coding。
struct VerifiedExportPayload {
    let data: Data
    let digest: String
    init(_ data: Data) {
        self.data = data
        digest = ContentFingerprint.hash(data)
    }
    init(_ data: Data, expectedDigest: String, expectedByteCount: Int64) throws {
        guard Int64(data.count) == expectedByteCount else { throw StoreError.corruptPayload }
        self.init(data)
        guard digest == expectedDigest else { throw StoreError.corruptPayload }
    }
}
