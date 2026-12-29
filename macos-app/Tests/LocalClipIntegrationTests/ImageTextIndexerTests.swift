// A2后台图片文字索引：临时库 + 私有fake剪贴板 + 可控识别器；另有一条本地Vision端到端用例，不读取用户图片或剪贴板，by AI.Coding。
import AppKit
import Testing
@testable import LocalClipCore
@testable import LocalClipMac

/// 识别器在测试放行前挂起，用于制造“识别进行中”的交错。
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = [], open = false, entered = 0
    var arrivals: Int { lock.withLock { entered } }
    func wait() async {
        await withCheckedContinuation { continuation in
            let resume = lock.withLock { () -> Bool in entered += 1; if open { return true }; waiters.append(continuation); return false }
            if resume { continuation.resume() }
        }
    }
    func release() { let pending = lock.withLock { open = true; defer { waiters = [] }; return waiters }; pending.forEach { $0.resume() } }
}
private final class Calls: @unchecked Sendable {
    private let lock = NSLock(); private var value = 0
    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}

@MainActor struct ImageTextIndexerTests {
    private struct Harness { let root: URL, store: HistoryStore, raw: RawBoard, model: HistoryViewModel }
    private func harness(_ settings: SettingsSnapshot = .init()) async throws -> Harness {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try HistoryStore(location: root, initialSettings: settings), raw = RawBoard(), board = MacPasteboardClient(access: raw)
        let capture = CaptureCoordinator(board: board, store: store)
        let model = HistoryViewModel(store: store, capture: capture, paste: PasteCoordinator(board: board, applications: FakeApplications(), store: store, capture: capture), derived: DerivedContentService(store: store))
        return .init(root: root, store: store, raw: raw, model: model)
    }
    /// 默认约束内存状态等待；真实 Vision 首次加载语言模型使用单独的有界期限。
    private func until(timeout: Duration = .seconds(10), _ predicate: () async throws -> Bool, line: Int = #line) async throws {
        let deadline = ContinuousClock.now + timeout
        while try await !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try await predicate(), "line \(line)")
    }
    private func ids(_ store: HistoryStore, _ text: String) async throws -> [ClipID] { try await store.search(.init(text)).items.map(\.id) }
    private func image(_ seed: Int) throws -> Data { try ImageFixtures.image(width: 8 + seed, height: 8) }
    private func ingest(_ store: HistoryStore, _ items: [PasteboardItemValue]) async throws -> ClipID {
        guard case .inserted(let id) = try await store.ingest(.init(payload: .init(items)), at: SystemClock().now()) else { throw StoreError.notFound }
        return id
    }
    private static func rawCount(_ root: URL) throws -> Int64 {
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite")); defer { try? db.close() }
        return try db.scalarInt("SELECT COUNT(*) FROM image_text")
    }
    private static func rendered(_ text: String) throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 900, pixelsHigh: 160, bitsPerSample: 8, samplesPerPixel: 4,
                                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState(); defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 900, height: 160).fill()
        NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 44), .foregroundColor: NSColor.black]).draw(at: NSPoint(x: 30, y: 50))
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    /// 图片识别完成后两个可见查询自行更新，保留原选择，不重新提交搜索词，by AI.Coding。
    @Test(arguments: [true, false])
    func refreshVisibleResultsAfterRecognition(_ hasExistingMatch: Bool) async throws {
        var settings = SettingsSnapshot(); settings.imageTextSearchSince = 1
        let h = try await harness(settings), manager = HistoryManagerModel(history: h.model)
        let gate = Gate(), term = "Invoice 8403"
        defer { gate.release(); manager.stop(); h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        var initial: [ClipID] = []
        if hasExistingMatch {
            initial.append(try await ingest(h.store, [.init([.init(SupportedType.string, Data(term.utf8))])]))
        }
        let shot = try await ingest(h.store, [.init([.init(SupportedType.png, try image(9))])])
        h.model.imageTextIndexer.recognize = { _ in await gate.wait(); return [term] }
        try await h.model.start(); h.model.capture.stop()
        try await until { gate.arrivals == 1 }
        h.model.query = term; h.model.searchChanged(debounce: false)
        manager.literal = term; manager.start()
        try await until {
            !h.model.historyBusy && !manager.loading && !manager.refreshing &&
                h.model.items.map(\.id) == initial && manager.rows.map(\.id) == initial
        }
        if let id = initial.first { h.model.select(id); manager.selection = [id] }
        gate.release()
        let expected = Set(initial + [shot])
        try await until {
            Set(h.model.items.map(\.id)) == expected && Set(manager.rows.map(\.id)) == expected &&
                !h.model.historyBusy && !manager.loading && !manager.refreshing
        }
        #expect(manager.total == expected.count && h.model.query == term && manager.literal == term)
        if let id = initial.first { #expect(h.model.selectedID == id && manager.selection == [id]) }
    }

    #if DEBUG
    nonisolated private static let interruptions = ["normal", "capture", "selection", "search", "memberships"]
    #else
    nonisolated private static let interruptions = ["normal"]
    #endif
    /// 新命中的图片排到首位，原末项跨到下一页时仍保留用户正在读的记录。
    @Test(arguments: Self.interruptions)
    func recognitionKeepsInspectorAcrossPageBoundary(_ interruption: String) async throws {
        var settings = SettingsSnapshot(); settings.imageTextSearchSince = 1
        let h = try await harness(settings), manager = HistoryManagerModel(history: h.model)
        let gate = Gate(), term = "page-invoice"
        defer { gate.release(); manager.stop(); h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        for i in 0..<25 {
            _ = try await ingest(h.store, [.init([.init(SupportedType.string, Data("\(term) \(i)".utf8))])])
        }
        _ = try await ingest(h.store, [.init([.init(SupportedType.png, try image(9))])])
        h.model.imageTextIndexer.recognize = { _ in await gate.wait(); return [term] }
        try await h.model.start(); h.model.capture.stop()
        manager.pageSize = 25; manager.literal = term; manager.start()
        try await until { gate.arrivals == 1 && !manager.loading && manager.rows.count == 25 }
        let selected = try #require(manager.rows.last?.id)
        let first = try #require(manager.rows.first?.id)
        let selectLastDuringRefresh = interruption == "search" || interruption == "memberships"
        let initial = selectLastDuringRefresh ? first : selected
        manager.selection = [initial]
        try await until { manager.detail?.detail.summary.id == initial }
        #if DEBUG
        let reading = Gate()
        defer { reading.release() }
        if interruption != "normal" {
            let stage: HistoryManagerModel.Read = interruption == "search" ? .search : interruption == "memberships" ? .memberships : .offset
            manager.readHook = { kind, _ in
                if kind == stage, reading.arrivals == 0 { await reading.wait() }
            }
        }
        #endif
        gate.release()
        #if DEBUG
        if interruption != "normal" {
            try await until { reading.arrivals == 1 }
            if selectLastDuringRefresh {
                // 搜索或分类查询期间从首行改到原来的末行。发布时必须按最新选择定位。
                manager.tableSelected([selected], checkboxClick: false)
                reading.release()
            } else if interruption == "capture" {
                // 新采集替换原刷新。让旧请求保持挂起，验证新任务自己能完成定位。
                _ = try await ingest(h.store, [.init([.init(SupportedType.string, Data("unrelated".utf8))])])
            } else {
                manager.selection = [first]; reading.release()
                try await until { manager.total == 26 && !manager.refreshing && !manager.loading }
                #expect(manager.page == 0 && manager.selection == [first])
                return
            }
        }
        #endif
        try await until { manager.total == 26 && !manager.refreshing && !manager.loading && manager.detail?.detail.summary.id == selected }
        #expect(manager.page == 1 && manager.rows.map(\.id) == [selected])
        #expect(manager.selection == [selected] && manager.detail?.detail.summary.id == selected)
        #expect(manager.targetIDs == [selected])
    }

    /// 一次识别把两条已选记录分到不同页。页面保留一整批及其顺序，主动翻页和换词仍重置选择。
    @Test(arguments: [25, 100])
    func recognitionRetainsWholePageSelection(_ size: Int) async throws {
        var settings = SettingsSnapshot(); settings.imageTextSearchSince = 1
        let h = try await harness(settings), manager = HistoryManagerModel(history: h.model)
        let gate = Gate(), term = "multi-invoice"
        defer { gate.release(); manager.stop(); h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        for index in 0..<size {
            _ = try await ingest(h.store, [.init([.init(SupportedType.string, Data("\(term) \(index)".utf8))])])
        }
        let shot = try await ingest(h.store, [.init([.init(SupportedType.png, try image(10))])])
        h.model.imageTextIndexer.recognize = { _ in await gate.wait(); return [term] }
        try await h.model.start(); h.model.capture.stop()
        manager.pageSize = size; manager.literal = term; manager.start()
        try await until { gate.arrivals == 1 && !manager.loading && manager.rows.count == size }
        let previous = manager.rows.map(\.id), selected = Array(previous.suffix(2))
        manager.selection = Set(selected)
        gate.release()
        try await until { manager.total == size + 1 && !manager.refreshing && !manager.loading }
        #expect(manager.rows.map(\.id) == previous && manager.targetIDs == selected)
        #expect(manager.selectionSummary.count == 2 && manager.rangeText.contains("保留本页"))
        if size == 25 {
            // 保留页也能明确切到全部命中。取消后恢复普通分页，不再隐藏刚刚识别出的图片。
            manager.selectAllMatching()
            try await until { !manager.selectingAll }
            #expect(manager.allMatching == [shot] + previous)
            manager.clearSelection()
            try await until { !manager.refreshing && manager.rows.first?.id == shot }
            #expect(manager.selection.isEmpty && !manager.rangeText.contains("保留本页"))
        }
        manager.go(toPage: 1)
        try await until { !manager.loading && !manager.refreshing }
        #expect(manager.selection.isEmpty && manager.rows.map(\.id) == Array(previous.suffix(1)))
        manager.selection = Set(previous.suffix(1))
        manager.literal = "not-in-the-invoice"
        try await until { !manager.loading && !manager.refreshing }
        #expect(manager.page == 0 && manager.selection.isEmpty && manager.rows.isEmpty)
        if size == 25 {
            // 普通采集也可能挤走选中行。若某项目本身随后被删除，不能把整批操作降级为单条。
            manager.literal = term
            try await until { !manager.loading && !manager.refreshing && manager.rows.count == size }
            let pair = Array(manager.rows.suffix(2).map(\.id))
            manager.selection = Set(pair)
            _ = try await ingest(h.store, [.init([.init(SupportedType.string, Data(term.utf8))])])
            try await until { manager.total == size + 2 && !manager.refreshing }
            #expect(manager.targetIDs == pair)
            let removed = try #require(pair.last)
            _ = try await h.store.apply(try await h.store.preview(.delete([removed])).token)
            try await until { manager.total == size + 1 && !manager.refreshing }
            #expect(manager.selection.isEmpty && manager.targetIDs.isEmpty && manager.toast?.failed == true)
        }
    }

    #if DEBUG
    /// 识别期间面板清空搜索，完成后只更新仍有关键词的管理窗口，不回填旧搜索。
    @Test func changedSearchDoesNotRefreshBrowseWindow() async throws {
        var settings = SettingsSnapshot(); settings.imageTextSearchSince = 1
        let h = try await harness(settings), manager = HistoryManagerModel(history: h.model)
        let gate = Gate(), term = "Receipt 9331"
        defer { gate.release(); manager.stop(); h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let shot = try await ingest(h.store, [.init([.init(SupportedType.png, try image(9))])])
        h.model.imageTextIndexer.recognize = { _ in await gate.wait(); return [term] }
        try await h.model.start(); h.model.capture.stop()
        try await until { gate.arrivals == 1 }
        manager.literal = term; manager.start()
        h.model.query = term; h.model.searchChanged(debounce: false)
        try await until { !h.model.historyBusy && !manager.loading && h.model.items.isEmpty && manager.rows.isEmpty }
        h.model.query = ""; h.model.searchChanged(debounce: false)
        try await until { !h.model.historyBusy && h.model.items.map(\.id) == [shot] }
        let refreshes = h.model.historyWindowRefreshCount
        gate.release()
        try await until { !manager.refreshing && manager.rows.map(\.id) == [shot] }
        #expect(h.model.historyWindowRefreshCount == refreshes && h.model.query.isEmpty)
    }

    /// 不在每张图处理完成后重复扫描整个候选集合。一次完整批次只查一轮，结尾再查一次。
    @Test func fetchesCandidatesInBatches() async throws {
        var settings = SettingsSnapshot(); settings.imageTextSearchSince = 1
        let h = try await harness(settings)
        defer { h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        for index in 1...10 { _ = try await ingest(h.store, [.init([.init(SupportedType.png, try image(index))])]) }
        let indexer = ImageTextIndexer(store: h.store)
        indexer.recognize = { _ in ["Batch"] }
        indexer.start(since: 1, backfill: true)
        await indexer.task?.value
        #expect(await h.store.imageTextCandidateScans == 3)
        #expect(try await ids(h.store, "batch").count == 10)
    }

    /// 空队列后的纯文本采集不重新扫描全库，新图与失败后仍待处理的候选必须重新检出。
    @Test func emptyQueueSurvivesOnlyNonImageCaptures() async throws {
        var settings = SettingsSnapshot(); settings.imageTextSearchSince = 1
        let h = try await harness(settings)
        defer { h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        #expect(try await h.store.pendingImageText(since: 1).isEmpty)
        for value in ["one", "two"] {
            _ = try await ingest(h.store, [.init([.init(SupportedType.string, Data(value.utf8))])])
            #expect(try await h.store.pendingImageText(since: 1).isEmpty)
        }
        #expect(await h.store.imageTextCandidateScans == 1)
        let id = try await ingest(h.store, [.init([.init(SupportedType.png, try image(10))])])
        #expect(try await h.store.pendingImageText(since: 1).map(\.clipID) == [id])
        _ = try await ingest(h.store, [.init([.init(SupportedType.string, Data("three".utf8))])])
        #expect(try await h.store.pendingImageText(since: 1).map(\.clipID) == [id])
    }

    /// 另一数据库连接的图片提交使旧的空队列失效，后续文字写入也不能覆盖该变化。
    @Test func emptyQueueRechecksOtherWriter() async throws {
        var settings = SettingsSnapshot(); settings.imageTextSearchSince = 1
        let h = try await harness(settings)
        defer { h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let other = try HistoryStore(location: h.root)
        #expect(try await h.store.pendingImageText(since: 1).isEmpty)
        let id = try await ingest(other, [.init([.init(SupportedType.png, try image(11))])])
        _ = try await ingest(h.store, [.init([.init(SupportedType.string, Data("local".utf8))])])
        #expect(try await h.store.pendingImageText(since: 1).map(\.clipID) == [id])
    }
    #endif

    /// 开启后新复制的图片在后台识别，搜索其中短语命中原图；不写系统剪贴板、不新增文字历史、不改复制次数。
    /// 开启前已有的图片不自动识别，只在用户明确触发后建立索引。
    @Test func newImagesIndexedInBackgroundAndBackfillIsExplicit() async throws {
        let h = try await harness(); defer { h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let older = try await ingest(h.store, [.init([.init(SupportedType.png, try image(1))])])
        try await h.model.start(); h.model.capture.stop()
        h.model.imageTextIndexer.recognize = { payload in
            payload.items.first?.representations.first?.data.count == (try? ImageFixtures.image(width: 9, height: 8).count) ? ["Old Receipt 1024"] : ["Launch Plan 7319"]
        }
        h.model.setImageTextSearch(true)
        try await until { h.model.settings.imageTextSearchSince != nil }
        try await Task.sleep(for: .milliseconds(5))
        let writes = h.raw.count
        let copied = try image(2)
        h.raw.count += 1; h.raw.items = [[SupportedType.png: copied]]; h.model.capture.tick()
        let shot = try await { () async throws -> ClipID in
            try await until { try await h.store.search(.init()).items.count == 2 }
            return try #require(try await h.store.search(.init()).items.first?.id)
        }()
        try await until { try await ids(h.store, "launch plan") == [shot] }
        #expect(h.raw.count == writes + 1 && h.raw.items == [[SupportedType.png: copied]])
        #expect(try await h.store.search(.init()).items.count == 2)
        #expect(try await h.store.search(.init()).items.first(where: { $0.id == shot })?.copyCount == 1)
        try await until { !h.model.imageTextIndexing }
        #expect(try await ids(h.store, "receipt").isEmpty)
        h.model.indexExistingImages()
        try await until { try await ids(h.store, "old receipt") == [older] }
        try await until { h.model.imageTextStatus?.hasPrefix("已有图片文字索引完成") == true }
        // 开启状态下清除：之后的变更不会把已清除的图片自动重新识别。
        // 设置保存自身的变更事件可能先于新起点写回界面状态到达：此刻按旧起点触发同步，也不能重新识别。
        let enabledAt = try #require(h.model.settings.imageTextSearchSince)
        h.model.clearImageTextIndex(); h.model.syncImageTextIndex()
        try await until { h.model.imageTextStatus == "已清除图片文字索引" && (h.model.settings.imageTextSearchSince ?? 0) > enabledAt && h.model.imageTextIndexer.task == nil }
        #expect(try await ids(h.store, "launch plan").isEmpty)
        // 与存储变更事件同一入口触发并等本轮跑完，不靠固定sleep猜事件循环时序。
        _ = try await h.store.apply(try await h.store.preview(.favorite(older, true)).token)
        h.model.syncImageTextIndex()
        try await until { h.model.imageTextIndexer.task == nil }
        #expect(try await ids(h.store, "launch plan").isEmpty && h.model.imageTextStatus == "已清除图片文字索引")
        h.model.indexExistingImages()
        try await until { try await ids(h.store, "launch plan") == [shot] }
        // 关闭后不再命中；再开启复用已有索引。
        h.model.setImageTextSearch(false)
        try await until { h.model.settings.imageTextSearchSince == nil }
        #expect(try await ids(h.store, "launch plan").isEmpty)
    }

    /// 识别进行中停止、关闭功能、开启隐藏内容或删除原图：在途结果都不能入库，也不留下可检索残留。
    @Test(arguments: ["stop", "disable", "hide", "delete"])
    func inFlightResultsAreDropped(action: String) async throws {
        var settings = SettingsSnapshot(); settings.imageTextSearchSince = 1
        let h = try await harness(settings); defer { h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let shot = try await ingest(h.store, [.init([.init(SupportedType.png, try image(3))])])
        let gate = Gate()
        h.model.imageTextIndexer.recognize = { _ in await gate.wait(); return ["Secret Draft 4242"] }
        try await h.model.start(); h.model.capture.stop()
        h.model.indexExistingImages()
        try await until { gate.arrivals == 1 }
        switch action {
        case "stop": h.model.stopImageTextIndexing()
        case "disable": h.model.setImageTextSearch(false); try await until { h.model.settings.imageTextSearchSince == nil }
        case "hide": h.model.updateSettings { $0.hideContents = true }; try await until { h.model.settings.hideContents }
        default: _ = try await h.store.apply(try await h.store.preview(.delete([shot])).token)
        }
        gate.release()
        try await until { h.model.imageTextIndexer.task == nil }
        try await Task.sleep(for: .milliseconds(100))
        // 恢复设置前直接查库：在途结果从未写入，而不是被之后的查询条件遮住。
        #expect(try Self.rawCount(h.root) == 0)
        #expect(try await h.store.pendingImageText(since: nil).count == (action == "delete" ? 0 : 1))
    }

    /// 同一图片项多种表示只识别一次，首个无法解码时改用下一种；无文字、损坏图记空结果，再次触发不重复识别；多图片记录逐项可检索。
    @Test func formatsFailuresAndMultipleItems() async throws {
        var settings = SettingsSnapshot(); settings.imageTextSearchSince = 1
        let h = try await harness(settings); defer { h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let tiff = try ImageFixtures.image(width: 12, height: 8, type: SupportedType.tiff)
        let broken = Representation(SupportedType.png, Data("not an image".utf8))
        let album = try await ingest(h.store, [.init([.init(SupportedType.png, try image(4)), .init(SupportedType.tiff, tiff)]), .init([broken, .init(SupportedType.tiff, tiff)])])
        let blank = try await ingest(h.store, [.init([.init(SupportedType.png, try image(5))])])
        let calls = Calls()
        h.model.imageTextIndexer.recognize = { payload in
            calls.add()
            let representation = try #require(payload.items.first?.representations.first)
            if representation.data == broken.data { throw ImageTextRecognizer.Failure(message: "图片无法解码") }
            if representation.data == (try? ImageFixtures.image(width: 13, height: 8)) { throw ImageTextRecognizer.Failure(message: "未识别到文字") }
            return [representation.type == SupportedType.tiff ? "Second Page Total" : "First Page Header"]
        }
        try await h.model.start(); h.model.capture.stop()
        h.model.indexExistingImages()
        try await until { try await h.store.pendingImageText(since: nil).isEmpty && !h.model.imageTextIndexing }
        #expect(calls.count == 4)
        #expect(try await ids(h.store, "first page header") == [album])
        #expect(try await ids(h.store, "second page total") == [album])
        #expect(try await ids(h.store, "page").contains(blank) == false)
        h.model.indexExistingImages()
        try await until { !h.model.imageTextIndexing }
        #expect(calls.count == 4)
        // 手动“复制图中文字”与后台索引分开：关闭本功能后仍可用。
        h.model.setImageTextSearch(false)
        try await until { h.model.settings.imageTextSearchSince == nil }
        h.model.recognizeImageText = { _ in ["Manual Copy 55"] }
        h.model.copyImageText(id: album)
        await h.model.imageTextTask?.value
        #expect(h.raw.items.first?[SupportedType.string].map { String(decoding: $0, as: UTF8.self) } == "Manual Copy 55")
    }

    /// 较新的一条记录原图损坏：只跳过该项，后面的图片照常建立索引，不卡住整个队列。
    @Test func corruptRecordDoesNotBlockQueue() async throws {
        var settings = SettingsSnapshot(); settings.imageTextSearchSince = 1
        let h = try await harness(settings); defer { h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let good = try await ingest(h.store, [.init([.init(SupportedType.png, try image(7))])])
        let bad = try image(8)
        _ = try await ingest(h.store, [.init([.init(SupportedType.png, bad)])])
        let db = try SQLiteConnection(h.root.appendingPathComponent("History/history.sqlite")); defer { try? db.close() }
        try db.run("UPDATE blobs SET payload=zeroblob(byteCount) WHERE digest=?", [.text(ContentFingerprint.hash(bad))])
        h.model.imageTextIndexer.recognize = { _ in ["Healthy Page"] }
        try await h.model.start(); h.model.capture.stop()
        h.model.indexExistingImages()
        try await until { !h.model.imageTextIndexing && h.model.imageTextStatus?.hasPrefix("已有图片文字索引完成") == true }
        #expect(h.model.imageTextStatus?.contains("1 项读取失败") == true)
        #expect(try await ids(h.store, "healthy page") == [good])
    }

    /// 关闭开关仍在保存时点“清除”：清除不能把用户刚关闭的隐私开关重新打开。
    @Test func disableThenClearStaysDisabled() async throws {
        var settings = SettingsSnapshot(); settings.imageTextSearchSince = 1
        let h = try await harness(settings); defer { h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        try await h.model.start(); h.model.capture.stop()
        h.model.setImageTextSearch(false); h.model.clearImageTextIndex()
        try await until { h.model.imageTextStatus == "已清除图片文字索引" }
        try await Task.sleep(for: .milliseconds(200))
        #expect(h.model.settings.imageTextSearchSince == nil)
        #expect(try await h.store.settings().imageTextSearchSince == nil)
    }

    /// 容量不足：停止索引并说明，不淘汰历史。
    @Test func capacityStopsIndexing() async throws {
        var settings = SettingsSnapshot(); settings.imageTextSearchSince = 1; settings.quotaBytes = 512 * 1024
        let h = try await harness(settings); defer { h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let shot = try await ingest(h.store, [.init([.init(SupportedType.png, Data(repeating: 7, count: 100 * 1024))])])
        let calls = Calls()
        h.model.imageTextIndexer.recognize = { _ in calls.add(); return [String(repeating: "overflow ", count: 60_000)] }
        try await h.model.start(); h.model.capture.stop()
        h.model.indexExistingImages()
        try await until { h.model.imageTextStatus == "存储空间不足，已停止图片文字索引；历史未受影响" && !h.model.imageTextIndexing }
        #expect(try await h.store.search(.init()).items.map(\.id) == [shot])
        // 停止后新复制不再触发自动重识别，直到用户再次手动建立索引。
        let before = calls.count
        let next = try await ingest(h.store, [.init([.init(SupportedType.png, try image(6))])])
        try await Task.sleep(for: .milliseconds(200))
        #expect(calls.count == before && h.model.imageTextIndexer.task == nil)
        #expect(try await h.store.search(.init()).items.map(\.id) == [next, shot])
    }

    @Test func transientVisionFailureDoesNotCacheAnEmptyResult() async throws {
        var settings = SettingsSnapshot(); settings.imageTextSearchSince = 1
        let h = try await harness(settings); defer { h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let shot = try await ingest(h.store, [.init([.init(SupportedType.png, try image(3))])])
        h.model.imageTextIndexer.recognize = { _ in throw StoreError.ioFailure }
        try await h.model.start(); h.model.capture.stop()
        h.model.indexExistingImages()
        try await until { !h.model.imageTextIndexing && h.model.imageTextStatus?.contains("识别失败") == true }
        #expect(try await h.store.pendingImageText(since: nil).map(\.clipID) == [shot])
        h.model.imageTextIndexer.recognize = { _ in ["retry success"] }
        h.model.indexExistingImages()
        try await until { try await ids(h.store, "retry success") == [shot] }
    }

    /// 端到端：本地Vision识别合成截图，按图中短语找回原图；文件名与识别词从未作为文字复制。
    @Test func localVisionFindsOriginalScreenshot() async throws {
        var settings = SettingsSnapshot(); settings.imageTextSearchSince = 1
        let h = try await harness(settings); defer { h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let shot = try await ingest(h.store, [.init([.init(SupportedType.png, try Self.rendered("LOCALCLIP INVOICE 7319"))])])
        try await h.model.start(); h.model.capture.stop()
        h.model.indexExistingImages()
        // 系统语言模型冷加载可能超过 30 秒，仍须在时限内完成并按两种查询找回原图。
        try await until(timeout: .seconds(60)) { !h.model.imageTextIndexing && h.model.imageTextStatus != nil }
        #expect(h.model.imageTextStatus?.hasPrefix("已有图片文字索引完成") == true)
        #expect(try await ids(h.store, "invoice 7319") == [shot])
        #expect(try await h.store.search(.init("invoice", kind: .image)).items.map(\.id) == [shot])
    }
}
