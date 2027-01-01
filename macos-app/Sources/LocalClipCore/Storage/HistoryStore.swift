// 存储写入由 actor 串行协调，事务内没有 await，by AI.Coding。
import Foundation
import Darwin

let protectedSQL = "isFavorite=1 OR EXISTS(SELECT 1 FROM clip_categories WHERE clipID=clips.id)"
let ordinarySQL = "isFavorite=0 AND NOT EXISTS(SELECT 1 FROM clip_categories WHERE clipID=clips.id)"
// 旧版最近复制可能包含应用内使用。保留期沿用旧截止基准，自动识别仅信任可确认的外部采集时间。
let captureTimeSQL = "COALESCE(lastCapturedAtMs,legacyRetentionAtMs,lastCopiedAtMs)"
private let imageCaptureTimeSQL = "COALESCE(clips.lastCapturedAtMs,clips.firstCopiedAtMs)"
func retentionCutoff(settings: SettingsSnapshot, at: Instant) -> Int64? {
    settings.retentionDays == 0 ? nil : at - Int64(settings.retentionDays) * dayMS
}

public actor HistoryStore: HistoryRepository, ClipboardOutputRepository {
    /// 只保留最近一次非空检索。候选 ID 用于缩小范围，已排序首页独立于候选数量上限。
    private struct SearchCache {
        let literal: String
        let filterSignature: String
        let revision: Int64
        let stamp: DatabaseStamp
        let at: Instant
        let ids: [ClipID]?
        var longText: LongTextMatches?
        /// 管理器按排名收集完整的有限 ID 列表，换页只取对应切片。
        var ordered: (signature: String, generation: Int64)?
        var firstPage: (signature: String, size: Int, withContext: Bool, page: SearchPage)?
    }
    private struct SearchExecution {
        var page: SearchPage
        var candidateIDs: [ClipID]?
        var indexIsComplete: Bool
    }
    private struct SearchContextKey: Hashable {
        var id: ClipID
        var literal: Data
    }
    let strategy: CommitStrategy
    let databaseURL: URL
    /// 图片文字派生表可用；旧库补建失败时为false，历史照常使用，只是不提供图片文字搜索，下次打开再补建，by AI.Coding。
    public nonisolated let imageTextReady: Bool
    let clock: any ClipClock
    let extractor: @Sendable (Representation) -> String?
    var listeners: [UUID: AsyncStream<HistoryEvent>.Continuation] = [:]
    private var previews: [UUID: (preview: ChangePreview, selection: SearchValidity?)] = [:]
    var unavailable = false
    private let allowSmallQuota: Bool
    // 仅复用按本实例配额规则成功校验的解码结果，每次仍以库里的版本和原始字节为准。
    private var decodedSettings: (document: Data, value: SettingsSnapshot)?
    #if DEBUG
    private(set) var settingsDecodeCount = 0
    #endif
    // 打开阶段已校验库；仅首次恢复复用，后续恢复仍重新检查，by AI.Coding。
    private var openingValidation: DatabaseStamp?
    struct DatabaseStamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modifiedSeconds: time_t
        let modifiedNanos: Int
        let changedSeconds: time_t
        let changedNanos: Int

        init?(_ url: URL) {
            var info = stat()
            guard url.path.withCString({ lstat($0, &info) }) == 0 else { return nil }
            device = info.st_dev; inode = info.st_ino; size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec; modifiedNanos = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec; changedNanos = info.st_ctimespec.tv_nsec
        }

        /// 搜索时只比较文件身份和内容修改时间。只读查询也可能更新 ctime，启动恢复仍严格比较所有字段。
        func matchesSearchData(_ other: DatabaseStamp?) -> Bool {
            guard let other else { return false }
            return device == other.device && inode == other.inode && size == other.size &&
                modifiedSeconds == other.modifiedSeconds && modifiedNanos == other.modifiedNanos
        }
    }
    /// 在写锁内核实旧缓存，记录同一连接上只随其他连接提交而改变的版本。
    private func cachedDataVersion(_ db: SQLiteConnection, stamp: DatabaseStamp) -> Int64? {
        guard stamp.matchesSearchData(DatabaseStamp(databaseURL)),
              let version = try? db.scalarInt("PRAGMA main.data_version"), version > 0 else { return nil }
        return version
    }
    /// COMMIT 已释放写锁。先取文件戳再复核版本，不能把期间另一连接的写入当成本次已知修改。
    private func verifiedCommitStamp(_ db: SQLiteConnection, previous: DatabaseStamp, version: Int64?) -> DatabaseStamp? {
        guard let version, let stamp = DatabaseStamp(databaseURL),
              previous.device == stamp.device, previous.inode == stamp.inode,
              (try? db.scalarInt("PRAGMA main.data_version")) == version else { return nil }
        return stamp
    }
    // 同步入库操作内复用同一策略快照，操作结束即释放，by AI.Coding。
    private var operationSettings: SettingsSnapshot?
    // finalize闭包结果保持actor隔离；同步事务无await，失败时统一清空，by AI.Coding。
    private var mutationRemovedIDs = Set<ClipID>()
    private enum IndexMaintenance { case unchanged, waitForSpace, resume }
    private var mutationIndex: IndexMaintenance = .unchanged
    // 仅缓存有限数量的字符统计，不保留正文；记录ID／指纹和可见性仍每次复查。
    private var characterCounts: [ClipID: (hash: String, count: Int)] = [:]
    private var searchCache: SearchCache?
    var longTextRebuildAfter: ClipID?
    var longTextRebuildFinished = false
    var longTextWaitingForSpace = false
    var damagedLongTextIndexIDs: Set<ClipID> = []
    package var longTextRepairPending = false
    private var searchContextRevision: Int64?
    private var searchContexts: [SearchContextKey: String] = [:]
    private var noMissingTextContentRevision: Int64?
    /// 后台只核对行是否缺失，不能据此跳过首次检索的旧 HTML 正文校验。
    private var backfillRowsComplete = false
    private var textVerificationStamp: DatabaseStamp?
    #if DEBUG
    private(set) var missingTextScans = 0
    #endif

    /// 派生表可由另一连接独立回收或改写，不一定推进历史修订号。
    private func checkTextVerification(_ stamp: DatabaseStamp?) {
        guard textVerificationStamp?.matchesSearchData(stamp) != true else { return }
        // 外部更新即使保留了正文行，也会使派生索引失效。不能沿用已经越过该行的游标。
        if textVerificationStamp != nil {
            htmlRebuildAfter = nil
            htmlRebuildFinished = false
            if !longTextWaitingForSpace { scheduleLongTextRepair() }
        }
        noMissingTextContentRevision = nil
        backfillRowsComplete = false
        verifiedHTML.removeAll(keepingCapacity: true)
        invalidateSearchCache()
        textVerificationStamp = stamp
    }

    /// 仅为已确认的本连接提交延续核对结果，不认领两次写锁之间的外部修改。
    private func advanceTextVerification(_ db: SQLiteConnection, from previous: DatabaseStamp?, version: Int64?) {
        if let previous, let current = verifiedCommitStamp(db, previous: previous, version: version) {
            textVerificationStamp = current
        } else {
            checkTextVerification(nil)
        }
    }
    #if DEBUG
    private(set) var narrowedSearchCount = 0
    var longTextCacheHits: Int { searchCache?.longText?.hits ?? 0 }
    /// 统计真正执行字面排名的次数，区分一次窗口刷新和内部多次重复排名。
    private(set) var literalRankingCount = 0
    private(set) var indexedLongTextCount = 0
    private(set) var textCapabilityBatchCount = 0
    #endif
    /// 高版本检查先于 pragma、恢复与任何写操作；仅应用启动首次开库且尚无 SQLite 连接时才可开启只读预读。
    public init(location: URL, clock: any ClipClock = SystemClock(), faults: any StorageFaultInjector = NoStorageFault(), initialSettings: SettingsSnapshot = .init(), prefetchForAppLaunch: Bool = false, allowSchemaChanges: Bool = true, extractor: @escaping @Sendable (Representation) -> String? = BasicTextDecoder.extract) throws {
        self.clock = clock; self.extractor = extractor
        // 仅显式建立小配额的测试库可使用较低上限，不能由持久配置本身放宽校验。
        allowSmallQuota = (1..<(100 * MiB)).contains(initialSettings.quotaBytes)
        let strategy = try CommitStrategy(root: location, faults: faults)
        if FileManager.default.fileExists(atPath: strategy.databaseURL.path) {
            if prefetchForAppLaunch {
                Self.adviseLaunchReadAhead(strategy.databaseURL)
            }
            // 读写打开让SQLite回滚崩溃遗留的热日志；只读取版本，高版本库不被修改。
            let db = try SQLiteConnection(strategy.databaseURL)
            // v5只允许已知的原子升级路径；更高或未知版本在任何写入前拒绝，by AI.Coding。
            let version = try db.scalarInt("PRAGMA user_version")
            guard version == 5 || version == Schema.version else { try db.close(); throw StoreError.incompatibleSchema }
            let validatedStamp = DatabaseStamp(strategy.databaseURL)
            try Self.validateDatabase(db)
            _ = try Schema.storeRevision(db, expectedVersion: version)
            _ = try Schema.readSettings(db, expectedVersion: version, allowSmallQuota: allowSmallQuota)
            let hasImageText = try db.scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='image_text'") == 1
            let hasFileCopies = try db.scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='file_copies'") == 1
            let columns = Set(try db.rows("PRAGMA table_info(clips)").map { $0.text("name") })
            let hasRetentionIndex = try db.rows("PRAGMA index_list(clips)").contains { $0.text("name") == "retention_expiry" }
            let needsRetention = !columns.contains("lastCapturedAtMs") || !columns.contains("legacyRetentionAtMs") || !hasRetentionIndex
            try db.close()
            // 手动接管失败后旧实例还要使用同一库。需要迁移时留给独立启动或具有回滚快照的内置安装。
            guard allowSchemaChanges || (version == Schema.version && hasImageText && hasFileCopies && !needsRetention) else {
                throw StoreError.incompatibleSchema
            }
            // 可选列允许旧版按原列清单读写，迁移和副本表补建共享一次原子提交。
            if version == 5 || !hasFileCopies || needsRetention {
                try strategy.commit(quota: .max, allowOverQuota: true) { db in
                    if version == 5 { try Schema.migrateV5(db) }
                    if !columns.contains("lastCapturedAtMs") { try db.exec("ALTER TABLE clips ADD COLUMN lastCapturedAtMs INTEGER") }
                    if !columns.contains("legacyRetentionAtMs") { try db.exec("ALTER TABLE clips ADD COLUMN legacyRetentionAtMs INTEGER") }
                    if !hasRetentionIndex { try db.exec(Schema.retentionIndexSQL) }
                    if !hasFileCopies { try db.exec(Schema.fileCopiesSQL) }
                }
            }
            // 同版本旧库只在单一事务内补建空派生表，不改动已有表与数据；失败回滚，原库保持可用。
            if hasImageText { imageTextReady = true }
            else {
                do { try strategy.commit(quota: .max, allowOverQuota: true) { try $0.exec(Schema.imageTextSQL) }; imageTextReady = true }
                catch { imageTextReady = false }
            }
            // 迁移和补表后的库由首次恢复重新验证，by AI.Coding。
            if version == Schema.version, hasFileCopies, hasImageText, !needsRetention {
                openingValidation = validatedStamp
            }
        } else {
            guard allowSchemaChanges else { throw StoreError.ioFailure }
            try initialSettings.validate(allowSmallQuota: allowSmallQuota)
            try strategy.initialize { try Schema.create($0, settings: initialSettings) }
            imageTextReady = true
        }
        self.strategy = strategy; databaseURL = strategy.databaseURL
    }
    /// 读取不可用状态不重放已提交写入。
    private func requireAvailable() throws {
        try strategy.requireActive()
        if unavailable { throw StoreError.postCommitUnavailable }
    }

    /// 在 actor 内等待既有同步读写结束，再阻止打开能够写原库的新连接。
    package func pauseForManualHandoff() {
        strategy.pausedForHandoff = true
    }

    /// 使用同一实例恢复本地状态；调用方必须已经重新拿到进程写者锁。
    package func resumeAfterManualHandoff() {
        openingValidation = nil
        previews.removeAll()
        invalidateUsageCaches()
        invalidateSearchCache()
        strategy.pausedForHandoff = false
    }
    /// 返回当前持久配置，只有确认版本与文档字节后才复用解码结果。
    public func settings() throws -> SettingsSnapshot {
        try requireAvailable()
        if let operationSettings { return operationSettings }
        return try strategy.readMetadata { db in
            let document = try db.readSettingsDocument(expectedVersion: Schema.version)
            // 修订号可能相同，Swift String 相等也不等同于持久化字节相等。
            if let decodedSettings, decodedSettings.document == document { return decodedSettings.value }
            let value = try Schema.decodeSettings(document, allowSmallQuota: allowSmallQuota)
            decodedSettings = (document, value)
            #if DEBUG
            settingsDecodeCount += 1
            #endif
            return value
        }
    }
    /// 名称只更新轻量元数据，原始表示与采集策略版本保持不变，by AI.Coding。
    public func renameClip(id: ClipID, title: String) throws {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard name.utf8.count <= 1024, !name.contains(where: { $0.isNewline }), !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw StoreError.invalidSettings }
        let settings = try settings()
        let current = try metadata(id: id, at: clock.now())
        let next = name.isEmpty ? nil : name
        guard current.summary.title != next else { return }
        // 名称是记录行的列：可检索、随删除级联，不再重写整份设置，by AI.Coding。
        // 不允许为名称淘汰历史，容量拒绝与提交失败保留原名。
        try mutate(quota: settings.quotaBytes, growth: 8192 + Int64(name.utf8.count) * 6) { db in
            try db.run("UPDATE clips SET title=?,normalizedTitle=? WHERE id=?", [next.map(SQLValue.text) ?? .null, next.map { .text(SearchNormalizer.normalize($0)) } ?? .null, .text(id)])
        }
    }
    /// 原地编辑保留记录身份与整理信息；指纹复查、正文和索引在同一事务更新，by AI.Coding。
    public func updateText(id: ClipID, text: String, expectedFingerprint: String) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ContentEditError.emptyText }
        guard text.utf8.count <= 50 * MiB else { throw ContentEditError.tooLarge }
        let settings = try settings()
        let payload = ClipboardPayload([.init([.init(SupportedType.string, Data(text.utf8))], declaredTypes: [SupportedType.string], plainText: text)])
        let hash = payload.fingerprint
        // 不调用ingest，避免暂停策略阻止修正，也不增加复制次数或触发历史淘汰。
        try mutate(quota: settings.quotaBytes, growth: payload.byteCount * 6 + 64 * 1024) { db in
            guard let row = try db.rows("SELECT *, (\(protectedSQL)) AS isProtected FROM clips WHERE id=?", [.text(id)]).first,
                  visible(row, at: clock.now(), settings: settings) else { throw StoreError.notFound }
            guard row.text("contentHash") == expectedFingerprint else { throw ContentEditError.contentChanged }
            let original = try readPayload(db, id: id)
            guard let originalText = original.editableText else { throw ContentEditError.unsupportedContent }
            // 未修改不重编码富文本，亦不触碰原分项与URL表示。
            guard text != originalText else { return }
            guard try db.scalarInt("SELECT COUNT(*) FROM clips WHERE contentHash=? AND id<>?", [.text(hash), .text(id)]) == 0 else { throw ContentEditError.duplicateContent }
            try db.run("DELETE FROM items WHERE clipID=?", [.text(id)])
            try db.run("DELETE FROM thumbnails WHERE clipID=?", [.text(id)])
            try db.run("UPDATE clips SET contentHash=?,kind=?,previewText=? WHERE id=?", [.text(hash), .text(payload.kind.rawValue), .text(String(text.prefix(180))), .text(id)])
            let declared = String(decoding: try JSONEncoder().encode([SupportedType.string]), as: UTF8.self)
            try db.run("INSERT INTO items VALUES(?,0,?)", [.text(id), .text(declared)])
            let data = Data(text.utf8), digest = ContentFingerprint.hash(data)
            // 与其他记录共享BLOB时校验字节；旧BLOB由现有事务回收器按引用清理。
            if let existing = try db.rows("SELECT payload FROM blobs WHERE digest=?", [.text(digest)]).first {
                guard existing.data("payload") == data else { throw StoreError.corruptPayload }
            } else { try db.run("INSERT INTO blobs VALUES(?,?,?)", [.text(digest), .integer(Int64(data.count)), .blob(data)]) }
            try db.run("INSERT INTO representations VALUES(?,0,?,?)", [.text(id), .text(SupportedType.string), .text(digest)])
            try LongTextIndex.insert(db, id: id, index: 0, plain: text.utf8.count > MiB ? "" : text, normalized: SearchNormalizer.normalize(text), single: true)
        }
        characterCounts[id] = nil
    }
    /// 分类名称去空白、NFC规范化与ASCII大小写去重，参数始终绑定。
    private func categoryName(_ value: String) throws -> String {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        guard (1...64).contains(name.count), !name.contains(where: { $0.isNewline }),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { throw CategoryError.invalidName }
        return name
    }
    /// 持久分类列表不与历史载荷混存；顺序按创建时间稳定排列。
    public func categories() throws -> [ClipCategory] {
        try requireAvailable()
        return try strategy.readMetadata { db in
            try db.rows("SELECT * FROM categories ORDER BY position,id").map { .init(id: $0.text("id"), name: $0.text("name"), colorHex: $0.text("colorHex"), position: Int($0.int("position"))) }
        }
    }
    /// 新建和重命名沿用候选提交与空间计量，失败不会先删除旧历史。
    public func createCategory(name value: String, colorHex: String) throws -> ClipCategory {
        guard colorHex.range(of: "^[0-9A-Fa-f]{6}$", options: .regularExpression) != nil else { throw StoreError.invalidSettings }
        let name = try categoryName(value), normalized = SearchNormalizer.normalize(name)
        let settings = try settings(), id = UUID().uuidString, at = clock.now()
        try mutate(quota: settings.quotaBytes, growth: 16 * 1024) { db in
            guard try db.scalarInt("SELECT COUNT(*) FROM categories WHERE normalizedName=?", [.text(normalized)]) == 0 else { throw CategoryError.duplicateName }
            try db.run("INSERT INTO categories VALUES(?,?,?,?,?,(SELECT COALESCE(MAX(position),-1)+1 FROM categories))", [.text(id), .text(name), .text(normalized), .integer(at), .text(colorHex)])
        }
        return .init(id: id, name: name, colorHex: colorHex)
    }
    /// 重命名只改名称，不更换ID，因此原归属及当前筛选保持。
    public func renameCategory(id: String, name value: String, colorHex: String) throws {
        guard colorHex.range(of: "^[0-9A-Fa-f]{6}$", options: .regularExpression) != nil else { throw StoreError.invalidSettings }
        let name = try categoryName(value), normalized = SearchNormalizer.normalize(name)
        let settings = try settings()
        try mutate(quota: settings.quotaBytes, growth: 8192) { db in
            guard try db.scalarInt("SELECT COUNT(*) FROM categories WHERE id=?", [.text(id)]) == 1 else { throw CategoryError.notFound }
            guard try db.scalarInt("SELECT COUNT(*) FROM categories WHERE normalizedName=? AND id<>?", [.text(normalized), .text(id)]) == 0 else { throw CategoryError.duplicateName }
            try db.run("UPDATE categories SET name=?,normalizedName=?,colorHex=? WHERE id=?", [.text(name), .text(normalized), .text(colorHex), .text(id)])
        }
    }
    /// 版本随每次持久变更递增。
    private func revision(_ db: SQLiteConnection) throws -> Int64 { try Schema.storeRevision(db) }
    /// 与 captureTimeSQL 一致，包括尚未写入独立采集时间的旧记录。
    private func captureTime(_ row: [String: SQLValue]) -> Instant {
        if case .integer(let captured) = row["lastCapturedAtMs"] { return captured }
        if case .integer(let legacy) = row["legacyRetentionAtMs"] { return legacy }
        return row.int("lastCopiedAtMs")
    }
    /// 可见性先应用期限，不能靠异步清理决定是否允许访问。
    private func visible(_ row: [String: SQLValue], at: Instant, settings: SettingsSnapshot) -> Bool {
        if row.int("isProtected") == 1 { return true }
        guard let cutoff = retentionCutoff(settings: settings, at: at) else { return true }
        return captureTime(row) > cutoff
    }
    /// 临时触发器捕获所有级联删除，只查本次失去引用的digest，by AI.Coding。
    private func trackBlobRemovals(_ db: SQLiteConnection) throws {
        guard !db.tracksBlobRemovals else { return }
        try db.exec("CREATE TEMP TABLE removed_blob_refs(digest TEXT PRIMARY KEY); CREATE TEMP TRIGGER track_removed_blob_refs AFTER DELETE ON main.representations BEGIN INSERT OR IGNORE INTO removed_blob_refs VALUES(old.blobDigest); END;")
        // 同一连接记录实际删除ID，覆盖级联/期限/配额淘汰，不扫描所有缓存ID。
        try db.exec("CREATE TEMP TABLE removed_clips(id TEXT PRIMARY KEY); CREATE TEMP TRIGGER track_removed_clips AFTER DELETE ON main.clips BEGIN INSERT OR IGNORE INTO removed_clips VALUES(old.id); END;")
        db.tracksBlobRemovals = true
    }
    /// 共享BLOB只有最后引用消失才删除，不扫描未变更记录；名称随记录行级联删除。
    private func garbageCollect(_ db: SQLiteConnection) throws {
        guard db.tracksBlobRemovals else {
            try db.exec("DELETE FROM blobs WHERE digest IS NULL")
            return
        }
        try db.exec("DELETE FROM blobs WHERE digest IS NULL; DELETE FROM blobs WHERE digest IN (SELECT digest FROM removed_blob_refs) AND NOT EXISTS(SELECT 1 FROM representations WHERE blobDigest=blobs.digest); DELETE FROM removed_blob_refs")
    }
    /// 共用候选配额算法，预览与实际执行不能采用不同淘汰规则。
    private func fitCandidate(_ db: SQLiteConnection, pending: Int64, quota: Int64, protectedID: ClipID?, allowOverQuota: Bool) throws {
        // 长文加速索引可完全重建，先回收它，不能因此多淘汰用户历史。
        var total = try CommitStrategy.pageBytes(db) + pending
        if total > quota {
            try LongTextIndex.reclaim(db)
            total = try CommitStrategy.pageBytes(db) + pending
        }
        while total > quota {
            let candidate = try db.scalarText("SELECT id FROM clips WHERE \(ordinarySQL) AND id<>? ORDER BY lastCopiedAtMs,firstCopiedAtMs,id LIMIT 1", [.text(protectedID ?? "")])
            guard !candidate.isEmpty else { break }
            try trackBlobRemovals(db)
            let digests = try db.rows("SELECT DISTINCT blobDigest FROM representations WHERE clipID=?", [.text(candidate)]).map { $0.text("blobDigest") }
            try db.run("DELETE FROM clips WHERE id=?", [.text(candidate)])
            for digest in digests {
                try db.run("DELETE FROM blobs WHERE digest=? AND NOT EXISTS(SELECT 1 FROM representations WHERE blobDigest=blobs.digest)", [.text(digest)])
            }
            total = try CommitStrategy.pageBytes(db) + pending
        }
        guard total > quota else { return }
        try db.exec("DELETE FROM thumbnails")
        if imageTextReady, try CommitStrategy.pageBytes(db) + pending > quota {
            // 回收派生索引后，原来已识别的存活图片可能重新进入候选集。
            try db.exec("DELETE FROM image_text")
            emptyImageQueue = nil
        }
        if !allowOverQuota, try CommitStrategy.pageBytes(db) + pending > quota { throw StoreError.quotaExceeded }
    }
    private struct CommittedMutation {
        let revision: Int64
        let removedCount: Int
    }

    /// 单一候选变更入口；淘汰只发生于候选，对外发布仍是一个原子点。
    @discardableResult
    private func mutate(operation: String = UUID().uuidString, quota: Int64, allowOverQuota: Bool = false, growth: Int64 = 0,
                        trim: Bool = false, protectedID: ClipID? = nil, preservesEmptyImageQueue: Bool = false, insertingClip: Bool = false,
                        _ body: (SQLiteConnection) throws -> Void) throws -> CommittedMutation {
        try requireAvailable()
        let started = ContinuousClock.now
        let timing = (try? settings().timingEnabled) == true
        defer { if timing { StageTiming.record("storage_commit", since: started, count: 1) } }
        let previousTextStamp = textVerificationStamp
        var textVersion: Int64?, queueVersion: Int64?
        var committedRevision: Int64 = 0
        mutationRemovedIDs.removeAll()
        defer { mutationRemovedIDs.removeAll(); mutationIndex = .unchanged }
        do {
            try strategy.commit(quota: quota, allowOverQuota: allowOverQuota, estimatedGrowth: growth, finalize: { db, pending in
                if trim {
                    try self.fitCandidate(db, pending: pending, quota: quota, protectedID: protectedID, allowOverQuota: allowOverQuota)
                } else if try CommitStrategy.pageBytes(db) + pending > quota {
                    try LongTextIndex.reclaim(db)
                }
                try LongTextIndex.flush(db, available: quota - pending)
                if db.deferredLongText { self.mutationIndex = .waitForSpace }
                // finalize在配额淘汰之后执行；结果只在commit成功后发布到内存。
                if db.tracksBlobRemovals {
                    self.mutationRemovedIDs = Set(try db.rows("SELECT id FROM removed_clips").map { $0.text("id") })
                }
                // 同一次淘汰大记录也可能恢复足够空间。只回收索引本身时避免立即重建。
                let retry = db.deferredLongText ? !self.mutationRemovedIDs.isEmpty : self.longTextWaitingForSpace
                if retry, try CommitStrategy.pageBytes(db) + pending + 128 * 1024 <= quota {
                    self.mutationIndex = .resume
                }
            }, afterCommit: { db in
                self.advanceTextVerification(db, from: previousTextStamp, version: textVersion)
                // 和正文校验一样，只有在写锁内确认过的空队列才能延续到提交后。
                if let empty = self.emptyImageQueue {
                    self.emptyImageQueue = self.verifiedCommitStamp(db, previous: empty.stamp, version: queueVersion)
                        .map { (empty.since, empty.at, $0) }
                }
            }) { db in
                let previousRevision = try self.revision(db)
                guard previousRevision < .max else { throw StoreError.corruptPayload }
                if let previousTextStamp { textVersion = cachedDataVersion(db, stamp: previousTextStamp) }
                if preservesEmptyImageQueue, let empty = emptyImageQueue {
                    queueVersion = cachedDataVersion(db, stamp: empty.stamp)
                }
                // 新增路径只会因过期、同哈希替换、配额淘汰删除记录，各分支在 DELETE 前启用跟踪。
                if !insertingClip { try trackBlobRemovals(db) }
                try body(db)
                try garbageCollect(db)
                let nextRevision = previousRevision + 1
                let updated = try db.rows("""
                    UPDATE store_meta SET storeRevision=?,lastOperationID=?
                    WHERE singletonID=1 AND storeRevision=? RETURNING storeRevision
                    """, [.integer(nextRevision), .text(operation), .integer(previousRevision)])
                guard updated.count == 1, updated.first?.int("storeRevision") == nextRevision else { throw StoreError.corruptPayload }
                committedRevision = nextRevision
            }
        } catch StoreError.postCommitUnavailable {
            // 数据已提交，即使重开失败也不能在内存继续保留删除前的摘要。
            invalidateSearchCache()
            unavailable = true; publish(.unavailable(.postCommitUnavailable)); throw StoreError.postCommitUnavailable
        }
        let revision = committedRevision
        // 只在实际提交后重置补建状态。空间恢复时由现有后台任务继续，避免在配额边缘反复写入。
        if mutationIndex == .resume {
            scheduleLongTextRepair()
        } else if mutationIndex == .waitForSpace {
            longTextWaitingForSpace = true
            longTextRebuildFinished = true
            longTextRepairPending = false
        }
        let removedIDs = mutationRemovedIDs
        // 新采集、删除、重排和设置提交都会改变搜索快照，立即释放上次首页的摘要。
        invalidateSearchCache()
        if noMissingTextContentRevision != nil { noMissingTextContentRevision = revision }
        // 删除后立即释放内存派生正文，不能等下一次访问才回收。
        if !removedIDs.isEmpty {
            damagedLongTextIndexIDs.subtract(removedIDs)
            for id in thumbnailOrder where removedIDs.contains(id) { thumbnailBytes -= thumbnailCache.removeValue(forKey: id)?.count ?? 0 }
            thumbnailOrder.removeAll { removedIDs.contains($0) }
            for id in removedIDs { characterCounts[id] = nil }
        }
        publish(.changed(revision))
        return CommittedMutation(revision: revision, removedCount: removedIDs.count)
    }
    private struct PendingFileCaptures {
        weak var group: FileCopyCaptureGroup?
        var newest: (id: ClipID, session: String, order: Int64)?
    }
    private var pendingFileCaptures: [String: PendingFileCaptures] = [:]
    private let fileReadRevision = FileCopyReadRevision()

    #if DEBUG
    private var beforeFileCopyRead: (@Sendable (URL) -> Void)?
    private var beforeFileResolution: (@Sendable (URL) -> Void)?
    private var beforeLargeIngestFingerprint: (@Sendable () -> Void)?
    /// 模拟慢文件读取，确认独立准备期间仍能读取历史。
    package func setBeforeFileCopyRead(_ hook: (@Sendable (URL) -> Void)?) { beforeFileCopyRead = hook }
    package func setBeforeFileResolution(_ hook: (@Sendable (URL) -> Void)?) { beforeFileResolution = hook }
    package func setBeforeLargeIngestFingerprint(_ hook: (@Sendable () -> Void)?) { beforeLargeIngestFingerprint = hook }
    #endif

    /// 直接调用者按默认规则执行一次缓存预读。
    public func prepareFileCopies(_ snapshot: ClipboardSnapshot) async -> ClipboardSnapshot {
        await prepareFileCopies(snapshot, isAllowed: { true })
    }

    /// 第一次提交前读取缓存文件。组只随仍存活的快照保留，历史库无需记录进程内序号。
    public func prepareFileCopies(_ snapshot: ClipboardSnapshot, isAllowed: @escaping @Sendable () -> Bool) async -> ClipboardSnapshot {
        let payload = snapshot.payload
        guard snapshot.preparedFileCopies == nil, payload.hasFileReferences,
              payload.items.count <= 32, payload.byteCount <= 50 * MiB,
              !Task.isCancelled, isAllowed() else { return snapshot }
        let root = strategy.root
        #if DEBUG
        let beforeRead = beforeFileCopyRead
        #else
        let beforeRead: (@Sendable (URL) -> Void)? = nil
        #endif
        // 路径读取与指纹计算不占存储 actor。仅准备结果，持久变更仍在串行事务中执行。
        let preparation = Task.detached(priority: .utility) { () -> (hash: String, copies: [(Int, VerifiedExportPayload)])? in
            guard !Task.isCancelled, isAllowed() else { return nil }
            let hash = payload.fingerprint
            return (hash, CachedFileCopy.capture(payload, storeRoot: root, isAllowed: isAllowed, beforeRead: beforeRead))
        }
        let result = await withTaskCancellationHandler {
            await preparation.value
        } onCancel: {
            preparation.cancel()
        }
        guard !Task.isCancelled, isAllowed(), let result else { return snapshot }
        var prepared = snapshot
        prepared.preparedFileCopies = result.copies
        prepared.preparedFileFingerprint = result.hash
        pendingFileCaptures = pendingFileCaptures.filter { $0.value.group != nil }
        let hash = result.hash
        if let group = pendingFileCaptures[hash]?.group {
            prepared.fileCopyCaptureGroup = group
        } else {
            let group = FileCopyCaptureGroup()
            prepared.fileCopyCaptureGroup = group
            pendingFileCaptures[hash] = PendingFileCaptures(group: group)
        }
        return prepared
    }

    /// 入库前再复查持久化策略；敏感内容从未进入正文、预览或索引。
    public func ingest(_ snapshot: ClipboardSnapshot, at: Instant) async throws -> IngestResult {
        try await ingest(snapshot, at: at, expiringAt: at)
    }

    /// 采集时间参与去重与排序，当前评估时间用于回收已过期的其他普通记录。
    public func ingest(_ snapshot: ClipboardSnapshot, at: Instant, expiringAt: Instant) async throws -> IngestResult {
        try Task.checkCancellation()
        if let rejection = try captureRejection(snapshot, at: at, settings: settings()) { return .skipped(rejection) }
        let payload = snapshot.payload
        if let rejection = payloadRejection(payload) { return .skipped(rejection) }
        let prepared: ClipboardSnapshot
        if payload.hasFileReferences, snapshot.preparedFileCopies == nil {
            let permission = fileReadRevision, revision = permission.current
            prepared = await prepareFileCopies(snapshot, isAllowed: { permission.current == revision })
        } else {
            prepared = snapshot
        }
        let digests: IngestDigests
        if payload.byteCount > MiB {
            #if DEBUG
            let beforeFingerprint = beforeLargeIngestFingerprint
            #else
            let beforeFingerprint: (@Sendable () -> Void)? = nil
            #endif
            let worker = Task.detached(priority: .utility) {
                beforeFingerprint?()
                return try IngestDigests(payload, preparedHash: prepared.preparedFileFingerprint)
            }
            digests = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        } else {
            digests = try IngestDigests(payload, preparedHash: prepared.preparedFileFingerprint)
        }
        try Task.checkCancellation()
        return try ingestSnapshot(prepared, at: at, expiringAt: expiringAt, digests: digests)
    }

    private struct IngestDigests: Sendable {
        let fingerprint: String
        let representations: [[String]]

        init(_ payload: ClipboardPayload, preparedHash: String?) throws {
            try Task.checkCancellation()
            fingerprint = preparedHash ?? payload.fingerprint
            representations = try payload.items.map { item in
                try item.representations.map {
                    try Task.checkCancellation()
                    return ContentFingerprint.hash($0.data)
                }
            }
        }
    }

    private func captureRejection(_ snapshot: ClipboardSnapshot, at: Instant, settings: SettingsSnapshot) throws -> SkipReason? {
        if let rejection = settings.rejection(source: snapshot.source, types: snapshot.payload.items.map(\.declaredTypes), at: at) { return rejection }
        guard snapshot.policyRevision == settings.revision else { throw StoreError.policyChanged }
        return nil
    }

    private func payloadRejection(_ payload: ClipboardPayload) -> SkipReason? {
        // 身份与容量按全部原始表示计算；超限整体拒绝，不能删减表示后入库。
        guard !payload.items.isEmpty, payload.items.count <= 32, payload.byteCount <= 50 * MiB else { return .tooLarge }
        for item in payload.items {
            let types = item.representations.map(\.type)
            guard !types.isEmpty, types.count == Set(types).count, types.allSatisfy({ SupportedType.all.contains($0) }) else { return .unsupported }
            // 无效引用和文件/非文件混合快照整体拒绝，不能仅保存其中一部分。
            if types.contains(SupportedType.fileURL), item.fileURL == nil { return .unsupported }
            if let url = item.representations.first(where: { $0.type == SupportedType.url }),
               let text = String(data: url.data, encoding: .utf8), URL(string: text)?.isFileURL == true,
               item.fileURL == nil { return .unsupported }
        }
        if payload.hasFileReferences, payload.fileURLs == nil { return .unsupported }
        return nil
    }

    /// 所有采集入口共用同一个无挂起的写入路径。
    private func ingestSnapshot(_ snapshot: ClipboardSnapshot, at: Instant, expiringAt: Instant, digests: IngestDigests) throws -> IngestResult {
        let settings = try settings()
        operationSettings = settings
        defer { operationSettings = nil }
        if let rejection = try captureRejection(snapshot, at: at, settings: settings) { return .skipped(rejection) }
        let payload = snapshot.payload
        // 只含空白或零宽字符的纯文字不入历史；图片、文件和无法解码的文字不按空白判断，by AI.Coding。
        let textTypes: Set<String> = [SupportedType.string, SupportedType.url, SupportedType.rtf, SupportedType.html]
        // 后台预处理已核对过原始表示时不在串行存储队列重解 RTF/HTML。直接入库仍走相同提取规则。
        let texts = payload.items.map { snapshot.hasPreparedText ? $0.plainText : extractedText($0) }
        if zip(payload.items, texts).allSatisfy({ item, text in
            item.representations.allSatisfy { textTypes.contains($0.type) }
                && text.map(BasicTextDecoder.isBlank) == true
        }) { return .skipped(.blank) }
        let hash = digests.fingerprint
        let existing = try strategy.readMetadata { db -> [String: SQLValue]? in
            guard let row = try db.rows("SELECT *, (\(protectedSQL)) AS isProtected FROM clips WHERE contentHash=?", [.text(hash)]).first,
                  visible(row, at: at, settings: settings) else { return nil }
            try verifyDuplicateRepresentations(db, id: row.text("id"), payload: payload, digests: digests.representations)
            return row
        }
        let id = existing?.text("id") ?? UUID().uuidString
        // 提交后不可用时 caller 不可重放；同 operationID 再调用不增加次数。
        if let existing, try strategy.readMetadata({ try $0.scalarText("SELECT lastOperationID FROM store_meta") }) == snapshot.captureID {
            return .deduplicated(existing.text("id"))
        }
        // 先按时间比较，同一毫秒内按采集顺序，迟到的旧快照仅增加复制次数。
        let latestCapture = existing.map { row in
            let previousTime = captureTime(row)
            if at != previousTime { return at > previousTime }
            if let group = snapshot.fileCopyCaptureGroup, pendingFileCaptures[hash]?.group === group,
               let newest = pendingFileCaptures[hash]?.newest, newest.id == id,
               newest.session == snapshot.captureSession, let order = snapshot.captureOrder {
                return order >= newest.order
            }
            return true
        } ?? true
        let copies = latestCapture ? snapshot.preparedFileCopies ?? [] : []
        let copyBytes = copies.reduce(Int64(0)) { $0 + Int64($1.1.data.count) }
        let preservesEmptyImageQueue = emptyImageQueue != nil && !payload.items.contains { item in
            item.representations.contains { ImageTextJob.imageTypes.contains($0.type) }
        }
        try mutate(operation: snapshot.captureID, quota: settings.quotaBytes, growth: payload.byteCount + copyBytes + Int64(payload.items.count) * 8192 + 64 * 1024,
                   trim: true, protectedID: id, preservesEmptyImageQueue: preservesEmptyImageQueue, insertingClip: existing == nil) { db in
            // 到期普通项先删除，随后回收无引用载荷，容量淘汰只考虑仍有效的历史。
            try removeExpired(db, settings: settings, at: expiringAt, preserving: id)
            if let existing {
                // 同一内容可能来自旧 HTML 解析器。重采直接复用已提取的文字，不重复解码。
                if payload.items.contains(where: { $0.representations.contains { $0.type == SupportedType.html } }) {
                    try htmlCorrection(db, id: id, captured: (payload, texts))?.persist(db)
                }
                // 补存的旧快照晚于同内容的新复制落库：只计这一次复制，不把时间、来源和分类次序回退到更早状态，by AI.Coding。
                if !latestCapture {
                    try db.run("UPDATE clips SET copyCount=copyCount+1 WHERE id=?", [.text(id)])
                } else {
                    try db.run("UPDATE clips SET lastCapturedAtMs=?,legacyRetentionAtMs=NULL,lastCopiedAtMs=MAX(lastCopiedAtMs,?),copyCount=copyCount+1,sourceBundleID=?,sourceName=?,sourceBasis=? WHERE id=?", [
                        .integer(at), .integer(at), snapshot.source.bundleID.map(SQLValue.text) ?? .null, .text(snapshot.source.name), .text(snapshot.source.basis), .text(id)])
                    // 迟到的外部复制可以推进采集时间，但不能覆盖更新的应用内置前顺序。
                    if at >= existing.int("lastCopiedAtMs") {
                        try prependHistoryItems([id], db: db)
                        for row in try db.rows("SELECT categoryID FROM clip_categories WHERE clipID=?", [.text(id)]) {
                            try prependCategoryItems([id], categoryID: row.text("categoryID"), db: db)
                        }
                    }
                }
                if let thumbnail = snapshot.thumbnail, thumbnail.count <= 16 * MiB {
                    try db.run("INSERT OR IGNORE INTO thumbnails VALUES(?,?,?,?)", [.text(id), .integer(0), .blob(thumbnail), .integer(Int64(thumbnail.count))])
                }
            } else {
                // 过期相同内容以新ID保存，不能复活已过期记录。
                // 在同一写事务内复查。新内容不需要编译包含级联删除的整套语句。
                if try db.scalarInt("SELECT EXISTS(SELECT 1 FROM clips WHERE contentHash=?)", [.text(hash)]) != 0 {
                    try trackBlobRemovals(db)
                    try db.run("DELETE FROM clips WHERE contentHash=?", [.text(hash)])
                }
                let text = texts.compactMap { $0 }.filter { !BasicTextDecoder.isBlank($0) }.joined(separator: "\n")
                try db.run("INSERT INTO clips(id,contentHash,firstCopiedAtMs,lastCopiedAtMs,lastCapturedAtMs,copyCount,kind,isFavorite,sourceBundleID,sourceName,sourceBasis,previewText) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)", [.text(id), .text(hash), .integer(at), .integer(at), .integer(at), .integer(1),
                    .text(payload.kind.rawValue), .integer(0), snapshot.source.bundleID.map(SQLValue.text) ?? .null,
                    .text(snapshot.source.name), .text(snapshot.source.basis), .text(String(text.prefix(180)))])
                try prependHistoryItems([id], db: db)
                for (index, item) in payload.items.enumerated() {
                    let declared = String(decoding: try JSONEncoder().encode(item.declaredTypes), as: UTF8.self)
                    try db.run("INSERT INTO items VALUES(?,?,?)", [.text(id), .integer(Int64(index)), .text(declared)])
                    for (representation, digest) in zip(item.representations, digests.representations[index]) {
                        let existingBlob = try db.rows("SELECT payload FROM blobs WHERE digest=?", [.text(digest)]).first
                        if let existingBlob { guard existingBlob.data("payload") == representation.data else { throw StoreError.corruptPayload } }
                        else { try db.run("INSERT INTO blobs VALUES(?,?,?)", [.text(digest), .integer(Int64(representation.data.count)), .blob(representation.data)]) }
                        try db.run("INSERT INTO representations VALUES(?,?,?,?)", [.text(id), .integer(Int64(index)), .text(representation.type), .text(digest)])
                    }
                    let extracted = texts[index]
                    // 与旧索引修复规则一致：无法解码的文字保留原字节，并登记空索引避免反复补建。
                    if extracted != nil || item.representations.contains(where: { [SupportedType.fileURL, SupportedType.string, SupportedType.url, SupportedType.rtf, SupportedType.html].contains($0.type) }) {
                        let text = extracted ?? ""
                        let compact = text.utf8.count > MiB && item.representations.contains(where: { $0.type == SupportedType.string })
                        try LongTextIndex.insert(db, id: id, index: index, plain: compact ? "" : text,
                                                 normalized: SearchNormalizer.normalize(text), single: payload.items.count == 1,
                                                 captured: (item, text))
                    }
                }
                // 采集阶段后台生成的缩略图随记录同一事务落库，重启与滚动不再重读原图，by AI.Coding。
                if let thumbnail = snapshot.thumbnail, thumbnail.count <= 16 * MiB {
                    try db.run("INSERT INTO thumbnails VALUES(?,?,?,?)", [.text(id), .integer(0), .blob(thumbnail), .integer(Int64(thumbnail.count))])
                }
            }
            // 同路径的文件可能已被覆盖。本次未成功读取的项目不再关联之前的字节，迟到的旧采集不改变副本。
            if existing != nil, latestCapture, payload.hasFileReferences, copies.count < payload.items.count {
                let saved = Set(copies.map { $0.0 })
                for index in payload.items.indices where !saved.contains(index) {
                    try db.run("DELETE FROM file_copies WHERE clipID=? AND itemIndex=?", [.text(id), .integer(Int64(index))])
                }
            }
            for (index, copy) in copies {
                try db.run("""
                    INSERT INTO file_copies VALUES(?,?,?,?,?)
                    ON CONFLICT(clipID,itemIndex) DO UPDATE SET digest=excluded.digest,byteCount=excluded.byteCount,payload=excluded.payload
                    WHERE file_copies.digest<>excluded.digest
                    """, [.text(id), .integer(Int64(index)), .text(copy.digest), .integer(Int64(copy.data.count)), .blob(copy.data)])
            }
        }
        if latestCapture, let group = snapshot.fileCopyCaptureGroup, pendingFileCaptures[hash]?.group === group,
           let session = snapshot.captureSession, let order = snapshot.captureOrder {
            pendingFileCaptures[hash]?.newest = (id, session, order)
        }
        return existing == nil ? .inserted(id) : .deduplicated(id)
    }
    /// 应用内复用仅置前并计数。旧库首次置前时单独冻结原保留期限，不能据此推断外部采集时间。
    public func touch(ids: [ClipID], at: Instant) throws {
        let settings = try settings()
        try mutate(quota: settings.quotaBytes, allowOverQuota: true, growth: 8192) { db in
            var seen = Set<ClipID>()
            var categoryItems: [String: [ClipID]] = [:]
            for id in ids where seen.insert(id).inserted {
                try db.run("""
                    UPDATE clips SET legacyRetentionAtMs=CASE WHEN lastCapturedAtMs IS NULL THEN COALESCE(legacyRetentionAtMs,lastCopiedAtMs) END,
                    lastCopiedAtMs=MAX(lastCopiedAtMs,?),copyCount=copyCount+1 WHERE id=?
                    """, [.integer(at), .text(id)])
                // 按原选择顺序收集，每个分类整批置前，避免Set乱序和逐项置前反转。
                for row in try db.rows("SELECT categoryID FROM clip_categories WHERE clipID=?", [.text(id)]) {
                    categoryItems[row.text("categoryID"), default: []].append(id)
                }
            }
            try prependHistoryItems(ids.filter { seen.remove($0) != nil }, db: db)
            for (categoryID, orderedIDs) in categoryItems {
                try prependCategoryItems(orderedIDs, categoryID: categoryID, db: db)
            }
        }
    }
    /// 文本优先级固定，原始格式不会因展示摘要损失。
    private func extractedText(_ item: PasteboardItemValue) -> String? {
        BasicTextDecoder.preferredText(in: item, using: extractor)
    }
    /// 指纹命中后核对表示元数据；读取路径继续验证实际 BLOB 字节，by AI.Coding。
    private func verifyDuplicateRepresentations(_ db: SQLiteConnection, id: ClipID, payload: ClipboardPayload, digests: [[String]]) throws {
        let rows = try db.rows("""
            SELECT i.itemIndex, r.type, r.blobDigest, b.byteCount
            FROM items i
            LEFT JOIN representations r ON r.clipID=i.clipID AND r.itemIndex=i.itemIndex
            LEFT JOIN blobs b ON b.digest=r.blobDigest
            WHERE i.clipID=? ORDER BY i.itemIndex
            """, [.text(id)])
        let byItem = Dictionary(grouping: rows) { $0.int("itemIndex") }
        guard byItem.count == payload.items.count else { throw StoreError.corruptPayload }
        for (index, item) in payload.items.enumerated() {
            guard let stored = byItem[Int64(index)], stored.count == item.representations.count else { throw StoreError.corruptPayload }
            let byType = Dictionary(uniqueKeysWithValues: stored.map { ($0.text("type"), $0) })
            for (representation, digest) in zip(item.representations, digests[index]) {
                guard let row = byType[representation.type], case .integer(let byteCount) = row["byteCount"],
                      byteCount == representation.data.count,
                      row.text("blobDigest") == digest else { throw StoreError.corruptPayload }
            }
        }
    }
    /// 原始恢复仅按项目顺序加载；核对类型、字节数和摘要防止静默损坏。
    private func readPayload(_ db: SQLiteConnection, id: ClipID) throws -> ClipboardPayload {
        try Self.readPayload(db, id: id, using: extractor)
    }

    static func readPayload(_ db: SQLiteConnection, id: ClipID, using extractor: (Representation) -> String?) throws -> ClipboardPayload {
        let items = try db.rows("SELECT * FROM items WHERE clipID=? ORDER BY itemIndex", [.text(id)])
        guard !items.isEmpty, items.count <= 32 else { throw StoreError.corruptPayload }
        var values: [PasteboardItemValue] = []
        for (index, row) in items.enumerated() {
            guard row.int("itemIndex") == Int64(index) else { throw StoreError.corruptPayload }
            let rows = try db.rows("SELECT type,blobDigest,payload,byteCount FROM representations JOIN blobs ON digest=blobDigest WHERE clipID=? AND itemIndex=? ORDER BY type", [.text(id), .integer(Int64(index))])
            guard !rows.isEmpty else { throw StoreError.corruptPayload }
            var reps: [Representation] = []
            for row in rows {
                let data = row.data("payload")
                guard SupportedType.all.contains(row.text("type")), Int64(data.count) == row.int("byteCount"), ContentFingerprint.hash(data) == row.text("blobDigest") else { throw StoreError.corruptPayload }
                reps.append(.init(row.text("type"), data))
            }
            let declared = try JSONDecoder().decode([String].self, from: Data(row.text("declaredTypes").utf8))
            values.append(PasteboardItemValue(reps, declaredTypes: declared))
        }
        let storedHash = try db.scalarText("SELECT contentHash FROM clips WHERE id=?", [.text(id)])
        guard ClipboardPayload(values).fingerprint == storedHash else { throw StoreError.corruptPayload }
        // 发送和编辑的文字来自通过完整性检查的原始表示，检索索引只用于查找。
        for index in values.indices {
            values[index].plainText = BasicTextDecoder.preferredText(in: values[index], using: extractor)
        }
        return ClipboardPayload(values)
    }
    /// 详情和输出在同一个读连接中复查可见性，by AI.Coding。
    private func visibleClip(_ db: SQLiteConnection, id: ClipID, at: Instant, settings: SettingsSnapshot) throws -> [String: SQLValue] {
        guard let row = try db.rows("SELECT *, (\(protectedSQL)) AS isProtected FROM clips WHERE id=?", [.text(id)]).first,
              visible(row, at: at, settings: settings) else { throw StoreError.notFound }
        return row
    }
    /// 同一可见性规则覆盖详情和恢复。
    public func detail(id: ClipID, at: Instant) throws -> ClipDetail {
        try Task.checkCancellation()
        let settings = try settings()
        return try strategy.read { db in
            let row = try visibleClip(db, id: id, at: at, settings: settings)
            let categoryIDs = Set(try db.rows("SELECT categoryID FROM clip_categories WHERE clipID=?", [.text(id)]).map { $0.text("categoryID") })
            var item = summary(row)
            if item.kind == .file || item.kind == .mixed {
                let copies = try CachedFileCopy.versions(db, id: id)
                if !copies.isEmpty { item.fileCopyVersions = copies }
            }
            return ClipDetail(summary: item, payload: try readPayload(db, id: id), revision: try self.revision(db),
                              categoryIDs: categoryIDs, savedFileCopyIndexes: Set(item.fileCopyVersions?.keys.map { Int($0) } ?? []))
        }
    }
    private static let textTypesSQL = "'public.utf8-plain-text','public.url','public.rtf','public.html','public.file-url'"
    /// 只有图片、HTML 的备用文字可能是占位空白。按原始内容指纹记忆复核结果，不保留正文。
    private struct TextCheck: Hashable {
        let hash: String
        let item: Int64
    }
    private var textChecks: [TextCheck: Bool] = [:]
    private static let imageOrHTML = (ImageTextJob.imageTypes + [SupportedType.html]).map { "'\($0)'" }.joined(separator: ",")
    /// 一次查询返回合格记录数和少量需回源的项目。缺索引、旧索引空白时不能仅凭类型判断。
    private func canCopyText(_ db: SQLiteConnection, condition: String, bindings: [SQLValue], expected: Int) throws -> Bool {
        let rows = try db.rows("""
            WITH eligible AS MATERIALIZED (
                SELECT id,contentHash FROM clips WHERE \(condition)
                AND EXISTS (SELECT 1 FROM items WHERE clipID=clips.id)
                AND NOT EXISTS (SELECT 1 FROM items i WHERE i.clipID=clips.id AND NOT EXISTS (
                    SELECT 1 FROM representations r WHERE r.clipID=i.clipID AND r.itemIndex=i.itemIndex
                        AND r.type IN (\(Self.textTypesSQL))
                ))
            )
            SELECT COUNT(*) AS total,NULL AS id,NULL AS contentHash,NULL AS itemIndex FROM eligible
            UNION ALL
            SELECT DISTINCT NULL,e.id,e.contentHash,r.itemIndex FROM eligible e
            CROSS JOIN representations r ON r.clipID=e.id AND r.type IN (\(Self.imageOrHTML))
            WHERE r.type='public.html' OR NOT EXISTS (
                SELECT 1 FROM text_content t WHERE t.clipID=r.clipID AND t.itemIndex=r.itemIndex
                    AND clip_has_text(substr(t.plainText,1,128)))
            """, bindings)
        guard rows.first?.int("total") == Int64(expected) else { return false }
        for row in rows.dropFirst() {
            try Task.checkCancellation()
            let key = TextCheck(hash: row.text("contentHash"), item: row.int("itemIndex"))
            if let allowed = textChecks[key] {
                if !allowed { return false }
                continue
            }
            let item = try SearchRepairSession.textItem(db, id: row.text("id"), index: key.item)
            let allowed = extractedText(item) != nil
            if textChecks.count >= 8192 { textChecks.removeAll(keepingCapacity: true) }
            textChecks[key] = allowed
            if !allowed { return false }
        }
        return true
    }
    /// 常规选择和异步缩略图复查只读索引与摘要，文字存疑时不读取图片字节。
    public func metadata(id: ClipID, at: Instant) throws -> ClipMetadata {
        try Task.checkCancellation()
        let settings = try settings()
        return try strategy.readMetadata { db in
            guard let row = try db.rows("SELECT *, (\(protectedSQL)) AS isProtected FROM clips WHERE id=?", [.text(id)]).first,
                  visible(row, at: at, settings: settings) else { throw StoreError.notFound }
            let categories = Set(try db.rows("SELECT categoryID FROM clip_categories WHERE clipID=?", [.text(id)]).map { $0.text("categoryID") })
            let textual = try canCopyText(db, condition: "id=?", bindings: [.text(id)], expected: 1)
            let bytes = try db.scalarInt("SELECT COALESCE(SUM(byteCount),0) FROM representations JOIN blobs ON digest=blobDigest WHERE clipID=?", [.text(id)])
            let files = try db.scalarInt("SELECT COUNT(*) FROM representations WHERE clipID=? AND type='public.file-url'", [.text(id)]) > 0
            var item = summary(row)
            if files {
                let copies = try CachedFileCopy.versions(db, id: id)
                if !copies.isEmpty { item.fileCopyVersions = copies }
            }
            return .init(summary: item, categoryIDs: categories, hasTextRepresentations: textual, revision: try self.revision(db), outputByteCount: bytes, hasFileReferences: files)
        }
    }
    /// 工具栏和读屏动作要求整组可见，每条至少一个项目且每个项目都有文本表示。
    public func canCopyAsText(_ ids: Set<ClipID>, at: Instant) throws -> Bool {
        try Task.checkCancellation()
        guard !ids.isEmpty else { return false }
        let values = Array(ids)
        let (condition, filters, _) = searchCondition(.init(), settings: try settings(), at: at)
        return try strategy.readMetadata { db in
            for start in stride(from: 0, to: values.count, by: 512) {
                try Task.checkCancellation()
                let batch = values[start..<min(start + 512, values.count)]
                let placeholders = batch.map { _ in "?" }.joined(separator: ",")
                let allowed = try canCopyText(db, condition: "(\(condition)) AND id IN (\(placeholders))",
                                              bindings: filters + batch.map(SQLValue.text), expected: batch.count)
                #if DEBUG
                textCapabilityBatchCount += 1
                #endif
                guard allowed else { return false }
            }
            try Task.checkCancellation()
            return true
        }
    }
    /// 历史管理表格一页一次读取分类归属，不逐条读取元数据，by AI.Coding。
    public func categoryMemberships(_ ids: [ClipID]) throws -> [ClipID: Set<String>] {
        try requireAvailable()
        guard !ids.isEmpty else { return [:] }
        return try strategy.read { db in
            let rows = try db.rows("SELECT clipID, categoryID FROM clip_categories WHERE clipID IN(" + ids.map { _ in "?" }.joined(separator: ",") + ")", ids.map(SQLValue.text))
            return rows.reduce(into: [:]) { $0[$1.text("clipID"), default: []].insert($1.text("categoryID")) }
        }
    }
    /// 浏览顺序（无检索词、最近复制优先、非单分类人工顺序）中给定记录的最小起始位置；不符合条件的记录忽略，by AI.Coding。
    public func firstOffset(of ids: Set<ClipID>, in request: SearchRequest) throws -> Int? {
        guard SearchNormalizer.normalize(request.literal).isEmpty, [.recentDesc, .manual].contains(request.sort), request.categoryIDs.count != 1 else { return nil }
        let (condition, filters, _) = searchCondition(request, settings: try settings(), at: clock.now())
        return try strategy.read { db in
            // 手动视图定位按持久位置计算，不能再用复制时间推算分页偏移。
            if request.sort == .manual {
                return try ids.compactMap { id -> Int? in
                    guard let row = try db.rows("SELECT manualPosition FROM clips WHERE " + condition + " AND id=?", filters + [.text(id)]).first else { return nil }
                    let position = row.int("manualPosition")
                    return Int(try db.scalarInt("SELECT COUNT(*) FROM clips WHERE " + condition + " AND (manualPosition<? OR (manualPosition=? AND id<?))", filters + [.integer(position), .integer(position), .text(id)]))
                }.min()
            }
            return try ids.compactMap { id -> Int? in
                guard let row = try db.rows("SELECT lastCopiedAtMs FROM clips WHERE " + condition + " AND id=?", filters + [.text(id)]).first else { return nil }
                let at = row.int("lastCopiedAtMs")
                return Int(try db.scalarInt("SELECT COUNT(*) FROM clips WHERE " + condition + " AND (lastCopiedAtMs>? OR (lastCopiedAtMs=? AND id<?))", filters + [.integer(at), .integer(at), .text(id)]))
            }.min()
        }
    }
    /// 接口分离避免列表批量读取图片。
    #if DEBUG
    private(set) var outputPayloadLoads = 0
    #endif
    public func loadPayload(id: ClipID, at: Instant) async throws -> ClipboardPayload {
        let output = try await prepareClipboardOutput(id: id, at: at, confirmedFingerprint: nil)
        return output.publishForReturn()
    }

    package func prepareClipboardOutput(id: ClipID, at: Instant, confirmedFingerprint: String?) async throws -> PreparedClipboardOutput {
        #if DEBUG
        outputPayloadLoads += 1
        #endif
        try Task.checkCancellation()
        let metadata = try metadata(id: id, at: at)
        let summary = metadata.summary
        if let confirmedFingerprint, confirmedFingerprint != summary.outputFingerprint { throw StoreError.stalePreview }
        guard metadata.hasFileReferences else {
            let settings = try settings()
            return try strategy.read { db in
                _ = try visibleClip(db, id: id, at: at, settings: settings)
                return try PreparedClipboardOutput(readPayload(db, id: id))
            }
        }
        guard let contentHash = summary.contentFingerprint else { throw StoreError.corruptPayload }
        let access = ClipExportAccess(database: databaseURL, id: id, revision: metadata.revision, types: [], contentHash: contentHash,
                                      fileCopies: summary.fileCopyVersions ?? [:], clock: clock)
        #if DEBUG
        let beforeResolution = beforeFileResolution
        #else
        let beforeResolution: (@Sendable (URL) -> Void)? = nil
        #endif
        let extractor = self.extractor
        let worker = Task.detached(priority: .utility) {
            try access.fileOutput(at: at, useConfirmedCopy: confirmedFingerprint != nil,
                                  using: extractor, beforeResolution: beforeResolution)
        }
        let output = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            access.cancel()
            worker.cancel()
        }
        try Task.checkCancellation()
        // 文件访问期间可以发生删除、到期、同路径重采或存储恢复。
        guard try self.metadata(id: id, at: max(at, clock.now())).summary.outputFingerprint == summary.outputFingerprint else { throw StoreError.stalePreview }
        return output
    }
    /// 可见文本卡片按需统计完整文字，不把180字符摘要当全文，不批量读取图片或文件载荷。
    /// N-01：图片记录每项按既有主表示顺序（PNG > TIFF > JPEG，与拖出/导出一致）取已保存字节数；
    /// 只读 blobs.byteCount 计数列，不读取或解码图片正文；计数异常或溢出返回 nil（显示未知），by AI.Coding。
    public func imageByteCount(id: ClipID, at: Instant) throws -> (bytes: Int64, items: Int)? {
        let settings = try settings()
        return try strategy.read { db in
            guard let row = try db.rows("SELECT *, (\(protectedSQL)) AS isProtected FROM clips WHERE id=?", [.text(id)]).first,
                  visible(row, at: at, settings: settings) else { throw StoreError.notFound }
            let order = [SupportedType.png, SupportedType.tiff, SupportedType.jpeg]
            let rows = try db.rows("SELECT itemIndex,type,byteCount FROM representations JOIN blobs ON digest=blobDigest WHERE clipID=? AND type IN(?,?,?)", [.text(id)] + order.map(SQLValue.text))
            var primary: [Int64: (rank: Int, bytes: Int64)] = [:]
            for value in rows {
                guard let rank = order.firstIndex(of: value.text("type")) else { continue }
                let index = value.int("itemIndex")
                if primary[index].map({ rank < $0.rank }) ?? true { primary[index] = (rank, value.int("byteCount")) }
            }
            guard !primary.isEmpty else { return nil }
            var total: Int64 = 0
            for value in primary.values {
                let (sum, overflow) = total.addingReportingOverflow(value.bytes)
                guard value.bytes >= 0, !overflow else { return nil }
                total = sum
            }
            return (total, primary.count)
        }
    }
    /// T13：仅单张图片记录，按同一主表示顺序取前 limit 字节供解析像素尺寸；用 sqlite3_blob 前缀读取，不读完整原图，by AI.Coding。
    public func imageHeaderPrefix(id: ClipID, at: Instant, limit: Int = 262_144) throws -> Data? {
        let settings = try settings()
        return try strategy.read { db in
            // rowid 查询与 blob 读取在同一读事务快照内，中途删除复用 rowid 也不会读到别的图片。
            try db.exec("BEGIN"); defer { try? db.exec("COMMIT") }
            guard let row = try db.rows("SELECT *, (\(protectedSQL)) AS isProtected FROM clips WHERE id=?", [.text(id)]).first,
                  visible(row, at: at, settings: settings) else { throw StoreError.notFound }
            let order = [SupportedType.png, SupportedType.tiff, SupportedType.jpeg]
            let rows = try db.rows("SELECT itemIndex,type,blobs.rowid AS blobRow FROM representations JOIN blobs ON digest=blobDigest WHERE clipID=? AND type IN(?,?,?)", [.text(id)] + order.map(SQLValue.text))
            guard Set(rows.map { $0.int("itemIndex") }).count == 1,
                  let primary = rows.min(by: { order.firstIndex(of: $0.text("type")) ?? 3 < order.firstIndex(of: $1.text("type")) ?? 3 }) else { return nil }
            return try db.blobPrefix(table: "blobs", column: "payload", rowid: primary.int("blobRow"), limit: limit)
        }
    }
    public func textCharacterCount(id: ClipID, at: Instant) throws -> Int? {
        let settings = try settings()
        return try strategy.readMetadata { db in
            guard let row = try db.rows("SELECT *, (\(protectedSQL)) AS isProtected FROM clips WHERE id=?", [.text(id)]).first,
                  visible(row, at: at, settings: settings) else { throw StoreError.notFound }
            let hash = row.text("contentHash")
            if let cached = characterCounts[id], cached.hash == hash { return cached.count }
            let types = [SupportedType.string, SupportedType.url, SupportedType.rtf, SupportedType.html]
            let placeholders = types.map { _ in "?" }.joined(separator: ",")
            let parameters: [SQLValue] = [.text(id)] + types.map(SQLValue.text)
            let indices = try db.rows("SELECT itemIndex, MAX(type='public.html') AS hasHTML FROM representations WHERE clipID=? AND type IN(" + placeholders + ") GROUP BY itemIndex ORDER BY itemIndex", parameters)
            guard !indices.isEmpty else { return nil }
            let indexed = try db.rows("SELECT itemIndex,plainText FROM text_content WHERE clipID=? ORDER BY itemIndex", [.text(id)])
            var texts: [String] = []
            for index in indices {
                let itemIndex = index.int("itemIndex")
                if let row = indexed.first(where: { $0.int("itemIndex") == itemIndex }),
                   let text = BasicTextDecoder.indexedText(row.text("plainText"), containsHTML: index.int("hasHTML") != 0) {
                    texts.append(text); continue
                }
                // 派生索引可能被容量策略回收；只恢复文字表示，绝不读取同项目的图片字节。
                let item = try SearchRepairSession.textItem(db, id: id, index: itemIndex)
                if let text = extractedText(item) { texts.append(text) }
            }
            guard !texts.isEmpty else { return nil }
            let count = texts.joined(separator: "\n").count
            if characterCounts.count >= 128 { characterCounts.removeAll(keepingCapacity: true) }
            characterCounts[id] = (hash, count)
            return count
        }
    }
    /// 摘要只包含轻量元数据；未知来源不沿用旧来源。
    private func summary(_ row: [String: SQLValue], context: String? = nil) -> ClipSummary {
        let bundle = row.text("sourceBundleID")
        return ClipSummary(id: row.text("id"), firstCopiedAt: row.int("firstCopiedAtMs"), lastCopiedAt: row.int("lastCopiedAtMs"),
            copyCount: Int(row.int("copyCount")), kind: ClipKind(rawValue: row.text("kind")) ?? .mixed,
            isFavorite: row.int("isFavorite") == 1, isProtected: row.int("isProtected") == 1, source: .init(bundleID: bundle.isEmpty ? nil : bundle, name: row.text("sourceName"), basis: row.text("sourceBasis")),
            preview: row.text("previewText"), context: context ?? row.text("previewText"), title: row.text("title").nonEmpty,
            contentFingerprint: row.text("contentHash").nonEmpty, lastCapturedAt: captureTime(row))
    }
    #if DEBUG
    private(set) var lastCandidateProjectionBytes = 0
    #endif
    /// 首页、候选和命中片段共享数据来源，删除或重新索引后一起释放。
    private func invalidateSearchCache() {
        searchCache = nil
        searchContexts.removeAll(keepingCapacity: true)
    }

    /// 全文字面子串。只有同一版数据且可见范围未变时才复用首页，分页仍校验游标。
    public func search(_ request: SearchRequest) async throws -> SearchPage {
        try await cachedSearch(request, includeMatchContext: true)
    }
    /// 管理器只消费摘要，跳过命中上下文提取，同时保留输出指纹和普通分页约束。
    public func searchSummaries(_ request: SearchRequest) async throws -> SearchPage {
        try await cachedSearch(request, includeMatchContext: false)
    }
    private struct SearchSnapshot {
        let revision: Int64
        let settings: SettingsSnapshot
        let literal: String
        let stamp: DatabaseStamp?
        let imageGeneration: Int64?
    }
    /// 完成异步修复后再取得读锁，配置、修订、文件戳和排名来自同一快照。调用方同步读完即关闭连接。
    private func beginSearchSnapshot(_ request: SearchRequest, repair: SearchRepairSession) throws -> SearchSnapshot {
        try requireAvailable()
        // prepareSearchRepair 已固定核对过的主库读快照。
        let db = repair.db
        let revision = try revision(db)
        let settings = try Schema.readSettings(db, allowSmallQuota: allowSmallQuota)
        let literal = SearchNormalizer.normalize(request.literal)
        let stamp = literal.isEmpty ? nil : repair.verifiedStamp
        let includeImages = !literal.isEmpty && imageTextReady && settings.imageTextSearchSince != nil
        return SearchSnapshot(revision: revision, settings: settings, literal: literal, stamp: stamp,
                              imageGeneration: includeImages ? observedImageGeneration(stamp) : nil)
    }
    /// 用保留期索引寻找下一次可能改变排序偏移的截止，不加载快照正文。
    private func searchValidity(_ request: SearchRequest, snapshot: SearchSnapshot, db: SQLiteConnection, at: Instant) throws -> SearchValidity {
        var deadline: Instant?
        if !request.favoritesOnly, request.categoryIDs.isEmpty,
           let cutoff = retentionCutoff(settings: snapshot.settings, at: at),
           let row = try db.rows("""
                SELECT \(captureTimeSQL) AS retainedAt FROM clips WHERE isFavorite=0 AND \(captureTimeSQL)>?
                AND NOT EXISTS(SELECT 1 FROM clip_categories WHERE clipID=clips.id)
                ORDER BY \(captureTimeSQL) LIMIT 1
                """, [.integer(cutoff)]).first {
            let (candidate, overflow) = row.int("retainedAt").addingReportingOverflow(Int64(snapshot.settings.retentionDays) * dayMS)
            // 异常未来时间加上保留天数后没有可表示的到期时刻。
            if !overflow { deadline = candidate }
        }
        return SearchValidity(signature: request.signature, revision: snapshot.revision, settingsRevision: snapshot.settings.revision,
                              imageGeneration: snapshot.imageGeneration, at: at, expiresAt: deadline, retentionDays: snapshot.settings.retentionDays)
    }
    /// 分页、页发布及全选共享时间身份；只有会影响结果的图片识别代次参与校验。
    private func validateSearchValidity(_ validity: SearchValidity, db: SQLiteConnection, at: Instant) throws {
        guard try revision(db) == validity.revision,
              try Schema.readSettings(db, allowSmallQuota: allowSmallQuota).revision == validity.settingsRevision else { throw StoreError.stalePreview }
        guard validity.contains(at) else { throw StoreError.invalidCursor }
        if let generation = validity.imageGeneration, generation != observedImageGeneration(DatabaseStamp(databaseURL)) {
            throw StoreError.invalidCursor
        }
    }
    package func validateSearchValidity(_ validity: SearchValidity) throws {
        try Task.checkCancellation()
        try requireAvailable()
        try strategy.read { db in
            try db.exec("BEGIN")
            try validateSearchValidity(validity, db: db, at: clock.now())
        }
    }
    /// 游标只能在同一版本、设置和保留时间段继续使用。
    private func validateCursor(_ request: SearchRequest, snapshot: SearchSnapshot, at: Instant) throws {
        guard let cursor = request.cursor else { return }
        guard cursor.revision == snapshot.revision, cursor.signature == request.signature,
              cursor.derivedGeneration == (snapshot.imageGeneration ?? 0),
              cursor.validity.map({ $0.settingsRevision == snapshot.settings.revision && $0.contains(at) }) ?? true else {
            throw StoreError.invalidCursor
        }
    }
    /// 调用者已检查库身份、修订、筛选和时钟。普通首页和保留选区的刷新共用展示字段及有效期判断。
    private func cachedFirstPage(_ request: SearchRequest, in cached: SearchCache, withContext: Bool,
                                 db: SQLiteConnection, settings: SettingsSnapshot, at: Instant) throws -> SearchPage? {
        guard request.cursor == nil, request.offset == 0, let first = cached.firstPage,
              first.size == request.pageSize, first.withContext == withContext,
              (first.page.total != nil) == request.countTotal, first.signature == request.signature,
              try !crossedRetentionBoundary(db, settings: settings, since: cached.at, at: at) else { return nil }
        try Task.checkCancellation()
        #if DEBUG
        lastCandidateProjectionBytes = 0
        #endif
        var page = first.page
        page.queryID = request.queryID
        return page
    }
    /// 轻量摘要和卡片共享候选集合；首页必须区分展示字段，不能互相覆盖命中片段。
    private func cachedSearch(_ request: SearchRequest, includeMatchContext: Bool) async throws -> SearchPage {
        let repair = try await prepareSearchRepair(request)
        defer { try? repair.db.close() }
        let snapshot = try beginSearchSnapshot(request, repair: repair)
        let literal = snapshot.literal, at = clock.now()
        // 其他连接写入或清除图片文字不会推进历史修订号。文件变动或无法核实身份时重新检索。
        let stamp = snapshot.stamp
        if let cached = searchCache, !cached.stamp.matchesSearchData(stamp) { invalidateSearchCache() }
        var candidates: Set<ClipID>?
        // 回拨后曾过期的记录可能重新可见，旧候选集合也不再是完整的上界。
        if let cached = searchCache, at >= cached.at,
           cached.revision == snapshot.revision, cached.filterSignature == filterSignature(request) {
            if let page = try cachedFirstPage(request, in: cached, withContext: includeMatchContext, db: repair.db, settings: snapshot.settings, at: at) {
                return page
            }
            if !includeMatchContext, let ordered = cached.ordered, ordered.signature == request.signature, let ids = cached.ids,
               try !crossedRetentionBoundary(repair.db, settings: snapshot.settings, since: cached.at, at: at) {
                // 版本、图片文字代次、筛选及保留期均不变时，管理器分页无须再读匹配长文。
                return try summaryPage(request, db: repair.db, ids: ids, snapshot: snapshot, at: at)
            }
            // NFC 后的 ASCII 折叠可能产生新的规范等价组合，但 SQLite 按 UTF-8 字节匹配。
            if let ids = cached.ids, literal.utf8.starts(with: cached.literal.utf8) {
                candidates = Set(ids)
            }
        }
        #if DEBUG
        if candidates != nil { narrowedSearchCount += 1 }
        #endif
        // 仅同一数据库版本和完整的持久文字索引可以按 rowid 复用。修复表与图片索引不跨次复用。
        if stamp != nil, repair.repaired == 0, snapshot.imageGeneration == nil {
            let prior = searchCache?.revision == snapshot.revision ? searchCache?.longText : nil
            repair.db.longTextMatches = LongTextMatches.prepare(literal, previous: prior)
        }
        let result = try searchExecution(request, onlyIDs: candidates, includeMatchContext: includeMatchContext, repair: repair, snapshot: snapshot, at: at)
        try Task.checkCancellation()
        if !literal.isEmpty, request.cursor == nil, let stamp {
            var cache = SearchCache(literal: literal, filterSignature: filterSignature(request),
                                    revision: result.page.revision, stamp: stamp, at: at, ids: result.candidateIDs)
            cache.longText = repair.db.longTextMatches
            if !includeMatchContext, result.indexIsComplete, cache.ids != nil {
                cache.ordered = (request.signature, result.page.derivedGeneration)
            }
            // 最多一页 50 条，超长字素或来源名仅本次展示，不把大段文本留在缓存里。
            if request.offset == 0, result.indexIsComplete, result.page.items.allSatisfy({ row in
                let sourceBytes = row.source.name.utf8.count + row.source.basis.utf8.count + (row.source.bundleID?.utf8.count ?? 0)
                return row.preview.utf8.count + row.context.utf8.count + sourceBytes <= 8192
            }) {
                cache.firstPage = (request.signature, request.pageSize, includeMatchContext, result.page)
            }
            searchCache = cache
        } else if request.cursor == nil {
            invalidateSearchCache()
        }
        if !literal.isEmpty, result.indexIsComplete { noMissingTextContentRevision = result.page.revision }
        return result.page
    }
    /// 从已验证的有序集合中读取一页最新摘要。游标仍核对身份，文件输出仍携带当前副本版本。
    private func summaryPage(_ request: SearchRequest, db: SQLiteConnection, ids: [ClipID], snapshot: SearchSnapshot,
                             at: Instant) throws -> SearchPage {
        try Task.checkCancellation()
        try validateCursor(request, snapshot: snapshot, at: at)
        let offset = request.cursor?.offset ?? request.offset
        guard offset >= 0 else { throw StoreError.invalidCursor }
        let slice = ids.dropFirst(min(ids.count, offset)).prefix(min(50, max(1, request.pageSize)))
        let json = String(decoding: try JSONEncoder().encode(Array(slice)), as: UTF8.self)
        var rows = try db.mapRows("""
            SELECT clips.*, (\(protectedSQL)) AS isProtected
            FROM json_each(?) AS page JOIN clips ON clips.id=page.value ORDER BY page.key
            """, [.text(json)]) { summary($0) }
        guard rows.count == slice.count else { throw StoreError.invalidCursor }
        try CachedFileCopy.attachVersions(db, to: &rows)
        try Task.checkCancellation()
        #if DEBUG
        lastCandidateProjectionBytes = 0
        #endif
        let end = slice.endIndex
        let generation = snapshot.imageGeneration ?? 0
        let validity = try searchValidity(request, snapshot: snapshot, db: db, at: at)
        let next = end < ids.count ? SearchCursor(revision: snapshot.revision, offset: end, signature: request.signature,
                                                 derivedGeneration: generation, validity: validity) : nil
        return SearchPage(queryID: request.queryID, revision: snapshot.revision, items: rows, next: next,
                          total: request.countTotal && request.cursor == nil ? ids.count : nil, derivedGeneration: generation, validity: validity)
    }
    /// 即使首页末项仍在，后续命中的过期也可能改变总数或下一页。用到期索引核对整个时间区间。
    private func crossedRetentionBoundary(_ db: SQLiteConnection, settings: SettingsSnapshot, since: Instant, at: Instant) throws -> Bool {
        guard let lower = retentionCutoff(settings: settings, at: since),
              let upper = retentionCutoff(settings: settings, at: at), upper > lower else { return false }
        return try db.scalarInt("""
            SELECT EXISTS(SELECT 1 FROM clips WHERE isFavorite=0 AND \(captureTimeSQL)>? AND \(captureTimeSQL)<=?
                AND NOT EXISTS(SELECT 1 FROM clip_categories WHERE clipID=clips.id))
            """, [.integer(lower), .integer(upper)]) != 0
    }
    /// 刷新前核对浏览锚点是否仍属于查询，删除/筛选移除的ID不能迫使扫描完整历史。
    public func matchingIDs(_ ids: Set<ClipID>, in request: SearchRequest) async throws -> (ids: Set<ClipID>, revision: Int64) {
        let repair = try await prepareSearchRepair(request)
        defer { try? repair.db.close() }
        var matching: Set<ClipID> = []
        let snapshot = try beginSearchSnapshot(request, repair: repair)
        let values = Array(ids)
        for start in stride(from: 0, to: values.count, by: 50) {
            var query = request; query.cursor = nil; query.pageSize = 50
            let page = try searchExecution(query, onlyIDs: Set(values[start..<min(start + 50, values.count)]), includeMatchContext: false,
                                           repair: repair, snapshot: snapshot, matchingOnly: true).page
            matching.formUnion(page.items.map(\.id))
        }
        return (matching, snapshot.revision)
    }
    /// 后台刷新打散页内多选时，重新核对原页的可见性、排序与摘要。最多一页，不能借此扫描所有结果。
    package func retainedPageSummaries(_ ids: Set<ClipID>, in request: SearchRequest) async throws -> SearchPage {
        guard !ids.isEmpty, ids.count <= 100 else { throw StoreError.invalidCursor }
        var query = request
        query.cursor = nil; query.offset = 0; query.countTotal = false
        let repair = try await prepareSearchRepair(query)
        defer { try? repair.db.close() }
        return try searchExecution(query, onlyIDs: ids, includeMatchContext: false, repair: repair, remaining: true).page
    }
    package func search(_ request: SearchRequest, onlyIDs: Set<ClipID>?) async throws -> SearchPage {
        let repair = try await prepareSearchRepair(request)
        defer { try? repair.db.close() }
        return try searchExecution(request, onlyIDs: onlyIDs, includeMatchContext: true, useContextCache: false, repair: repair).page
    }
    /// 缺索引回退在有界批次之间让出actor；取消/删除/采集可运行，最终查询仍返回完整集合，by AI.Coding。
    #if DEBUG
    package private(set) var searchRepairInvalidations = 0
    private var beforeSearchRepairValidation: (@Sendable () throws -> Void)?
    package func setBeforeSearchRepairValidation(_ hook: (@Sendable () throws -> Void)?) {
        beforeSearchRepairValidation = hook
    }
    #endif

    private func prepareSearchRepair(_ request: SearchRequest) async throws -> SearchRepairSession {
        try requireAvailable()
        let searching = !request.literal.isEmpty
        let textCache = SearchRepairSession.TextCache()
        retry: for _ in 0..<3 {
            try Task.checkCancellation()
            let opened = DatabaseStamp(databaseURL)
            let repair = try SearchRepairSession(database: databaseURL)
            let db = repair.db
            do {
                // 完整标记与排名必须在同一个快照中使用，不能先跳过补查再检查文件戳。
                try db.exec("BEGIN")
                let initial = try revision(db)
                let stamp = DatabaseStamp(databaseURL)
                if let opened, let stamp, opened.device != stamp.device || opened.inode != stamp.inode {
                    try discardSearchRepair(db)
                    continue
                }
                checkTextVerification(stamp)
                guard searching, initial != noMissingTextContentRevision else {
                    repair.verifiedStamp = stamp
                    return repair
                }
                let version = try db.scalarInt("PRAGMA main.data_version")
                try db.exec("ROLLBACK")
                var after: ClipID?
                while true {
                    let ids = try SearchRepairSession.htmlIDs(db, after: after, limit: 8)
                    let deadline = ContinuousClock.now + .milliseconds(8)
                    var checked = 0
                    for id in ids {
                        try Task.checkCancellation()
                        if let correction = try htmlCorrection(db, id: id, textCache: textCache) { try repair.overlay(correction) }
                        checked += 1
                        if ContinuousClock.now >= deadline { break }
                    }
                    if checked == ids.count, ids.count < 8 { break }
                    after = ids[checked - 1]
                    await Task.yield()
                    try Task.checkCancellation()
                    if try db.scalarInt("PRAGMA main.data_version") != version {
                        try discardSearchRepair(db)
                        continue retry
                    }
                }
                while try repair.repairBatch(textCache: textCache, extractor: extractor) > 0 {
                    await Task.yield()
                    try Task.checkCancellation()
                    if try db.scalarInt("PRAGMA main.data_version") != version {
                        try discardSearchRepair(db)
                        continue retry
                    }
                }
                // 批次间不持有读锁。若期间发生外部提交或原子换库，丢弃本轮临时表重新核对。
                #if DEBUG
                try beforeSearchRepairValidation?()
                #endif
                try Task.checkCancellation()
                try db.exec("BEGIN")
                let current = try revision(db)
                guard current == initial, try db.scalarInt("PRAGMA main.data_version") == version,
                      stamp == nil || stamp?.matchesSearchData(DatabaseStamp(databaseURL)) == true else {
                    try discardSearchRepair(db)
                    continue
                }
                try Task.checkCancellation()
                repair.verifiedStamp = stamp
                return repair
            } catch { try? db.close(); throw error }
        }
        try Task.checkCancellation()
        // 持续写入时由调用方重试；丢弃的增量表不能发布为完整结果。
        throw SearchSnapshotChanged()
    }

    private func discardSearchRepair(_ db: SQLiteConnection) throws {
        checkTextVerification(nil)
        try db.close()
        #if DEBUG
        searchRepairInvalidations += 1
        #endif
    }
    private func filterSignature(_ request: SearchRequest) -> String {
        var filters = request; filters.literal = ""
        return filters.signature
    }
    /// 卡片全选和 End 只做一次剩余检索，已展示的首段保持命中摘要，未展示段使用轻量预览。
    public func remainingSummaries(_ request: SearchRequest) async throws -> SearchPage {
        let repair = try await prepareSearchRepair(request)
        defer { try? repair.db.close() }
        return try searchExecution(request, onlyIDs: nil, includeMatchContext: false, repair: repair, remaining: true).page
    }

    private func rankedSearch(_ request: SearchRequest, snapshot: SearchSnapshot, condition: String,
                              filters: [SQLValue], repair: SearchRepairSession) throws -> RankedSearch {
        let db = repair.db, images = snapshot.imageGeneration != nil
        if repair.repaired == 0 {
            let damaged = try LongTextIndex.prepare(db, needle: snapshot.literal, condition: condition, filters: filters, includeImageText: images)
            registerDamagedLongTextIndexes(damaged)
            #if DEBUG
            indexedLongTextCount += db.scannedRanks.count
            #endif
        }
        return RankedSearch(request, needle: snapshot.literal, condition: condition, filters: filters,
                            indexed: repair.indexedSQL, includeImageText: images, cachedRows: db.cachedRankRows)
    }

    /// 深窗口刷新与按 ID 定位只排一次序。先以窄列确定末端，再读实际需要的摘要和多一条续页标志。
    public func historyWindow(_ request: SearchRequest, minimum: Int, selected: Set<ClipID>, tail: [ClipID],
                              contextIDs: Set<ClipID> = []) async throws -> SearchPage {
        guard request.cursor == nil, request.offset == 0, minimum > 0 else { throw StoreError.invalidCursor }
        let repair = try await prepareSearchRepair(request)
        defer { try? repair.db.close() }
        let db = repair.db, snapshot = try beginSearchSnapshot(request, repair: repair), at = clock.now()
        let revision = snapshot.revision, needle = snapshot.literal
        var (condition, filters, order) = searchCondition(request, settings: snapshot.settings, at: at)
        let generation = snapshot.imageGeneration ?? 0
        // 同一版首屏重复刷新不必重排。选区或尾部超出首页时仍定位全部锚点，不能把旧选择截断。
        if !needle.isEmpty, let cached = searchCache, cached.revision == revision, at >= cached.at,
           cached.literal.utf8.elementsEqual(needle.utf8), cached.filterSignature == filterSignature(request),
           cached.stamp.matchesSearchData(snapshot.stamp) {
            if minimum == request.pageSize, !request.countTotal,
               let page = try cachedFirstPage(request, in: cached, withContext: true, db: db, settings: snapshot.settings, at: at),
               page.derivedGeneration == generation {
                let visible = Set(page.items.map(\.id))
                if selected.isSubset(of: visible), tail.allSatisfy(visible.contains) { return page }
            }
            // 只在候选完整时缩小扫描集。保留时限向前推进只会去掉已过期的候选。
            if let ids = cached.ids {
                condition += " AND clips.id IN (SELECT value FROM json_each(?))"
                filters.append(.text(String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)))
            }
        }
        let ordered: String
        var parameters: [SQLValue]
        if needle.isEmpty {
            // 分类排序占位符位于 SELECT 内，在 WHERE 参数之前绑定。
            ordered = "WITH ordered AS MATERIALIZED (SELECT id,0 AS matchRank,ROW_NUMBER() OVER (ORDER BY \(order)) AS ordinal FROM clips WHERE \(condition))"
            parameters = browseOrderParameters(request) + filters
        } else {
            #if DEBUG
            literalRankingCount += 1
            #endif
            let rank = try rankedSearch(request, snapshot: snapshot, condition: condition, filters: filters, repair: repair)
            ordered = "\(rank.common), ordered AS MATERIALIZED (SELECT id,matchRank,ROW_NUMBER() OVER (ORDER BY \(rank.matchOrder)) AS ordinal FROM matching)"
            parameters = rank.bindings
        }
        // 只取旧尾部最后一个仍匹配的 ID；全选使用单一 JSON 绑定，不受 SQL 参数数量限制。
        let sql = """
        \(ordered), boundary AS MATERIALIZED (
            SELECT MAX(?,
                COALESCE((SELECT MAX(ordinal) FROM ordered WHERE id IN (SELECT value FROM json_each(?))),0),
                COALESCE((SELECT ordinal FROM ordered JOIN json_each(?) AS old ON ordered.id=old.value ORDER BY old.key DESC LIMIT 1),0)
            ) AS lastRow
        )
        SELECT clips.*, (\(protectedSQL)) AS isProtected, page.matchRank, page.ordinal, boundary.lastRow
        FROM boundary JOIN ordered AS page ON page.ordinal<=boundary.lastRow+1 JOIN clips ON clips.id=page.id
        ORDER BY page.ordinal
        """
        parameters += [.integer(Int64(minimum)), .text(String(decoding: try JSONEncoder().encode(selected), as: UTF8.self)),
                       .text(String(decoding: try JSONEncoder().encode(tail), as: UTF8.self))]
        var hasMore = false
        var rows = try repair.mapRows(sql, parameters) { session, row -> ClipSummary in
            try Task.checkCancellation()
            if row.int("ordinal") > row.int("lastRow") { hasMore = true; return summary(row) }
            // 与 End 一样，远端仅加载轻量预览。首屏、当前视口及焦点重算命中片段。
            if !needle.isEmpty, row.int("ordinal") <= 50 || contextIDs.contains(row.text("id")) {
                return try matchedSummary(row, literal: request.literal, repair: session)
            }
            return summary(row)
        }
        if hasMore { rows.removeLast() }
        try repair.correctPreviews(&rows)
        try CachedFileCopy.attachVersions(db, to: &rows)
        try Task.checkCancellation()
        let validity = try searchValidity(request, snapshot: snapshot, db: db, at: at)
        let next = hasMore ? SearchCursor(revision: revision, offset: rows.count, signature: request.signature,
                                         derivedGeneration: generation, validity: validity) : nil
        return SearchPage(queryID: request.queryID, revision: revision, items: rows, next: next,
                          derivedGeneration: generation, validity: validity)
    }

    /// 图片文字刷新后只有选中项离开当前页才会定位。优先使用刚读过的完整有序集合，
    /// 超过缓存上限则只查排名，不创建所有记录的摘要或读取正文预览。
    package func summaryOffset(of id: ClipID, in request: SearchRequest) async throws -> Int? {
        let repair = try await prepareSearchRepair(request)
        defer { try? repair.db.close() }
        let db = repair.db, snapshot = try beginSearchSnapshot(request, repair: repair), at = clock.now()
        if snapshot.literal.isEmpty {
            let (condition, filters, order) = searchCondition(request, settings: snapshot.settings, at: at)
            let sql = """
            SELECT position FROM (SELECT id,ROW_NUMBER() OVER (ORDER BY \(order)) - 1 AS position FROM clips WHERE \(condition))
            WHERE id=?
            """
            return try db.rows(sql, browseOrderParameters(request) + filters + [.text(id)]).first.map { Int($0.int("position")) }
        }
        if let cached = searchCache, let ordered = cached.ordered, let ids = cached.ids,
           ordered.signature == request.signature, at >= cached.at,
           cached.stamp.matchesSearchData(snapshot.stamp), cached.revision == snapshot.revision,
           ordered.generation == (snapshot.imageGeneration ?? 0),
           try !crossedRetentionBoundary(db, settings: snapshot.settings, since: cached.at, at: at) {
            return ids.firstIndex(of: id)
        }
        let (condition, filters, _) = searchCondition(request, settings: snapshot.settings, at: at)
        let rank = try rankedSearch(request, snapshot: snapshot, condition: condition, filters: filters, repair: repair)
        let sql = """
        \(rank.common)
        SELECT position FROM (SELECT id,ROW_NUMBER() OVER (ORDER BY \(rank.matchOrder)) - 1 AS position FROM matching)
        WHERE id=?
        """
        return try db.rows(sql, rank.bindings + [.text(id)]).first.map { Int($0.int("position")) }
    }

    /// 管理器全选一次排序全部 ID，分类按批读取时再次确认结果版本。
    public func selectionSnapshot(_ request: SearchRequest) async throws -> SelectionSnapshot {
        let repair = try await prepareSearchRepair(request)
        defer { try? repair.db.close() }
        let db = repair.db, snapshot = try beginSearchSnapshot(request, repair: repair)
        let at = clock.now()
        let (condition, filters, order) = searchCondition(request, settings: snapshot.settings, at: at)
        let needle = snapshot.literal
        let sql: String, parameters: [SQLValue]
        let projection = "clips.id,clips.kind,clips.isFavorite,clips.lastCopiedAtMs,clips.contentHash"
        if needle.isEmpty {
            sql = "SELECT \(projection) FROM clips WHERE \(condition) ORDER BY \(order)"
            parameters = filters + browseOrderParameters(request)
        } else {
            let rank = try rankedSearch(request, snapshot: snapshot, condition: condition, filters: filters, repair: repair)
            sql = "\(rank.common) SELECT \(projection) FROM matching AS page JOIN clips ON clips.id=page.id ORDER BY \(rank.pageOrder)"
            parameters = rank.bindings
        }
        var rows = try db.mapRows(sql, parameters, transform: SelectionRow.init)
        try CachedFileCopy.attachVersions(db, to: &rows)
        try Task.checkCancellation()
        let validity = try searchValidity(request, snapshot: snapshot, db: db, at: at)
        return SelectionSnapshot(rows: rows, revision: snapshot.revision, validity: validity)
    }

    /// 仅验证会影响本次查询的派生代次，普通浏览不受 OCR 写入影响。
    public func validateSelection(_ snapshot: SelectionSnapshot) throws {
        try validateSearchValidity(snapshot.validity)
    }

    /// 仅按分类内位置浏览时追加排序参数，参数位于筛选条件之后。
    private func browseOrderParameters(_ request: SearchRequest) -> [SQLValue] {
        guard let id = request.browsePositionCategory else { return [] }
        return [.text(id)]
    }

    /// 仅显式全选/跳尾允许一次取回剩余摘要，常规搜索保持 50 条上限。
    /// 计算排名、可见范围与缓存共用同一查询时刻。
    private func searchExecution(_ request: SearchRequest, onlyIDs: Set<ClipID>?, includeMatchContext: Bool, useContextCache: Bool = true,
                                 repair: SearchRepairSession, snapshot prepared: SearchSnapshot? = nil, remaining: Bool = false,
                                 matchingOnly: Bool = false, at instant: Instant? = nil) throws -> SearchExecution {
        let snapshot: SearchSnapshot
        if let prepared { snapshot = prepared }
        else { snapshot = try beginSearchSnapshot(request, repair: repair) }
        let settings = snapshot.settings, at = instant ?? clock.now()
        let knownCompleteRevision = noMissingTextContentRevision
        // 最终SQL没有await；修复连接不跨等待持有主库读锁。
        func query(_ repair: SearchRepairSession) throws -> SearchExecution {
            let db = repair.db
            let revision = snapshot.revision, needle = snapshot.literal
            let generation = snapshot.imageGeneration ?? 0
            try validateCursor(request, snapshot: snapshot, at: at)
            if searchContextRevision != revision {
                searchContextRevision = revision; searchContexts.removeAll(keepingCapacity: true)
            }
            var (condition, filters, order) = searchCondition(request, settings: settings, at: at)
            if let onlyIDs {
                let ids = onlyIDs.sorted()
                condition += " AND id IN (" + ids.map { _ in "?" }.joined(separator: ",") + ")"
                filters += ids.map { .text($0) }
            }
            let offset = request.cursor?.offset ?? request.offset
            let size = min(50, max(1, request.pageSize))
            guard offset >= 0 else { throw StoreError.invalidCursor }
            let countsTotal = request.countTotal && request.cursor == nil
            if needle.isEmpty {
                // 多取一行判断下一页，普通浏览不再为每页额外统计全库，顺序/版本身份不变，by AI.Coding。
                let orderParams = browseOrderParameters(request)
                if remaining {
                    let rows = try db.mapRows("SELECT *, (\(protectedSQL)) AS isProtected FROM clips WHERE " + condition + " ORDER BY " + order + " LIMIT -1 OFFSET ?",
                                              filters + orderParams + [.integer(Int64(offset))]) { summary($0) }
                    let result = SearchPage(queryID: request.queryID, revision: revision, items: rows, next: nil)
                    return .init(page: result, candidateIDs: nil, indexIsComplete: knownCompleteRevision == revision)
                }
                let rows = try db.rows("SELECT *, (\(protectedSQL)) AS isProtected FROM clips WHERE " + condition + " ORDER BY " + order + " LIMIT ? OFFSET ?", filters + orderParams + [.integer(Int64(size + 1)), .integer(Int64(offset))])
                if rows.isEmpty && offset > 0 {
                    guard offset <= Int(try db.scalarInt("SELECT COUNT(*) FROM clips WHERE " + condition, filters)) else { throw StoreError.invalidCursor }
                }
                var page = SearchPage(queryID: request.queryID, revision: revision, items: rows.prefix(size).map { summary($0) }, next: rows.count > size ? .init(revision: revision, offset: offset + size, signature: request.signature) : nil)
                if countsTotal { page.total = Int(try db.scalarInt("SELECT COUNT(*) FROM clips WHERE " + condition, filters)) }
                return .init(page: page, candidateIDs: nil, indexIsComplete: knownCompleteRevision == revision)
            }
            // 按SQLite页缓存扫描有界结果，不在Swift中常驻全部正文/规范化副本。
            // BLOB instr保持NUL及UTF-8字节字面语义，不使用LIKE/FTS通配规则。
            let indexIsComplete = repair.repaired == 0
            #if DEBUG
            literalRankingCount += 1
            #endif
            let rank = try rankedSearch(request, snapshot: snapshot, condition: condition, filters: filters, repair: repair)
            let matchOrder = rank.matchOrder, pageOrder = rank.pageOrder
            if remaining {
                let sql = """
                \(rank.common)
                SELECT clips.*, (\(protectedSQL)) AS isProtected FROM matching AS page JOIN clips ON clips.id=page.id
                ORDER BY \(pageOrder) LIMIT -1 OFFSET ?
                """
                let rows = try db.mapRows(sql, rank.bindings + [.integer(Int64(offset))]) { summary($0) }
                let result = SearchPage(queryID: request.queryID, revision: revision, items: rows, next: nil, derivedGeneration: generation)
                return .init(page: result, candidateIDs: nil, indexIsComplete: indexIsComplete)
            }
            // 仅第一页需要候选缓存；候选JSON只随首行返回，by AI.Coding。
            let collectCandidates = request.cursor == nil && !matchingOnly
            let candidateProjection = collectCandidates ? "CASE WHEN page.id IS (SELECT id FROM page ORDER BY \(matchOrder) LIMIT 1) THEN (SELECT candidateIDs FROM candidate_ids) END" : "NULL"
            // 卡片只需无序候选；管理器按页码复用已排序候选。第 5001 项存在时放弃整组，绝不缓存截断集合。
            let candidateRows = includeMatchContext ? "matching" : "(SELECT id FROM matching ORDER BY \(matchOrder))"
            let sql = """
            \(rank.common), candidate_ids AS (
                SELECT CASE WHEN NOT EXISTS(SELECT 1 FROM matching LIMIT 1 OFFSET 5000)
                    THEN (SELECT json_group_array(id) FROM \(candidateRows)) END AS candidateIDs
            ), page AS MATERIALIZED (
                SELECT * FROM matching ORDER BY \(matchOrder) LIMIT ? OFFSET ?
            ) SELECT clips.*, (\(protectedSQL)) AS isProtected, page.matchRank,\(candidateProjection) AS candidateIDs,
                \(countsTotal ? "(SELECT COUNT(*) FROM matching)" : "NULL") AS totalMatches
              FROM (SELECT 1) LEFT JOIN page ON true
              LEFT JOIN clips ON clips.id=page.id
              ORDER BY \(pageOrder)
            """
            let rows = try db.rows(sql, rank.bindings + [.integer(Int64(size + 1)), .integer(Int64(offset))])
            let candidateJSON = rows.first?.text("candidateIDs") ?? ""
            let candidateIDs = candidateJSON.isEmpty ? nil : try JSONDecoder().decode([ClipID].self, from: Data(candidateJSON.utf8))
            #if DEBUG
            lastCandidateProjectionBytes = rows.reduce(0) { $0 + $1.text("candidateIDs").utf8.count }
            #endif
            let pageRows = rows.filter { !$0.text("id").isEmpty }
            let literalBytes = Data(needle.utf8)
            var page: [ClipSummary] = []
            page.reserveCapacity(min(size, pageRows.count))
            for row in pageRows.prefix(size) {
                try Task.checkCancellation()
                if !includeMatchContext { page.append(summary(row)); continue }
                let key = SearchContextKey(id: row.text("id"), literal: literalBytes)
                if useContextCache, let cached = searchContexts[key] { page.append(summary(row, context: cached)); continue }
                let item = try matchedSummary(row, literal: request.literal, repair: repair)
                // 仅缓存有界命中片段；修订变更清空，筛选、可见性及排序仍每次查询，by AI.Coding。
                if useContextCache, searchContexts.count < 256, item.context.utf8.count <= 4096 { searchContexts[key] = item.context }
                page.append(item)
            }
            // 匹配集合已物化，总数在同一条SQL内取得，不再额外扫描正文，by AI.Coding。
            let resultPage = SearchPage(queryID: request.queryID, revision: revision, items: page,
                next: pageRows.count > size ? .init(revision: revision, offset: offset + size, signature: request.signature, derivedGeneration: generation) : nil,
                total: countsTotal ? Int(rows.first?.int("totalMatches") ?? 0) : nil, derivedGeneration: generation)
            return .init(page: resultPage, candidateIDs: candidateIDs, indexIsComplete: indexIsComplete)
        }
        var result = try query(repair)
        if !matchingOnly {
            try repair.correctPreviews(&result.page.items)
            try CachedFileCopy.attachVersions(repair.db, to: &result.page.items)
            let validity = try searchValidity(request, snapshot: snapshot, db: repair.db, at: at)
            result.page.validity = validity
            result.page.next?.validity = validity
        }
        return result
    }
    /// 排名仅用字节；只有卡片需要按字素提取上下文，管理表与远端摘要不经过此路径。
    private func matchedSummary(_ row: [String: SQLValue], literal: String, repair: SearchRepairSession) throws -> ClipSummary {
        let db = repair.db, id = row.text("id")
        let context: String
        if row.int("matchRank") == 3 { context = row.text("sourceName") }
        else if let leading = try repair.leadingContext(id: id, literal: literal) { context = leading }
        else if let tail = try LongTextIndex.tailContext(db, id: id, literal: literal) { context = tail }
        else {
            let texts = try db.rows("SELECT itemIndex,plainText,normalizedText FROM \(repair.indexedSQL) WHERE clipID=? ORDER BY itemIndex", [.text(id)])
            // 与排名的 group_concat 一致，每个索引项都占一个位置。空占位不能丢掉分隔符或触发读图。
            let compact = texts.contains { $0.text("plainText").isEmpty && !$0.text("normalizedText").isEmpty }
            let items = compact ? try readPayload(db, id: id).items : []
            let originals = try texts.map { text -> String in
                let plain = text.text("plainText")
                guard plain.isEmpty, !text.text("normalizedText").isEmpty else { return plain }
                let index = Int(text.int("itemIndex"))
                guard items.indices.contains(index), let value = items[index].plainText else { throw StoreError.corruptPayload }
                return value
            }
            // 首尾的空图片占位不在卡片上产生空行，检索分隔符本身时则保留所有换行。
            var range = originals.indices
            if !literal.utf8.contains(10) {
                while let first = range.first, originals[first].isEmpty { range = range.dropFirst() }
                while let last = range.last, originals[last].isEmpty { range = range.dropLast() }
            }
            let original = range.count == 1 ? originals[range.lowerBound] : originals[range].joined(separator: "\n")
            let normalized = range.count == 1 ? texts[range.lowerBound].text("normalizedText") : texts[range].map { $0.text("normalizedText") }.joined(separator: "\n")
            context = SearchNormalizer.context(original, normalized: normalized, literal: literal)
        }
        return summary(row, context: context.isEmpty ? row.text("previewText") : context)
    }
    /// 仅缓存自动识别范围确实为空的事实，不缓存候选或正文。读图失败等未完成项始终可以重试。
    private var emptyImageQueue: (since: Instant, at: Instant, stamp: DatabaseStamp)?
    #if DEBUG
    private(set) var imageTextCandidateScans = 0
    #endif
    /// 待识别的图片项：仍可见、内嵌图片（不含文件引用）、尚无与当前原图表示一致的结果；同一项多种图片表示只算一项。
    /// since为nil时包含全部已有图片（用户明确触发），否则只取此后复制的图片，by AI.Coding。
    public func pendingImageText(since: Instant?, limit: Int = 8) throws -> [ImageTextJob] {
        guard imageTextReady else { return [] }
        try requireAvailable()
        let at = clock.now(), stamp = DatabaseStamp(databaseURL)
        // 手动补建、时钟回拨、起点变化或其他连接修改了数据库时，重新核对全部候选。
        if let since, let empty = emptyImageQueue, empty.since == since, at >= empty.at,
           empty.stamp.matchesSearchData(stamp) { return [] }
        emptyImageQueue = nil
        let settings = try settings()
        var condition = "1", values: [SQLValue] = []
        if let cutoff = retentionCutoff(settings: settings, at: at) { condition = "((\(protectedSQL)) OR \(captureTimeSQL)>?)"; values.append(.integer(cutoff)) }
        // 清除索引会把起点移到现在；调用方可能还持有旧起点（设置保存的变更事件先于界面状态到达），以已持久化的较晚起点为准。
        if let since { condition += " AND \(imageCaptureTimeSQL)>=?"; values.append(.integer(max(since, settings.imageTextSearchSince ?? since))) }
        let images = ImageTextJob.imageTypes.map { "'\($0)'" }.joined(separator: ",")
        #if DEBUG
        imageTextCandidateScans += 1
        #endif
        let jobs = try strategy.read { db in
            try db.rows("""
            SELECT DISTINCT r.clipID,r.itemIndex,\(imageCaptureTimeSQL) AS captured FROM representations r JOIN clips ON clips.id=r.clipID
            WHERE r.type IN(\(images)) AND \(condition)
              AND NOT EXISTS(SELECT 1 FROM representations f WHERE f.clipID=r.clipID AND f.itemIndex=r.itemIndex AND f.type='\(SupportedType.fileURL)')
              AND NOT EXISTS(SELECT 1 FROM image_text o WHERE o.clipID=r.clipID AND o.itemIndex=r.itemIndex
                AND EXISTS(SELECT 1 FROM representations x WHERE x.clipID=o.clipID AND x.itemIndex=o.itemIndex AND x.blobDigest=o.blobDigest))
            ORDER BY captured DESC,r.clipID,r.itemIndex LIMIT ?
            """, values + [.integer(Int64(max(1, limit)))]).map { ImageTextJob(clipID: $0.text("clipID"), itemIndex: Int($0.int("itemIndex")), indexEpoch: imageTextEpoch) }
        }
        if jobs.isEmpty, let since, let stamp { emptyImageQueue = (since, at, stamp) }
        return jobs
    }
    /// 后台识别结果只写派生索引，不改原payload、指纹、次数、收藏、分类与排序时间；受容量预算约束且不淘汰历史。
    /// 功能已关闭、内容已隐藏、记录已删除或到期、原图表示已变化时不写入并返回false，by AI.Coding。
    @discardableResult public func saveImageText(_ job: ImageTextJob, digest: String, text: String) throws -> Bool {
        guard imageTextReady, job.indexEpoch == imageTextEpoch else { return false }
        let settings = try settings(), at = clock.now()
        guard settings.imageTextSearchSince != nil, !settings.hideContents else { return false }
        let images = ImageTextJob.imageTypes.map { "'\($0)'" }.joined(separator: ",")
        let current = try strategy.read { db -> Bool in
            guard let row = try db.rows("SELECT *, (\(protectedSQL)) AS isProtected FROM clips WHERE id=?", [.text(job.clipID)]).first,
                  visible(row, at: at, settings: settings) else { return false }
            return try db.scalarInt("SELECT COUNT(*) FROM representations WHERE clipID=? AND itemIndex=? AND blobDigest=? AND type IN(\(images))",
                                    [.text(job.clipID), .integer(Int64(job.itemIndex)), .text(digest)]) > 0
        }
        guard current else { return false }
        let normalized = SearchNormalizer.normalize(text)
        try commitImageText(quota: settings.quotaBytes, growth: Int64(normalized.utf8.count) + 4096,
                            emptyJob: normalized.isEmpty ? job : nil) { db in
            try db.run("INSERT OR REPLACE INTO image_text VALUES(?,?,?,?)", [.text(job.clipID), .integer(Int64(job.itemIndex)), .text(digest), .text(normalized)])
        }
        return true
    }
    /// 设置中的独立清除入口：只删派生索引，不影响历史与手动识别。
    public func clearImageText() throws {
        guard imageTextReady else { return }
        let settings = try settings()
        try commitImageText(quota: settings.quotaBytes, allowOverQuota: true, clearing: true) { try $0.exec("DELETE FROM image_text") }
    }
    /// 仅在清除已持久化后失效撤销包及在途任务，事务回滚则保留原状态。
    private func imageTextChanged(clearing: Bool) {
        emptyImageQueue = nil
        if clearing {
            undoPacket?.tables.removeValue(forKey: "image_text")
            imageTextEpoch = (imageTextEpoch ?? 0) + 1
        }
        invalidateUsageCaches()
        imageTextStamp = nil
        invalidateSearchCache()
    }
    // 识别任务仅在清除、关闭或改变识别范围时失效，同一批次内其他项写入不影响它。
    private var imageTextEpoch: Int64?
    private var imageTextGeneration: Int64 = 0
    // 独立于首页缓存，切换查询、窗口和全选后仍可验证旧游标。未知外部修改按索引可能变化处理。
    private var imageTextStamp: DatabaseStamp?
    private func observedImageGeneration(_ stamp: DatabaseStamp?) -> Int64 {
        if imageTextStamp?.matchesSearchData(stamp) != true {
            imageTextGeneration += 1
            imageTextStamp = stamp
            invalidateSearchCache()
        }
        return imageTextGeneration
    }
    /// 图片文字是派生数据：与缩略图一样不递增storeRevision、不发布事件，后台索引只使依赖图片文字的分页游标失效，
    /// 也不会挤掉事件缓冲里的采集变更；只清空本进程搜索缓存，让下一次查询看到新文字；超额抛quotaExceeded且不淘汰历史，by AI.Coding。
    private func commitImageText(quota: Int64, allowOverQuota: Bool = false, growth: Int64 = 0, clearing: Bool = false,
                                 emptyJob: ImageTextJob? = nil, _ body: (SQLiteConnection) throws -> Void) throws {
        try requireAvailable()
        // 首次写入无字标记不会改变可搜索内容，索引器也不会通知刷新。
        // 若覆盖了已有文字，或有外部连接交错写入，仍让旧游标失效。
        let previousTextStamp = textVerificationStamp
        var version: Int64?, textVersion: Int64?, unchanged: DatabaseStamp?
        do {
            try strategy.commit(quota: quota, allowOverQuota: allowOverQuota, estimatedGrowth: growth, afterCommit: { db in
                self.advanceTextVerification(db, from: previousTextStamp, version: textVersion)
                if let stamp = imageTextStamp, let version {
                    unchanged = verifiedCommitStamp(db, previous: stamp, version: version)
                }
            }) { db in
                _ = try revision(db)
                if let previousTextStamp { textVersion = cachedDataVersion(db, stamp: previousTextStamp) }
                if let emptyJob, let stamp = imageTextStamp,
                   try db.scalarInt("SELECT COUNT(*) FROM image_text WHERE clipID=? AND itemIndex=? AND normalizedText<>''",
                                    [.text(emptyJob.clipID), .integer(Int64(emptyJob.itemIndex))]) == 0 {
                    version = cachedDataVersion(db, stamp: stamp)
                }
                try body(db)
            }
        }
        catch StoreError.postCommitUnavailable {
            // SQLite 已提交，重开失败后仍不能通过原会话撤销恢复旧文字。
            imageTextChanged(clearing: clearing)
            unavailable = true; publish(.unavailable(.postCommitUnavailable)); throw StoreError.postCommitUnavailable
        }
        imageTextChanged(clearing: clearing)
        imageTextStamp = unchanged
    }
    /// 只读取待识别图片项的图片表示，按PNG > TIFF > JPEG顺序并逐个校验摘要；不读整条记录的其它项，by AI.Coding。
    public func imageTextSource(_ job: ImageTextJob, at: Instant) throws -> [Representation] {
        guard job.indexEpoch == imageTextEpoch else { throw StoreError.notFound }
        let settings = try settings()
        return try strategy.read { db in
            guard let row = try db.rows("SELECT *, (\(protectedSQL)) AS isProtected FROM clips WHERE id=?", [.text(job.clipID)]).first,
                  visible(row, at: at, settings: settings) else { throw StoreError.notFound }
            // 混合格式也只读取图片表示，避免为识别加载同项的大段 HTML 或其他文本。
            let images = ImageTextJob.imageTypes.map { "'\($0)'" }.joined(separator: ",")
            let rows = try db.rows("SELECT type,blobDigest,payload,byteCount FROM representations JOIN blobs ON digest=blobDigest WHERE clipID=? AND itemIndex=? AND type IN(\(images))",
                                   [.text(job.clipID), .integer(Int64(job.itemIndex))])
            return try ImageTextJob.imageTypes.flatMap { type in
                try rows.filter { $0.text("type") == type }.map { row in
                    let data = row.data("payload")
                    guard Int64(data.count) == row.int("byteCount"), ContentFingerprint.hash(data) == row.text("blobDigest") else { throw StoreError.corruptPayload }
                    return Representation(type, data)
                }
            }
        }
    }
    private var htmlRebuildAfter: ClipID?
    private var htmlRebuildFinished = false
    private var verifiedHTML = Set<String>()

    /// 旧解析器可能把属性中的任意片段写入索引或截断摘要。复核以内容身份为准，不根据普通 > 改写正文。
    private func htmlCorrection(_ db: SQLiteConnection, id: ClipID,
                                captured: (ClipboardPayload, [String?])? = nil,
                                textCache: SearchRepairSession.TextCache? = nil) throws -> SearchRepairSession.HTMLCorrection? {
        guard let row = try db.rows("SELECT contentHash,previewText FROM clips WHERE id=?", [.text(id)]).first else { return nil }
        let hash = row.text("contentHash"), original = row.text("previewText")
        if captured == nil && verifiedHTML.contains(hash) { return nil }
        // 短标签也可能带有旧版图片占位换行。没有可信记录时，以原始表示确定正文。
        if captured == nil, try LongTextIndex.verifiedMixedHTML(db, id: id) { return nil }
        let indices = try db.rows("""
            SELECT itemIndex,MAX(type='public.html') AS hasHTML FROM representations
            WHERE clipID=? AND type IN(\(Self.textTypesSQL)) GROUP BY itemIndex ORDER BY itemIndex
            """, [.text(id)])
        var entries: [SearchRepairSession.HTMLCorrection.Entry] = [], preview = ""
        for row in indices {
            try Task.checkCancellation()
            let index = row.int("itemIndex"), html = row.int("hasHTML") != 0
            guard html || preview.count < 180 else { continue }
            let item: PasteboardItemValue, text: String
            var verifiedNormalized: String?
            if let (payload, texts) = captured {
                guard payload.items.indices.contains(Int(index)) else { throw StoreError.corruptPayload }
                item = payload.items[Int(index)]
                text = texts[Int(index)] ?? ""
            } else if html, let textCache {
                let verified = try SearchRepairSession.verifiedTextItem(db, id: id, index: index)
                let derived = textCache.derive(id, index, verified, extractor: extractor)
                item = verified.value
                text = derived.plain
                verifiedNormalized = derived.normalized
            } else {
                item = try SearchRepairSession.textItem(db, id: id, index: index)
                text = extractedText(item) ?? ""
            }
            if preview.count < 180, !BasicTextDecoder.isBlank(text) {
                if !preview.isEmpty { preview.append("\n") }
                preview += text.prefix(180 - preview.count)
            }
            guard html else { continue }
            let compact = text.utf8.count > MiB && item.representations.contains { $0.type == SupportedType.string }
            let plain = compact ? "" : text, normalized = verifiedNormalized ?? SearchNormalizer.normalize(text)
            if try db.scalarInt("""
                SELECT EXISTS(SELECT 1 FROM text_content WHERE clipID=? AND itemIndex=? AND plainText=? AND normalizedText=?)
                """, [.text(id), .integer(index), .text(plain), .text(normalized)]) == 0 {
                entries.append(.init(index: index, plain: plain, normalized: normalized))
            }
        }
        if entries.isEmpty, preview == original {
            if verifiedHTML.count >= 8192 { verifiedHTML.removeAll(keepingCapacity: true) }
            verifiedHTML.insert(hash)
            return nil
        }
        return .init(id: id, hash: hash, preview: preview, entries: entries)
    }

    private func scheduleLongTextRepair() {
        longTextWaitingForSpace = false
        longTextRebuildAfter = nil
        longTextRebuildFinished = false
        longTextRepairPending = true
    }

    /// 同一坏行由后台按预算处理一次，重复查到同一坏行不会反复发通知。
    private func registerDamagedLongTextIndexes(_ ids: [ClipID]) {
        let needsWake = damagedLongTextIndexIDs.isEmpty || !longTextRepairPending
        var added = false
        for id in ids where damagedLongTextIndexIDs.count < LongTextIndex.repairQueueLimit {
            if damagedLongTextIndexIDs.insert(id).inserted { added = true }
        }
        guard added, needsWake, !longTextWaitingForSpace, let first = ids.first else { return }
        longTextRepairPending = true
        publish(.derived(first))
    }

    /// 补建只写派生表。配额不足回滚整批，不得为加速查询淘汰记录或改变历史版本。
    func commitLongTextIndex(_ body: (SQLiteConnection) throws -> Void) throws {
        let previous = textVerificationStamp
        var version: Int64?, textVersion: Int64?
        invalidateUsageCaches()
        do {
            try strategy.commit(quota: settings().quotaBytes, estimatedGrowth: 128 * 1024, afterCommit: { db in
                self.advanceTextVerification(db, from: previous, version: textVersion)
                if let stamp = imageTextStamp {
                    imageTextStamp = verifiedCommitStamp(db, previous: stamp, version: version)
                }
            }) { db in
                _ = try revision(db)
                if let stamp = imageTextStamp { version = cachedDataVersion(db, stamp: stamp) }
                if let previous { textVersion = cachedDataVersion(db, stamp: previous) }
                try body(db)
            }
        } catch StoreError.postCommitUnavailable {
            invalidateSearchCache()
            unavailable = true; publish(.unavailable(.postCommitUnavailable)); throw StoreError.postCommitUnavailable
        }
    }

    /// 旧库曾回收的全文索引以最多200条候选批次补齐；失败不淘汰任何历史。
    public func rebuildSearchIndex(limit: Int = 200) throws -> Int {
        try requireAvailable()
        checkTextVerification(DatabaseStamp(databaseURL))
        if !damagedLongTextIndexIDs.isEmpty && !longTextWaitingForSpace {
            return try rebuildLongTextIndex(limit: limit)
        }
        if !htmlRebuildFinished {
            // 游标每次最多推进八条。核实过的普通 HTML 不触发写事务和历史刷新。
            let size = min(8, max(1, limit))
            let ids = try strategy.read { try SearchRepairSession.htmlIDs($0, after: htmlRebuildAfter, limit: size + 1) }
            var corrections: [SearchRepairSession.HTMLCorrection] = []
            var checked = 0, pendingBytes = 0
            try strategy.read { db in
                for id in ids.prefix(size) {
                    try Task.checkCancellation()
                    checked += 1
                    guard let correction = try htmlCorrection(db, id: id) else { continue }
                    corrections.append(correction)
                    pendingBytes += correction.entries.reduce(0) { $0 + $1.plain.utf8.count + $1.normalized.utf8.count }
                    if pendingBytes >= MiB { break }
                }
            }
            if !corrections.isEmpty {
                try mutate(quota: settings().quotaBytes) { db in
                    for correction in corrections { try correction.persist(db) }
                }
                if !longTextWaitingForSpace, corrections.contains(where: { correction in
                    correction.entries.contains { $0.index == 0 && $0.normalized.utf8.count >= LongTextMatches.minimumSize }
                }) { scheduleLongTextRepair() }
            }
            if checked > 0 { htmlRebuildAfter = ids[checked - 1] }
            htmlRebuildFinished = checked == ids.count
            if !htmlRebuildFinished || !corrections.isEmpty { return checked }
        }
        // 一次完整核对后，长文补建的后续批次不必反复扫 representations。
        let missing: [ClipID] = try strategy.read { db in
            try db.exec("BEGIN")
            let current = try revision(db)
            checkTextVerification(DatabaseStamp(databaseURL))
            if backfillRowsComplete || noMissingTextContentRevision == current { return [] }
            #if DEBUG
            missingTextScans += 1
            #endif
            let rows = try db.rows("SELECT DISTINCT r.clipID FROM representations r LEFT JOIN text_content t ON t.clipID=r.clipID AND t.itemIndex=r.itemIndex WHERE t.clipID IS NULL AND r.type IN('public.utf8-plain-text','public.url','public.rtf','public.html','public.file-url') LIMIT ?", [.integer(Int64(min(200, max(1, limit))))]).map { $0.text("clipID") }
            backfillRowsComplete = rows.isEmpty
            return rows
        }
        guard !missing.isEmpty else { return try rebuildLongTextIndex(limit: limit) }
        let settings = try settings()
        var restoredLongText = false
        try mutate(quota: settings.quotaBytes) { db in
            for id in missing {
                try Task.checkCancellation()
                let indices = try db.rows("SELECT itemIndex FROM items WHERE clipID=? ORDER BY itemIndex", [.text(id)])
                for row in indices {
                    let index = row.int("itemIndex")
                    let item = try SearchRepairSession.textItem(db, id: id, index: index)
                    guard !item.representations.isEmpty,
                          try db.scalarInt("SELECT COUNT(*) FROM text_content WHERE clipID=? AND itemIndex=?", [.text(id), .integer(Int64(index))]) == 0 else { continue }
                    let text = extractedText(item) ?? ""
                    let compact = text.utf8.count > MiB && item.representations.contains(where: { $0.type == SupportedType.string })
                    let normalized = SearchNormalizer.normalize(text)
                    try db.run("INSERT INTO text_content VALUES(?,?,?,?)", [.text(id), .integer(index), .text(compact ? "" : text), .text(normalized)])
                    if index == 0, normalized.utf8.count >= LongTextMatches.minimumSize { restoredLongText = true }
                }
            }
        }
        if restoredLongText && !longTextWaitingForSpace { scheduleLongTextRepair() }
        return missing.count
    }
    /// 变更预览带数据库/设置版本，确认过期必须重新预览。
    public func preview(_ change: HistoryChange) throws -> ChangePreview {
        try preview(change, matching: [:])
    }
    /// 可见行和磁盘上的当前记录必须仍是同一版。后续提交再由预览令牌复核修订。
    public func preview(_ change: HistoryChange, matching fingerprints: [ClipID: String]) throws -> ChangePreview {
        try preview(change, matching: fingerprints, validating: nil)
    }
    /// 预览和最终写事务都校验全选时的查询身份，确认期间发生 OCR 写入也会使令牌失效。
    package func preview(_ change: HistoryChange, matching fingerprints: [ClipID: String], validating selection: SearchValidity?) throws -> ChangePreview {
        if let selection { try validateSelectionForWrite(selection) }
        if !fingerprints.isEmpty {
            let ids = Array(fingerprints.keys)
            try strategy.read { db in
                for offset in stride(from: 0, to: ids.count, by: 256) {
                    try Task.checkCancellation()
                    let batch = ids[offset..<min(ids.count, offset + 256)]
                    let placeholders = batch.map { _ in "?" }.joined(separator: ",")
                    var rows = try db.mapRows("SELECT id, kind, isFavorite, lastCopiedAtMs, contentHash FROM clips WHERE id IN (\(placeholders))",
                                              batch.map(SQLValue.text), transform: SelectionRow.init)
                    guard rows.count == batch.count else { throw StoreError.notFound }
                    try CachedFileCopy.attachVersions(db, to: &rows)
                    guard rows.allSatisfy({ fingerprints[$0.id] == $0.outputFingerprint }) else { throw StoreError.stalePreview }
                }
            }
        }
        let result = try makePreview(change, at: clock.now())
        if previews.count >= 64 { previews.removeAll() }
        previews[result.token] = (result, selection)
        return result
    }
    private func validateSelectionForWrite(_ selection: SearchValidity, db: SQLiteConnection? = nil) throws {
        do {
            if let db { try validateSearchValidity(selection, db: db, at: clock.now()) }
            else { try validateSearchValidity(selection) }
        } catch StoreError.invalidCursor { throw StoreError.stalePreview }
    }
    #if DEBUG
    private var beforeClearPreviewRevision: (@Sendable () throws -> Void)?
    /// 测试在清空计数与修订读取之间尝试另一连接提交。
    func setBeforeClearPreviewRevision(_ hook: @escaping @Sendable () throws -> Void) { beforeClearPreviewRevision = hook }
    #endif

    /// 同一评估时刻复用预览规则；执行前检查纯时间变化，不创建额外确认令牌。
    private func makePreview(_ change: HistoryChange, at: Instant) throws -> ChangePreview {
        try requireAvailable()
        var message = "删除后立即移除；30秒内、合计50MiB以内可在本会话撤销。超出预算不可撤销。"
        var confirmation = true; var count = 0
        var protectedCount = 0; var canUndo: Bool?; var undoUnavailableReason: String?
        let (revision, settings) = try strategy.read { db -> (Int64, SettingsSnapshot) in
            // 确认条数、设置与修订号必须描述同一份读快照。
            try db.exec("BEGIN")
            let settings = try Schema.readSettings(db, allowSmallQuota: allowSmallQuota)
            switch change {
            case .favorite(let id, let value):
                guard let row = try db.rows("SELECT *, (\(protectedSQL)) AS isProtected FROM clips WHERE id=?", [.text(id)]).first,
                      visible(row, at: at, settings: settings) else { throw StoreError.notFound }
                let expired = retentionCutoff(settings: settings, at: at).map { captureTime(row) <= $0 } ?? false
                let otherProtection = try db.scalarInt("SELECT COUNT(*) FROM clip_categories WHERE clipID=?", [.text(id)]) > 0
                confirmation = !value && expired && !otherProtection; count = confirmation ? 1 : 0
                message = confirmation ? "取消收藏后将按保留规则删除" : "更改收藏"
            case .favorites(let ids, let value):
                try requireVisible(db, ids: ids, settings: settings, at: at)
                count = value ? 0 : try expiredUnprotectedCount(db, ids: ids, removingCategory: nil, removingFavorite: true, settings: settings, at: at)
                confirmation = !value && count > 0; message = "批量更改收藏；失去最后保护的到期记录将删除"
            case .category(let ids, let category, let included):
                guard try db.scalarInt("SELECT COUNT(*) FROM categories WHERE id=?", [.text(category)]) == 1 else { throw CategoryError.notFound }
                try requireVisible(db, ids: ids, settings: settings, at: at)
                count = included ? 0 : try expiredUnprotectedCount(db, ids: ids, removingCategory: category, removingFavorite: false, settings: settings, at: at)
                confirmation = !included && count > 0; message = "移除分类归属；失去最后保护的到期记录将删除"
            case .deleteCategory(let category):
                let ids = try db.rows("SELECT clipID FROM clip_categories WHERE categoryID=?", [.text(category)]).map { $0.text("clipID") }
                count = try expiredUnprotectedCount(db, ids: ids, removingCategory: category, removingFavorite: false, settings: settings, at: at)
                confirmation = true; message = "删除分类，保留有效记录；失去最后保护的到期记录将删除"
            case .delete(let ids):
                let estimate = try deletionEstimate(db, ids: ids, settings: settings, at: at)
                count = estimate.ids.count; protectedCount = estimate.protectedCount
                canUndo = estimate.bytes != nil && count > 0
                confirmation = count > 0 && canUndo != true
                if let reason = estimate.reason {
                    undoUnavailableReason = reason
                    message = "将删除\(count)条记录（含\(protectedCount)条受保护记录），\(reason)，整批不可撤销。"
                } else { message = count == 0 ? "没有可删除的记录。" : "删除\(count)条记录；30秒内可在本会话撤销。" }
            case .clearOrdinary:
                count = Int(try db.scalarInt("SELECT COUNT(*) FROM clips WHERE \(ordinarySQL)"))
                #if DEBUG
                try beforeClearPreviewRevision?()
                #endif
            case .retention(let days):
                guard (0...365).contains(days) else { throw StoreError.invalidSettings }
                var proposed = settings; proposed.retentionDays = days
                if let cutoff = retentionCutoff(settings: proposed, at: at) {
                    count = Int(try db.scalarInt("SELECT COUNT(*) FROM clips WHERE \(ordinarySQL) AND \(captureTimeSQL)<=?", [.integer(cutoff)]))
                } else { count = 0 }
                confirmation = days != 0 && (settings.retentionDays == 0 || days < settings.retentionDays); message = "更改保留期限；到期普通历史将删除，收藏与分类保护保留。"
            case .quota(let bytes):
                guard (100 * MiB...4096 * MiB).contains(bytes) else { throw StoreError.invalidSettings }
                count = Int(try db.scalarInt("SELECT COUNT(*) FROM clips WHERE \(ordinarySQL)"))
                confirmation = bytes < settings.quotaBytes; message = "调整容量，必要时从最早复制的普通历史开始清理；收藏与分类保护保留。"
            }
            return (try self.revision(db), settings)
        }
        // 用同一个候选配额算法做只读结果预演；不替换原库、不发布事件。
        var estimated: Int64 = 0
        if case .quota(let bytes) = change, bytes < settings.quotaBytes {
            let before = try usage().measuredTotal
            let oldCount = try strategy.read { try $0.scalarInt("SELECT COUNT(*) FROM clips") }
            try strategy.commit(quota: bytes, allowOverQuota: true, dryRun: true, finalize: { db, pending in
                try self.fitCandidate(db, pending: pending, quota: bytes, protectedID: nil, allowOverQuota: true)
            }) { db in
                try trackBlobRemovals(db)
                var lowered = settings; lowered.quotaBytes = bytes; lowered.revision += 1
                try Schema.writeSettings(db, lowered)
                try self.removeExpired(db, settings: settings, at: at)
                try garbageCollect(db)
            }
            count = Int(oldCount - strategy.lastPreviewClipCount)
            estimated = max(0, before - strategy.lastCandidateBytes - (try CommitStrategy.bytes(strategy.staging)))
        }
        let preview = ChangePreview(token: UUID(), operation: change, storeRevision: revision, settingsRevision: settings.revision,
            affectedCount: count, estimatedReclaimBytes: estimated, requiresConfirmation: confirmation, message: message, protectedCount: protectedCount, canUndo: canUndo, undoUnavailableReason: undoUnavailableReason)
        return preview
    }
    /// 用户取消不会调用 apply；token 单次且重新校验版本。
    public func apply(_ token: UUID) throws -> ChangeResult {
        guard let (preview, selection) = previews.removeValue(forKey: token) else { throw StoreError.stalePreview }
        var settings = try settings()
        let current = try strategy.read { try self.revision($0) }
        guard preview.storeRevision == current, preview.settingsRevision == settings.revision else { throw StoreError.stalePreview }
        let before = try? strategy.measuredBytes()
        let at = clock.now()
        // 数据库版本不含时钟；删除集合只会随到期边界扩展，数量改变必须重新确认。
        switch preview.operation {
        case .delete, .clearOrdinary: break
        default:
            let latest = try makePreview(preview.operation, at: at)
            guard latest.affectedCount == preview.affectedCount,
                  latest.requiresConfirmation == preview.requiresConfirmation else { throw StoreError.stalePreview }
        }
        if case .quota(let bytes) = preview.operation { settings.quotaBytes = bytes }
        if case .retention(let days) = preview.operation { settings.retentionDays = days }
        var undoCandidate: UndoPacket?
        var removedFingerprints = Set<String>()
        let trim: Bool = { if case .quota = preview.operation { true } else { false } }()
        // 下调容量的预演与提交都保留保护内容；超额时停止新增，by AI.Coding。
        let commit = try mutate(quota: settings.quotaBytes, allowOverQuota: true, trim: trim) { db in
            // 在写锁内重验确认，防止其他连接在预检后改动历史或设置。
            guard try revision(db) == preview.storeRevision,
                  try Schema.readSettings(db, allowSmallQuota: allowSmallQuota).revision == preview.settingsRevision
            else { throw StoreError.stalePreview }
            if let selection { try validateSelectionForWrite(selection, db: db) }
            switch preview.operation {
            case .favorite(let id, let value):
                _ = try visibleClip(db, id: id, at: clock.now(), settings: settings)
                try db.run("UPDATE clips SET isFavorite=? WHERE id=?", [.integer(value ? 1 : 0), .text(id)])
                if !value, let cutoff = retentionCutoff(settings: settings, at: at) {
                    try db.run("DELETE FROM clips WHERE id=? AND \(ordinarySQL) AND \(captureTimeSQL)<=?", [.text(id), .integer(cutoff)])
                }
            case .favorites(let ids, let value):
                try requireVisible(db, ids: ids, settings: settings, at: clock.now())
                for id in Set(ids) { try db.run("UPDATE clips SET isFavorite=? WHERE id=?", [.integer(value ? 1 : 0), .text(id)]) }
                if !value { try removeExpired(db, settings: settings, at: at, ids: ids) }
            case .category(let ids, let category, let included):
                // 多选拖入保持原有从左到右顺序，不能经Set迭代随机打乱，by AI.Coding。
                var seen: Set<ClipID> = []
                let ordered = ids.filter { seen.insert($0).inserted }
                try requireVisible(db, ids: ordered, settings: settings, at: clock.now())
                if !included {
                    for id in ordered { try db.run("DELETE FROM clip_categories WHERE categoryID=? AND clipID=?", [.text(category), .text(id)]) }
                }
                if included { try prependCategoryItems(ordered, categoryID: category, db: db) }
                if !included { try removeExpired(db, settings: settings, at: at, ids: ordered) }
            case .deleteCategory(let category):
                let ids = try db.rows("SELECT clipID FROM clip_categories WHERE categoryID=?", [.text(category)]).map { $0.text("clipID") }
                try db.run("DELETE FROM categories WHERE id=?", [.text(category)])
                try removeExpired(db, settings: settings, at: at, ids: ids)
            case .delete(let ids):
                // 事务内复估并快照。只回报实际删除的内容，供采集端取消同内容的旧补存任务。
                undoCandidate = try makeUndo(db, ids: ids, preview: preview, settings: settings)
                for id in Set(ids) {
                    if let row = try db.rows("DELETE FROM clips WHERE id=? RETURNING contentHash", [.text(id)]).first {
                        removedFingerprints.insert(row.text("contentHash"))
                    }
                }
            case .clearOrdinary: try db.exec("DELETE FROM clips WHERE \(ordinarySQL)")
            case .retention, .quota:
                settings.revision += 1; try Schema.writeSettings(db, settings)
                try removeExpired(db, settings: settings, at: at)
            }
        }
        // 目标已不存在的删除不清除上一次删除的撤销，by AI.Coding。
        if case .delete = preview.operation, preview.affectedCount > 0 {
            undoExpiry?.cancel(); undoPacket = undoCandidate
            // 计时任务只持有到期时间，清除识别索引后不能继续保留旧撤销包。
            if let expires = undoCandidate?.expires { undoExpiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                await self?.clearUndo(expires: expires)
            } }
        }
        return changeResult(commit, measuredBefore: before, removedFingerprints: removedFingerprints)
    }

    /// 统计失败时仍返回事务内记录的删除结果，让采集端及时废弃旧快照。
    private func changeResult(_ commit: CommittedMutation, measuredBefore before: Int64?,
                              removedFingerprints: Set<String> = []) -> ChangeResult {
        var released: Int64?
        if let before {
            do {
                try strategy.faults.checkPostCommitMeasurement()
                released = max(0, before - (try strategy.measuredBytes()))
            } catch {
                invalidateUsageCaches()
            }
        }
        return ChangeResult(removed: commit.removedCount, reclaimedBytes: released ?? 0, revision: commit.revision,
                            removedFingerprints: removedFingerprints, reclaimMeasurementAvailable: released != nil)
    }
    /// 定时到期清理独立于保存失败，不会删除收藏。
    public func expire(at: Instant) throws -> ChangeResult {
        let settings = try settings()
        guard let cutoff = retentionCutoff(settings: settings, at: at) else {
            return .init(removed: 0, reclaimedBytes: 0, revision: try strategy.readMetadata { try revision($0) })
        }
        // 采集事务已经做过到期清理。仍用当前时刻复查跨过的期限，命中首条即停止。
        let unchanged = try strategy.readMetadata { db -> ChangeResult? in
            if try db.scalarInt("SELECT EXISTS(SELECT 1 FROM clips WHERE \(ordinarySQL) AND \(captureTimeSQL)<=?)", [.integer(cutoff)]) != 0 {
                return nil
            }
            return .init(removed: 0, reclaimedBytes: 0, revision: try revision(db))
        }
        if let unchanged { return unchanged }
        let before = try? strategy.measuredBytes()
        let commit = try mutate(quota: settings.quotaBytes, allowOverQuota: true) { db in
            try db.run("DELETE FROM clips WHERE \(ordinarySQL) AND \(captureTimeSQL)<=?", [.integer(cutoff)])
        }
        return changeResult(commit, measuredBefore: before)
    }
    private struct UsageKey: Equatable {
        let revision: Int64
        let pending: Int64
        let temporary: Int64
        let total: Int64
    }

    private var usageCache: (key: UsageKey, usage: StorageUsage)?
    private var captureCapacityCache: (key: UsageKey, quota: Int64, allowed: Bool)?
    #if DEBUG
    private(set) var captureCapacityPreviewCount = 0
    private(set) var captureCapacityShortCircuitCount = 0
    #endif

    /// 派生数据与恢复可能在修订号不变时改变占用，by AI.Coding。
    private func invalidateUsageCaches() {
        usageCache = nil
        captureCapacityCache = nil
    }

    /// 占用统计和采集预演共用修订及实际文件大小。目录 mtime 无法发现已有文件被追加或截断，by AI.Coding。
    private func measuredUsageKey(_ db: SQLiteConnection) throws -> UsageKey {
        let pending = try CommitStrategy.bytes(strategy.staging)
        let temporary = try CommitStrategy.bytes(strategy.root.appendingPathComponent("Exports"))
        let total = try CommitStrategy.bytes(strategy.databaseURL.deletingLastPathComponent()) + pending + temporary
        return try UsageKey(revision: revision(db), pending: pending, temporary: temporary, total: total)
    }

    /// 仅在请求占用明细时汇总共享载荷分类，公共页与日志不重复分摊，by AI.Coding。
    public func usage() throws -> StorageUsage {
        try requireAvailable()
        return try strategy.read { db in
            let key = try measuredUsageKey(db)
            if let cached = usageCache, cached.key == key { return cached.usage }
            let favorite = try db.scalarInt("SELECT COALESCE(SUM(byteCount),0) FROM blobs WHERE EXISTS(SELECT 1 FROM representations JOIN clips ON clips.id=representations.clipID WHERE blobDigest=blobs.digest AND (\(protectedSQL)))")
            // 副本按所属记录计入历史载荷，物理配额仍由数据库实际占用决定。
            let protectedCopies = try db.scalarInt("SELECT COALESCE(SUM(byteCount),0) FROM file_copies JOIN clips ON clips.id=file_copies.clipID WHERE " + protectedSQL)
            let all = try db.scalarInt("SELECT (SELECT COALESCE(SUM(byteCount),0) FROM blobs) + (SELECT COALESCE(SUM(byteCount),0) FROM file_copies)")
            let protected = favorite + protectedCopies
            let usage = StorageUsage(measuredTotal: key.total, favoritePayload: protected, normalPayload: all - protected,
                                     common: max(0, key.total - key.pending - key.temporary - all), pending: key.pending, temporary: key.temporary)
            usageCache = (key, usage)
            return usage
        }
    }
    /// 采集只需总量和版本，达到上限才在回滚事务中精确计算可释放空间，by AI.Coding。
    public func canCapture() throws -> Bool {
        let quota = try settings().quotaBytes
        let key = try strategy.read { try measuredUsageKey($0) }
        if key.total < quota { return true }
        if let cached = captureCapacityCache, cached.key == key, cached.quota == quota { return cached.allowed }
        captureCapacityCache = nil
        #if DEBUG
        captureCapacityPreviewCount += 1
        #endif
        let partial = try previewCaptureCapacity(quota: quota, pending: key.pending + key.temporary, allowPartial: true)
        var pending = try CommitStrategy.bytes(strategy.staging)
        var temporary = try CommitStrategy.bytes(strategy.root.appendingPathComponent("Exports"))
        if partial, strategy.lastCandidateBytes + pending + temporary >= quota {
            // 外部导出可能在预演过程中增长。局部预演只用于证明有空间，不能据此拒绝采集。
            _ = try previewCaptureCapacity(quota: quota, pending: pending + temporary, allowPartial: false)
            pending = try CommitStrategy.bytes(strategy.staging)
            temporary = try CommitStrategy.bytes(strategy.root.appendingPathComponent("Exports"))
        }
        let allowed = strategy.lastCandidateBytes + pending + temporary < quota
        // 预演期间目录可能被其他任务修改；结果只缓存到与实际判定相符的键，by AI.Coding。
        if pending == key.pending, temporary == key.temporary {
            captureCapacityCache = (key, quota, allowed)
        }
        return allowed
    }

    private func previewCaptureCapacity(quota: Int64, pending: Int64, allowPartial: Bool) throws -> Bool {
        var partial = false
        try strategy.commit(quota: quota, allowOverQuota: true, dryRun: true) { db in
            try self.trackBlobRemovals(db)
            if allowPartial {
                let pageLimit = quota - pending
                let used = try CommitStrategy.pageBytes(db)
                if used < pageLimit { partial = true; return }
                let id = try db.scalarText("""
                    SELECT id FROM (
                        SELECT clips.id, file_copies.byteCount FROM file_copies JOIN clips ON clips.id=file_copies.clipID
                        WHERE file_copies.byteCount>? AND (\(ordinarySQL))
                        UNION ALL
                        SELECT clips.id, blobs.byteCount FROM blobs JOIN representations ON representations.blobDigest=blobs.digest
                        JOIN clips ON clips.id=representations.clipID WHERE blobs.byteCount>? AND (\(ordinarySQL))
                    ) ORDER BY byteCount DESC,id LIMIT 1
                    """, [.integer(used - pageLimit), .integer(used - pageLimit)])
                if !id.isEmpty {
                    try db.run("DELETE FROM clips WHERE id=? AND (\(ordinarySQL))", [.text(id)])
                    try self.garbageCollect(db)
                    // 大载荷只用于选候选。共享 BLOB 实际释放多少仍按同一事务的页数判断。
                    if try CommitStrategy.pageBytes(db) < pageLimit { partial = true; return }
                }
            }
            try db.exec("DELETE FROM clips WHERE \(ordinarySQL); DELETE FROM thumbnails")
            if self.imageTextReady { try db.exec("DELETE FROM image_text") }
            try LongTextIndex.reclaim(db)
            try self.garbageCollect(db)
        }
        #if DEBUG
        if partial { captureCapacityShortCircuitCount += 1 }
        #endif
        return partial
    }
    /// 非破坏性设置也递增版本；容量与期限只能走确认接口。
    public func updateCaptureSettings(_ next: SettingsSnapshot) throws -> SettingsSnapshot {
        try updateCaptureSettings(next, clearImageText: false)
    }
    /// 设置入口把新识别起点和清除动作合并提交，防止起点保存失败后自动重新识别旧图。
    public func updateCaptureSettings(_ next: SettingsSnapshot, clearImageText: Bool) throws -> SettingsSnapshot {
        try next.validate(); let current = try settings()
        guard next.retentionDays == current.retentionDays, next.quotaBytes == current.quotaBytes, next.revision == current.revision else { throw StoreError.stalePreview }
        guard !clearImageText || imageTextReady else { throw StoreError.unavailable }
        var next = next; next.revision += 1
        do {
            try mutate(quota: current.quotaBytes, allowOverQuota: true) { db in
                try Schema.writeSettings(db, next)
                if clearImageText { try db.exec("DELETE FROM image_text") }
            }
        } catch StoreError.postCommitUnavailable {
            if clearImageText { imageTextChanged(clearing: true) }
            throw StoreError.postCommitUnavailable
        }
        if clearImageText {
            imageTextChanged(clearing: true)
        } else if current.imageTextSearchSince != nil,
                  next.imageTextSearchSince != current.imageTextSearchSince || (next.hideContents && !current.hideContents) {
            imageTextEpoch = (imageTextEpoch ?? 0) + 1
        }
        publish(.settings(next.revision)); return next
    }
    /// 订阅只传版本与状态，不在日志/事件里泄漏正文。
    public func events() -> AsyncStream<HistoryEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(8)) { continuation in
            listeners[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.removeListener(id) } }
        }
    }
    /// 取消订阅立即释放 continuation。
    private func removeListener(_ id: UUID) { listeners.removeValue(forKey: id) }
    /// 仅持久化提交后发布。
    private func publish(_ event: HistoryEvent) {
        switch event {
        case .settings, .unavailable: fileReadRevision.advance()
        case .changed, .derived: break
        }
        for listener in listeners.values { listener.yield(event) }
    }
    /// 启动恢复完成之前协调层不会开始采集；只做快速检查，完整检查交给后台维护，by AI.Coding。
    public func recover() throws -> RecoveryReport {
        let validatedStamp = openingValidation
        openingValidation = nil
        invalidateUsageCaches()
        do {
            let journalExists = FileManager.default.fileExists(atPath: strategy.databaseURL.path + "-journal")
            let pending = try strategy.recover()
            let db = try SQLiteConnection(strategy.databaseURL)
            guard try db.scalarInt("PRAGMA user_version") == Schema.version else { throw StoreError.corruptPayload }
            // 只复用同一份未变化的数据库校验；恢复日志后重查，by AI.Coding。
            if unavailable || journalExists || validatedStamp == nil || validatedStamp != DatabaseStamp(strategy.databaseURL) {
                try Self.validateDatabase(db)
            }
            let revision = try self.revision(db)
            try db.close()
            unavailable = false
            return .init(revision: revision, pendingBytes: pending)
        } catch StoreError.corruptPayload {
            markCorrupt()
            throw StoreError.corruptPayload
        }
    }

    private static let launchReadAheadLimit: off_t = off_t(256 * MiB)
    private static let sqliteHeaderMagic: [UInt8] = Array("SQLite format 3\0".utf8)

    /// 仅在启动首次开库、进程内尚未打开任何 SQLite 连接前提示内核顺序预读（最多 256 MiB）。
    /// 切勿在已有 SQLite 连接时对同 inode open/close，避免释放本进程 POSIX 文件锁，by AI.Coding。
    private static func adviseLaunchReadAhead(_ url: URL) {
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        }
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 100 else { return }
        var header = [UInt8](repeating: 0, count: 100)
        let bytesRead = header.withUnsafeMutableBytes { buffer in
            Darwin.pread(fd, buffer.baseAddress, buffer.count, 0)
        }
        guard bytesRead == 100, header.prefix(16).elementsEqual(sqliteHeaderMagic) else { return }
        let version = (UInt32(header[60]) << 24) | (UInt32(header[61]) << 16) | (UInt32(header[62]) << 8) | UInt32(header[63])
        guard version == 5 || version == UInt32(Schema.version) else { return }
        let count = Int32(min(info.st_size, launchReadAheadLimit))
        var advisory = radvisory(ra_offset: 0, ra_count: count)
        _ = Darwin.fcntl(fd, F_RDADVISE, &advisory)
    }

    private static func validateDatabase(_ db: SQLiteConnection) throws {
        guard try db.scalarText("PRAGMA quick_check") == "ok", try db.rows("PRAGMA foreign_key_check").isEmpty else {
            throw StoreError.corruptPayload
        }
    }

    /// 完整性失败后释放搜索摘要，恢复时重新构建候选集合。
    private func markCorrupt() {
        invalidateSearchCache()
        if !unavailable { unavailable = true; publish(.unavailable(.corruptPayload)) }
    }
    /// 完整页级校验在actor内执行：期间写入排队等待而非因锁超时失败；读取错误抛出，
    /// 只有确认损坏才返回false并进入不可用流程，由维护任务低频调用，by AI.Coding。
    public func integrityCheck() throws -> Bool {
        try requireAvailable()
        do {
            let result = try strategy.read { db in
                _ = try revision(db)
                return try db.scalarText("PRAGMA integrity_check")
            }
            guard !result.isEmpty else { throw StoreError.ioFailure }
            if result == "ok" { return true }
        } catch StoreError.corruptPayload {
            // SQLite 也可能在准备或执行语句时直接返回 CORRUPT / NOTADB。
        }
        markCorrupt()
        return false
    }
    private var thumbnailCache: [ClipID: Data] = [:]
    private var thumbnailOrder: [ClipID] = []
    private var thumbnailBytes = 0
    /// 隐藏后回收可再生的编码缓存；持久缩略图、原始数据及修订号不变，by AI.Coding。
    public func releaseThumbnailMemoryCache() {
        thumbnailCache.removeAll(); thumbnailOrder.removeAll(); thumbnailBytes = 0
    }
    /// 不可变内容按ID缓存至多16MiB派生数据；当前可见性检查阻止删除后重生，by AI.Coding。
    public func cacheThumbnail(id: ClipID, revision expected: Int64, data: Data) throws -> Bool {
        let metadata = try? metadata(id: id, at: clock.now())
        guard metadata != nil, data.count <= 16 * MiB else { return false }
        if let previous = thumbnailCache.removeValue(forKey: id) { thumbnailBytes -= previous.count }
        thumbnailOrder.removeAll { $0 == id }
        while thumbnailBytes + data.count > 16 * MiB || thumbnailOrder.count >= 256, let old = thumbnailOrder.first {
            thumbnailOrder.removeFirst(); thumbnailBytes -= thumbnailCache.removeValue(forKey: old)?.count ?? 0
        }
        thumbnailCache[id] = data; thumbnailOrder.append(id); thumbnailBytes += data.count
        // 旧记录首次生成的缩略图也落库；派生数据不递增版本、不发布事件，超额时只保留内存缓存，by AI.Coding。
        if let quota = try? settings().quotaBytes {
            // 派生事务不推进版本；提交结果未确认时也不能沿用占用缓存，by AI.Coding。
            invalidateUsageCaches()
            // 已确认只有本次缩略图写入时，保留检索游标和全选快照的图片文字代次。
            let previousTextStamp = textVerificationStamp
            var thumbnailVersion: Int64?, textVersion: Int64?
            do {
                try strategy.commit(quota: quota, estimatedGrowth: Int64(data.count), afterCommit: { db in
                    self.advanceTextVerification(db, from: previousTextStamp, version: textVersion)
                    if let previous = imageTextStamp {
                        imageTextStamp = verifiedCommitStamp(db, previous: previous, version: thumbnailVersion)
                    }
                }) { db in
                    _ = try revision(db)
                    if let previousTextStamp { textVersion = cachedDataVersion(db, stamp: previousTextStamp) }
                    if let stamp = imageTextStamp { thumbnailVersion = cachedDataVersion(db, stamp: stamp) }
                    try db.run("INSERT OR IGNORE INTO thumbnails SELECT ?,?,?,? WHERE EXISTS(SELECT 1 FROM clips WHERE id=?)", [.text(id), .integer(expected), .blob(data), .integer(Int64(data.count)), .text(id)])
                }
            } catch StoreError.postCommitUnavailable {
                // 业务记录未变，缩略图事务已经提交但存储需恢复，不能再以进程内命中代替持久结果。
                releaseThumbnailMemoryCache()
                invalidateSearchCache()
                unavailable = true
                publish(.unavailable(.postCommitUnavailable))
                throw StoreError.postCommitUnavailable
            } catch {
                // 事务回滚时继续提供内存缩略图。
            }
        }
        return true
    }
    /// 内存命中也复查可见性；持久旧缓存不会产生新写入。
    public func thumbnail(id: ClipID, at: Instant) throws -> Data? {
        _ = try metadata(id: id, at: at)
        if let cached = thumbnailCache[id] { return cached }
        return try strategy.read { try $0.rows("SELECT encodedImage FROM thumbnails WHERE clipID=?", [.text(id)]).first?.data("encodedImage") }
    }

    private struct UndoPacket {
        let expires: Instant
        var tables: [String: [[String: SQLValue]]]
        let bytes: Int64
    }
    private var undoPacket: UndoPacket?
    private var undoExpiry: Task<Void, Never>?
    /// 预览和事务内都整批校验，分段绑定 ID，避免全选时逐行读正文或超出参数上限。
    private func requireVisible(_ db: SQLiteConnection, ids: [ClipID], settings: SettingsSnapshot, at: Instant) throws {
        let unique = Array(Set(ids))
        let (condition, filters, _) = searchCondition(.init(), settings: settings, at: at)
        for start in stride(from: 0, to: unique.count, by: 512) {
            let batch = unique[start..<min(start + 512, unique.count)]
            let placeholders = batch.map { _ in "?" }.joined(separator: ",")
            let count = try db.scalarInt("SELECT COUNT(*) FROM clips WHERE \(condition) AND id IN(\(placeholders))",
                                         filters + batch.map(SQLValue.text))
            guard count == batch.count else { throw StoreError.notFound }
        }
    }
    /// 分类保护在SQL与内存摘要中一致；永不过期仍遵循物理容量。
    private func removeExpired(_ db: SQLiteConnection, settings: SettingsSnapshot, at: Instant, preserving id: ClipID? = nil) throws {
        guard let cutoff = retentionCutoff(settings: settings, at: at) else { return }
        if let id {
            let condition = "\(ordinarySQL) AND \(captureTimeSQL)<=? AND id<>?"
            let values: [SQLValue] = [.integer(cutoff), .text(id)]
            guard try db.scalarInt("SELECT EXISTS(SELECT 1 FROM clips WHERE \(condition))", values) != 0 else { return }
            try trackBlobRemovals(db)
            try db.run("DELETE FROM clips WHERE \(condition)", values)
        } else {
            try db.run("DELETE FROM clips WHERE \(ordinarySQL) AND \(captureTimeSQL)<=?", [.integer(cutoff)])
        }
    }
    /// 局部保护变更只清理该次目标；全库定时清理仍使用原入口。
    private func removeExpired(_ db: SQLiteConnection, settings: SettingsSnapshot, at: Instant, ids: [ClipID]) throws {
        guard let cutoff = retentionCutoff(settings: settings, at: at) else { return }
        for id in Set(ids) {
            try db.run("DELETE FROM clips WHERE id=? AND \(ordinarySQL) AND \(captureTimeSQL)<=?", [.text(id), .integer(cutoff)])
        }
    }
    /// 最后保护移除前仅计数，供用户确认，不读取正文。
    private func expiredUnprotectedCount(_ db: SQLiteConnection, ids: [ClipID], removingCategory: String?, removingFavorite: Bool, settings: SettingsSnapshot, at: Instant) throws -> Int {
        guard let cutoff = retentionCutoff(settings: settings, at: at) else { return 0 }
        var count = 0
        for id in Set(ids) {
            count += Int(try db.scalarInt("SELECT COUNT(*) FROM clips WHERE id=? AND \(captureTimeSQL)<=? AND (?=1 OR isFavorite=0) AND NOT EXISTS(SELECT 1 FROM clip_categories WHERE clipID=clips.id AND categoryID<>?)", [.text(id), .integer(cutoff), .integer(removingFavorite ? 1 : 0), .text(removingCategory ?? "")]))
        }
        return count
    }
    /// 查询参数绑定，日期为本地日历转换的半开区间；单分类按入口区分默认与显式排序。
    private func searchCondition(_ request: SearchRequest, settings: SettingsSnapshot, at: Instant) -> (String, [SQLValue], String) {
        // 未过期的常见记录直接通过，只有已过期的记录才需要检查收藏或分类保护。
        var clauses = ["(? IS NULL OR \(captureTimeSQL)>? OR (\(protectedSQL)))"]
        let cutoff = retentionCutoff(settings: settings, at: at)
        var values: [SQLValue] = [cutoff.map(SQLValue.integer) ?? .null, cutoff.map(SQLValue.integer) ?? .null]
        if request.favoritesOnly { clauses.append("isFavorite=1") }
        // 检查全部文件项的原始 URL，缺少派生文字时筛选集合保持一致。
        if request.kind == .image {
            clauses.append("""
                (kind='image' OR (kind='file'
                AND EXISTS(SELECT 1 FROM items WHERE clipID=clips.id)
                AND NOT EXISTS(
                    SELECT 1 FROM items i
                    LEFT JOIN representations r ON r.clipID=i.clipID AND r.itemIndex=i.itemIndex AND r.type='\(SupportedType.fileURL)'
                    LEFT JOIN blobs b ON b.digest=r.blobDigest
                    WHERE i.clipID=clips.id AND clip_image_file_url(b.payload)=0)))
                """)
        } else if let kind = request.kind { clauses.append("kind=?"); values.append(.text(kind.rawValue)) }
        if let source = request.sourceBundleID { clauses.append("COALESCE(sourceBundleID,'')=?"); values.append(.text(source)) }
        if let from = request.from { clauses.append("lastCopiedAtMs>=?"); values.append(.integer(from)) }
        if let until = request.until { clauses.append("lastCopiedAtMs<?"); values.append(.integer(until)) }
        if !request.categoryIDs.isEmpty {
            clauses.append("EXISTS(SELECT 1 FROM clip_categories WHERE clipID=clips.id AND categoryID IN(" + request.categoryIDs.map { _ in "?" }.joined(separator: ",") + "))")
            values += request.categoryIDs.sorted().map(SQLValue.text)
        }
        let order: String
        switch request.sort {
        case .manual, .recentDesc:
            if request.browsePositionCategory != nil {
                order = "(SELECT position FROM clip_categories WHERE clipID=clips.id AND categoryID=?),id"
            } else {
                order = request.sort == .manual ? "manualPosition,id" : "lastCopiedAtMs DESC,id"
            }
        case .recentAsc:
            order = "lastCopiedAtMs ASC,id"
        case .copyCountDesc:
            order = "copyCount DESC,lastCopiedAtMs DESC,id"
        case .firstCopiedDesc:
            order = "firstCopiedAtMs DESC,id"
        }
        return (clauses.joined(separator: " AND "), values, order)
    }
    /// 新复制整批置前；撤销包的旧位置保留占位，避免删除头部后新记录与恢复记录同位。
    private func prependHistoryItems(_ ids: [ClipID], db: SQLiteConnection) throws {
        var minimum = try db.scalarInt("SELECT COALESCE(MIN(manualPosition),0) FROM clips")
        if let packet = undoPacket, packet.expires > clock.now() {
            for row in packet.tables["clips"] ?? [] { minimum = min(minimum, row.int("manualPosition")) }
        }
        for (index, id) in ids.enumerated() {
            try db.run("UPDATE clips SET manualPosition=? WHERE id=?", [.integer(minimum - Int64(ids.count) + Int64(index)), .text(id)])
        }
    }
    /// 按锚点移动一批记录；完整范围内计算位置，未加载页与筛选隐藏项不会丢失。
    public func reorderItems(_ ids: [ClipID], categoryID: String?, relativeTo anchor: ClipID, after: Bool) throws {
        var seen = Set<ClipID>()
        let moving = ids.filter { seen.insert($0).inserted }
        guard !moving.isEmpty, !seen.contains(anchor) else { return }
        let settings = try settings(), at = clock.now()
        // actor内无await，读取和提交之间不会插入其他写入；无效投放不推进版本。
        let original = try strategy.read { db in
            let condition = searchCondition(.init(categoryIDs: Set(categoryID.map { [$0] } ?? [])), settings: settings, at: at)
            return try db.rows("SELECT id FROM clips WHERE " + condition.0 + " ORDER BY " + (categoryID == nil ? "manualPosition,id" : "(SELECT position FROM clip_categories WHERE clipID=clips.id AND categoryID=?),id"), condition.1 + (categoryID.map { [.text($0)] } ?? [])).map { $0.text("id") }
        }
        guard original.contains(anchor), seen.isSubset(of: Set(original)) else { throw StoreError.notFound }
        var next = original.filter { !seen.contains($0) }
        guard let index = next.firstIndex(of: anchor) else { return }
        next.insert(contentsOf: moving, at: index + (after ? 1 : 0))
        guard next != original else { return }
        // 有效撤销记录继续占据原位置，重排其余记录时跳过占位，恢复不会因同位而依赖UUID排序。
        let reserved: Set<Int64>
        if let packet = undoPacket, packet.expires > clock.now() {
            reserved = Set(categoryID.map { category in
                (packet.tables["clip_categories"] ?? []).filter { $0.text("categoryID") == category }.map { $0.int("position") }
            } ?? (packet.tables["clips"] ?? []).map { $0.int("manualPosition") })
        } else { reserved = [] }
        try mutate(quota: settings.quotaBytes) { db in
            var position = try db.scalarInt(categoryID == nil ? "SELECT COALESCE(MIN(manualPosition),0) FROM clips" : "SELECT COALESCE(MIN(position),0) FROM clip_categories WHERE categoryID=?", categoryID.map { [.text($0)] } ?? [])
            position = min(position, reserved.min() ?? position)
            for id in next {
                while reserved.contains(position) { position += 1 }
                defer { position += 1 }
                if let categoryID {
                    try db.run("UPDATE clip_categories SET position=? WHERE categoryID=? AND clipID=?", [.integer(Int64(position)), .text(categoryID), .text(id)])
                } else {
                    try db.run("UPDATE clips SET manualPosition=? WHERE id=?", [.integer(Int64(position)), .text(id)])
                }
            }
        }
    }
    /// 最新加入/重新拖入批次置前，只写本批归属，不重排整个分类或改变复制身份，by AI.Coding。
    private func prependCategoryItems(_ ids: [ClipID], categoryID: String, db: SQLiteConnection) throws {
        guard !ids.isEmpty else { return }
        var minimum = try db.scalarInt("SELECT COALESCE(MIN(position),0) FROM clip_categories WHERE categoryID=?", [.text(categoryID)])
        // 删除头部后仍为有效撤销包保留位置，避免恢复时与新拖入项同位置，by AI.Coding。
        if let packet = undoPacket, packet.expires > clock.now() {
            for row in packet.tables["clip_categories"] ?? [] where row.text("categoryID") == categoryID {
                minimum = min(minimum, row.int("position"))
            }
        }
        let first = minimum - Int64(ids.count)
        for (index, id) in ids.enumerated() {
            try db.run("INSERT INTO clip_categories(categoryID,clipID,position) VALUES(?,?,?) ON CONFLICT(categoryID,clipID) DO UPDATE SET position=excluded.position", [.text(categoryID), .text(id), .integer(first + Int64(index))])
        }
    }
    /// 分类与板内记录移动一次提交，不刷新复制身份。
    public func moveCategory(id: String, delta: Int) throws {
        let ordered = try categories().map(\.id)
        guard let index = ordered.firstIndex(of: id) else { throw CategoryError.notFound }
        var next = ordered; next.swapAt(index, min(next.count - 1, max(0, index + delta)))
        let settings = try settings()
        try mutate(quota: settings.quotaBytes) { db in
            for (position, id) in next.enumerated() { try db.run("UPDATE categories SET position=? WHERE id=?", [.integer(Int64(position)), .text(id)]) }
        }
    }
    public func moveItem(id: ClipID, categoryID: String, delta: Int) throws {
        try requireAvailable()
        var ids = try strategy.read { try $0.rows("SELECT clipID FROM clip_categories WHERE categoryID=? ORDER BY position,clipID", [.text(categoryID)]).map { $0.text("clipID") } }
        guard let index = ids.firstIndex(of: id) else { throw StoreError.notFound }
        ids.swapAt(index, min(ids.count - 1, max(0, index + delta)))
        let settings = try settings()
        try mutate(quota: settings.quotaBytes) { db in
            for (position, id) in ids.enumerated() { try db.run("UPDATE clip_categories SET position=? WHERE categoryID=? AND clipID=?", [.integer(Int64(position)), .text(categoryID), .text(id)]) }
        }
    }
    /// 来源建议来自本地元数据，不加载载荷、不记录搜索正文。
    public func sources() throws -> [SourceAttribution] {
        try requireAvailable()
        return try strategy.read { db in try db.rows("SELECT sourceBundleID,MIN(sourceName) AS sourceName,MIN(sourceBasis) AS sourceBasis FROM clips GROUP BY COALESCE(sourceBundleID,'') ORDER BY sourceName").map { .init(bundleID: $0.text("sourceBundleID").isEmpty ? nil : $0.text("sourceBundleID"), name: $0.text("sourceName"), basis: $0.text("sourceBasis")) } }
    }
    /// 只有声明归属参与排除，预览、建立撤销包与恢复共用这一规则。
    private func undoSourceExcluded(_ row: [String: SQLValue], settings: SettingsSnapshot) -> Bool {
        row.text("sourceBasis") == "declared" && settings.excludedBundleIDs.contains(row.text("sourceBundleID"))
    }
    /// 预览和提交使用同一个只读估算。先检查整批在撤销窗口内能否恢复，再统计内存，不读取 BLOB 正文。
    private func deletionEstimate(_ db: SQLiteConnection, ids: [ClipID], settings: SettingsSnapshot, at: Instant) throws
        -> (ids: [ClipID], protectedCount: Int, bytes: Int64?, reason: String?) {
        var existing: [ClipID] = []; var protectedCount = 0
        var excluded = 0, expiring = 0
        let cutoff = retentionCutoff(settings: settings, at: at + 30_000)
        let unique = Array(Set(ids))
        for start in stride(from: 0, to: unique.count, by: 512) {
            let batch = unique[start..<min(start + 512, unique.count)]
            let placeholders = batch.map { _ in "?" }.joined(separator: ",")
            let rows = try db.rows("""
                SELECT id,sourceBasis,sourceBundleID,\(captureTimeSQL) AS captured,(\(protectedSQL)) AS isProtected
                FROM clips WHERE id IN(\(placeholders))
                """, batch.map(SQLValue.text))
            for row in rows {
                existing.append(row.text("id"))
                if row.int("isProtected") == 1 { protectedCount += 1 }
                else if let cutoff, row.int("captured") <= cutoff { expiring += 1 }
                if undoSourceExcluded(row, settings: settings) { excluded += 1 }
            }
        }
        guard !existing.isEmpty else { return ([], 0, nil, nil) }
        var reasons: [String] = []
        if excluded > 0 { reasons.append("\(excluded)条记录的来源已被排除") }
        if expiring > 0 { reasons.append("\(expiring)条记录已到期或将在30秒内到期") }
        if existing.count > 4096 { reasons.append("超过4096条撤销上限") }
        guard reasons.isEmpty else { return (existing, protectedCount, nil, reasons.joined(separator: "，")) }
        let placeholders = existing.map { _ in "?" }.joined(separator: ",")
        let values = existing.map(SQLValue.text)
        let blobCondition = "digest IN(SELECT blobDigest FROM representations WHERE clipID IN(" + placeholders + "))"
        let bytes = try db.scalarInt("SELECT COALESCE(SUM(byteCount),0) FROM blobs WHERE " + blobCondition, values)
        let metadata = try db.scalarInt("SELECT COALESCE(SUM(length(CAST(previewText AS BLOB))+COALESCE(length(CAST(title AS BLOB))*2,0)),0) FROM clips WHERE id IN(" + placeholders + ")", values)
        let texts = try db.scalarInt("SELECT COALESCE(SUM(length(CAST(plainText AS BLOB))+length(CAST(normalizedText AS BLOB))),0) FROM text_content WHERE clipID IN(" + placeholders + ")", values)
        let declarations = try db.scalarInt("SELECT COALESCE(SUM(length(CAST(declaredTypes AS BLOB))),0) FROM items WHERE clipID IN(" + placeholders + ")", values)
        let copies = try db.scalarInt("SELECT COALESCE(SUM(byteCount),0) FROM file_copies WHERE clipID IN(" + placeholders + ")", values)
        let imageText = imageTextReady ? try db.scalarInt("SELECT COALESCE(SUM(length(CAST(normalizedText AS BLOB))),0) FROM image_text WHERE clipID IN(" + placeholders + ")", values) : 0
        let total = bytes + copies + metadata + texts + declarations + imageText + Int64(existing.count) * 8192
        guard total <= 50 * MiB else { return (existing, protectedCount, nil, "超过50MiB撤销预算") }
        let used = try CommitStrategy.pageBytes(db) + CommitStrategy.bytes(strategy.staging) + CommitStrategy.bytes(strategy.root.appendingPathComponent("Exports"))
        guard used <= settings.quotaBytes else { return (existing, protectedCount, nil, "当前存储已超出容量限制") }
        return (existing, protectedCount, total, nil)
    }
    /// 删除包只驻留内存。确认期间跨过到期边界或新索引令预算超限时，旧令牌不能无提示地永久删除。
    private func makeUndo(_ db: SQLiteConnection, ids: [ClipID], preview: ChangePreview, settings: SettingsSnapshot) throws -> UndoPacket? {
        let at = clock.now()
        let estimate = try deletionEstimate(db, ids: ids, settings: settings, at: at)
        guard preview.affectedCount == estimate.ids.count,
              preview.undoUnavailableReason == estimate.reason else { throw StoreError.stalePreview }
        guard let bytes = estimate.bytes else { return nil }
        let placeholders = estimate.ids.map { _ in "?" }.joined(separator: ",")
        let values = estimate.ids.map(SQLValue.text)
        let blobCondition = "digest IN(SELECT blobDigest FROM representations WHERE clipID IN(" + placeholders + "))"
        var tables: [String: [[String: SQLValue]]] = [:]
        tables["clips"] = try db.rows("SELECT * FROM clips WHERE id IN(" + placeholders + ")", values)
        for table in ["items", "representations", "text_content", "clip_categories", "file_copies"] + (imageTextReady ? ["image_text"] : []) {
            tables[table] = try db.rows("SELECT * FROM " + table + " WHERE clipID IN(" + placeholders + ")", values)
        }
        tables["blobs"] = try db.rows("SELECT * FROM blobs WHERE " + blobCondition, values)
        return UndoPacket(expires: at + 30_000, tables: tables, bytes: bytes)
    }
    /// 到期主动释放内存正文，不能只隐藏撤销入口。
    private func clearUndo(expires: Instant) { if undoPacket?.expires == expires { undoPacket = nil }; undoExpiry = nil }
    public func undoAvailable() -> Bool {
        if let packet = undoPacket, packet.expires > clock.now() { return true }
        undoPacket = nil; return false
    }
    /// 当前规则与配额重新检查，撤销不允许淘汰任何已有历史。
    public func undoDelete() throws {
        guard let packet = undoPacket, packet.expires > clock.now() else { undoPacket = nil; throw StoreError.notFound }
        let settings = try settings(), at = clock.now()
        try mutate(quota: settings.quotaBytes, growth: packet.bytes) { db in
            for row in packet.tables["clips"] ?? [] {
                if undoSourceExcluded(row, settings: settings) { throw StoreError.policyChanged }
                guard try db.scalarInt("SELECT COUNT(*) FROM clips WHERE contentHash=? OR id=?", [.text(row.text("contentHash")), .text(row.text("id"))]) == 0 else { throw StoreError.stalePreview }
                let memberships = (packet.tables["clip_categories"] ?? []).filter { $0.text("clipID") == row.text("id") }
                let protected = try memberships.contains { try db.scalarInt("SELECT COUNT(*) FROM categories WHERE id=?", [.text($0.text("categoryID"))]) > 0 }
                let withinRetention = retentionCutoff(settings: settings, at: at).map { captureTime(row) > $0 } ?? true
                guard row.int("isFavorite") == 1 || protected || withinRetention else { throw StoreError.notFound }
            }
            for table in ["clips", "items", "blobs", "representations", "text_content", "clip_categories", "file_copies", "image_text"] {
                for row in packet.tables[table] ?? [] {
                    if table == "clip_categories", try db.scalarInt("SELECT COUNT(*) FROM categories WHERE id=?", [.text(row.text("categoryID"))]) == 0 { continue }
                    let columns = row.keys.sorted()
                    let verb = table == "blobs" ? "INSERT OR IGNORE" : "INSERT"
                    try db.run(verb + " INTO " + table + "(" + columns.joined(separator: ",") + ") VALUES(" + columns.map { _ in "?" }.joined(separator: ",") + ")", columns.map { row[$0]! })
                }
            }
        }
        // 撤销包可能来自尚未补建索引的旧记录，不能继承删除期间的完整标记。
        noMissingTextContentRevision = nil
        backfillRowsComplete = false
        if packet.tables["representations"]?.contains(where: { $0.text("type") == SupportedType.html }) == true {
            for row in packet.tables["clips"] ?? [] { verifiedHTML.remove(row.text("contentHash")) }
            htmlRebuildAfter = nil
            htmlRebuildFinished = false
            longTextRepairPending = true
        }
        if !longTextWaitingForSpace, packet.tables["text_content"]?.contains(where: {
            $0.int("itemIndex") == 0 && $0.text("normalizedText").utf8.count >= LongTextMatches.minimumSize
        }) == true { scheduleLongTextRepair() }
        undoPacket = nil; undoExpiry?.cancel(); undoExpiry = nil
    }

    /// 只公开只读延迟导出句柄，拖拽开始只查询类型和版本，不读取图片正文。
    public func exportAccess(id: ClipID) throws -> ClipExportAccess {
        let metadata = try metadata(id: id, at: clock.now())
        // 同一只读连接取得类型与内容身份，保留此前元数据可见性检查。
        let (types, hash) = try strategy.read { db in
            (try db.rows("SELECT DISTINCT type FROM representations WHERE clipID=? ORDER BY type", [.text(id)]).map { $0.text("type") },
             try db.scalarText("SELECT contentHash FROM clips WHERE id=?", [.text(id)]))
        }
        let copies = metadata.hasFileReferences ? metadata.summary.fileCopyVersions ?? [:] : nil
        return ClipExportAccess(database: strategy.databaseURL, id: id, revision: metadata.revision, types: types, contentHash: hash, fileCopies: copies, clock: clock)
    }
    /// 导出仅占用自有临时空间，拒绝超配额，不淘汰历史；10分钟内文件租约保留。
    public func writeExport(_ data: Data, id: ClipID, revision: Int64, fileExtension: String = "png") throws -> URL {
        guard ["png", "tiff", "jpg"].contains(fileExtension) || ContentInspector.textExtensions.contains(fileExtension) else { throw StoreError.invalidSettings }
        _ = try metadata(id: id, at: clock.now())
        guard Int64(data.count) <= 50 * MiB else { throw StoreError.stalePreview }
        let settings = try settings(), usage = try usage()
        guard usage.temporary + Int64(data.count) + 8192 <= 50 * MiB, usage.measuredTotal + Int64(data.count) + 8192 <= settings.quotaBytes else { throw StoreError.quotaExceeded }
        let directory = strategy.root.appendingPathComponent("Exports")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(UUID().uuidString + "." + fileExtension)
        do { try data.write(to: file, options: .atomic); guard try self.usage().measuredTotal <= settings.quotaBytes else { throw StoreError.quotaExceeded }; return file }
        catch { try? FileManager.default.removeItem(at: file); throw error }
    }
    /// 拖给只认路径目标的图片长期保留（目标可能只引用该路径，如Typora），按内容去重；
    /// 不随10分钟租约回收，也不计入历史配额，by AI.Coding。
    public func writeDragFile(_ data: Data, id: ClipID, fileName: String) throws -> URL {
        try writeTrackedDragFile(data, id: id, fileName: fileName).url
    }
    /// 区分本次新建与已被外部引用的文件，取消/内部归类只允许回收新建路径，by AI.Coding。
    public func writeTrackedDragFile(_ data: Data, id: ClipID, fileName: String) throws -> (url: URL, created: Bool) {
        _ = try metadata(id: id, at: clock.now())
        return try DragFileStorage.write(data, root: strategy.root, fileName: fileName)
    }
    /// 仅删除本次新建路径，沿用统一输出目录边界检查，by AI.Coding。
    public func removeDragFiles(_ files: [URL]) throws {
        try strategy.requireActive()
        try DragFileStorage.remove(files, root: strategy.root)
    }
    /// 历史输出文件的实际占用，供设置页手动清理入口展示，by AI.Coding。
    public func dragFilesBytes() throws -> Int64 { try CommitStrategy.bytes(strategy.root.appendingPathComponent("DragFiles"), countHardLinksOnce: true) }
    /// 用户确认后整体删除；只引用这些路径的文档会失去对应文件，历史中的副本仍可重新输出，by AI.Coding。
    public func clearDragFiles() throws {
        try strategy.requireActive()
        let directory = strategy.root.appendingPathComponent("DragFiles")
        if FileManager.default.fileExists(atPath: directory.path) { try FileManager.default.removeItem(at: directory) }
    }
    /// 仅清理本应用导出目录中过期文件；不碰原件，不提前回收交给目标的租约。
    /// F-07：逐项隔离错误，一个文件不可删不阻断其他过期文件；失败项留到下一轮并继续计入容量，by AI.Coding。
    public func cleanExports() throws {
        try strategy.requireActive()
        let directory = strategy.root.appendingPathComponent("Exports")
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        var firstError: (any Error)?
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]) {
            do {
                let values = try file.resourceValues(forKeys: [.contentModificationDateKey])
                if let date = values.contentModificationDate, date.timeIntervalSinceNow < -600 { try FileManager.default.removeItem(at: file) }
            } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
                continue
            } catch { firstError = firstError ?? error }
        }
        if let firstError { throw firstError }
    }

}

private extension String { var nonEmpty: String? { isEmpty ? nil : self } }
