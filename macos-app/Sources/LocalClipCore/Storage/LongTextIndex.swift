import Foundation
import CryptoKit

/// 可丢弃的长文索引。首尾按原字节精确匹配，中间的位图仅用于证明某段字节从未出现。
/// 任何未覆盖的词、可能的碰撞或不完整的索引都回到原来的全文检索。
enum LongTextIndex {
    static let repairQueueLimit = 64
    private static let edge = 512
    private static let maxTerm = 128
    private static let singles = 2 * edge
    private static let pairs = singles + 32
    private static let triples = pairs + 1024
    private static let flags = triples + 4096
    private static let payloadSize = flags + 2
    private static let version: UInt8 = 1
    private static let identicalBytes: UInt8 = 1
    private static let capturedWithHTML: UInt8 = 2

    static func exists(_ db: SQLiteConnection) throws -> Bool {
        try db.scalarInt("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='long_text_index')") == 1
    }

    /// 数据和版本、记录身份一起校验。坏行只损失本次加速，不能产生漏查。
    private static func digest(_ data: Data, id: String) -> SHA256.Digest {
        var hash = SHA256()
        hash.update(data: data.prefix(payloadSize))
        hash.update(data: Data(id.utf8))
        return hash.finalize()
    }

    private static func pair(_ x: Int) -> Int { (x ^ (x >> 7)) & 8191 }
    private static func triple(_ x: Int) -> Int { ((x &* 0x9e3779b1) >> 17) & 32767 }

    private static func valid(_ data: Data, id: ClipID) -> Bool {
        data.count == payloadSize + SHA256.Digest.byteCount && data[flags] == version &&
            data.suffix(SHA256.Digest.byteCount).elementsEqual(digest(data, id: id))
    }

    /// 后台持写锁时重新核对待修项目，避免覆盖已由其他写入修复的索引。
    static func hasValidSketch(_ db: SQLiteConnection, id: ClipID) throws -> Bool {
        let size = payloadSize + SHA256.Digest.byteCount
        guard let data = try db.rows("""
            SELECT sketch FROM long_text_index WHERE clipID=? AND length(sketch)=?
            """, [.text(id), .integer(Int64(size))]).first?.data("sketch") else { return false }
        return valid(data, id: id)
    }

    /// 旧库、后台补建、仅有 HTML 或原文与纯文本不一致时仍走完整校正。
    static func verifiedMixedHTML(_ db: SQLiteConnection, id: ClipID) throws -> Bool {
        guard try exists(db), let data = try db.rows("""
            SELECT sketch FROM long_text_index WHERE clipID=? AND
              (SELECT COUNT(*) FROM representations r JOIN blobs b ON b.digest=r.blobDigest WHERE r.clipID=?)=2
            """, [.text(id), .text(id)]).first?.data("sketch") else { return false }
        return valid(data, id: id) && data[flags + 1] & capturedWithHTML != 0
    }

