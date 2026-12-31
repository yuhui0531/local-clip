// 底栏多选、隐藏命中、窄屏布局和整组文字能力；只使用临时库及未投递的合成事件，by AI.Coding。
import AppKit
import Testing
import LocalClipCore
@testable import LocalClipMac

@MainActor struct HistoryToolbarReviewTests {
    /// 不启动系统采集器和桌面窗口。
    private func model(at root: URL) async throws -> HistoryViewModel {
        let store = try HistoryStore(location: root)
        let board = MacPasteboardClient(access: RawBoard())
        let capture = CaptureCoordinator(board: board, store: store)
        let model = HistoryViewModel(store: store, capture: capture,
            paste: PasteCoordinator(board: board, applications: FakeApplications(), store: store, capture: capture),
            derived: DerivedContentService(store: store))
        for (i, name) in ["A", "B"].enumerated() {
            _ = try await store.ingest(.init(payload: .init([.init([.init(SupportedType.string, Data(name.utf8))])])),
                                       at: SystemClock().now() + Int64(i))
        }
        try await model.start(); capture.stop()
        try await wait { !model.historyBusy && model.items.count == 2 }
        return model
    }

    /// 只等待模型异步结果，不使用固定时长推断提交成功。
    private func wait(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(ready())
    }

    /// 倒序选择也按整组确定菜单方向，部分归属有两个显式方向。
    @Test(arguments: [false, true])
    func categoryAndFavoriteUseWholeSelection(_ reverse: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try await model(at: root), store = model.store, footer = model.listState.footerState
        let category = try await store.createCategory(name: "工作", colorHex: "34C759")
        let a = model.items[0].id, b = model.items[1].id
        _ = try await store.apply(store.preview(.category([a], category.id, true)).token)
        _ = try await store.apply(store.preview(.favorite(a, true)).token)
        try await wait { !model.historyBusy && model.items.contains { $0.id == a && $0.isFavorite } }
        model.select(reverse ? b : a)
        model.choose(reverse ? a : b, modifiers: .command)
        #expect(footer.snapshot.categoryCounts == nil)
        try await wait { footer.snapshot.categoryKey != nil }
        let original = try #require(footer.snapshot.categoryKey)
        await model.loadSelectionCategories(original)
        let initial = footer.snapshot
        #expect(initial.favoriteState == .mixed)
        #expect(initial.favoriteState.favoriteTitle == "全部收藏")
        #expect(ClipCard.voiceOverActions(plainText: true, hidden: false, favorite: false, mixed: true).contains("全部收藏"))
        #expect(initial.membership(category.id) == .mixed)
        model.setSelectionCategory(category.id, included: true, selection: initial)
        try await wait { !model.surfaceOperationPending && footer.snapshot.categoryKey != nil && footer.snapshot.categoryKey != original }
        let joined = try #require(footer.snapshot.categoryKey)
        await model.loadSelectionCategories(joined)
        #expect(footer.snapshot.membership(category.id) == .all)
        model.setSelectionCategory(category.id, included: false, selection: footer.snapshot)
        try await wait { !model.surfaceOperationPending && footer.snapshot.categoryKey != nil && footer.snapshot.categoryKey != joined }
        await model.loadSelectionCategories(try #require(footer.snapshot.categoryKey))
        #expect(footer.snapshot.membership(category.id) == SelectionMembership.none)
        // 旧菜单失效后不能把上一次的操作套到新的单选。
        model.select(b)
        model.setSelectionCategory(category.id, included: true, selection: initial)
        #expect(!model.surfaceOperationPending)
        #expect(try await store.categoryMemberships([a, b]).isEmpty)
        #expect(footer.snapshot.favoriteState == .none)
        model.select(a)
        #expect(footer.snapshot.favoriteState == .all)
    }

    /// 同一版本只读取一次；内容变化同步撤销，旧版本查完后也不得重新授权。
    @Test func selectedTextReadIsSharedAndVersioned() async {
        let state = HistorySelectionText()
        let ids = Set((0..<5000).map(String.init))
        let key = HistoryFooterState.TextCapabilityKey(ids: ids)
        var calls = 0
        state.reset(to: key)
        for _ in 0..<6 {
            await state.load(key) { targets in calls += 1; return targets == ids }
        }
        #expect(calls == 1 && state.allowed)
        var edited = key; edited.fingerprints["0"] = "edited"
        state.reset(to: edited)
        #expect(!state.allowed)
        await state.load(edited) { _ in
            calls += 1; state.reset(to: .init()); return true
        }
        #expect(!state.allowed && calls == 2)
    }

    /// 不发系统事件；遮罩显示后，旧按下、双击及拖动都交还原生控件。
    @Test func hiddenCardsPassThroughInput() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try await model(at: root)
        let view = HistoryDragBridge.DragView(frame: .init(x: 0, y: 0, width: 208, height: 208))
        view.model = model; view.id = model.items[1].id
        let first = model.items[0].id
        model.select(first)
        func event(_ type: NSEvent.EventType, count: Int = 1) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: .init(x: 100, y: 100), modifierFlags: [],
                timestamp: 1, windowNumber: 0, context: nil, eventNumber: 1, clickCount: count, pressure: 1))
        }
        let down = try event(.leftMouseDown)
        #expect(view.handle(down) == nil)
        model.updateSettings { $0.hideContents = true }
        try await wait { !model.canDisplayContents }
        for type in [NSEvent.EventType.leftMouseUp, .leftMouseDown, .leftMouseDragged, .leftMouseUp] {
            let pointer = try event(type, count: 2)
            #expect(view.handle(pointer) === pointer)
        }
        #expect(model.selectedID == first && !model.dragActive && !model.panelPasteInProgress)
    }

    /// 展开搜索及多选时，所有断点均至少保留完整类型菜单和分类溢出入口。
    @Test(arguments: [false, true], [false, true])
    func toolbarReservesNavigation(filtered: Bool, compact: Bool) {
        for width: CGFloat in [999, 1000, 1024, 1280, 1440] {
            for expanded in [true, false] {
                for multi in [true, false] {
                    let layout = HistoryToolbarLayout(width: width, expanded: expanded, multi: multi, filtered: filtered, compact: compact)
                    #expect(layout.navigationWidth >= (layout.compactKinds ? 120 : 390))
                    #expect(layout.searchWidth >= (expanded ? 200 : 160))
                    if compact { #expect(layout.compactStatus && layout.compactKinds) }
                }
            }
        }
    }

    /// 原断点附近逐点变宽，分配给分类视口的空间不能下降。
    @Test(arguments: [false, true], [false, true])
    func navigationGrowsAcrossOldStatusBreaks(filtered: Bool, multi: Bool) {
        for expanded in [false, true] {
            let layouts = (1347...1393).map {
                HistoryToolbarLayout(width: CGFloat($0), expanded: expanded, multi: multi, filtered: filtered, compact: false)
            }
            for (previous, next) in zip(layouts, layouts.dropFirst()) {
                #expect(next.navigationWidth >= previous.navigationWidth - 0.001)
            }
        }
    }

    /// 前缀保留在搜索词中，清除面板条件只在确有面板筛选时可用。
    @Test func prefixedSearchDoesNotOfferAnEmptyPanelReset() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try await model(at: root)
        model.query = "is:fav"
        model.searchChanged(debounce: false)
        try await wait { !model.historyBusy && !model.queryConditions.isEmpty }
        #expect(!model.hasPanelHistoryFilters)
        model.kind = .image
        #expect(model.hasPanelHistoryFilters)
        model.clearHistoryFilters()
        #expect(!model.hasPanelHistoryFilters && model.query == "is:fav")
    }
}
