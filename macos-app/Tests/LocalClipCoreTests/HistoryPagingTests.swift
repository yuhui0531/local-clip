// 历史管理窗口按页码取页：起始位置、总数与排序在浏览和字面检索两条路径一致，by AI.Coding。
import Foundation
import Testing
@testable import LocalClipCore
struct HistoryPagingTests {
    private func makeStore(_ count: Int) async throws -> (HistoryStore, TestClock, [ClipID], URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let clock = TestClock(); let store = try HistoryStore(location: root, clock: clock)
        var ids: [ClipID] = []
        for index in 0..<count { ids.append(insertedID(try await store.ingest(fixture("page-\(index)"), at: clock.now()))); clock.advance(1) }
        return (store, clock, ids, root)
    }
    @Test func offsetPageAndTotalMatchForBrowseAndLiteral() async throws {
        let (store, _, ids, root) = try await makeStore(60)
        defer { try? FileManager.default.removeItem(at: root) }
        let newest = Array(ids.reversed())
        for literal in ["", "page-"] {
            var request = SearchRequest(literal, pageSize: 25); request.offset = 25; request.countTotal = true
            let page = try await store.search(request)
            #expect(page.items.map(\.id) == Array(newest[25..<50]))
            #expect(page.total == 60)
            // 末页不足一页；越过末尾的字面检索返回空页而不是旧数据。
            request.offset = 50
            let last = try await store.search(request)
            #expect(last.items.map(\.id) == Array(newest[50...]) && last.next == nil && last.total == 60)
            // 面板默认不统计；游标续页不重复统计。
            let plain = try await store.search(.init(literal, pageSize: 25))
            #expect(plain.total == nil)
            #expect(try await store.search(.init(literal, cursor: plain.next, pageSize: 25)).total == nil)
        }
        var filtered = SearchRequest("page-5", pageSize: 25); filtered.countTotal = true
        #expect(try await store.search(filtered).total == 11)
    }
    /// 1万条下按页码取首页、末页（含总数）与一页分类归属的耗时；结果打印到测试输出，by AI.Coding。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_MANAGER_PERF"] == "1"))
    func tenThousandRowPaging() async throws {
        let (store, _, _, root) = try await makeStore(10_000)
        defer { try? FileManager.default.removeItem(at: root) }
        for literal in ["", "page-"] {
            for offset in [0, 9_950] {
                var request = SearchRequest(literal, pageSize: 50); request.offset = offset; request.countTotal = true
                var samples: [Double] = []
                for _ in 0..<5 {
                    let started = ContinuousClock.now
                    let page = try await store.search(request)
                    let elapsed = (ContinuousClock.now - started).components
                    samples.append(Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15)
                    if offset == 0 { _ = try await store.categoryMemberships(page.items.map(\.id)) }
                }
                print("manager-perf literal=\"\(literal)\" offset=\(offset) median_ms=\(samples.sorted()[2])")
            }
        }
    }
    @Test func firstOffsetLocatesBrowseRows() async throws {
        let (store, _, ids, root) = try await makeStore(60)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try await store.firstOffset(of: [ids[0]], in: .init()) == 59)
        #expect(try await store.firstOffset(of: [ids[0], ids[30]], in: .init()) == 29)
        #expect(try await store.firstOffset(of: ["missing"], in: .init()) == nil)
        #expect(try await store.firstOffset(of: [ids[0]], in: .init("page-")) == nil)
    }
    /// 目标已不存在的删除不能清除上一次删除的撤销。
    @Test func emptyDeleteKeepsUndo() async throws {
        let (store, _, ids, root) = try await makeStore(2)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.apply(try await store.preview(.delete([ids[0]])).token)
        _ = try await store.apply(try await store.preview(.delete([ids[0]])).token)
        #expect(await store.undoAvailable())
        try await store.undoDelete()
        #expect(try await store.search(.init()).items.count == 2)
    }
    /// 修订或图片文字代次改变时旧检索不能续页，普通浏览仍保留有效游标。
    @Test func cursorAndDerivedGenerationDetectChanges() async throws {
        let (store, clock, _, root) = try await makeStore(60)
        defer { try? FileManager.default.removeItem(at: root) }
        let head = try await store.search(.init("page-"))
        _ = try await store.ingest(fixture("page-new"), at: clock.now())
        await #expect(throws: StoreError.self) { try await store.search(.init("page-", cursor: head.next)) }
        clock.advance(1)
        let png = Data(repeating: 7, count: 64)
        let picture = insertedID(try await store.ingest(.init(payload: .init([.init([.init(SupportedType.png, png)])])), at: clock.now()))
        // 采集快照绑定策略版本，开启图片文字搜索放在采集之后。
        var settings = try await store.settings(); settings.imageTextSearchSince = 1
        _ = try await store.updateCaptureSettings(settings)
        let before = try await store.search(.init("page-"))
        let browse = try await store.search(.init())
        #expect(try await store.saveImageText(.init(clipID: picture, itemIndex: 0), digest: ContentFingerprint.hash(png), text: "page-ocr"))
        await #expect(throws: StoreError.invalidCursor) { try await store.search(.init("page-", cursor: before.next)) }
        await #expect(throws: StoreError.invalidCursor) { try await store.remainingSummaries(.init("page-", cursor: before.next)) }
        let after = try await store.search(.init("page-"))
        #expect(after.revision == before.revision && after.derivedGeneration != before.derivedGeneration)
        #expect(after.items.first?.id == picture)
        #expect(try await store.search(.init(cursor: browse.next)).items.count == 12)
    }
    /// 来源未知与全部应用的游标、候选缓存都必须区别对待。
    @Test func wideningSourceKeepsKnownApplications() async throws {
        let (store, clock, _, root) = try await makeStore(2)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.ingest(fixture("page-known", source: .init(bundleID: "local.test", name: "Known", basis: "declared")), at: clock.now())
        let unknown = try await store.search(.init("page-", pageSize: 1, sourceBundleID: ""))
        let cursor = try #require(unknown.next)
        await #expect(throws: StoreError.invalidCursor) { try await store.search(.init("page-", cursor: cursor)) }
        #expect(try await store.search(.init("page-")).items.count == 3)
    }
    /// 批量投影必须与正常分页顺序和字段一致，覆盖多页、局部命中和无命中。
    @Test func bulkProjectionsMatchPagedSearch() async throws {
        let (store, _, ids, root) = try await makeStore(62)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await store.apply(try await store.preview(.favorites([ids[1], ids[44]], true)).token)
        let category = try await store.createCategory(name: "测试", colorHex: "007AFF")
        _ = try await store.apply(try await store.preview(.category(ids, category.id, true)).token)
        for literal in ["", "page-", "page-1", "unmatched"] {
            for sort in HistorySortOrder.allCases {
                let request = SearchRequest(literal, pageSize: 9, categoryIDs: [category.id], sort: sort)
                let selection = try await store.selectionSnapshot(request)
                let first = try await store.search(request)
                var all = first.items, next = first.next
                while let cursor = next {
                    var following = request; following.cursor = cursor
                    let part = try await store.search(following)
                    all += part.items; next = part.next
                }
                #expect(selection.rows.map(\.id) == all.map(\.id))
                #expect(selection.rows.map(\.isFavorite) == all.map(\.isFavorite))
                if let cursor = first.next {
                    var following = request; following.cursor = cursor
                    let remaining = try await store.remainingSummaries(following)
                    #expect(remaining.next == nil && remaining.items.map(\.id) == Array(all.dropFirst(9)).map(\.id))
                }
            }
        }
    }
    @Test func sortOrdersApplyToBothPaths() async throws {
        let (store, clock, ids, root) = try await makeStore(5)
        defer { try? FileManager.default.removeItem(at: root) }
        // 再次复制最早的一条：最近复制与次数都排到最前，首次复制时间不变。
        _ = try await store.ingest(fixture("page-0"), at: clock.now())
        for literal in ["", "page-"] {
            func order(_ sort: HistorySortOrder) async throws -> [ClipID] { try await store.search(.init(literal, sort: sort)).items.map(\.id) }
            #expect(try await order(.recentDesc) == [ids[0], ids[4], ids[3], ids[2], ids[1]])
            #expect(try await order(.recentAsc) == [ids[1], ids[2], ids[3], ids[4], ids[0]])
            #expect(try await order(.copyCountDesc).first == ids[0])
            #expect(try await order(.firstCopiedDesc) == [ids[4], ids[3], ids[2], ids[1], ids[0]])
        }
    }
}
