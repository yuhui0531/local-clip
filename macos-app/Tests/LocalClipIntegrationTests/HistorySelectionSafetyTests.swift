// 使用临时库、可控时钟与模拟输出，覆盖查询切换和跨页选择，不打开窗口。
import Combine
import Foundation
import Testing
@testable import LocalClipCore
@testable import LocalClipMac

@MainActor struct HistorySelectionSafetyTests {
    private final class Clock: ClipClock, @unchecked Sendable {
        private let lock = NSLock()
        private var value: Instant = 1_800_000_000_000
        func now() -> Instant { lock.withLock { value } }
        func advance(_ delta: Instant) { lock.withLock { value += delta } }
    }
    private func until(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(ready())
    }
    private func make(_ root: URL, count: Int, raw: RawBoard = RawBoard(), clock: Clock = Clock(),
                      images: Bool = false) async throws -> HistoryViewModel {
        var settings = SettingsSnapshot()
        if images { settings.imageTextSearchSince = 1 }
        let store = try HistoryStore(location: root, clock: clock, initialSettings: settings)
        for index in 0..<count {
            let text = "row-\(index)"
            _ = try await store.ingest(.init(payload: .init([.init([.init(SupportedType.string, Data(text.utf8))], plainText: text)])), at: clock.now())
            clock.advance(1)
        }
        let board = MacPasteboardClient(access: raw), capture = CaptureCoordinator(board: board, store: store, clock: clock)
        let paste = PasteCoordinator(board: board, applications: FakeApplications(), store: store, capture: capture, clock: clock)
        let model = HistoryViewModel(store: store, capture: capture, paste: paste, derived: DerivedContentService(store: store), clock: clock)
        model.configureHistoryViewport(width: 464, cardWidth: 200)
        model.refresh()
        try await until { !model.historyBusy && model.items.count == 2 }
        return model
    }

