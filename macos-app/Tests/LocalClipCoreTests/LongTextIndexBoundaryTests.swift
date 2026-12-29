import Foundation
import Testing
@testable import LocalClipCore

struct LongTextIndexBoundaryTests {
    /// 切口两侧最远的跨界起点和终点，恰好要求中段向前、向后各覆盖 127 字节。
    @Test func indexedEdgesAndLiteralFallbackMatchFullText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let filler = String(repeating: "x", count: 66_000)
        let gap = String(repeating: "x", count: 600)
        let margin = String(repeating: "z", count: 385)
        let left = "#" + String(repeating: "l", count: 126) + "1"
        let right = "#" + String(repeating: "r", count: 126) + "2"
        let emoji = "👩🏾‍🔧"
        let bodies = [
            margin + left + "!" + filler + right + margin,
            "#front " + filler + "abc_bcd" + gap + " #back",
            String(repeating: "x", count: 511) + "界" + emoji + filler + "e\u{301}\0\0\0终",
            filler + "abcd" + gap + " #front"
        ]
        let now = SystemClock().now()
        var ids: [ClipID] = []
        for (i, body) in bodies.enumerated() {
            guard case .inserted(let id) = try await store.ingest(fixture(body), at: now + Int64(i)) else {
                throw StoreError.ioFailure
            }
            ids.append(id)
        }
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        #expect(try db.scalarInt("SELECT COUNT(*) FROM long_text_index") == Int64(bodies.count))

        // 第二条有全部二元和三元片段 abc、bcd，却没有连续的 abcd。
        // 首字节相同的连续换词同时覆盖首段、尾段、跨界和未命中。
        let cases: [(String, [Int])] = [
            ("#front", [1, 3]), ("#back", [1]), ("#gone", []),
            (left, [0]), (right, [0]), (left + "!", [0]), (right + "!", []),
            ("abcd", [3]), ("abc_bcd", [1]), ("界" + emoji, [2]),
            ("é\0\0\0终", [2]), ("\0\0\0终", [2]), ("\0\0\0\0终", [])
        ]
        var pages: [SearchPage] = []
        for (literal, indices) in cases {
            var request = SearchRequest(literal)
            request.countTotal = true
            let page = try await store.search(request)
            #expect(page.items.map(\.id) == indices.map { ids[$0] })
            #expect(page.total == indices.count && page.next == nil)
            pages.append(page)
        }
        // 仅清空合成库的派生表。重开连接并逐词绕过候选缓存，比较完整摘要和命中片段。
        try db.exec("DELETE FROM long_text_index")
        try db.close()
        let reference = try HistoryStore(location: root)
        for (i, pair) in cases.enumerated() {
            var request = SearchRequest(pair.0)
            request.countTotal = true
            let full = try await reference.search(request, onlyIDs: nil)
            #expect(pages[i].items == full.items)
            #expect(pages[i].total == full.total)
        }
    }
}
