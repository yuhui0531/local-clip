// 单次搜索的可取消派生索引；只读原库，临时表随连接关闭回收，by AI.Coding。
import Foundation

final class SearchRepairSession {
    let db: SQLiteConnection
    var verifiedStamp: HistoryStore.DatabaseStamp?
    private(set) var repaired = 0
    private var cursor: (id: ClipID, index: Int64)?
    private static let textTypes = "'public.utf8-plain-text','public.url','public.rtf','public.html','public.file-url'"

    /// 临时索引使用SQLite文件页，避免缺索引全文常驻内存；不持有跨await读事务。
    init(database: URL) throws {
        db = try SQLiteConnection(database, readonly: true)
        db.enableSearchCancellation()
        try db.exec("PRAGMA temp_store=FILE; PRAGMA cache_size=-2048; PRAGMA mmap_size=201326592; CREATE TEMP TABLE search_repair(clipID TEXT,itemIndex INTEGER,plainText TEXT,normalizedText TEXT,owner TEXT,PRIMARY KEY(clipID,itemIndex))")
    }

    /// 逐行传入当前会话，避免查询连接的同时由外层闭包再次捕获同一会话。
    func mapRows<T>(_ sql: String, _ values: [SQLValue],
                    transform: (SearchRepairSession, [String: SQLValue]) throws -> T) throws -> [T] {
        try db.mapRows(sql, values) { row in try transform(self, row) }
    }

    struct VerifiedTextItem {
        let value: PasteboardItemValue
        let versions: [String]
        var byteCount: Int { value.representations.reduce(0) { $0 + $1.data.count } }
    }

    struct DerivedText {
        let plain: String
        let normalized: String
    }

    /// 同一请求重试时才复用派生结果。每次仍先从当前库核验该项的原始字节。
    final class TextCache {
        private struct Key: Hashable { let id: ClipID; let index: Int64 }
        private struct Entry { let versions: [String]; let text: DerivedText; let bytes: Int }
        private var entries: [Key: Entry] = [:]
        private var retainedBytes = 0

        func derive(_ id: ClipID, _ index: Int64, _ item: VerifiedTextItem,
                    extractor: @Sendable (Representation) -> String?) -> DerivedText {
            let key = Key(id: id, index: index)
            if let entry = entries[key], entry.versions == item.versions { return entry.text }
            if let replaced = entries.removeValue(forKey: key) { retainedBytes -= replaced.bytes }
            let plain = BasicTextDecoder.preferredText(in: item.value, using: extractor) ?? ""
            let text = DerivedText(plain: plain, normalized: SearchNormalizer.normalize(plain))
            let bytes = plain.utf8.count + text.normalized.utf8.count
            guard item.byteCount >= 8192, bytes <= 512 * 1024 else { return text }
            if entries.count >= 64 || retainedBytes + bytes > 4 * 1024 * 1024 {
                entries.removeAll(keepingCapacity: true)
                retainedBytes = 0
            }
            entries[key] = Entry(versions: item.versions, text: text, bytes: bytes)
            retainedBytes += bytes
            return text
        }
    }

