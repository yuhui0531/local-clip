// 列表与输入各自发布，不把卡片更新转发给工具栏和分类行，by AI.Coding。
import SwiftUI
import LocalClipCore

@MainActor final class HistoryQueryState: ObservableObject {
    @Published var literal = ""
}

/// 收藏和分类使用一致的三态；混合选择不能由主选卡片代替，by AI.Coding。
enum SelectionMembership: Equatable {
    case none, mixed, all

    /// 无选择时不把空集视作全部已加入。
    init(count: Int, selected: Int) {
        self = count == 0 ? .none : count == selected ? .all : .mixed
    }

    /// 混合收藏的快捷动作只补齐未收藏项，移除需要明确的取消动作。
    var favoriteTitle: String {
        switch self { case .none: "收藏"; case .mixed: "全部收藏"; case .all: "取消收藏" }
    }
}

/// 整组文字能力由工具栏读取一次，卡片只观察结果，避免每张已选卡都查询整组，by AI.Coding。
@MainActor final class HistorySelectionText: ObservableObject {
    @Published private(set) var allowed = false
    private var key = HistoryFooterState.TextCapabilityKey()
    private var loaded = false

    /// 先撤销旧选择的能力，异步读取完成前保持不可用。
    func reset(to key: HistoryFooterState.TextCapabilityKey) {
        guard key != self.key else { return }
        self.key = key; loaded = false
        if allowed { allowed = false }
    }

    /// 仅接收当前选择版本。工具栏重建时复用已完成的结果。
    func load(_ requested: HistoryFooterState.TextCapabilityKey, read: @MainActor (Set<ClipID>) async -> Bool) async {
        guard !loaded, !requested.ids.isEmpty, requested == key else { return }
        let result = await read(requested.ids)
        guard !Task.isCancelled, requested == key else { return }
        loaded = true
        if result != allowed { allowed = result }
    }
}

@MainActor final class HistoryFooterState: ObservableObject {
    let selectionText = HistorySelectionText()
    /// 文字输出能力只随所选内容变化；元数据回填和分页不应让按钮反复置灰。
    struct TextCapabilityKey: Equatable {
        var ids: Set<ClipID> = []
        var fingerprints: [ClipID: String] = [:]
    }
    /// 分类归属会独立于正文变化，需跟随存储修订，by AI.Coding。
    struct CategoryKey: Equatable {
        let ids: Set<ClipID>
        let revision: Int64
    }
    struct Snapshot: Equatable {
        var itemCount = 0
        var selectedCount = 0
        var selectedIDs: Set<ClipID> = []
        var selectedID: ClipID?
        var selectedItem: ClipSummary?
        var selectedMetadata: ClipMetadata?
        var loading = false
        var hasMore = false
        var textCapability = TextCapabilityKey()
        var favoriteState = SelectionMembership.none
        var categoryCounts: [String: Int]?

        /// 主选元数据未回填时不读取或使用上一批的归属。
        var categoryKey: CategoryKey? {
            guard let selectedMetadata, selectedMetadata.summary.id == selectedID,
                  selectedIDs.contains(selectedMetadata.summary.id), selectedCount > 1 else { return nil }
            return .init(ids: selectedIDs, revision: selectedMetadata.revision)
        }

        /// 空字典表示全未加入，nil 表示仍未确定。
        func membership(_ category: String) -> SelectionMembership? {
            categoryCounts.map { SelectionMembership(count: $0[category] ?? 0, selected: selectedCount) }
        }
    }
    @Published private(set) var snapshot = Snapshot()
    /// 批量归属与文字能力分别失效，分页或辅助元数据回填不重查同一组文字。
    fileprivate func update(from list: HistoryListState.Snapshot, metadata: ClipMetadata?) {
        let selectedIDs = list.selectedIDs
        var fingerprints: [ClipID: String] = [:], favorites = 0
        for row in list.items where selectedIDs.contains(row.id) {
            fingerprints[row.id] = row.contentFingerprint ?? ""
            if row.isFavorite { favorites += 1 }
        }
        var value = Snapshot(itemCount: list.items.count, selectedCount: selectedIDs.count, selectedIDs: selectedIDs,
            selectedID: list.selectedID, selectedItem: list.items.first { $0.id == list.selectedID },
            selectedMetadata: metadata, loading: list.loading, hasMore: list.cursor != nil,
            textCapability: .init(ids: selectedIDs, fingerprints: fingerprints),
            favoriteState: .init(count: favorites, selected: selectedIDs.count))
        if selectedIDs.count == 1, let metadata, metadata.summary.id == list.selectedID, selectedIDs.contains(metadata.summary.id) {
            value.categoryCounts = Dictionary(uniqueKeysWithValues: metadata.categoryIDs.map { ($0, 1) })
        } else if let key = value.categoryKey, key == snapshot.categoryKey {
            value.categoryCounts = snapshot.categoryCounts
        }
        selectionText.reset(to: value.textCapability)
        if value != snapshot { snapshot = value }
    }
    /// 不让旧任务把已失效的归属应用到新的选择。
    func publishCategories(_ counts: [String: Int], for key: CategoryKey) {
        guard snapshot.categoryKey == key, snapshot.categoryCounts != counts else { return }
        snapshot.categoryCounts = counts
    }
}

