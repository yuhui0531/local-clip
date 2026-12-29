import Foundation

/// 长文换词时，复用上个查询首字节在正文中所有出现位置之后的短片段。
/// 只收录能完整枚举的稀疏行。首字节密集、长词或达到预算时仍走原有全文匹配。
/// 跟随 HistoryStore 的搜索快照释放，不把片段写入数据库。
final class LongTextMatches {
    static let minimumSize = 64 * 1024
    private static let width = 128
    private struct Entry {
        let startsAtZero: Bool
        let fragments: [Data]
    }
    private var entries: [Int64: Entry] = [:]
    private var fragmentCount = 0
    private(set) var needle: Data
    var isEmpty: Bool { entries.isEmpty }
    #if DEBUG
    private(set) var hits = 0
    #endif

    /// 只由持有快照的存储 actor 在同步查询前切换查找词。
    static func prepare(_ text: String, previous: LongTextMatches?) -> LongTextMatches? {
        guard !text.isEmpty, text.utf8.count <= width else { return nil }
        let bytes = Data(text.utf8)
        if let previous, previous.needle.first == bytes.first {
            previous.needle = bytes
            return previous
        }
        return LongTextMatches(bytes)
    }

    private init(_ bytes: Data) { needle = bytes }

    var count: Int { entries.count }
    var rows: [Int64] { Array(entries.keys) }
    func covers(_ row: Int64) -> Bool { entries[row] != nil }

    /// 上限 4096 行和 32768 个片段，正文副本合计不超过 4 MiB。
    func collect(row: Int64, body: UnsafeRawPointer, count: Int, completeEdges: Bool = false) -> Int32? {
        guard (completeEdges || count >= Self.minimumSize), entries.count < 4096, fragmentCount < 32768,
              let first = needle.first else { return nil }
        // 密集行只探测偏移，确认全部位置都在预算内后再复制片段。
        let capacity = min(16, 32768 - fragmentCount)
        let fragments: [Data]? = withUnsafeTemporaryAllocation(of: Int.self, capacity: 16) { offsets in
            var cursor = body, found = 0
            let end = body + count
            while cursor < end, let hit = memchr(cursor, Int32(first), end - cursor) {
                guard found < capacity else { return nil }
                offsets[found] = UnsafeRawPointer(hit) - body
                found += 1
                cursor = UnsafeRawPointer(hit) + 1
            }
            return offsets.prefix(found).map { Data(bytes: body + $0, count: min(Self.width, count - $0)) }
        }
        guard let fragments else { return nil }
        let entry = Entry(startsAtZero: body.load(as: UInt8.self) == first, fragments: fragments)
        entries[row] = entry
        fragmentCount += fragments.count
        return evaluate(entry)
    }

    func rank(row: Int64) -> Int32? {
        guard let entry = entries[row] else { return nil }
        #if DEBUG
        hits += 1
        #endif
        return evaluate(entry)
    }

    private func evaluate(_ entry: Entry) -> Int32 {
        // 能缓存的正文一定比查找词长，因此不可能是全文完全相等的 0 级命中。
        for (index, fragment) in entry.fragments.enumerated() where fragment.starts(with: needle) {
            return index == 0 && entry.startsAtZero ? 1 : 2
        }
        return 4
    }
}

extension SQLiteConnection {
    /// 无缓存时为空数组，少数行时先在 SQLite 里过滤，其余情况由排名函数逐行判定。
    var cachedRankRows: [Int64]? {
        let limit = 128
        guard scannedRanks.count <= limit, (longTextMatches?.count ?? 0) <= limit else { return nil }
        let keys = Set(scannedRanks.keys).union(longTextMatches?.rows ?? [])
        return keys.count <= limit ? keys.sorted() : nil
    }
}
