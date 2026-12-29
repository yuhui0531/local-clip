// 历史管理复核回归，使用临时库与假系统客户端，不打开窗口，by AI.Coding。
import AppKit
import SwiftUI
import Testing
import LocalClipCore
@testable import LocalClipMac

@MainActor struct HistoryManagerAuditTests {
    /// 固定两条易于区分的记录；管理器按需加载，不启动系统采集。
    private func fixture(_ root: URL) async throws -> (HistoryManagerModel, [ClipSummary]) {
        let store = try HistoryStore(location: root)
        let now = SystemClock().now()
        for index in 0..<2 {
            let payload = ClipboardPayload([.init([.init(SupportedType.string, Data("audit-\(index)".utf8))])])
            _ = try await store.ingest(.init(payload: payload), at: now - Int64(2 - index) * 1_000)
        }
        let board = MacPasteboardClient(access: RawBoard()), capture = CaptureCoordinator(board: board, store: store)
        let history = HistoryViewModel(store: store, capture: capture,
            paste: PasteCoordinator(board: board, applications: FakeApplications(), store: store, capture: capture),
            derived: DerivedContentService(store: store))
        return (HistoryManagerModel(history: history), try await store.search(.init()).items)
    }

    private func waitForManager(_ model: HistoryManagerModel) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while (model.loading || model.surfaceOperationPending), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!model.loading && !model.surfaceOperationPending && !model.failed)
    }

    /// 同一分类在面板保留拖放顺序，在管理器遵从排序菜单和表头。
    @Test func categoryOrderAndHeaderFollowExplicitSort() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, rows) = try await fixture(root)
        defer { model.stop() }
        let store = model.history.store, recent = rows.map(\.id), manual = Array(recent.reversed())
        let category = try await store.createCategory(name: "工作", colorHex: "007AFF")
        _ = try await store.apply(try await store.preview(.category(manual, category.id, true)).token)
        let panel = SearchRequest(categoryIDs: [category.id])
        #expect(try await store.search(panel).items.map(\.id) == manual)
        model.scope = .category(category.id)
        model.sort = .recentAsc
        #expect(model.tableSortOrder.first?.order == .forward)
        model.tableSortOrder = [KeyPathComparator(\ClipSummary.lastCopiedAt, order: .reverse)]
        for query in ["audit", ""] {
            model.literal = query
            let request = model.request(offset: 0, pageSize: 50)
            #expect(request.signature != panel.signature)
            #expect(try await store.searchSummaries(request).items.map(\.id) == recent)
        }
        model.sort = .manual
        #expect(try await store.searchSummaries(model.request(offset: 0, pageSize: 50)).items.map(\.id) == manual)
        model.sort = .copyCountDesc
        #expect(model.tableSortOrder.isEmpty)
        model.tableSortOrder = []
        #expect(model.sort == .copyCountDesc)
    }

    /// 页码按正数解析，拒绝下溢与无法转成整数的粘贴内容。
    @Test func pageInputBoundaries() {
        for invalid in [String(Int.min), "0", " ", String(repeating: "9", count: 1_000)] {
            #expect(HistoryManagerModel.pageIndex(invalid) == nil)
        }
        #expect(HistoryManagerModel.pageIndex("1") == 0)
        #expect(HistoryManagerModel.pageIndex(" 3 ") == 2)
        #expect(HistoryManagerModel.pageIndex(String(Int.max)) == Int.max - 1)
    }

    /// 切行、筛选和失败重试都不能以未保存的输入覆盖另一条记录。
    @Test func titleDraftsSurviveSelectionFiltersAndFailedSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, rows) = try await fixture(root)
        defer { model.stop() }
        let edits = model.history.surfaceEdits
        model.selection = [rows[0].id]
        let invalid = String(repeating: "x", count: 1_025)
        model.changeName(rows[0], to: invalid)
        model.selection = [rows[1].id]
        model.changeName(rows[1], to: "第二条")
        model.literal = "audit-0"
        #expect(edits.hasChanges(.manager))
        #expect(!(await edits.resolve(.manager) { _ in .cancel }))
        #expect(!(await model.saveName(rows[0].id)))
        #expect(model.names.text(for: rows[0]) == invalid)
        #expect(model.names.text(for: rows[1]) == "第二条")
        #expect(!(await edits.resolve(.manager) { _ in .save }))
        #expect(model.names.text(for: rows[0]) == invalid && edits.hasChanges(.manager))
        #expect(try await model.history.store.search(.init()).items.map(\.title) == [nil, "第二条"])
        model.changeName(rows[0], to: " 第一条 ")
        #expect(await edits.resolve(.manager) { _ in .save })
        #expect(!edits.hasChanges(.manager))
        #expect(try await model.history.store.search(.init()).items.map(\.title) == ["第一条", "第二条"])
        model.changeName(rows[1], to: "放弃这一份")
        #expect(await edits.resolve(.manager) { _ in .discard })
        #expect(!edits.hasChanges(.manager))
    }

    /// 过期的全选没有实际删除，保留输入。删除成功后仅移除对应草稿，撤销恢复原名。
    @Test func committedDeletionClearsOnlyTargetNameDraft() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, rows) = try await fixture(root)
        defer { model.stop() }
        let store = model.history.store, edits = model.history.surfaceEdits
        try await store.renameClip(id: rows[0].id, title: "原名")
        model.reload()
        try await waitForManager(model)
        let target = try #require(model.rows.first)
        model.changeName(target, to: "未提交的名称")
        model.changeName(rows[1], to: "另一条")
        model.delete([target.id], selectAll: UUID())
        #expect(model.names.text(for: target) == "未提交的名称")

        // 仅测试小记录的免弹窗、可撤销删除。
        let preview = try await store.preview(.delete([target.id]))
        try #require(!preview.requiresConfirmation && preview.canUndo == true)
        model.delete([target.id])
        try await waitForManager(model)
        #expect(model.canUndo && model.toast?.undo == true)
        #expect(model.names.text(for: target) == "原名")
        #expect(model.names.text(for: rows[1]) == "另一条" && edits.hasChanges(.manager))
        try #require(await model.history.restoreDeleted())
        #expect(await edits.resolve(.manager) { _ in .save })
        #expect(!edits.hasChanges(.manager))
        #expect(try await store.search(.init()).items.map(\.title) == ["原名", "另一条"])
    }

    /// 外部删除和到期不阻塞关闭。切页、筛选后仍应保存其余记录，不把草稿内容带入提示。
    @Test(arguments: [false, true])
    func closeSkipsMissingNameAndSavesFilteredDraft(_ expired: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, rows) = try await fixture(root)
        defer { model.stop() }
        let store = model.history.store, edits = model.history.surfaceEdits
        model.pageSize = 1
        try await waitForManager(model)
        try #require(model.rows.map(\.id) == [rows[0].id])
        model.changeName(rows[0], to: "另一页的名称")
        model.go(toPage: 1)
        try await waitForManager(model)
        try #require(model.rows.map(\.id) == [rows[1].id])
        let secret = expired ? String(repeating: "隐", count: 400) : "私密草稿"
        model.changeName(rows[1], to: secret)
        if expired {
            let days = try await store.settings().retentionDays
            let result = try await store.expire(at: rows[1].lastCopiedAt + Int64(days) * dayMS)
            try #require(result.removed == 1)
        } else {
            _ = try await store.apply(try await store.preview(.delete([rows[1].id])).token)
        }
        model.scope = .favorites
        try await waitForManager(model)
        #expect(model.rows.isEmpty && model.names.text(for: rows[0]) == "另一页的名称")
        #expect(await edits.resolve(.manager) { _ in .save })
        #expect(!edits.hasChanges(.manager) && !model.surfaceOperationPending)
        #expect(model.toast?.text == "记录已删除或过期，未保存名称")
        #expect(try await store.search(.init()).items.map(\.title) == ["另一页的名称"])
    }

    /// 点外部关闭浮层后保留名称与颜色，重复名称失败也可就地修改。
    @Test func categoryPopoverResumesDraftUntilExplicitEnd() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, _) = try await fixture(root)
        defer { model.stop() }
        model.beginNewCategory()
        model.newCategory.name = "工作"; model.newCategory.color = "FF0000"
        model.newCategory.shown = false; model.beginNewCategory()
        #expect(model.newCategory.name == "工作" && model.newCategory.color == "FF0000")
        #expect(await model.saveNewCategory())
        model.beginNewCategory()
        #expect(model.newCategory.name.isEmpty)
        model.newCategory.name = "工作"
        #expect(!(await model.saveNewCategory()))
        #expect(!model.newCategory.error.isEmpty && model.newCategory.name == "工作")
        model.cancelNewCategory(); model.beginNewCategory()
        #expect(model.newCategory.name.isEmpty && !model.history.surfaceEdits.hasChanges(.manager))
        let original = model.newCategory.color
        model.newCategory.color = original == "FF0000" ? "007AFF" : "FF0000"
        model.newCategory.shown = false
        #expect(model.history.surfaceEdits.hasChanges(.manager))
        model.beginNewCategory()
        #expect(model.newCategory.color != original)
        model.newCategory.color = original
        #expect(!model.history.surfaceEdits.hasChanges(.manager))
    }

    /// 只向离屏 SwiftUI 容器提议宽高，不创建窗口；长分类列表不能增加检查器的最低尺寸。
    @Test func inspectorFitsLongCategoryNamesAndManyMemberships() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, rows) = try await fixture(root)
        defer { model.stop() }
        for index in 0..<23 {
            _ = try await model.history.store.createCategory(name: "\(index)" + String(repeating: "长分类", count: 20), colorHex: "007AFF")
        }
        await model.history.reloadCategories()
        let categories = model.history.categories
        #expect(categories.count == 23)
        for count in [0, 2, 23] {
            let ids = Set(categories.prefix(count).map(\.id))
            let chips = NSHostingController(rootView: ManagerCategoryChips(model: model, history: model.history, row: rows[0], included: ids))
            var summary = HistoryManagerModel.SelectionSummary()
            summary.add(kind: .text, favorite: true, copiedAt: 1_500_000_000_000, categories: ids)
            summary.add(kind: .file, favorite: false, copiedAt: 1_800_000_000_000, categories: ids)
            let batch = NSHostingController(rootView: ManagerSelectionSummary(summary: summary, categories: categories))
            for width in [HistoryManagerWindow.inspectorMinWidth, HistoryManagerWindow.inspectorIdealWidth] {
                let bar = chips.sizeThatFits(in: .init(width: width - 24, height: 32))
                #expect(bar.width <= width - 24 && bar.height <= 32)
                let size = batch.sizeThatFits(in: .init(width: width, height: 400))
                #expect(size.width <= width && size.height <= 400)
            }
        }
    }

    /// 模拟慢卷，同一文件改名不重复触发检查，取消后旧结果不能重新启用访达按钮。
    @Test func fileStatusIsVersionedAndCancellable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, rows) = try await fixture(root)
        defer { model.stop() }
        var row = rows[0]; row.kind = .file
        let urls = (0..<6).map { root.appendingPathComponent(String($0)) }
        let key = FileDetailStatus.Key(row, urls: urls)
        row.title = "重命名"
        #expect(key == FileDetailStatus.Key(row, urls: urls))
        row.copyCount += 1
        #expect(key != FileDetailStatus.Key(row, urls: urls))
        let (events, signal) = AsyncStream<Bool>.makeStream()
        let resume = DispatchSemaphore(value: 0)
        let old = Task {
            let result = await FileDetailStatus.load(key, exists: { _ in
                signal.yield(Thread.isMainThread)
                if !Thread.isMainThread { _ = resume.wait(timeout: .now() + 3) }
                return true
            }, icon: { _ in nil })
            return result == nil
        }
        var iterator = events.makeAsyncIterator()
        let onMain = await iterator.next()
        old.cancel(); resume.signal()
        #expect(onMain == false)
        #expect(await old.value)
        let current = await FileDetailStatus.load(.init(row, urls: urls), exists: { $0 != urls[1] && $0 != urls[5] }, icon: { url in
            #expect(!Thread.isMainThread && urls.prefix(4).contains(url))
            return nil
        })
        #expect(current?.unavailable == [1, 5])
        #expect(current?.existingURLs == [urls[0], urls[2], urls[3], urls[4]])
    }

    /// 模拟读取期间原件被替换，表格不能展示旧内容。
    @Test func filePreviewRejectsReplacementDuringRendering() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("before".utf8).write(to: file)
        let result = await FileDetailStatus.verifiedPreview(file) { url in
            do { try Data("after".utf8).write(to: url, options: .atomic) }
            catch { Issue.record("替换测试原件失败") }
            return .text("before")
        }
        guard case .unavailable = result else { Issue.record("旧版本预览仍然可用"); return }
    }
}