/// 查询状态独立发布，换词与收集跨页结果时只更新受影响的操作入口。
@MainActor final class HistoryQueryStatus: ObservableObject {
    @Published private(set) var switching = false
    @Published private(set) var failed = false
    @Published var collecting = false
    func update(switching: Bool? = nil, failed: Bool? = nil) {
        if let switching, switching != self.switching { self.switching = switching }
        if let failed, failed != self.failed { self.failed = failed }
    }
}

@MainActor final class HistoryListState: ObservableObject {
    struct Snapshot: Equatable {
        var items: [ClipSummary] = []
        fileprivate(set) var selectionOrder: [ClipID] = []
        var selectedIDs: Set<ClipID> { Set(selectionOrder) }
        var selectedID: ClipID?
        var loading = false
        var cursor: SearchCursor?
        var scrollRestoration: HistoryViewModel.ScrollRestoration?
        /// 新查询替换整个列表时递增；滚动区据此重建身份。
        var scrollEpoch = 0
        /// 只为一次成功拖放的列表发布启用短位移动画，by AI.Coding。
        var reorderRevision = 0
    }
    @Published private(set) var snapshot = Snapshot()
    let footerState = HistoryFooterState()
    let queryStatus = HistoryQueryStatus()
    private var pending: Snapshot?
    var current: Snapshot { pending ?? snapshot }

    func replace(_ id: ClipID?) {
        self[\.selectionOrder] = id.map { [$0] } ?? []
    }
    func toggle(_ id: ClipID) -> Bool {
        if let index = current.selectionOrder.firstIndex(of: id) {
            self[\.selectionOrder].remove(at: index)
            return false
        }
        self[\.selectionOrder].append(id)
        return true
    }
    func append(contentsOf ids: [ClipID]) {
        var seen = current.selectedIDs
        self[\.selectionOrder].append(contentsOf: ids.filter { seen.insert($0).inserted })
    }
    func remove(_ ids: Set<ClipID>) {
        guard !ids.isEmpty else { return }
        self[\.selectionOrder].removeAll(where: ids.contains)
    }
    func retain(_ ids: Set<ClipID>) {
        self[\.selectionOrder].removeAll { !ids.contains($0) }
    }
    /// 选择元数据只有底栏消费，不让异步元数据结果重新计算整条历史，by AI.Coding。
    var selectedMetadata: ClipMetadata? {
        didSet {
            if pending == nil, selectedMetadata != oldValue {
                footerState.update(from: snapshot, metadata: selectedMetadata)
            }
        }
    }
    /// 同步修改累积在一个快照里，观察者只收到完成后的列表、游标与选择，by AI.Coding。
    func update(_ body: () -> Void) {
        if pending != nil { body(); return }
        pending = snapshot; body()
        let value = pending!; pending = nil
        if value != snapshot { snapshot = value }
        footerState.update(from: value, metadata: selectedMetadata)
    }
    subscript<Value: Equatable>(_ key: WritableKeyPath<Snapshot, Value>) -> Value {
        get { current[keyPath: key] }
        set {
            if pending != nil { pending![keyPath: key] = newValue }
            else if snapshot[keyPath: key] != newValue {
                var value = snapshot; value[keyPath: key] = newValue
                snapshot = value; footerState.update(from: value, metadata: selectedMetadata)
            }
        }
    }
}
