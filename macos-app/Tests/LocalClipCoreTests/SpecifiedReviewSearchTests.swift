// 指定报告的搜索规模、候选投影和可取消修复验证，全部使用合成库，by AI.Coding。
import Foundation
import Synchronization
import Testing
@testable import LocalClipCore

struct SpecifiedReviewSearchTests {
    /// 模拟临时库图片损坏。已索引的同记录正文仍能生成片段，实际取回原图仍须校验。
    @Test func emptyImagePlaceholderDoesNotReadImageForTextContext() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root), now = SystemClock().now()
        let image = Data(repeating: 1, count: 4096)
        let payload = ClipboardPayload([.init([.init(SupportedType.png, image), .init(SupportedType.string, Data("\n".utf8))]),
                                        .init([.init(SupportedType.string, Data("find text".utf8))])])
        let id = insertedID(try await store.ingest(.init(payload: payload), at: now))
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.run("UPDATE blobs SET payload=zeroblob(byteCount) WHERE digest=?", [.text(ContentFingerprint.hash(image))])
        try db.close()
        #expect(try await store.search(.init("find")).items.first?.context == "find text")
        await #expect(throws: StoreError.corruptPayload) { try await store.loadPayload(id: id, at: now) }
    }

    @Test func cachedLiteralUsesTheSameUTF8BytesAsRanking() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let left = "J\u{030C}", right = "ǰ"
        let a = insertedID(try await store.ingest(fixture(left), at: SystemClock().now()))
        let b = insertedID(try await store.ingest(fixture(right), at: SystemClock().now()))
        #expect(try await store.searchSummaries(.init(left)).items.map(\.id) == [a])
        let window = try await store.historyWindow(.init(right), minimum: 1, selected: [], tail: [])
        #expect(window.items.map(\.id) == [b])
        #expect(try await store.searchSummaries(.init(right)).items.map(\.id) == [b])
        #expect(try await store.search(.init(left)).items.map(\.id) == [a])
    }

    /// 同首字节换词时，稀疏、密集和短记录混排，排名、精确总数和片段均应与未复用时相同。
    @Test func longLiteralRefinementMatchesFullSearch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let filler = String(repeating: "好", count: 24000)
        let long = "n" + String(repeating: "a", count: 130)
        let texts = ["nEXT " + filler + " n0", filler + " next", filler + " n0\0末尾",
                     filler + long, "next", String(repeating: "n", count: 70000) + "ext", filler]
        var ids: [ClipID] = []
        let now = SystemClock().now()
        for (index, text) in texts.enumerated() {
            let snapshot = ClipboardSnapshot(payload: .init([.init([.init(SupportedType.string, Data(text.utf8))])]),
                                             source: .init(bundleID: nil, name: index == 6 ? "Next" : "test"))
            guard case .inserted(let id) = try await store.ingest(snapshot, at: now + Int64(index)) else { throw StoreError.ioFailure }
            ids.append(id)
        }
        for term in ["n0", "next", "n0\0末尾", "n", long, "好", "末尾", "n0", "next"] {
            var request = SearchRequest(term); request.countTotal = true
            let actual = try await store.search(request)
            let expected = try await store.search(request, onlyIDs: nil)
            #expect(actual.total == expected.total)
            #expect(actual.items == expected.items)
            if term == "next" {
                #expect(actual.items.map(\.id) == [ids[4], ids[0], ids[5], ids[1], ids[6]])
                #if DEBUG
                #expect(await store.longTextCacheHits >= 5)
                #endif
            }
        }
        let prior = try await store.metadata(id: ids[1], at: now)
        try await store.updateText(id: ids[1], text: filler + " new-value",
                                   expectedFingerprint: try #require(prior.summary.contentFingerprint))
        #expect(try await store.search(.init("new-value")).items.map(\.id) == [ids[1]])
        #expect(try await !store.search(.init("next")).items.contains(where: { $0.id == ids[1] }))
    }

    /// 一次事务构造合法表示/哈希/索引，避免基准把逐条生产提交时间混入查询时间。
    private func fixtureStore(count: Int, indexed: Bool = true) throws -> (URL, HistoryStore, [ClipID]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try HistoryStore(location: root)
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite")); try db.configure()
        try db.exec("BEGIN")
        var ids: [ClipID] = []
        let now = SystemClock().now()
        for index in 0..<count {
            let id = UUID().uuidString, text = "review-needle 中文 \(index) tail"
            let bytes = Data(text.utf8), payload = ClipboardPayload([.init([.init(SupportedType.string, bytes)])])
            let digest = ContentFingerprint.hash(bytes); ids.append(id)
            try db.run("INSERT INTO clips(id,contentHash,firstCopiedAtMs,lastCopiedAtMs,copyCount,kind,isFavorite,sourceName,sourceBasis,previewText) VALUES(?,?,?,?,1,'text',0,'fixture','unknown',?)", [.text(id), .text(payload.fingerprint), .integer(now), .integer(now + Int64(index)), .text(text)])
            try db.run("INSERT INTO items VALUES(?,0,?)", [.text(id), .text("[\"public.utf8-plain-text\"]")])
            try db.run("INSERT INTO blobs VALUES(?,?,?)", [.text(digest), .integer(Int64(bytes.count)), .blob(bytes)])
            try db.run("INSERT INTO representations VALUES(?,0,?,?)", [.text(id), .text(SupportedType.string), .text(digest)])
            if indexed { try db.run("INSERT INTO text_content VALUES(?,0,?,?)", [.text(id), .text(text), .text(SearchNormalizer.normalize(text))]) }
        }
        try db.exec("UPDATE store_meta SET storeRevision=1; COMMIT"); try db.close()
        return (root, store, ids)
    }

    /// 窗口只延伸到仍匹配的末项或选择，失效锚点不迫使读取全部历史，后续游标不能跳项。
    @Test func retainedWindowHonorsAnchorsAndContinuation() async throws {
        let (root, store, ids) = try fixtureStore(count: 160)
        defer { try? FileManager.default.removeItem(at: root) }
        for literal in ["", "review-needle"] {
            var request = SearchRequest(literal)
            let page = try await store.historyWindow(request, minimum: 52, selected: [ids[68], "gone"],
                                                     tail: [ids[5], ids[72], "deleted"])
            #expect(page.items.map(\.id) == Array(ids[68...].reversed()))
            let cursor = try #require(page.next)
            request.cursor = cursor
            #expect(try await store.search(request).items.map(\.id) == Array(ids[18..<68].reversed()))
            let missing = try await store.historyWindow(.init(literal), minimum: 52, selected: ["missing"], tail: [])
            #expect(missing.items.count == 52 && missing.next?.offset == 52)
        }
        // 分类的排序键和过滤条件各有一组 SQL 参数，无词与带词路径都要与分类拖动顺序一致。
        let category = try await store.createCategory(name: "保留范围", colorHex: "34C759")
        let members = [ids[12], ids[42], ids[9], ids[0]]
        _ = try await store.apply(try await store.preview(.category(members, category.id, true)).token)
        for literal in ["", "review-needle"] {
            let request = SearchRequest(literal, kind: .text, categoryIDs: [category.id], sort: .manual)
            let page = try await store.historyWindow(request, minimum: 1, selected: [ids[9]], tail: [])
            #expect(page.items.map(\.id) == Array(members.prefix(3)) && page.next?.offset == 3)
            if !literal.isEmpty {
                // 管理器分页缓存尚未建立，独立排名也要遵循分类内排序及类型过滤。
                #expect(try await store.summaryOffset(of: ids[9], in: request) == 2)
                #expect(try await store.summaryOffset(of: ids[10], in: request) == nil)
            }
        }
    }
    /// 长文的开头、尾部、符号、组合字符与跨分项匹配均可复现；表格不必为每行生成正文片段。
    @Test func summarySearchKeepsLiteralRankingAndFullCardContexts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock(), store = try HistoryStore(location: root, clock: clock)
        for size in [3000, 350_000] {
            // 覆盖 plainText 正常保存及超过 1 MiB 后从表示恢复的两种路径。
            let text = "cafe\u{301} %_ 首部\(size) " + String(repeating: "中", count: size) + "\u{0}尾部 👋 \(size)"
            let id = insertedID(try await store.ingest(fixture(text), at: clock.now()))
            for term in ["Café %_ 首部\(size)", "\u{0}尾部 👋 \(size)"] {
                var query = SearchRequest(term); query.countTotal = true
                let table = try await store.searchSummaries(query)
                let card = try await store.search(query)
                #expect(table.items.map(\.id) == [id] && table.total == 1 && table.next == nil)
                #expect(table.items.first?.context == table.items.first?.preview)
                #expect(card.items.first?.context == SearchNormalizer.context(text, literal: term))
            }
        }
        let parts = ["alpha", "beta"].map { PasteboardItemValue([.init(SupportedType.string, Data($0.utf8))]) }
        let multi = insertedID(try await store.ingest(.init(payload: .init(parts)), at: clock.now()))
        #expect(try await store.searchSummaries(.init("ha\nbe")).items.map(\.id) == [multi])
    }
    /// 稀疏、密集和超长检索词都以完整字节匹配；末位、单字节和 NUL 不能受提前跳过首位影响。
    @Test func byteSearchPreservesDenseAndBoundaryMatches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock(), store = try HistoryStore(location: root, clock: clock)
        let dense = String(repeating: "a", count: 4096)
        let long = String(repeating: "long-中文", count: 50)
        let text = "头部" + dense + "b\u{0}c" + long + "🧑🏽‍💻!"
        let id = insertedID(try await store.ingest(fixture(text), at: clock.now()))
        for term in ["头部", "a", "!", "\u{0}", "b\u{0}c", "aaaaab", long, long + "🧑🏽‍💻!", dense + "b", text] {
            let page = try await store.search(.init(term))
            #expect(page.items.map(\.id) == [id])
            #expect(page.items.first?.context == SearchNormalizer.context(text, literal: term))
        }
        for missing in ["?", "aaaaa!", "\u{0}d", long + "!", text + "x"] {
            #expect(try await store.search(.init(missing)).items.isEmpty)
        }
    }
    /// 首页复用不能丢失页外选区或返回已删除的首条记录。
    @Test func retainedFirstPageReusesOnlyUnchangedAndCoveredResults() async throws {
        let (root, store, ids) = try fixtureStore(count: 125)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await store.search(SearchRequest("review-needle", pageSize: 5))
        let tail = first.items.map(\.id)
        let request = SearchRequest("review-needle", pageSize: 5)
        #if DEBUG
        let rankings = await store.literalRankingCount
        #endif
        let page = try await store.historyWindow(request, minimum: 5, selected: [ids[124]], tail: tail)
        #expect(page.queryID == request.queryID && page.items.map(\.id) == tail && page.next != nil)
        #if DEBUG
        #expect(await store.literalRankingCount == rankings)
        #endif
        let expanded = try await store.historyWindow(request, minimum: 5, selected: [ids[50]], tail: tail)
        #expect(expanded.items.map(\.id) == Array(ids[50...].reversed()))
        _ = try await store.apply(try await store.preview(.delete([ids[124]])).token)
        let updated = try await store.historyWindow(request, minimum: 5, selected: [ids[123]], tail: tail)
        #expect(updated.items.map(\.id) == Array(ids[119...123].reversed()))
    }

    /// 管理器在同一批有限命中之间翻页不再次排名；版本改变后旧页必须失效。
    @Test func summaryPagesReuseOrderUntilMutation() async throws {
        let (root, store, ids) = try fixtureStore(count: 125)
        defer { try? FileManager.default.removeItem(at: root) }
        let newest = Array(ids.reversed())
        var request = SearchRequest("review-needle"); request.countTotal = true
        let start = try await store.searchSummaries(request)
        #if DEBUG
        let rankings = await store.literalRankingCount
        #endif
        let cursor = try #require(start.next)
        request.cursor = cursor
        let second = try await store.searchSummaries(request)
        #expect(second.items.map(\.id) == Array(newest[50..<100]) && second.total == nil)
        request.cursor = nil; request.offset = 100
        let last = try await store.searchSummaries(request)
        #expect(last.items.map(\.id) == Array(newest[100...]) && last.next == nil && last.total == 125)
        #if DEBUG
        #expect(await store.literalRankingCount == rankings)
        #endif
        _ = try await store.apply(try await store.preview(.delete([ids[0]])).token)
        let changed = try await store.searchSummaries(request)
        #expect(changed.total == 124 && changed.items.count == 24)
        request.cursor = start.next
        await #expect(throws: StoreError.invalidCursor) { try await store.searchSummaries(request) }
    }
    /// LC-005：候选边界和分页返回顺序保持一致；最多只返回一份候选JSON。
    @Test(arguments: [0, 1, 5000, 5001])
    func candidateEnvelopeBoundary(count: Int) async throws {
        let (root, store, ids) = try fixtureStore(count: count)
        defer { try? FileManager.default.removeItem(at: root) }
        for size in [1, 8, 50] {
            let page = try await store.search(.init("review-needle", pageSize: size))
            #expect(page.items.map(\.id) == Array(ids.reversed().prefix(size)))
            #if DEBUG
            #expect(await store.lastCandidateProjectionBytes == (count > 5000 ? 0 : count == 0 ? 2 : 39 * count + 1))
            #endif
            if let next = page.next {
                let second = try await store.search(.init("review-needle", cursor: next, pageSize: size))
                #expect(second.items.map(\.id) == Array(ids.reversed().dropFirst(size).prefix(size)))
            #if DEBUG
                #expect(await store.lastCandidateProjectionBytes == 0)
            #endif
            }
        }
    }

    /// 同一首页沿用已排序的切片，调用方身份、页码、排序和写入后的快照仍要分别核对，by AI.Coding。
    @Test func repeatedFirstPageHonorsRequestAndMutation() async throws {
        let (root, store, ids) = try fixtureStore(count: 6)
        defer { try? FileManager.default.removeItem(at: root) }
        var request = SearchRequest("review-needle", pageSize: 2)
        let first = try await store.search(request)
        request.queryID = UUID()
        let repeatPage = try await store.search(request)
        #expect(repeatPage.queryID == request.queryID && repeatPage.queryID != first.queryID)
        #expect(repeatPage.items == first.items && repeatPage.next == first.next)
        #if DEBUG
        // 命中已有首页时，无须再从 SQLite 投影候选 ID。
        #expect(await store.lastCandidateProjectionBytes == 0)
        #endif
        request.countTotal = true
        #expect(try await store.search(request).total == 6)
        request.offset = 2
        #expect(try await store.search(request).items.map(\.id) == [ids[3], ids[2]])
        request.offset = 0
        request.pageSize = 1
        #expect(try await store.search(request).items.map(\.id) == [ids[5]])
        request.sort = .recentAsc
        #expect(try await store.search(request).items.map(\.id) == [ids[0]])
        request.favoritesOnly = true
        #expect(try await store.search(request).items.isEmpty)
        _ = try await store.apply(store.preview(.favorite(ids[4], true)).token)
        #expect(try await store.search(request).items.map(\.id) == [ids[4]])
        let cursor = try #require(first.next)
        await #expect(throws: StoreError.invalidCursor) {
            try await store.search(.init("review-needle", cursor: cursor))
        }
    }

    /// 时间变化本身不推进库版本。未显示的末条到期也会影响翻页，时钟回拨后不能漏掉旧候选，by AI.Coding。
    @Test func repeatedSearchRechecksRetentionInBothDirections() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock(), store = try HistoryStore(location: root, clock: clock)
        let old = insertedID(try await store.ingest(fixture("expiry old"), at: clock.now()))
        clock.advance(100)
        let new = insertedID(try await store.ingest(fixture("expiry new"), at: clock.now()))
        var query = SearchRequest("expiry", pageSize: 1)
        query.countTotal = true
        let first = try await store.search(query)
        #expect(first.total == 2 && first.next != nil)
        clock.advance(30 * dayMS - 100)
        let later = try await store.search(query)
        #expect(later.total == 1 && later.next == nil && later.items.map(\.id) == [new])
        clock.advance(-1)
        let restored = try await store.search(query)
        #expect(restored.total == 2 && restored.next != nil)
        #expect(try await store.search(.init("expiry old")).items.map(\.id) == [old])
    }

    /// 同库另一连接提交或清除图片文字时，历史修订号不推进，旧首页和旧候选都不能再用。
    @Test func repeatedSearchDetectsExternalImageTextChanges() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = SettingsSnapshot()
        settings.imageTextSearchSince = 1
        let store = try HistoryStore(location: root, initialSettings: settings)
        let data = Data(repeating: 7, count: 64)
        let payload = ClipboardPayload([.init([.init(SupportedType.png, data)])])
        let image = insertedID(try await store.ingest(.init(payload: payload), at: SystemClock().now()))
        let writer = try HistoryStore(location: root)
        let query = SearchRequest("index-marker")
        let before = try await store.search(query)
        #expect(before.items.isEmpty)
        let job = try #require(try await writer.pendingImageText(since: nil).first)
        #expect(try await writer.saveImageText(job, digest: ContentFingerprint.hash(data), text: query.literal))
        let updated = try await store.search(query)
        #expect(updated.items.map(\.id) == [image] && updated.revision == before.revision)
        try await writer.clearImageText()
        #expect(try await store.search(query).items.isEmpty)
    }

    /// OCR 命中插到旧首页之前，不能沿用旧偏移；全选与窗口游标也须独立验证，不能依赖首页缓存仍在。
    @Test func externalImageTextInvalidatesCursorsAndSelections() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = SettingsSnapshot(); settings.imageTextSearchSince = 1
        let clock = TestClock(), reader = try HistoryStore(location: root, clock: clock, initialSettings: settings)
        let writer = try HistoryStore(location: root, clock: clock)
        let query = SearchRequest("index-marker", pageSize: 1)
        let older = insertedID(try await reader.ingest(fixture("index-marker A"), at: clock.now()))
        clock.advance(1)
        let newer = insertedID(try await reader.ingest(fixture("index-marker B"), at: clock.now()))
        clock.advance(1)
        let data = Data(repeating: 12, count: 64)
        let image = insertedID(try await reader.ingest(.init(payload: .init([.init([.init(SupportedType.png, data)])])), at: clock.now()))
        let first = try await reader.searchSummaries(query)
        let cursor = try #require(first.next)
        let next = SearchRequest(query.literal, cursor: cursor, pageSize: 1)
        let selected = try await reader.selectionSnapshot(query)
        #expect(first.items.map(\.id) == [newer] && selected.rows.map(\.id) == [newer, older])
        #expect(try await reader.cacheThumbnail(id: image, revision: first.revision, data: Data([1, 2])))
        try await reader.validateSelection(selected)
        #expect(try await reader.searchSummaries(next).items.map(\.id) == [older])
        let browse = try await reader.selectionSnapshot(.init())
        let plain = try await reader.search(.init(pageSize: 1))
        let job = try #require(try await writer.pendingImageText(since: nil).first)
        try #require(try await writer.saveImageText(job, digest: ContentFingerprint.hash(data), text: query.literal))
        await #expect(throws: StoreError.invalidCursor) { try await reader.searchSummaries(next) }
        await #expect(throws: StoreError.invalidCursor) { try await reader.validateSelection(selected) }
        try await reader.validateSelection(browse)
        #expect(try await reader.search(.init(cursor: plain.next)).items.map(\.id) == [newer, older])

        let window = try await reader.historyWindow(query, minimum: 1, selected: [], tail: [])
        #expect(window.revision == first.revision && window.derivedGeneration != first.derivedGeneration)
        #expect(window.items.map(\.id) == [image])
        let nextWindow = try #require(window.next)
        let following = SearchRequest(query.literal, cursor: nextWindow)
        let current = try await reader.selectionSnapshot(query)
        #expect(current.derivedGeneration == window.derivedGeneration)
        try await writer.clearImageText()
        await #expect(throws: StoreError.invalidCursor) { try await reader.validateSelection(current) }
        await #expect(throws: StoreError.invalidCursor) { try await reader.remainingSummaries(following) }
        #expect(try await reader.historyWindow(query, minimum: 1, selected: [], tail: []).items.map(\.id) == [newer])
    }

    /// 同词命中也必须响应取消，删除已提交而数据库重开失败时不能再返回缓存内容。
    @Test func repeatedSearchHonorsCancellationAndUnavailableStore() async throws {
        let (root, _, ids) = try fixtureStore(count: 1)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root, faults: ThrowAt(point: .reopen))
        let request = SearchRequest("review-needle")
        #expect(try await store.search(request).items.map(\.id) == ids)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await store.search(request)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        let preview = try await store.preview(.delete(ids))
        await #expect(throws: StoreError.postCommitUnavailable) { try await store.apply(preview.token) }
        await #expect(throws: StoreError.postCommitUnavailable) { try await store.search(request) }
        let reopened = try HistoryStore(location: root)
        #expect(try await reopened.search(request).items.isEmpty)
    }

    /// LC-001：4096/4097真实不同ID边界；预览计数与保护数量准确，取消无写入。
    @Test func deletionCountBoundaryAndStalePreview() async throws {
        let (root, store, ids) = try fixtureStore(count: 4097)
        defer { try? FileManager.default.removeItem(at: root) }
        let favorite = try await store.preview(.favorite(ids[0], true)); _ = try await store.apply(favorite.token)
        let small = try await store.preview(.delete(Array(ids.prefix(4096))))
        let large = try await store.preview(.delete(ids + [ids[0], "missing"]))
        #expect(small.canUndo == true && !small.requiresConfirmation)
        #expect(large.affectedCount == 4097 && large.protectedCount == 1 && large.canUndo == false && large.requiresConfirmation)
        try await store.renameClip(id: ids[0], title: "changed")
        await #expect(throws: StoreError.stalePreview) { try await store.apply(large.token) }
        #expect(try await store.metadata(id: ids[0], at: SystemClock().now()).summary.title == "changed")
    }

    /// LC-006：缺索引结果完整；挂起查询期间存储actor可响应，取消不改原始数据。
    @Test func repairYieldsAndCancellationPreservesHistory() async throws {
        let (root, store, ids) = try fixtureStore(count: 1000, indexed: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let pending = Task { try await store.search(.init("tail")) }
        await Task.yield()
        _ = try await store.metadata(id: ids[0], at: SystemClock().now())
        pending.cancel()
        do { _ = try await pending.value } catch is CancellationError { }
        let page = try await store.search(.init("tail"))
        #expect(page.items.map(\.id) == Array(ids.reversed().prefix(50)))
        #expect(try await store.rebuildSearchIndex(limit: 3) == 3)
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"), readonly: true)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM clips") == 1000)
        try db.close()
    }

    #if DEBUG
    @Test func continuouslyInvalidatedRepairStopsAndCanBeRetried() async throws {
        let (root, store, ids) = try fixtureStore(count: 24, indexed: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("History/history.sqlite")
        await store.setBeforeSearchRepairValidation {
            let writer = try SQLiteConnection(database)
            defer { try? writer.close() }
            try writer.run("UPDATE store_meta SET storeRevision=storeRevision+1")
        }
        await #expect(throws: SearchSnapshotChanged.self) { try await store.search(.init("tail")) }
        #expect(await store.searchRepairInvalidations == 3)
        await store.setBeforeSearchRepairValidation(nil)
        let result = try await store.search(.init("tail"))
        #expect(result.items.map(\.id) == Array(ids.reversed()))
        #expect(await store.searchRepairInvalidations == 3)
    }

    @Test(arguments: [false, true]) func repairRetriesReuseOnlyVerifiedDerivations(_ damagesPayload: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let count = Mutex<[String: Int]>([:])
        let store = try HistoryStore(location: root, extractor: { representation in
            count.withLock { $0[representation.type, default: 0] += 1 }
            return BasicTextDecoder.extract(representation)
        })
        let at = SystemClock().now()
        let text = String(repeating: "abcde", count: 2000) + " request-needle visible"
        let plain = Data(text.utf8)
        let html = Data(("<p title='attribute needle'>" + text + "</p>").utf8)
        let plainID = insertedID(try await store.ingest(fixture(text), at: at))
        let htmlID = insertedID(try await store.ingest(.init(payload: .init([.init([.init(SupportedType.html, html)])])), at: at + 1))
        try #require(!plainID.isEmpty && !htmlID.isEmpty)
        let database = root.appendingPathComponent("History/history.sqlite")
        let writer = try SQLiteConnection(database)
        try writer.exec("DELETE FROM text_content")
        try writer.close()
        count.withLock { $0.removeAll() }

        let first = Mutex(true), digest = ContentFingerprint.hash(plain)
        await store.setBeforeSearchRepairValidation {
            guard first.withLock({ value in defer { value = false }; return value }) else { return }
            let other = try SQLiteConnection(database)
            defer { try? other.close() }
            try other.exec("UPDATE store_meta SET storeRevision=storeRevision+1")
            if damagesPayload { try other.run("UPDATE blobs SET payload=zeroblob(byteCount) WHERE digest=?", [.text(digest)]) }
        }
        if damagesPayload {
            await #expect(throws: StoreError.corruptPayload) { try await store.search(.init("request-needle")) }
        } else {
            let page = try await store.search(.init("request-needle"))
            #expect(page.items.map(\.id) == [htmlID, plainID])
            #expect(page.items.allSatisfy { $0.context.contains("request-needle") && !$0.context.contains("attribute") })
        }
        #expect(await store.searchRepairInvalidations == 1)
        #expect(count.withLock { $0 } == [SupportedType.string: 1, SupportedType.html: 1])
    }
    #endif

    /// 第 20 行已经从 SQLite 返回时取消。不能靠在 SQL 执行前检查一次取消蒙混过关。
    @Test func cancellationInterruptsRunningSearchOnly() async throws {
        let (root, store, ids) = try fixtureStore(count: 8)
        defer { try? FileManager.default.removeItem(at: root) }
        let task = Task {
            let session = try SearchRepairSession(database: root.appendingPathComponent("History/history.sqlite"))
            var seen = 0
            do {
                _ = try session.db.mapRows("""
                    WITH RECURSIVE series(n) AS (VALUES(1) UNION ALL SELECT n+1 FROM series WHERE n<50000)
                    SELECT n FROM series
                    """, []) { row in
                        seen += 1
                        if seen == 20 { withUnsafeCurrentTask { $0?.cancel() } }
                        return row.int("n")
                    }
                Issue.record("运行中的只读查询没有响应取消")
            } catch is CancellationError { }
            return seen
        }
        let seen = try await task.value
        #expect(seen >= 20 && seen < 1_000)
        try await store.renameClip(id: ids[0], title: "still writable")
        #expect(try await store.search(.init("still writable")).items.map(\.id) == [ids[0]])
    }

    /// LC-005/006：同构建合成查询原始样本；仅测试宿主，不冒充GUI首帧或RSS。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_REVIEW_BENCHMARK"] == "1"))
    func nativeSearchSamples() async throws {
        let output = try #require(ProcessInfo.processInfo.environment["LOCALCLIP_REVIEW_BENCHMARK_OUTPUT"])
        var result: [[String: Any]] = []
        for indexed in [true, false] {
            let (root, store, _) = try fixtureStore(count: 5000, indexed: indexed)
            defer { try? FileManager.default.removeItem(at: root) }
            var samples: [Double] = []
            for _ in 0..<30 {
                let start = ContinuousClock.now
                let page = try await store.search(.init("review-needle"), onlyIDs: nil)
                #expect(page.items.count == 50)
                let duration = start.duration(to: .now).components
                samples.append(Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15)
            }
            result.append(["indexed": indexed, "count": 5000, "pageSize": 50, "milliseconds": samples])
        }
        try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: output), options: .atomic)
    }
}