    static func store(_ db: SQLiteConnection, id: ClipID, plain: String, normalized: String, mixedHTML: Bool = false) throws {
        let length = normalized.utf8.count
        guard length >= LongTextMatches.minimumSize, length <= 8 * MiB else { return }
        var sketch = Data(count: payloadSize)
        let identical = plain.utf8.elementsEqual(normalized.utf8)
        var text = normalized
        text.withUTF8 { bytes in
            sketch.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                let bits = raw.bindMemory(to: UInt8.self)
                bits[flags] = version
                bits[flags + 1] = (identical ? identicalBytes : 0) | (mixedHTML ? capturedWithHTML : 0)
                raw.baseAddress!.copyMemory(from: bytes.baseAddress!, byteCount: edge)
                (raw.baseAddress! + edge).copyMemory(from: bytes.baseAddress! + length - edge, byteCount: edge)
                // 两侧各多覆盖 127 字节，跨过任一切口的短词必定完整落在这个区间。
                var window = 0
                for i in (edge - maxTerm + 1)..<(length - edge + maxTerm - 1) {
                    let b = Int(bytes[i])
                    let next = ((window << 8) | b) & 0xffffff
                    if next == window && i != edge - maxTerm + 1 { continue }
                    window = next
                    let p = pair(window & 0xffff), t = triple(window)
                    bits[singles + (b >> 3)] |= 1 << (b & 7)
                    bits[pairs + (p >> 3)] |= 1 << (p & 7)
                    bits[triples + (t >> 3)] |= 1 << (t & 7)
                }
            }
        }
        sketch.append(contentsOf: digest(sketch, id: id))
        if try !exists(db) { try db.exec(Schema.longTextIndexSQL) }
        if mixedHTML { try db.exec(Schema.longTextHTMLGuards) }
        try db.run("INSERT OR REPLACE INTO long_text_index(clipID,sketch) VALUES(?,?)", [.text(id), .blob(sketch)])
    }

    /// 正文入库和编辑共用。单项之外保留原有跨项换行匹配。
    static func insert(_ db: SQLiteConnection, id: ClipID, index: Int, plain: String, normalized: String, single: Bool,
                       captured: (item: PasteboardItemValue, text: String)? = nil) throws {
        try db.run("INSERT INTO text_content VALUES(?,?,?,?)", [.text(id), .integer(Int64(index)), .text(plain), .text(normalized)])
        if single && index == 0 && normalized.utf8.count >= LongTextMatches.minimumSize && normalized.utf8.count <= 8 * MiB {
            let reps = captured?.item.representations ?? []
            var mixedHTML = false
            if reps.count == 2, reps.contains(where: { $0.type == SupportedType.html }),
               let raw = reps.first(where: { $0.type == SupportedType.string })?.data,
               var text = captured?.text, text.utf8.count == raw.count {
                mixedHTML = text.withUTF8 { bytes in
                    raw.withUnsafeBytes { memcmp(bytes.baseAddress!, $0.baseAddress!, bytes.count) == 0 }
                }
            }
            db.pendingLongText = (id, plain, normalized, mixedHTML)
        }
    }

    /// 正文写入和配额判断完成后，再尝试写入一份派生数据。失败时连同首次建表一起撤回。
    static func flush(_ db: SQLiteConnection, available: Int64) throws {
        guard let pending = db.pendingLongText else { return }
        db.pendingLongText = nil
        try db.exec("SAVEPOINT index_long_text")
        do {
            try store(db, id: pending.id, plain: pending.plain, normalized: pending.normalized, mixedHTML: pending.mixedHTML)
            if try CommitStrategy.pageBytes(db) > available { throw StoreError.quotaExceeded }
            try db.exec("RELEASE index_long_text")
        } catch {
            try db.exec("ROLLBACK TO index_long_text; RELEASE index_long_text")
            db.deferredLongText = true
        }
    }

    static func reclaim(_ db: SQLiteConnection) throws {
        guard try exists(db) else { return }
        try db.exec("""
            DROP TRIGGER IF EXISTS long_text_index_insert;
            DROP TRIGGER IF EXISTS long_text_index_update;
            DROP TRIGGER IF EXISTS long_text_index_delete;
            DROP TRIGGER IF EXISTS long_text_html_preview;
            DROP TRIGGER IF EXISTS long_text_html_add;
            DROP TRIGGER IF EXISTS long_text_html_remove;
            DROP TRIGGER IF EXISTS long_text_html_change;
            DROP TRIGGER IF EXISTS long_text_html_blob;
            DROP TRIGGER IF EXISTS long_text_html_replace;
            DROP TABLE long_text_index;
            """)
        db.deferredLongText = true
    }

    /// 除了单字节外，也记录相邻的两、三个字节，可排除很多共享常用字节的近似查询。
    private static func probes(_ term: [UInt8]) -> [(Int, UInt8)] {
        var result: [(Int, UInt8)] = []
        func add(_ offset: Int, _ bit: Int) { result.append((offset + (bit >> 3), 1 << (bit & 7))) }
        var window = 0
        for (i, byte) in term.enumerated() {
            window = ((window << 8) | Int(byte)) & 0xffffff
            add(singles, Int(byte))
            if i >= 1 { add(pairs, pair(window & 0xffff)) }
            if i >= 2 { add(triples, triple(window)) }
        }
        return result
    }

    /// 与主查询处于同一读事务。仅登记本次已读到的坏行，当前查找仍回退到全文。
    static func prepare(_ db: SQLiteConnection, needle: String, condition: String, filters: [SQLValue],
                        includeImageText: Bool) throws -> [ClipID] {
        guard !needle.isEmpty, needle.utf8.count <= maxTerm, try exists(db) else { return [] }
        db.indexedTailLookup = true
        let windows = db.longTextMatches
        if let windows, !windows.isEmpty, try db.scalarInt("SELECT COUNT(*) FROM clips") == Int64(windows.count) { return [] }
        let noOCR = includeImageText ? "AND NOT EXISTS(SELECT 1 FROM image_text o WHERE o.clipID=clips.id AND o.normalizedText<>'')" : ""
        let sql = """
            SELECT clips.rowid AS owner,clips.id,i.sketch
            FROM long_text_index i JOIN clips ON clips.id=i.clipID
            WHERE \(condition) AND NOT EXISTS(SELECT 1 FROM text_content other WHERE other.clipID=clips.id AND other.itemIndex>0)
            \(noOCR) LIMIT 8192
            """
        let term = Array(needle.utf8), tests = probes(term)
        var ranks: [Int64: Int32] = [:]
        var damaged: [ClipID] = []
        let _: [Void] = try db.mapRows(sql, filters) { row in
            try Task.checkCancellation()
            let key = row.int("owner")
            guard windows?.covers(key) != true else { return }
            let data = row.data("sketch"), id = row.text("id")
            guard valid(data, id: id) else {
                if damaged.count < repairQueueLimit { damaged.append(id) }
                return
            }
            data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                let base = raw.baseAddress!
                let absent = tests.contains { raw[$0.0] & $0.1 == 0 }
                // 首字节在中段不存在时，首尾覆盖了所有起点及其后最多 128 字节。
                if let first = tests.first, raw[first.0] & first.1 == 0 {
                    _ = windows?.collect(row: key, body: base, count: 2 * edge, completeEdges: true)
                }
                term.withUnsafeBytes { bytes in
                    if let hit = memmem(base, edge, bytes.baseAddress!, bytes.count) {
                        ranks[key] = UnsafeRawPointer(hit) == base ? 1 : 2
                    } else if memmem(base + edge, edge, bytes.baseAddress!, bytes.count) != nil {
                        ranks[key] = 2
                    } else if absent {
                        ranks[key] = 4
                    }
                }
            }
        }
        db.scannedRanks = ranks
        return damaged
    }

    /// 只为排序后真正展示的行点查尾段，换词命中内存缓存时同样可用。
    static func tailContext(_ db: SQLiteConnection, id: ClipID, literal: String) throws -> String? {
        guard db.indexedTailLookup else { return nil }
        let term = Array(SearchNormalizer.normalize(literal).utf8)
        guard !term.isEmpty, term.count <= maxTerm,
              let data = try db.rows("""
                  SELECT sketch FROM long_text_index WHERE clipID=?
                  AND NOT EXISTS(SELECT 1 FROM text_content t WHERE t.clipID=? AND t.itemIndex>0)
                  """, [.text(id), .text(id)]).first?.data("sketch"),
              valid(data, id: id), data[flags + 1] & identicalBytes != 0 else { return nil }
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard probes(term).contains(where: { raw[$0.0] & $0.1 == 0 }) else { return nil }
            return term.withUnsafeBytes { bytes in
                let base = raw.baseAddress!
                guard memmem(base, edge, bytes.baseAddress!, bytes.count) == nil,
                      let hit = memmem(base + edge, edge, bytes.baseAddress!, bytes.count) else { return nil }
                return tail(raw, offset: UnsafeRawPointer(hit) - base, length: bytes.count)
            }
        }
    }

    /// 只有首个命中在尾段、原文逐字节相等且截取范围是独立 ASCII 字素时才省略回源。
    /// 多字节字符、CRLF 及无法确定两侧字素边界时一律交给标准片段生成器。
    private static func tail(_ raw: UnsafeRawBufferPointer, offset: Int, length: Int) -> String? {
        let start = offset - 35, end = min(2 * edge, offset + length + 79)
        guard start > edge, raw[(start - 1)..<min(end + 1, 2 * edge)].allSatisfy({ $0 < 128 && $0 != 13 }) else { return nil }
        return "…" + String(decoding: raw[start..<end], as: UTF8.self) + (end < 2 * edge ? "…" : "")
    }
}