    /// 每批至少前进一项。小项可合批，大表示在下次继续，避免多次解码连占 actor。
    func repairBatch(textCache: TextCache, extractor: @Sendable (Representation) -> String?) throws -> Int {
        try Task.checkCancellation()
        let after = cursor == nil ? "" : " AND (r.clipID,r.itemIndex)>(?,?)"
        let values: [SQLValue] = cursor.map { [.text($0.id), .integer($0.index)] } ?? []
        let missing = try db.rows("""
            SELECT DISTINCT r.clipID,r.itemIndex FROM representations r
            LEFT JOIN text_content t ON t.clipID=r.clipID AND t.itemIndex=r.itemIndex
            LEFT JOIN search_repair s ON s.clipID=r.clipID AND s.itemIndex=r.itemIndex
            WHERE t.clipID IS NULL AND s.clipID IS NULL AND r.type IN(\(Self.textTypes))\(after)
            ORDER BY r.clipID,r.itemIndex LIMIT 8
            """, values)
        if missing.isEmpty, cursor != nil {
            // 每轮仅重查一次前段，包含让出actor期间恢复到游标之前的旧记录，by AI.Coding。
            cursor = nil
            return try repairBatch(textCache: textCache, extractor: extractor)
        }
        let deadline = ContinuousClock.now + .milliseconds(8)
        var processed = 0, bytes = 0
        for row in missing {
            try Task.checkCancellation()
            let id = row.text("clipID"), index = row.int("itemIndex")
            let item = try Self.verifiedTextItem(db, id: id, index: index)
            let text = textCache.derive(id, index, item, extractor: extractor)
            try db.run("INSERT INTO search_repair SELECT id,?,?,?,contentHash FROM clips WHERE id=?", [.integer(index), .text(text.plain), .text(text.normalized), .text(id)])
            cursor = (id, index)
            processed += 1
            bytes += item.byteCount
            if bytes >= 256 * 1024 || ContinuousClock.now >= deadline { break }
        }
        repaired += processed
        return processed
    }

    /// 只有原始 HTML 能证明旧索引是否把属性当成了正文。只遍历表示的覆盖索引，不扫描普通长文。
    static func htmlIDs(_ db: SQLiteConnection, after: ClipID?, limit: Int) throws -> [ClipID] {
        try db.rows("""
            SELECT DISTINCT clipID FROM representations WHERE type='public.html'
            AND clipID>? ORDER BY clipID LIMIT ?
            """, [.text(after ?? ""), .integer(Int64(limit))]).map { $0.text("clipID") }
    }

    struct HTMLCorrection {
        struct Entry {
            let index: Int64
            let plain, normalized: String
        }
        let id: ClipID
        let hash: String
        let preview: String
        let entries: [Entry]

        /// 只替换不一致的派生字段，原始载荷、名称、分类、复制次数等均不参与校正。
        func persist(_ db: SQLiteConnection) throws {
            guard try db.scalarText("SELECT contentHash FROM clips WHERE id=?", [.text(id)]) == hash else { return }
            for entry in entries {
                try db.run("INSERT OR REPLACE INTO text_content VALUES(?,?,?,?)",
                           [.text(id), .integer(entry.index), .text(entry.plain), .text(entry.normalized)])
            }
            try db.run("UPDATE clips SET previewText=? WHERE id=? AND previewText<>?", [.text(preview), .text(id), .text(preview)])
        }
    }

    private var hasPreviewCorrections = false
    /// 首次搜索先在只读连接覆盖旧索引，启动补建随后再校正持久索引。
    func overlay(_ correction: HTMLCorrection) throws {
        if !hasPreviewCorrections {
            try db.exec("CREATE TEMP TABLE corrected_previews(owner TEXT PRIMARY KEY,previewText TEXT NOT NULL)")
            hasPreviewCorrections = true
        }
        try db.run("INSERT OR REPLACE INTO corrected_previews VALUES(?,?)", [.text(correction.hash), .text(correction.preview)])
        // 单独修正摘要时也不能跨请求缓存旧的持久首页。
        repaired += 1
        for entry in correction.entries {
            try db.run("INSERT INTO search_repair VALUES(?,?,?,?,?)",
                       [.text(correction.id), .integer(entry.index), .text(entry.plain), .text(entry.normalized), .text(correction.hash)])
        }
    }

    /// 摘要与搜索上下文分开发布。仅替换过期的默认摘要，不覆盖本次正文或来源命中片段。
    func correctPreviews(_ items: inout [ClipSummary]) throws {
        guard hasPreviewCorrections else { return }
        for start in stride(from: 0, to: items.count, by: 256) {
            try Task.checkCancellation()
            let range = start..<min(start + 256, items.count)
            let hashes = items[range].compactMap(\.contentFingerprint)
            guard !hashes.isEmpty else { continue }
            let slots = hashes.map { _ in "?" }.joined(separator: ",")
            let rows = try db.rows("SELECT owner,previewText FROM corrected_previews WHERE owner IN (\(slots))", hashes.map(SQLValue.text))
            let previews = Dictionary(uniqueKeysWithValues: rows.map { ($0.text("owner"), $0.text("previewText")) })
            for index in range {
                guard let hash = items[index].contentFingerprint, let preview = previews[hash] else { continue }
                if items[index].context == items[index].preview { items[index].context = preview }
                items[index].preview = preview
            }
        }
    }

