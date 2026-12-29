import Foundation
import Testing
@testable import LocalClipCore

struct UncachedSearchTests {
    /// 用事先指定的命中项校验冷查询，不以另一条可能共用同一匹配器的搜索路径作参照。
    @Test func coldLongTextPreservesRankingPagesAndContexts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        try seed(root)
        let original = try await store.search(.init("target"))
        while try await store.rebuildSearchIndex() > 0 {}
        #expect(try await store.search(.init("target")).items == original.items)

        var request = SearchRequest("TARGET", pageSize: 3)
        request.countTotal = true
        let first = try await store.search(request)
        #if DEBUG
        #expect(await store.indexedLongTextCount > 0)
        #endif
        // 全文相等，然后按时间混排标题和正文前缀，再是正文中间及来源。
        #expect(first.total == 6)
        #expect(first.items.map(\.id) == ["0", "9", "3"])
        let continuation = try #require(first.next)
        request.cursor = continuation
        let last = try await store.search(request)
        #expect(last.next == nil && last.total == nil)
        #expect(last.items.map(\.id) == ["1", "4", "2"])
        #expect(last.items.first { $0.id == "4" }?.context == "…" + String(repeating: "x", count: 35) + "target\0末尾")
        #expect(last.items.last?.context == "Target Source")

        let reopened = try HistoryStore(location: root)
        for (term, expected) in [("xxx|tail", ["8"]), ("xxx|missing", []), ("\0末尾", ["4"]),
                                 ("cross\nitem", ["5"]), ("J\u{030C}", ["6"]), ("ǰ", ["7"])] {
            var query = SearchRequest(term)
            query.countTotal = true
            let page = try await reopened.search(query)
            #expect(page.items.map(\.id) == expected, "查询词 \(term)")
            #expect(page.total == expected.count && page.next == nil)
        }
        let category = SearchRequest("target", categoryIDs: ["group"], sort: .manual)
        #expect(try await reopened.selectionSnapshot(category).rows.map(\.id) == ["1", "9", "4"])
        #expect(try await reopened.search(.init("target"), onlyIDs: ["2", "4"]).items.map(\.id) == ["4", "2"])

        // 连接内新词、单次批量操作和跨页定位都遵从同一顺序。超长粘贴词走单连接。
        let ranked = SearchRequest("target")
        #expect(try await reopened.summaryOffset(of: "2", in: ranked) == 5)
        #expect(try await reopened.selectionSnapshot(ranked).rows.map(\.id) == ["0", "9", "3", "1", "4", "2"])
        let window = try await reopened.historyWindow(ranked, minimum: 2, selected: ["4"], tail: [])
        #expect(window.items.map(\.id) == ["0", "9", "3", "1", "4"])
        #if DEBUG
        let indexed = await reopened.indexedLongTextCount
        #endif
        let long = String(repeating: "x", count: 65_537) + "|tail"
        #expect(try await reopened.searchSummaries(.init(long)).items.map(\.id) == ["8"])
        #if DEBUG
        #expect(await reopened.indexedLongTextCount == indexed)
        #endif

        // 同一记录同时有长文和图片文字时，单独扫描正文不足以否定整条记录。
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.configure()
        var settings = try Schema.readSettings(db)
        settings.imageTextSearchSince = 1
        try Schema.writeSettings(db, settings)
        let image = Data([1, 2, 3]), digest = ContentFingerprint.hash(image)
        try db.run("INSERT INTO blobs VALUES(?,3,?)", [.text(digest), .blob(image)])
        try db.run("INSERT INTO items VALUES('8',1,'[\"public.png\"]')", [])
        try db.run("INSERT INTO representations VALUES('8',1,'public.png',?)", [.text(digest)])
        try db.run("INSERT INTO image_text VALUES('8',1,?,'ocr-only')", [.text(digest)])
        try db.close()
        for term in ["ocr-only", "tail\nocr"] {
            let result = try await reopened.search(.init(term))
            #expect(result.items.map(\.id) == ["8"])
        }
        #if DEBUG
        #expect(await reopened.indexedLongTextCount > indexed)
        #endif
    }

    /// 存量索引补建前后使用相同的规范化正文。单事务写入搜索所需的元数据和完整原文。
    private func seed(_ root: URL) throws {
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.configure()
        try db.exec("BEGIN IMMEDIATE")
        let now = SystemClock().now()
        let filler = String(repeating: "x", count: 75_000)
        let tails = [4: "target\0末尾", 5: "cross", 6: "J\u{030C}", 7: "ǰ", 8: "|tail"]
        for i in 0..<13 {
            let prefix = i == 1 || i == 9 ? "target \(i) " : "\(i) "
            let original = i == 0 ? "target" : prefix + filler + (tails[i] ?? "")
            let source = i == 2 ? "Target Source" : "fixture"
            let title: SQLValue = i == 3 ? .text("target") : .null
            let id = SQLValue.text(String(i))
            try db.run("""
                INSERT INTO clips(id,contentHash,firstCopiedAtMs,lastCopiedAtMs,copyCount,kind,isFavorite,
                 sourceName,sourceBasis,previewText,title,normalizedTitle)
                VALUES(?,?,?,?,1,'text',0,?,'unknown',?,?,?)
                """, [id, id, .integer(now), .integer(now + Int64(i)), .text(source), .text(String(original.prefix(180))), title, title])
            for (index, text) in (i == 5 ? [original, "item"] : [original]).enumerated() {
                let item = SQLValue.integer(Int64(index))
                try db.run("INSERT INTO items VALUES(?,?,?)", [id, item, .text("[\"public.utf8-plain-text\"]")])
                let normalized = i == 6 ? SearchNormalizer.normalize(text) : text
                try db.run("INSERT INTO text_content VALUES(?,?,?,?)", [id, item, .text(text), .text(normalized)])
            }
        }
        try db.exec("""
            INSERT INTO categories VALUES('group','group','group',0,'34C759',0);
            INSERT INTO clip_categories(clipID,categoryID,position) VALUES('1','group',1),('9','group',2),('4','group',3);
            UPDATE store_meta SET storeRevision=1;
            COMMIT
            """)
        try db.close()
    }
}
