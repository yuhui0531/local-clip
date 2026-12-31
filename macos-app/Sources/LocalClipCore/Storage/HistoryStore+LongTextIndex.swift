import CSQLite
import Foundation

extension HistoryStore {
    /// 已知损坏行优先限批修复，其他缺行仍按原游标补建。
    func rebuildLongTextIndex(limit: Int) throws -> Int {
        longTextRepairPending = false
        let repairing = !damagedLongTextIndexIDs.isEmpty
        guard !longTextWaitingForSpace, repairing || !longTextRebuildFinished,
              sqlite3_libversion_number() >= 3_043_000 else { return 0 }
        try Task.checkCancellation()
        let size = min(8, max(1, limit))
        let eligible = """
            t.itemIndex=0 AND octet_length(t.normalizedText) BETWEEN \(LongTextMatches.minimumSize) AND \(8 * MiB)
            AND octet_length(t.plainText)<=\(8 * MiB)
            AND NOT EXISTS(SELECT 1 FROM text_content x WHERE x.clipID=t.clipID AND x.itemIndex>0)
            """
        let missing = " AND NOT EXISTS(SELECT 1 FROM long_text_index i WHERE i.clipID=t.clipID)"
        do {
            let ids: [ClipID]
            if repairing {
                // 只查已发现的损坏行，不额外扫描健康索引。
                ids = Array(damagedLongTextIndexIDs.sorted().prefix(size))
            } else {
                // 先读元数据，空批次不取写锁，也不触发建表。复用 (clipID,itemIndex) 的顺序。
                ids = try strategy.read { db in
                    let absent = try LongTextIndex.exists(db) ? missing : ""
                    return try db.rows("""
                        SELECT t.clipID FROM text_content t WHERE t.clipID>? AND \(eligible)\(absent)
                        ORDER BY t.clipID LIMIT ?
                        """, [.text(longTextRebuildAfter ?? ""), .integer(Int64(size + 1))]).map { $0.text("clipID") }
                }
            }
            guard !ids.isEmpty else { longTextRebuildFinished = true; return 0 }
            var checked = 0
            try commitLongTextIndex { db in
                // 跨连接写入或替换数据库后，只使用本次写事务内重新核对的正文。
                let hasTable = try LongTextIndex.exists(db)
                let absent = hasTable && !repairing ? missing : ""
                var bytes: Int64 = 0
                for id in ids.prefix(size) {
                    try Task.checkCancellation()
                    if repairing, hasTable, try LongTextIndex.hasValidSketch(db, id: id) {
                        checked += 1
                        continue
                    }
                    let key: [SQLValue] = [.text(id)]
                    let length = try db.scalarInt("""
                        SELECT octet_length(t.normalizedText) FROM text_content t
                        WHERE t.clipID=? AND \(eligible)\(absent)
                        """, key)
                    // 单条超过批次预算时独占一批，防止在游标处停滞。
                    if bytes > 0, bytes + length > 4 * MiB { break }
                    checked += 1
                    guard length > 0, let row = try db.rows(
                        "SELECT plainText,normalizedText FROM text_content WHERE clipID=? AND itemIndex=0", key
                    ).first else { continue }
                    try LongTextIndex.store(db, id: id, plain: row.text("plainText"), normalized: row.text("normalizedText"))
                    bytes += length
                }
                try Task.checkCancellation()
            }
            if repairing {
                damagedLongTextIndexIDs.subtract(ids.prefix(checked))
            } else {
                if checked > 0 { longTextRebuildAfter = ids[checked - 1] }
                longTextRebuildFinished = checked == ids.count
            }
            return checked
        } catch is CancellationError {
            throw CancellationError()
        } catch StoreError.postCommitUnavailable {
            throw StoreError.postCommitUnavailable
        } catch {
            // 配额、磁盘或可选表异常时停止本轮补建，仍可通过原始索引完整检索。
            if let failure = error as? StoreError, failure == .quotaExceeded || failure == .diskFull {
                longTextWaitingForSpace = true
            }
            longTextRebuildFinished = true
            return 0
        }
    }
}