    /// 保留原始类型以识别图片的空白备用表示；只加载文字字节并校验长度、内容哈希。
    static func textItem(_ db: SQLiteConnection, id: ClipID, index: Int64) throws -> PasteboardItemValue {
        try decodeTextItem(textRows(db, id: id, index: index))
    }

    static func verifiedTextItem(_ db: SQLiteConnection, id: ClipID, index: Int64) throws -> VerifiedTextItem {
        let rows = try textRows(db, id: id, index: index)
        let value = try decodeTextItem(rows)
        return VerifiedTextItem(value: value, versions: rows.flatMap { [$0.text("type"), $0.text("blobDigest")] })
    }

    private static func textRows(_ db: SQLiteConnection, id: ClipID, index: Int64) throws -> [[String: SQLValue]] {
        try db.rows("""
            SELECT type,payload,byteCount,blobDigest FROM representations
            LEFT JOIN blobs ON digest=blobDigest AND type IN(\(textTypes))
            WHERE clipID=? AND itemIndex=? ORDER BY type
            """, [.text(id), .integer(index)])
    }

    private static func decodeTextItem(_ rows: [[String: SQLValue]]) throws -> PasteboardItemValue {
        let representations = try rows.compactMap { row -> Representation? in
            try Task.checkCancellation()
            if ImageTextJob.imageTypes.contains(row.text("type")) { return nil }
            let data = row.data("payload")
            guard Int64(data.count) == row.int("byteCount"), ContentFingerprint.hash(data) == row.text("blobDigest") else { throw StoreError.corruptPayload }
            return .init(row.text("type"), data)
        }
        return .init(representations, declaredTypes: rows.map { $0.text("type") })
    }

    /// 只信任当前正文的前缀。摘要可独立过期，省略原文副本的行必须回源验证。
    func leadingContext(id: ClipID, literal: String) throws -> String? {
        guard repaired == 0 else { return nil }
        let rows = try db.rows("SELECT rowid FROM text_content WHERE clipID=? ORDER BY itemIndex LIMIT 2", [.text(id)])
        guard rows.count == 1, let first = rows.first else { return nil }
        let limit = 2048
        let data = try db.blobPrefix(table: "text_content", column: "plainText", rowid: first.int("rowid"), limit: limit)
        guard !data.isEmpty else { return nil }
        let prefix = String(decoding: data, as: UTF8.self)
        let normalized = SearchNormalizer.normalize(prefix)
        if data.count == limit {
            // 截断可能落在多字节字符或组合字素内；只有右侧窗口已完整且还有余量时才能使用。
            guard let hit = normalized.range(of: SearchNormalizer.normalize(literal), options: .literal),
                  normalized[hit.upperBound...].prefix(82).count == 82 else { return nil }
        }
        return SearchNormalizer.context(prefix, normalized: normalized, literal: literal)
    }

    /// 覆盖只适用于读取时的内容指纹。让出 actor 之后，已改写的记录仍使用新的持久索引。
    var indexedSQL: String {
        repaired == 0 ? "text_content" : """
            (SELECT t.* FROM text_content t WHERE NOT EXISTS (
                SELECT 1 FROM search_repair s JOIN clips owner ON owner.id=s.clipID AND owner.contentHash=s.owner
                WHERE s.clipID=t.clipID AND s.itemIndex=t.itemIndex
            ) UNION ALL
            SELECT s.clipID,s.itemIndex,s.plainText,s.normalizedText FROM search_repair s
            JOIN clips owner ON owner.id=s.clipID AND owner.contentHash=s.owner)
            """
    }
}