    @Test func deletionRequiresDisplayedVersion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try await make(root, count: 2)
        let row = try #require(model.items.first)
        let fingerprint = try #require(row.contentFingerprint)
        try await model.store.updateText(id: row.id, text: "edited elsewhere", expectedFingerprint: fingerprint)
        var completed: Bool?
        model.change(.delete([row.id])) { completed = $0 }
        try await until { completed != nil }
        #expect(completed == false)
        #expect(try await model.store.search(.init("edited elsewhere")).items.map(\.id) == [row.id])
    }

    @Test func pendingDeleteDoesNotCancelNewQuery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try await make(root, count: 2)
        let old = try #require(model.items.first?.id)
        var completed: Bool?
        model.change(.delete([old])) { completed = $0 }
        model.query = "row-0"
        model.searchChanged(debounce: false)
        try await until { completed != nil && !model.historyBusy }
        #expect(completed == false)
        #expect(model.items.map(\.preview) == ["row-0"])
        #expect(try await model.store.search(.init()).items.map(\.id).contains(old))
    }

    #if DEBUG
    @Test(arguments: ["success", "empty", "failure", "replaced"])
    func staleOutputBeforeQueryPublication(_ outcome: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = RawBoard(), model = try await make(root, count: 2, raw: raw)
        let old = try #require(model.items.first?.id)
        var gate: CheckedContinuation<Void, Never>?
        defer { model.queryResultForTesting = nil; gate?.resume() }
        model.queryResultForTesting = { await withCheckedContinuation { gate = $0 } }
        model.query = outcome == "empty" ? "missing" : "row-0"
        #expect(!model.canActOnResults)
        model.searchChanged(debounce: false)
        try await until { gate != nil }
        #expect(model.historyBusy && model.selectedID == old)
        model.perform(action: .copy)
        model.perform(.plainText, action: .directPaste, transform: .uppercase, ids: [old])
        model.doubleClick(old)
        #expect(!model.panelPasteInProgress && raw.items.isEmpty)
        model.queryResultForTesting = nil
        if outcome == "failure" {
            await model.store.setUnavailableForTesting(true)
            model.query = "failed"; model.searchChanged(debounce: false)
        } else if outcome == "replaced" {
            model.query = "row-1"; model.searchChanged(debounce: false)
        }
        gate?.resume(); gate = nil
        try await until { !model.historyBusy }
        #expect(raw.count == 1 && raw.items.isEmpty)
        if outcome == "failure" || outcome == "empty" {
            await model.store.setUnavailableForTesting(false)
            #expect(model.listState.queryStatus.failed == (outcome == "failure"))
            #expect(model.items.isEmpty && model.selectedIDs.isEmpty)
            model.perform(action: .copy, ids: [old])
            #expect(!model.panelPasteInProgress && raw.items.isEmpty)
        } else {
            model.perform(action: .copy)
            try await until { !model.panelPasteInProgress }
            let expected = outcome == "replaced" ? "row-1" : "row-0"
            #expect(raw.items.first?[SupportedType.string] == Data(expected.utf8))
        }
    }
    @Test func ordinaryPrefetchKeepsCurrentOutputAvailable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = RawBoard(), model = try await make(root, count: 3, raw: raw)
        model.loadMore()
        #expect(model.historyBusy && model.canActOnResults)
        model.perform(action: .copy)
        try await until { !model.historyBusy && !model.panelPasteInProgress }
        #expect(raw.items.first?[SupportedType.string] == Data("row-2".utf8))
    }
    @Test(arguments: [false, true])
    func changedSearchBlocksAnAlreadyPreparedWrite(_ doubleClick: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = RawBoard(), model = try await make(root, count: 2, raw: raw)
        var gate: CheckedContinuation<Void, Never>?
        defer { model.paste.outputPreparedForTesting = nil; gate?.resume() }
        model.paste.outputPreparedForTesting = { await withCheckedContinuation { gate = $0 } }
        if doubleClick { model.doubleClick(model.items[0].id) }
        else { model.perform(.plainText, action: .copy, transform: .uppercase) }
        try await until { gate != nil }
        model.query = "row-0"; model.searchChanged(debounce: false)
        try await until { !model.historyBusy && model.items.count == 1 }
        gate?.resume(); gate = nil
        try await until { !model.panelPasteInProgress }
        #expect(raw.count == 1 && raw.items.isEmpty)
    }
    @Test(arguments: ["selection", "escape", "delete", "complete"])
    func bulkSelectionPublishesOnlyTheCompletedResult(_ outcome: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try await make(root, count: 15)
        let original = model.items, first = original[0].id, second = original[1].id
        var gate: CheckedContinuation<Void, Never>?, published: [Int] = []
        let watch = model.listState.$snapshot.dropFirst().sink { published.append($0.selectedIDs.count) }
        defer { watch.cancel(); model.bulkRequestForTesting = nil; gate?.resume() }
        model.bulkRequestForTesting = { await withCheckedContinuation { gate = $0 } }
        model.selectAllResults()
        try await until { gate != nil }
        #expect(model.pickedSelection == [first] && model.items == original && !model.canActOnResults)
        model.perform(action: .copy)
        #expect(!model.panelPasteInProgress)
        switch outcome {
        case "selection": model.choose(second, modifiers: [])
        case "escape": #expect(!model.handleEscape())
        case "delete": _ = try await model.store.apply(model.store.preview(.delete([second])).token)
        default: break
        }
        gate?.resume(); gate = nil
        try await until { !model.historyBusy }
        #expect(model.canActOnResults)
        #expect(published.allSatisfy { $0 == 1 || $0 == 15 })
        if outcome == "complete" {
            #expect(published.filter { $0 == 15 }.count == 1)
            #expect(model.pickedSelection == model.items.map(\.id) && model.selectedIDs.count == 15)
        } else {
            #expect(model.pickedSelection == [outcome == "selection" ? second : first])
            #expect(model.hasMore && model.items.count == 2)
            if outcome == "delete" { #expect(!model.contains(second) && model.message.contains("重新全选")) }
        }
    }
    @Test func refreshPrunesDeletedRowsAndKeepsANewSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try await make(root, count: 8)
        try await model.start(); model.capture.stop()
        try await until { !model.historyBusy }
        model.selectAllResults()
        try await until { !model.historyBusy && model.selectedIDs.count == 8 }
        let ids = model.pickedSelection
        var gate: CheckedContinuation<Void, Never>?
        defer { model.queryResultForTesting = nil; gate?.resume() }
        model.queryResultForTesting = { await withCheckedContinuation { gate = $0 } }
        _ = try await model.store.apply(model.store.preview(.delete([ids[0]])).token)
        try await until { gate != nil }
        model.select(ids[6]); model.choose(ids[2], modifiers: .command)
        model.queryResultForTesting = nil; gate?.resume(); gate = nil
        try await until { !model.historyBusy }
        #expect(!model.contains(ids[0]) && model.pickedSelection == [ids[6], ids[2]])
    }
    #endif

    @Test func batchTextCheckMatchesMetadataAndVisibility() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = Clock(), model = try await make(root, count: 2, clock: clock)
        let texts = Set(model.items.map(\.id)), favorite = try #require(texts.first)
        _ = try await model.store.apply(model.store.preview(.favorite(favorite, true)).token)
        let string = Representation(SupportedType.string, Data("multi".utf8))
        let image = Representation(SupportedType.png, Data(repeating: 7, count: 64))
        let file = Representation(SupportedType.fileURL, Data(root.appendingPathComponent("fixture").absoluteString.utf8))
        let samples: [[PasteboardItemValue]] = [[.init([image])], [.init([string, image])],
                                               [.init([string]), .init([image])], [.init([file])]]
        for items in samples {
            guard case .inserted(let id) = try await model.store.ingest(.init(payload: .init(items)), at: clock.now()) else {
                throw StoreError.ioFailure
            }
            let expected = try await model.store.metadata(id: id, at: clock.now()).hasTextRepresentations
            #expect(await model.canCopyAsText(texts.union([id])) == expected)
        }
        #expect(await model.canCopyAsText(texts))
        #expect(await !model.canCopyAsText(texts.union(["missing"])))
        #expect(await !model.canCopyAsText([]))
        let cancelled = Task { try await model.store.canCopyAsText(texts, at: clock.now()) }
        cancelled.cancel()
        do { _ = try await cancelled.value; Issue.record("已取消的文字校验仍返回结果") }
        catch is CancellationError {}
        clock.advance(31 * dayMS)
        #expect(await !model.canCopyAsText(texts))
        #expect(await model.canCopyAsText([favorite]))
        _ = try await model.store.apply(model.store.preview(.delete([favorite])).token)
        #expect(await !model.canCopyAsText([favorite]))
    }

    @Test(arguments: ["after:7d", "after:2024-01-01"], ["page", "all", "end"])
    func continuationRetainsOriginalDateBounds(_ query: String, _ operation: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = Clock(), model = try await make(root, count: 7, clock: clock)
        model.query = query; model.searchChanged(debounce: false)
        try await until { !model.historyBusy }
        let expected = try await model.store.search(.init(sort: .manual)).items.map(\.id)
        clock.advance(1)
        if operation == "all" { model.selectAllResults() }
        else if operation == "end" { model.edgeSelection(true, extend: false) }
        else { model.loadMore() }
        try await until { !model.historyBusy }
        #expect(!model.hasMore && model.items.map(\.id) == expected)
        if operation == "all" { #expect(model.pickedSelection == expected) }
        if operation == "end" { #expect(model.selectedID == expected.last) }
    }
    @Test(arguments: ["page", "all", "end"])
    func newImageTextMatchInvalidatesThePublishedCursor(_ operation: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = Clock(), model = try await make(root, count: 3, clock: clock, images: true)
        let png = Data(repeating: 9, count: 64)
        _ = try await model.store.ingest(.init(payload: .init([.init([.init(SupportedType.png, png)])])), at: clock.now())
        model.query = "row-"; model.searchChanged(debounce: false)
        try await until { !model.historyBusy && model.items.count == 2 }
        let job = try #require(try await model.store.pendingImageText(since: nil).first)
        #expect(try await model.store.saveImageText(job, digest: ContentFingerprint.hash(png), text: "row-ocr"))
        if operation == "all" { model.selectAllResults() }
        else if operation == "end" { model.edgeSelection(true, extend: false) }
        else { model.loadMore() }
        try await until { !model.historyBusy }
        #expect(model.selectedIDs.count == 1)
        if operation != "page" { #expect(model.message.contains("结果已变化")) }
        model.selectAllResults()
        try await until { !model.historyBusy }
        let expected = try await model.store.search(.init("row-", sort: .manual)).items.map(\.id)
        #expect(expected.count == 4 && expected.contains(job.clipID))
        #expect(model.items.map(\.id) == expected && model.orderedSelection == expected)
    }
    @Test func repeatedSummaryDoesNotCrashFooter() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try await make(root, count: 2), row = try #require(model.items.first)
        model.listState[\.items] = [row, row]
        #expect(model.listState.footerState.snapshot.textCapability.fingerprints.count == 1)
    }
}
