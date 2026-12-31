// 历史管理窗口自有查询、页码与选择；写入复用面板的预览→确认→提交，存储事件驱动刷新，by AI.Coding。
import AppKit
import Combine
import LocalClipCore

@MainActor final class HistoryManagerModel: ObservableObject {
    enum Scope: Hashable { case all, favorites, kind(ClipKind), category(String) }
    /// 只保存约定的轻量条件，页码、多选、滚动和预览不跨窗口恢复。
    struct BrowsingState { var scope: Scope; var literal: String; var sort: HistorySortOrder }
    var browsingState: BrowsingState { .init(scope: scope, literal: literal, sort: sort) }
    /// 已删除分类退回全部，避免恢复到永远空白的失效范围。
    func restoreBrowsing(_ state: BrowsingState) {
        if case .category(let id) = state.scope, !history.categories.contains(where: { $0.id == id }) { scope = .all }
        else { scope = state.scope }
        literal = state.literal; sort = state.sort
    }
    enum TimeRange: String, CaseIterable, Identifiable {
        case all = "全部", today = "今天", week = "近 7 天", month = "近 30 天"
        var id: Self { self }
    }
    struct Toast: Equatable { var id = UUID(); var text: String; var undo = false; var failed = false }
    enum Read: Equatable { case search, memberships, sources, offset, retained, detail }
    static let pageSizes = [25, 50, 100]

    let history: HistoryViewModel
    private var store: HistoryStore { history.store }
    private var clock: any ClipClock { history.previewClock }

    @Published var scope = Scope.all { didSet { if scope != oldValue { filtersChanged() } } }
    @Published var literal = "" { didSet { if literal != oldValue { filtersChanged(debounce: true) } } }
    @Published var time = TimeRange.all { didSet { if time != oldValue { filtersChanged() } } }
    /// 来源 bundle ID；空字符串表示未知来源，nil 不限。
    @Published var source: String? { didSet { if source != oldValue { filtersChanged() } } }
    @Published var sort = HistorySortOrder.recentDesc { didSet { if sort != oldValue { filtersChanged() } } }
    /// 表头直接投影菜单选择，切到次数或手动排序即清除时间箭头。
    var tableSortOrder: [KeyPathComparator<ClipSummary>] {
        get {
            guard sort == .recentAsc || sort == .recentDesc else { return [] }
            return [KeyPathComparator(\ClipSummary.lastCopiedAt, order: sort == .recentAsc ? .forward : .reverse)]
        }
        set {
            guard let first = newValue.first else { return }
            sort = first.order == .forward ? .recentAsc : .recentDesc
        }
    }
    @Published var pageSize = 50 { didSet { if pageSize != oldValue { filtersChanged() } } }
    @Published private(set) var page = 0
    @Published private(set) var rows: [ClipSummary] = []
    @Published private(set) var revealAnchor: ClipID?
    @Published private(set) var total = 0
    /// 翻页和全选沿用屏幕上的查询及相对日期基准，避免临界记录在同一轮浏览中出入集合。
    private struct PublishedSearch {
        let request: SearchRequest
        let now: Instant
        let revision: Int64
        let derivedGeneration: Int64
        let validity: SearchValidity
        var retainedPage = false
    }
    private var publishedSearch: PublishedSearch?
    @Published private(set) var memberships: [ClipID: Set<String>] = [:]
    @Published private(set) var membershipsFailed = false
    @Published private(set) var sources: [SourceAttribution] = []
    /// 换条件/翻页/重试：清空旧结果等待；同条件后台刷新：保留内容；失败与二者分开，by AI.Coding。
    @Published private(set) var loading = false
    @Published private(set) var refreshing = false
    @Published private(set) var failed = false
    /// app:/in: 等条件无法解析时不执行查询，列出原因，by AI.Coding。
    @Published private(set) var queryProblems: [String] = []
    /// 全选时表格投影为本页全部。改选总是退回页内，即使与全选前的旧集合相同。
    private enum Selection { case page(Set<ClipID>), all([ClipID]) }
    @Published private var selected = Selection.page([])
    var selection: Set<ClipID> {
        get {
            if case .page(let ids) = selected { return ids }
            return Set(rows.map(\.id))
        }
        set {
            if case .page(let ids) = selected, ids == newValue, !selectingAll { return }
            if case .all = selected {
                allSummary = .init(); allMemberships = [:]; allFavorites = []; allFingerprints = [:]
                allMatchingValidity = nil; selectAllID = nil
            }
            selected = .page(newValue)
            selectionChanged()
        }
    }
    private(set) var allMatching: [ClipID]? {
        get { if case .all(let ids) = selected { return ids }; return nil }
        set {
            if let newValue {
                closeQuickLook(); detailTask?.cancel(); detail = nil; detailFailed = false
                selected = .all(newValue)
            } else if case .all = selected { selection = [] }
        }
    }
    /// 跨页目标的汇总与分类归属；批量分类菜单与检查器汇总按完整集合显示，by AI.Coding。
    private var allSummary = SelectionSummary()
    private var allMemberships: [ClipID: Set<String>] = [:]
    private var allFavorites: Set<ClipID> = []
    private var allFingerprints: [ClipID: String] = [:]
    private var allMatchingValidity: SearchValidity?
    /// 本次“选择全部”的身份；界面入口随目标一起捕获，全选作废后旧回调凭它被拒绝，by AI.Coding。
    private(set) var selectAllID: UUID?
    @Published private(set) var selectingAll = false
    @Published private(set) var detail: ClipDetailContent?
    @Published private(set) var detailFailed = false
    @Published var editor: ClipContentEditorState?
    @Published var toast: Toast?
    @Published var canUndo = false
    /// 分类草稿属于管理窗口；不得借用底栏弹层，否则隐藏面板会抢走编辑入口。
    @Published private(set) var categoryBeingEdited: ClipCategory?
    @Published var categoryEditorShown = false
    @Published var categoryName = ""
    @Published var categoryColor = ""
    @Published private(set) var categoryError = ""
    @Published private(set) var savingCategory = false
    private let categoryDraftID = UUID()
    /// 侧栏与检查器会因筛选或布局变化重建，草稿由窗口持有。
    struct NewCategoryDraft {
        var shown = false, saving = false
        var initialColor = ""
        var name = "", color = "", error = ""
    }
    @Published var newCategory = NewCategoryDraft()
    private let newCategoryDraftID = UUID()
    let names = NameEdits()
    private let namesDraftID = UUID()
    /// 由宿主在面板中定位记录。
    var locate: ((ClipID) -> Void)?
    /// 右击记录决定定位页，原选区仅决定本页要勾选的记录。
    private var pendingReveal: (anchor: ClipID, ids: Set<ClipID>)?
    private var loadTask: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?
    private var visibilityDeadline: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var subscription: Task<Void, Never>?
    private var selectAllTask: Task<Void, Never>?
    #if DEBUG
    /// 测试等待被取消的收集任务自身结束。
    var selectAllTaskForTesting: Task<Void, Never>? { selectAllTask }
    #endif
    /// 写入在途时忽略重复操作，连按⌫不会对同一批再次预览提交，by AI.Coding。
    private var changing = false
    /// 预览确认尚在途时保留所属窗口，避免出现脱离原窗口的迟到确认。
    var surfaceOperationPending: Bool {
        changing || editor?.saving == true || savingCategory || newCategory.saving ||
            names.drafts.values.contains { !$0.pending.isEmpty }
    }
    /// 来源列表只在出现未知来源后重读，不在每次采集时全库扫描；scannedFor 防止同一条件反复重读，by AI.Coding。
    private var sourcesStale = true
    private var scannedFor: String?
    #if DEBUG
    private(set) var detailLoads = 0
    /// 测试在存储读取前插入屏障或写入。
    var readHook: ((Read, SearchRequest?) async throws -> Void)?
    #endif

    private let quickPreview: any ClipPreviewPresenting
    private var previewTask: Task<Void, Never>?
    private var previewID = UUID()
    private var quickPreviewSummary: ClipSummary?
    private(set) var previewFollowsSelection = false
    private var previewSettings: AnyCancellable?
    /// 隐藏时释放详情与所有操作目标。仅保留当前单行的身份，取消隐藏后可继续浏览。
    private var hiddenRow: (id: ClipID, fingerprint: String, query: String)?
    var previewParent: (() -> NSWindow?)?
    /// 每个窗口独立持有预览状态，不能借用底部卡片的选择或要求底部面板保持可见。
    init(history: HistoryViewModel, preview: any ClipPreviewPresenting = QuickPreview()) {
        self.history = history; self.quickPreview = preview
        if let native = preview as? QuickPreview {
            native.onPin = { [weak history] id in history?.pinClip(id) }
        }
    }
    /// 空格只对可独立预览的图片/文件生效，重复按键不会反复开关；正文继续在检查器显示。
    @discardableResult func toggleQuickLook() -> Bool {
        if previewTask != nil || quickPreview.isVisible { closeQuickLook(); return true }
        guard let row = selectedRow, row.kind == .image || row.kind == .file, history.canDisplayContents else { return false }
        previewFollowsSelection = true; loadQuickLook(row.id); return true
    }
    /// 右键菜单与检查器按钮沿用卡片的显式预览语义：先选中目标再打开，不误关已有预览。
    func preview(_ id: ClipID) {
        guard history.canDisplayContents, let row = rows.first(where: { $0.id == id }), row.kind == .image || row.kind == .file else { return }
        closeQuickLook(); selection = [id]
        previewFollowsSelection = true; loadQuickLook(id)
    }
    /// 取消在途请求并收回预览，不影响检查器选择。
    func closeQuickLook() {
        previewTask?.cancel(); previewTask = nil; previewID = UUID()
        quickPreviewSummary = nil
        previewFollowsSelection = false; quickPreview.close()
    }
    /// 与卡片一致：按需读原件，呈现前复查选择、内容指纹及隐藏策略，过期请求绝不弹窗。
    private func loadQuickLook(_ id: ClipID) {
        previewTask?.cancel(); previewID = UUID()
        let generation = previewID
        previewTask = Task {
            do {
                let value = try await store.detail(id: id, at: clock.now())
                let items = await QuickPreview.loadItems(value)
                let latest = try await store.metadata(id: id, at: clock.now())
                let settings = try await store.settings()
                guard !Task.isCancelled, generation == previewID else { return }
                previewTask = nil
                guard isUnexpired(latest.summary), isUnexpired(value.summary) else { closeQuickLook(); revalidateVisibleContent(); return }
                guard history.canDisplayContents, !settings.hideContents, let selectedRow, selectedRow.id == id,
                      latest.summary.outputFingerprint == value.summary.outputFingerprint,
                      selectedRow.outputFingerprint == value.summary.outputFingerprint else { closeQuickLook(); return }
                if selectedRow.kind == .file {
                    let key = FileDetailStatus.Key(value.summary)
                    guard key == FileDetailStatus.Key(latest.summary), key == FileDetailStatus.Key(selectedRow) else {
                        closeQuickLook(); return
                    }
                }
                guard !items.isEmpty else { closeQuickLook(); show("图片预览不可用：数据无法解码或超过40MP，原始数据已保留", failed: true); return }
                // 等待数据库期间共享策略可能已经收紧，不能用旧快照覆盖刚生效的隐藏共享状态。
                quickPreviewSummary = latest.summary
                quickPreview.show(items, clipID: id, parent: previewParent?(), excludeFromSharing: history.settings.excludeFromSharing || settings.excludeFromSharing)
                scheduleVisibilityDeadline()
            } catch {
                guard !Task.isCancelled, generation == previewID else { return }
                closeQuickLook(); show("预览不可用，记录已变化", failed: true)
            }
        }
    }

    var pageCount: Int { max(1, (total + pageSize - 1) / pageSize) }
    var hasFilters: Bool { time != .all || source != nil }
    /// 批量操作作用于“选择全部”或本页选择，按表格顺序。
    var targetIDs: [ClipID] { allMatching ?? rows.map(\.id).filter(selection.contains) }
    var selectedRow: ClipSummary? { selection.count == 1 && allMatching == nil ? rows.first { selection.contains($0.id) } : nil }
    /// 多选检查器汇总：本页选择按当前行统计，跨页全选用收集时同步统计的结果，不另行查询，by AI.Coding。
    var selectionSummary: SelectionSummary {
        if allMatching != nil { return allSummary }
        var summary = SelectionSummary()
        for row in rows where selection.contains(row.id) { summary.add(row, categories: memberships[row.id] ?? []) }
        return summary
    }
    func categoryIDs(of id: ClipID) -> Set<String> { allMemberships[id] ?? memberships[id] ?? [] }
    /// 内容隐藏时收起编辑附页但保留草稿，重新显示后继续编辑，by AI.Coding。
    var editorPresented: Bool { editor != nil && history.canDisplayContents }
    var rangeText: String {
        if loading { return "正在加载…" }
        if publishedSearch?.retainedPage == true { return "已保留本页 \(rows.count) 条，共 \(total) 条" }
        return rows.isEmpty ? "共 \(total) 条" : "\(page * pageSize + 1)–\(page * pageSize + rows.count)，共 \(total) 条"
    }

    /// 窗口打开时开始订阅；关闭时停止，不在后台持续查询。
    func start() {
        guard subscription == nil else { return }
        // 使用通知携带的新设置，不在Published的willSet阶段回读旧值；隐藏立即取消待弹出的预览。
        previewSettings = history.$settings.sink { [weak self] settings in
            guard let self else { return }
            self.quickPreview.setSharing(excluded: settings.excludeFromSharing)
            if settings.hideContents {
                if let row = self.selectedRow, let fingerprint = row.outputFingerprint,
                   let query = self.publishedSearch?.request.signature, self.allMatching == nil, !self.selectingAll {
                    self.hiddenRow = (row.id, fingerprint, query)
                }
                self.closeQuickLook(); self.pendingReveal = nil; self.clearSelection()
            } else if let previous = self.hiddenRow {
                self.hiddenRow = nil
                if self.selection.isEmpty, self.publishedSearch?.request.signature == previous.query,
                   self.rows.contains(where: { $0.id == previous.id && $0.outputFingerprint == previous.fingerprint }) {
                    self.selection = [previous.id]
                }
            }
            self.revalidateVisibleContent(retentionDays: settings.retentionDays)
        }
        history.onCaptureSource = { [weak self] source in
            guard let self, !self.sources.contains(where: { $0.bundleID == source.bundleID }) else { return }
            self.sourcesStale = true
        }
        // 新的图片命中可能把检查器所指记录挤到下一页，刷完当前页再按需定位。
        history.onImageTextIndexed = { [weak self] in
            guard let self, !self.literal.isEmpty,
                  !self.request(offset: 0, pageSize: 1).literal.isEmpty else { return }
            if (self.publishedSearch?.derivedGeneration ?? 0) != 0 {
                self.expireSelectAll("历史已变化，已取消全选，请重新选择")
            }
            self.reload(background: true)
        }
        reload()
        subscription = Task { [weak self] in
            guard let store = self?.store else { return }
            let stream = await store.events()
            // 启动即读取真实撤销状态，重开窗口仍可撤销有效期内的删除，by AI.Coding。
            let undo = await store.undoAvailable()
            self?.canUndo = undo
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                switch event {
                // 连续采集合并为一次刷新，by AI.Coding。
                case .changed:
                    // 跨页全选立即作废，不等防抖刷新，by AI.Coding。
                    self.expireSelectAll("历史已变化，已取消全选，请重新选择")
                    // app: 按来源列表解析；删除或撤销可使来源消失或恢复，变更后重读，不沿用旧歧义或旧唯一匹配。
                    // ponytail: 使用 app: 时每次变更都全库扫描来源，规模变大时改为按版本或删除事件失效。
                    if self.usesSourceCondition { self.sourcesStale = true }
                    self.reload(debounce: true, background: true); self.canUndo = await self.store.undoAvailable()
                case .settings: self.reload(debounce: true, background: true); self.canUndo = await self.store.undoAvailable()
                default: break
                }
            }
        }
    }
    /// 关闭窗口同步撤销历史与图片索引监听，不在后台继续刷新。
    func stop() {
        history.surfaceEdits.remove(namesDraftID); history.surfaceEdits.remove(newCategoryDraftID)
        names.drafts.removeAll(); newCategory = .init()
        history.onImageTextIndexed = nil
        closeQuickLook(); previewSettings?.cancel(); previewSettings = nil
        subscription?.cancel(); subscription = nil; history.onCaptureSource = nil
        loadTask?.cancel(); loadTask = nil; detailTask?.cancel(); detailTask = nil; toastTask?.cancel(); toastTask = nil; clearSelection(); pendingReveal = nil
        visibilityDeadline?.cancel(); visibilityDeadline = nil
        hiddenRow = nil; publishedSearch = nil; redrawRevealAnchor(nil); rows = []; detail = nil; memberships = [:]; editor = nil
    }
    /// 显示指定记录：清除筛选回到全部历史，跳到记录所在页后选中。
    func reveal(_ ids: [ClipID], anchor: ClipID? = nil) {
        literal = ""; time = .all; source = nil; scope = .all; sort = .recentDesc
        // 条件复位会清除旧的待显示记录，之后再登记本次目标；用户随后换条件或翻页即放弃定位。
        if history.canDisplayContents, let anchor = anchor ?? ids.first {
            pendingReveal = (anchor, Set(ids).union([anchor]))
        } else { pendingReveal = nil }
        publishedSearch = nil; page = 0; redrawRevealAnchor(nil); clearSelection(); reload()
    }
    /// 必须先验证正页码再减一，避免粘贴 Int.min 导致算术溢出。
    static func pageIndex(_ input: String) -> Int? {
        guard let value = Int(input.trimmingCharacters(in: .whitespacesAndNewlines)), value > 0 else { return nil }
        return value - 1
    }
    func go(toPage value: Int) {
        let target = min(max(0, value), pageCount - 1)
        guard target != page else { return }
        page = target; pendingReveal = nil; redrawRevealAnchor(nil); clearSelection(); reload()
    }
    func clearFilters() { time = .all; source = nil }
    private func filtersChanged(debounce: Bool = false) {
        publishedSearch = nil; page = 0; pendingReveal = nil; redrawRevealAnchor(nil); clearSelection(); reload(debounce: debounce)
    }

    func request(offset: Int, pageSize: Int, at reference: Instant? = nil) -> SearchRequest {
        let now = reference ?? publishedSearch?.now ?? clock.now()
        let parsed = SearchQueryParser.parse(literal, sources: sources, categories: history.categories, now: now)
        var request = SearchRequest(parsed.literal, favorites: parsed.favorites || scope == .favorites, pageSize: pageSize, sourceBundleID: parsed.sourceBundleID ?? source, sort: sort)
        request.prefersCategoryPosition = false
        if case .kind(let kind) = scope { request.kind = kind }
        if let kind = parsed.kind { request.kind = kind }
        if case .category(let id) = scope { request.categoryIDs = [id] }
        if !parsed.categoryIDs.isEmpty { request.categoryIDs = parsed.categoryIDs }
        request.from = parsed.from ?? Self.start(of: time, now: now)
        request.until = parsed.until
        request.offset = offset
        return request
    }
    static func start(of range: TimeRange, now: Instant) -> Instant? {
        let day: Int64 = 86_400_000
        switch range {
        case .all: return nil
        case .today: return Int64(Calendar.current.startOfDay(for: Date(timeIntervalSince1970: Double(now) / 1000)).timeIntervalSince1970 * 1000)
        case .week: return now - 7 * day
        case .month: return now - 30 * day
        }
    }

    /// 存储单页上限50；每页100时取两次。页码越界（删除末页后）回到最后一页。
    /// background 为同条件的事件刷新：保留现有内容；其余加载先清空旧结果，旧行不冒充新条件的结果，by AI.Coding。
    func reload(debounce: Bool = false, attempt: Int = 0, background: Bool = false, anchorPage: Int? = nil) {
        loadTask?.cancel()
        // 只在跳到定位页时固定目标。普通刷新按最后一次异步读取结束时的选择决定是否定位。
        let anchor = anchorPage == nil ? nil : selectedRow?.id
        if background { refreshing = !loading }
        else { rows = []; memberships = [:]; loading = true; refreshing = false; failed = false }
        loadTask = Task { [weak self] in
            guard let self else { return }
            if debounce { do { try await Task.sleep(for: .milliseconds(150)) } catch { return } }
            let size = self.pageSize
            let now = self.publishedSearch?.now ?? self.clock.now()
            do {
                let problems = await self.conditionProblems()
                try Task.checkCancellation()
                self.queryProblems = problems
                guard problems.isEmpty else { self.publish([], total: 0, memberships: [:], search: nil); return }
                // 待显示记录只定位右击锚点，原批量选区的大小不增加定位查询。
                let reveal = self.pendingReveal
                var revealPage: Int?
                if let reveal {
                    let probe = self.request(offset: 0, pageSize: 1, at: now)
                    let offset = try await self.read(.offset, probe) { try await self.store.firstOffset(of: [reveal.anchor], in: probe) }
                    try Task.checkCancellation()
                    revealPage = offset.map { $0 / size }
                }
                let requestedPage = revealPage ?? anchorPage ?? self.page
                var first = self.request(offset: requestedPage * size, pageSize: min(50, size), at: now); first.countTotal = true
                let head = try await self.search(first)
                guard let validity = head.validity else { throw StoreError.invalidCursor }
                var items = head.items
                // 第二段沿用首段游标；期间有写入（revision）或图片文字索引更新（派生代次）则有界重取整页，不发布混合结果，by AI.Coding。
                if size > 50, let next = head.next {
                    var rest = first; rest.countTotal = false; rest.cursor = next; rest.pageSize = size - 50
                    do {
                        let tail = try await self.search(rest)
                        guard tail.derivedGeneration == head.derivedGeneration else { throw StoreError.invalidCursor }
                        items += tail.items
                    } catch StoreError.invalidCursor {
                        guard !Task.isCancelled else { return }
                        if attempt < 3 { self.reload(attempt: attempt + 1, background: background, anchorPage: anchorPage) }
                        else { self.loadFailed(); self.show("记录持续变化，请稍后重试", failed: true) }
                        return
                    }
                }
                let total = head.total ?? items.count
                try Task.checkCancellation()
                if items.isEmpty, requestedPage > 0, anchorPage == nil, reveal == nil {
                    self.page = max(0, (total - 1) / size); self.reload(background: background); return
                }
                let ids = items.map(\.id)
                let memberships = try await self.readMemberships(ids)
                try await self.validatePage(validity)
                let search = PublishedSearch(request: first, now: now, revision: head.revision,
                                             derivedGeneration: head.derivedGeneration, validity: validity)
                if let reveal {
                    // 锚点在定位和摘要查询之间移动时重新定位，不能误选一页无关记录。
                    if revealPage != nil, !ids.contains(reveal.anchor) { throw StoreError.stalePreview }
                    self.page = requestedPage
                } else if let anchorPage {
                    // 定位期间改选或清空时，留在原页。用户主动翻页和换条件会直接取消本次任务。
                    guard let anchor, self.selectedRow?.id == anchor, ids.contains(anchor) else { throw StoreError.stalePreview }
                    self.page = anchorPage
                } else if background, self.allMatching == nil, !self.selectingAll,
                          !self.selection.isSubset(of: ids) {
                    if let selected = self.selectedRow?.id {
                        let position = try await self.read(.offset, first) { try await self.store.summaryOffset(of: selected, in: first) }
                        try Task.checkCancellation()
                        guard self.selectedRow?.id == selected else { throw StoreError.stalePreview }
                        if let position {
                            guard attempt < 3, position / size != requestedPage else { throw StoreError.stalePreview }
                            self.reload(attempt: attempt + 1, background: true, anchorPage: position / size)
                            return
                        }
                    } else if self.selection.count > 1, try await self.retainSelectionPage(search, total: total) {
                        return
                    }
                    // 定位可能挂起；继续显示原查询页前再次验证首段身份。
                    try await self.validatePage(validity)
                }
                self.publish(items, total: total, memberships: memberships, search: search)
            } catch is CancellationError {
            } catch StoreError.stalePreview {
                guard !Task.isCancelled else { return }
                if attempt < 3 { self.reload(attempt: attempt + 1, background: background) }
                else { self.loadFailed(); self.show("记录持续变化，请稍后重试", failed: true) }
            } catch StoreError.invalidCursor where attempt < 3 {
                guard !Task.isCancelled else { return }
                self.reload(attempt: attempt + 1, background: background, anchorPage: anchorPage)
            } catch StoreError.invalidCursor where self.page > 0 && self.pendingReveal == nil {
                // 浏览路径越界会报错；先取总数再落到最后一页。
                var probe = self.request(offset: 0, pageSize: 1, at: now); probe.countTotal = true
                let total = (try? await self.search(probe).total) ?? 0
                guard !Task.isCancelled else { return }
                let lastPage = max(0, (total - 1) / size)
                if lastPage < self.page { self.page = lastPage; self.reload(background: background) }
                else { self.loadFailed() }
            } catch is MembershipReadFailure {
                guard !Task.isCancelled else { return }
                self.membershipsFailed = true
                self.loadFailed()
            } catch is SearchSnapshotChanged {
                guard !Task.isCancelled else { return }
                self.loadFailed(); self.show("记录持续变化，请稍后重试", failed: true)
            } catch {
                // 已被新查询取代的任务不能把失败状态写到新状态上，by AI.Coding。
                guard !Task.isCancelled else { return }
                self.loadFailed()
            }
        }
    }
    /// 新命中可能把多选分散到两页。保留这一页的记录身份，按最新版本重读，避免静默缩小批量目标。
    private func retainSelectionPage(_ search: PublishedSearch, total: Int) async throws -> Bool {
        let original = selection, pageIDs = Set(rows.map(\.id))
        let retained = try await read(.retained, search.request) { try await store.retainedPageSummaries(pageIDs, in: search.request) }
        try Task.checkCancellation()
        guard retained.revision == search.revision, retained.derivedGeneration == search.derivedGeneration,
              selection == original, allMatching == nil, !selectingAll else { throw StoreError.stalePreview }
        let ids = retained.items.map(\.id)
        guard original.isSubset(of: ids) else { return false }
        let links = try await readMemberships(ids)
        try await validatePage(search.validity)
        guard selection == original, allMatching == nil, !selectingAll else { throw StoreError.stalePreview }
        var displayed = search
        displayed.retainedPage = true
        if publishedSearch?.retainedPage != true { show("新结果已跨页，暂时保留本页。取消多选后更新。") }
        publish(retained.items, total: total, memberships: links, search: displayed)
        return true
    }
    /// 读取失败后重试：无内容时进入加载，有同条件旧内容时保留并显示刷新中，by AI.Coding。
    func retry() { failed = false; reload(background: !rows.isEmpty) }
    private func loadFailed() { failed = true; loading = false; refreshing = false }
    private struct MembershipReadFailure: Error {}
    /// 归属读取失败保留整份旧结果；只有成功读取才允许把缺失的键解释为未分类。
    private func readMemberships(_ ids: [ClipID]) async throws -> [ClipID: Set<String>] {
        do { return try await read(.memberships, nil) { try await store.categoryMemberships(ids) } }
        catch is CancellationError { throw CancellationError() }
        catch { throw MembershipReadFailure() }
    }
    /// 分类归属读取后复核首段的版本和有效期，避免把过时结果发布到表格。
    private func validatePage(_ validity: SearchValidity) async throws {
        try await store.validateSearchValidity(validity)
        try Task.checkCancellation()
        guard validity.contains(clock.now()) else { throw StoreError.invalidCursor }
    }
    private func read<T: Sendable>(_ kind: Read, _ request: SearchRequest?, _ body: () async throws -> T) async throws -> T {
        #if DEBUG
        try await readHook?(kind, request)
        #endif
        return try await body()
    }
    /// 管理表不展示命中上下文，翻页只取摘要，打开检查器再读正文。
    private func search(_ request: SearchRequest) async throws -> SearchPage {
        try await read(.search, request) { try await store.searchSummaries(request) }
    }
    /// 出现新来源后重读来源；条件仍无法解析时按当前输入重读一次来源与分类，仍不行则返回原因，不退化为全库查询，by AI.Coding。
    private func conditionProblems() async -> [String] {
        var scanned = false
        if sourcesStale, let value = try? await read(.sources, nil, { try await store.sources() }) { sources = value; sourcesStale = false; scanned = true }
        var problems = blockingProblems()
        if !problems.isEmpty, !scanned, scannedFor != literal {
            scannedFor = literal
            if let value = try? await read(.sources, nil, { try await store.sources() }) { sources = value; sourcesStale = false }
            await history.reloadCategories()
            problems = blockingProblems()
        }
        return problems
    }
    private var usesSourceCondition: Bool {
        let parsed = SearchQueryParser.parse(literal, sources: sources, categories: history.categories, now: clock.now())
        return parsed.sourceBundleID != nil || parsed.problems.contains { $0.contains("来源") }
    }
    /// 引号未闭合只是按字面检索的提示；来源、分类无法解析才阻止查询。
    func blockingProblems() -> [String] {
        SearchQueryParser.parse(literal, sources: sources, categories: history.categories, now: clock.now()).blockingProblems
    }
    private func publish(_ items: [ClipSummary], total: Int, memberships: [ClipID: Set<String>], search: PublishedSearch?) {
        if selectingAll || allMatching != nil,
           publishedSearch?.revision != search?.revision || publishedSearch?.derivedGeneration != search?.derivedGeneration ||
           publishedSearch?.request.signature != search?.request.signature || self.total != total || rows.map(\.id) != items.map(\.id) {
            expireSelectAll("历史已变化，已取消全选，请重新选择")
        }
        publishedSearch = search
        names.reconcile(items)
        rows = items; self.total = total; self.memberships = memberships
        membershipsFailed = false; failed = false; loading = false; refreshing = false
        scheduleVisibilityDeadline()
        let visible = Set(items.map(\.id))
        if let reveal = pendingReveal {
            pendingReveal = nil
            guard visible.contains(reveal.anchor) else { show("记录已删除或已过期", failed: true); return }
            let found = reveal.ids.intersection(visible)
            selection = found
            redrawRevealAnchor(reveal.anchor)
            let omitted = reveal.ids.count - found.count
            if omitted > 0 { show("已选本页 \(found.count) 条，另有 \(omitted) 条未在本页选择") }
            return
        }
        if allMatching == nil, !selection.isSubset(of: visible) { cancelChangedPageSelection() }
        else if selection.count == 1, !detailIsCurrent { loadDetail() }
    }
    private func redrawRevealAnchor(_ id: ClipID?) {
        if revealAnchor != id { revealAnchor = id }
    }
    /// 表格收到本页行后才滚动；新翻页、查询或选择会取消旧定位。
    func scrollToRevealAnchor(in table: NSTableView) {
        guard let anchor = revealAnchor else { return }
        Task { [weak self, weak table] in
            guard let self, let table, revealAnchor == anchor, table.numberOfRows == rows.count,
                  let index = rows.firstIndex(where: { $0.id == anchor }) else { return }
            redrawRevealAnchor(nil)
            table.scrollRowToVisible(index)
        }
    }
    /// 单条失效也取消整批选择，避免用户随后只对剩余记录执行原定批量操作。
    private func cancelChangedPageSelection() {
        let count = selection.count
        clearSelection()
        show("所选记录已变化，已取消 \(count) 条选择，请重新选择", failed: true)
    }
    /// 到期即撤下普通记录和检查器，更新总数和页码由后续完整查询负责。
    func revalidateVisibleContent(retentionDays: Int? = nil) {
        guard let search = publishedSearch else { return }
        let days = retentionDays ?? search.validity.retentionDays
        let at = clock.now()
        let expired = Set(rows.filter { !isUnexpired($0, at: at, retentionDays: days) }.map(\.id))
        let detailExpired = detail.map { !isUnexpired($0.detail.summary, at: at, retentionDays: days) } ?? false
        let previewExpired = quickPreviewSummary.map { !isUnexpired($0, at: at, retentionDays: days) } ?? false
        guard days != search.validity.retentionDays || !search.validity.contains(at) || !expired.isEmpty || detailExpired || previewExpired else {
            scheduleVisibilityDeadline(); return
        }
        // 先使旧操作身份失效，再去掉行；在途详情、预览及迟到回调均不再持有已过期选择。
        expireSelectAll("历史已变化，已取消全选，请重新选择")
        if !selection.isDisjoint(with: expired) { cancelChangedPageSelection() }
        if !expired.isEmpty {
            rows.removeAll { expired.contains($0.id) }
            for id in expired { memberships[id] = nil }
        }
        if detailExpired {
            detailTask?.cancel(); detail = nil; detailFailed = false
        }
        if previewExpired { closeQuickLook() }
        // 查询快照的第一次全局截止已处理。即使后台重读失败，留在屏幕上的内容仍按自己的截止撤下。
        scheduleVisibilityDeadline(retentionDays: days, includeQueryDeadline: false)
        reload(background: true)
    }
    private func scheduleVisibilityDeadline(retentionDays: Int? = nil, includeQueryDeadline: Bool = true) {
        visibilityDeadline?.cancel(); visibilityDeadline = nil
        guard let validity = publishedSearch?.validity else { return }
        let days = retentionDays ?? validity.retentionDays
        let at = clock.now()
        var deadlines = rows.compactMap { expiration(of: $0, retentionDays: days) }
        if let detail, let expiry = expiration(of: detail.detail.summary, retentionDays: days) { deadlines.append(expiry) }
        if let quickPreviewSummary, let expiry = expiration(of: quickPreviewSummary, retentionDays: days) { deadlines.append(expiry) }
        if includeQueryDeadline, let expiry = validity.expiresAt { deadlines.append(expiry) }
        guard let deadline = deadlines.min() else { return }
        let (delay, overflow) = deadline.subtractingReportingOverflow(at)
        let milliseconds = deadline <= at ? 0 : (overflow ? Int64.max : delay)
        visibilityDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(milliseconds)) } catch { return }
            guard let self else { return }
            if clock.now() < deadline { scheduleVisibilityDeadline(retentionDays: days, includeQueryDeadline: includeQueryDeadline) }
            else { revalidateVisibleContent(retentionDays: days) }
        }
    }
    private func expiration(of row: ClipSummary, retentionDays: Int) -> Instant? {
        guard retentionDays > 0, !row.isProtected else { return nil }
        let (deadline, overflow) = row.retentionAnchor.addingReportingOverflow(Int64(retentionDays) * dayMS)
        return overflow ? nil : deadline
    }
    private func isUnexpired(_ row: ClipSummary, at: Instant? = nil, retentionDays: Int? = nil) -> Bool {
        let days = retentionDays ?? history.settings.retentionDays
        guard days > 0, !row.isProtected else { return true }
        let (cutoff, belowRange) = (at ?? clock.now()).subtractingReportingOverflow(Int64(days) * dayMS)
        return belowRange || row.retentionAnchor > cutoff
    }
    /// 只在详情所示字段变化时重读完整内容，频繁采集不反复解析正文与原图，by AI.Coding。
    private var detailIsCurrent: Bool {
        guard let row = selectedRow, let current = detail?.detail else { return false }
        return current.summary.id == row.id && current.summary.outputFingerprint == row.outputFingerprint
            && current.summary.copyCount == row.copyCount && current.summary.lastCopiedAt == row.lastCopiedAt
            && current.categoryIDs == memberships[row.id] ?? []
    }

    /// 跨页收集当前条件下所有记录ID；条件、页码或选择变化即取消，过期结果不会套到新查询上，by AI.Coding。
    func selectAllMatching() {
        guard history.canDisplayContents else { return }
        cancelSelectAll()
        guard blockingProblems().isEmpty else { show("条件未生效，无法选择全部", failed: true); return }
        guard !membershipsFailed else { show("分类读取失败，请重试后再选择全部", failed: true); return }
        guard !loading, !rows.isEmpty, let displayed = publishedSearch else { return }
        var base = displayed.request
        base.offset = 0; base.pageSize = 50; base.countTotal = false
        selectingAll = true
        selectAllTask = Task {
            var ids: [ClipID] = [], summary = SelectionSummary(), memberships: [ClipID: Set<String>] = [:], favorites: Set<ClipID> = []
            var fingerprints: [ClipID: String] = [:]
            do {
                // 只计算一次排名。每批让出主线程，同时允许新复制和用户取消中断收集。
                let snapshot = try await read(.search, base) { try await store.selectionSnapshot(base) }
                try Task.checkCancellation()
                guard snapshot.revision == displayed.revision else { throw StoreError.stalePreview }
                // 到期可改变可见集合而不推进版本，连同总数、页内顺序一并核对。
                guard displayed.validity.contains(clock.now()), snapshot.derivedGeneration == displayed.derivedGeneration,
                      snapshot.validity.signature == displayed.validity.signature, snapshot.rows.count == total else { throw StoreError.invalidCursor }
                let visible = rows.map(\.id)
                if displayed.retainedPage {
                    let pageIDs = Set(visible)
                    guard snapshot.rows.lazy.map(\.id).filter(pageIDs.contains).elementsEqual(visible) else { throw StoreError.invalidCursor }
                } else if !snapshot.rows.dropFirst(displayed.request.offset).prefix(rows.count).map(\.id).elementsEqual(visible) {
                    throw StoreError.invalidCursor
                }
                ids.reserveCapacity(snapshot.rows.count)
                fingerprints.reserveCapacity(snapshot.rows.count)
                for begin in stride(from: 0, to: snapshot.rows.count, by: 50) {
                    try Task.checkCancellation()
                    let batch = snapshot.rows[begin..<min(begin + 50, snapshot.rows.count)]
                    let pageIDs = batch.map(\.id)
                    let categories = try await readMemberships(pageIDs)
                    try Task.checkCancellation()
                    for row in batch {
                        let links = categories[row.id] ?? []
                        fingerprints[row.id] = row.outputFingerprint
                        summary.add(kind: row.kind, favorite: row.isFavorite, copiedAt: row.lastCopiedAt, categories: links)
                        if row.isFavorite { favorites.insert(row.id) }
                    }
                    ids += pageIDs
                    memberships.merge(categories) { $1 }
                }
                // 最后一批归属读取时也可能有改动，复核成功后再一次性发布整份选择。
                try await validatePage(snapshot.validity)
                allSummary = summary; allMemberships = memberships; allFavorites = favorites; allFingerprints = fingerprints
                allMatchingValidity = snapshot.validity; selectAllID = UUID()
                allMatching = ids
            } catch StoreError.stalePreview {
                if !Task.isCancelled {
                    expireSelectAll("历史已变化，已取消全选，请重新选择")
                    reload(background: true)
                }
                return
            } catch is MembershipReadFailure {
                guard !Task.isCancelled else { return }
                membershipsFailed = true
                loadFailed()
                expireSelectAll("选择全部失败：分类读取失败，请重试")
                return
            } catch {
                // 已被取消或取代的旧任务不动新的选择；本任务失败则连同页内选择一起清除，不退回原局部选择，by AI.Coding。
                if Task.isCancelled { return }
                selectingAll = false; selectAllTask = nil; selection = []
                show("选择全部失败：记录已变化，请重新选择", failed: true)
                if case StoreError.invalidCursor = error { reload(background: true) }
                return
            }
            selectingAll = false; selectAllTask = nil
        }
    }
    func clearSelection() { selection = [] }
    /// 勾选框：跨页全选时可见行都显示为选中；此时取消任一行退回本页其余记录，by AI.Coding。
    func isChecked(_ id: ClipID) -> Bool { allMatching != nil ? allFingerprints[id] != nil : selection.contains(id) }
    func setChecked(_ id: ClipID, _ on: Bool) {
        guard rows.contains(where: { $0.id == id }), on != isChecked(id) else { return }
        if on { selection.insert(id) } else { selection.remove(id) }
    }
    /// “选择本页全部”：本页全选或已跨页全选时为选中。
    var pageChecked: Bool { allMatching != nil || (!rows.isEmpty && Set(rows.map(\.id)).isSubset(of: selection)) }
    /// 表格改选：系统双击间隔内点勾选列时，表格会把这次点击当成行点击并改为只选该行；按勾选切换处理，保留其余勾选，by AI.Coding。
    func tableSelected(_ value: Set<ClipID>, checkboxClick: Bool) {
        if checkboxClick, value.count == 1, let id = value.first { setChecked(id, !isChecked(id)) }
        else if value != selection { selection = value }
    }
    func setPageChecked(_ on: Bool) { if on { selection = Set(rows.map(\.id)) } else { clearSelection() } }
    private func cancelSelectAll() { selectAllTask?.cancel(); selectAllTask = nil; selectingAll = false }
    /// 全选在途或已完成时作废，连同页内选择一起清除，不静默降级为本页操作，by AI.Coding。
    private func expireSelectAll(_ message: String) {
        guard selectingAll || allMatching != nil else { return }
        cancelSelectAll(); allMatching = nil; selection = []
        show(message, failed: true)
    }
    /// 跨页目标按收集时的收藏状态判断，不读正文，by AI.Coding。
    func allFavorite(_ ids: [ClipID]) -> Bool {
        !ids.isEmpty && favoriteCount(ids) == ids.count
    }
    private func favoriteCount(_ ids: [ClipID]) -> Int {
        let favorites = allMatching != nil ? allFavorites.union(rows.lazy.filter(\.isFavorite).map(\.id)) : Set(rows.filter(\.isFavorite).map(\.id))
        return ids.lazy.filter(favorites.contains).count
    }
    /// 批量栏与右键的三态文案采用相同计数；⌘D 按“全部已收藏”判断切换方向。
    func favoriteActionTitle(_ ids: [ClipID]) -> String {
        let count = favoriteCount(ids)
        if count == 0 { return "收藏" }
        return count == ids.count ? "取消收藏" : "收藏其余 \(ids.count - count) 条"
    }
    func categoryMembershipCount(_ ids: [ClipID], categoryID: String) -> Int {
        ids.lazy.filter { self.categoryIDs(of: $0).contains(categoryID) }.count
    }
    static let deleteRowTitle = "仅删除本条"
    /// 只有与键盘相同的操作范围才显示快捷键，跨页提示与已收集目标数一致。
    func selectionDeleteTitle(_ ids: [ClipID], selectAll: UUID?) -> String {
        let scope = selectAll != nil && ids.count > rows.count ? "跨页所选" : "所选"
        return "删除\(scope) \(ids.count) 条 · ⌫"
    }

    private func selectionChanged() {
        cancelSelectAll()
        redrawRevealAnchor(nil)
        if publishedSearch?.retainedPage == true, selection.count < 2, subscription != nil, !refreshing, !loading {
            reload(background: true)
        }
        // 持续预览随本页单选更新；多选、取消选择、切页或换筛选都关闭旧内容。
        if previewFollowsSelection, previewTask != nil || quickPreview.isVisible {
            if let row = selectedRow, row.kind == .image || row.kind == .file { loadQuickLook(row.id) }
            else { closeQuickLook() }
        }
        loadDetail()
    }
    func loadDetail() {
        detailTask?.cancel()
        guard let row = selectedRow else { detail = nil; detailFailed = false; return }
        if detail?.detail.summary.id != row.id { detail = nil }
        detailFailed = false
        let id = row.id
        #if DEBUG
        detailLoads += 1
        #endif
        detailTask = Task {
            do {
                // 检查器不显示“识别结果”，跳过整份内容判定，by AI.Coding。
                let fetched = try await store.detail(id: id, at: clock.now())
                let content = try await read(.detail, nil) { fetched }
                let value = try await ClipDetailContent.load(content, inspect: false)
                guard !Task.isCancelled, history.canDisplayContents, selectedRow?.id == id else { return }
                guard isUnexpired(value.detail.summary) else { revalidateVisibleContent(); return }
                if detail?.detail.summary == value.detail.summary, detail?.detail.categoryIDs == value.detail.categoryIDs { return }
                // 同一路径再次复制时原件或已保存的副本也可能变化，不能只比较路径指纹。
                let contentChanged = detail.map { old in
                    let previous = old.detail.summary
                    guard previous.id == id else { return false }
                    return !FileDetailStatus.sameContent(previous, value.detail.summary)
                } ?? false
                detail = value
                if contentChanged, previewFollowsSelection, quickPreview.isVisible { loadQuickLook(id) }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, let selectedRow, selectedRow.id == id else { return }
                if isUnexpired(selectedRow) { detailFailed = true } else { revalidateVisibleContent() }
            }
        }
    }

    // MARK: 操作
    func show(_ text: String, undo: Bool = false, failed: Bool = false) {
        let value = Toast(text: text, undo: undo, failed: failed)
        toast = value; toastTask?.cancel()
        toastTask = Task { try? await Task.sleep(for: .seconds(undo || failed ? 6 : 3)); if toast == value { toast = nil } }
    }
    /// 管理窗口只复制，从不直接粘贴到其他应用。
    func copy(_ ids: [ClipID], plain: Bool = false, selectAll: UUID? = nil) {
        guard !ids.isEmpty, history.canDisplayContents else { return }
        guard !selectingAll else { show("正在选择全部…"); return }
        let identity = selectAll ?? (allMatching == ids ? selectAllID : nil)
        if let identity, identity != selectAllID || allMatching != ids {
            show("全选结果已过期，请重新选择", failed: true); return
        }
        guard !loading, let queryID = publishedSearch?.request.queryID else { return }
        let validity = identity == nil ? nil : allMatchingValidity
        var fingerprints = identity == nil ? [:] : allFingerprints
        if identity == nil {
            for row in rows { fingerprints[row.id] = row.outputFingerprint }
        }
        guard ids.allSatisfy({ fingerprints[$0] != nil }) else {
            show("查询已变化，请重新选择", failed: true); return
        }
        Task {
            // 显式标注主线程闭包，供异步复制前后复核查询和全选状态，by AI.Coding。
            let isCurrent: @MainActor @Sendable () -> Bool = {
                self.history.canDisplayContents && !self.loading && self.publishedSearch?.request.queryID == queryID
                    && (identity == nil || identity == self.selectAllID)
                    && (validity?.contains(self.clock.now()) ?? true)
            }
            let validateSelection: (@MainActor () async throws -> Void)?
            if let validity {
                validateSelection = {
                    do { try await self.validatePage(validity) }
                    catch StoreError.invalidCursor { throw PasteSelectionInvalidated() }
                    catch StoreError.stalePreview { throw PasteSelectionInvalidated() }
                    guard isCurrent() else { throw PasteSelectionInvalidated() }
                }
            } else { validateSelection = nil }
            // 已失效的范围无需载入正文；载荷准备完成后，PasteCoordinator 在写板前调用同一校验。
            do { try await validateSelection?() }
            catch is PasteSelectionInvalidated { invalidateCopySelection(identity); return }
            catch { show("复制失败，请重试", failed: true); return }
            guard isCurrent() else { return }
            let request = PasteRequest(ids: ids, format: plain ? .plainText : history.settings.defaultFormat, action: .copy)
            let outcome = await history.outputOutcome(request, expectedFingerprints: fingerprints,
                                                      validateSelection: validateSelection, willRecordUse: {
                // 复制已完成，先注销原全选身份，避免本次置前事件覆盖成功提示。
                if let identity, identity == self.selectAllID { self.clearSelection() }
            }, isCurrent: isCurrent)
            switch outcome {
            case .copied: show(ids.count > 1 ? "已复制 \(ids.count) 条" : "已复制")
            case .failed(.selectionInvalidated): invalidateCopySelection(identity)
            case .failed(let reason): show(reason.message, failed: true)
            default: show(outcome.result.message)
            }
        }
    }
    /// 旧复制回调只能取消自己捕获的全选，保留期间已经建立的新选择。
    private func invalidateCopySelection(_ identity: UUID?) {
        let message = PasteOutcome.Failure.selectionInvalidated.message
        if let identity, identity == selectAllID { expireSelectAll(message); reload(background: true) }
        else { show(message, failed: true) }
    }
    /// selectAll 为入口生成时捕获的全选身份；单条与局部选择不传。
    func setFavorite(_ ids: [ClipID], _ value: Bool, selectAll: UUID? = nil) { apply(.favorites(ids, value), ids, selectAll) }
    func setCategory(_ ids: [ClipID], _ categoryID: String, _ included: Bool, selectAll: UUID? = nil) {
        guard !membershipsFailed else { show("分类读取失败，请重试后再操作", failed: true); return }
        // 补齐部分归属时只加入缺少的记录，已在分类中的位置不因批量加入而改变。
        let changed = included ? ids.filter { !categoryIDs(of: $0).contains(categoryID) } : ids
        if !changed.isEmpty { apply(.category(changed, categoryID, included), ids, selectAll) }
        else if let selectAll, selectAll != selectAllID { show("全选结果已过期，请重新选择", failed: true) }
    }
    func delete(_ ids: [ClipID], selectAll: UUID? = nil) { apply(.delete(ids), ids, selectAll) }
    func deleteRow(_ id: ClipID) { apply(.delete([id]), [id], inferSelectAll: false) }
    /// 确认附页挂在管理窗口上；它以非激活方式前置，右键时不一定是key窗口，by AI.Coding。
    static var window: NSWindow? { NSApp.windows.first { $0 is HistoryManagerWindow && $0.isVisible } }
    /// 删除分类沿用预览→管理窗口附页确认→提交；与记录内容无关，内容隐藏时也可删除，进行中的写入给出提示，by AI.Coding。
    func deleteCategory(_ id: String) {
        guard !changing else { show("正在处理上一个操作"); return }
        changing = true
        Task {
            defer { changing = false }
            do {
                guard let result = try await history.commit(.deleteCategory(id), confirm: { await ChangeConfirmation.confirm($0, parent: Self.window) }, willApply: {
                    // 确认后才作废全选：删除会改变记录归属，避免随后的存储事件以“全选已过期”覆盖成功提示；取消则保留全选。
                    if allMatching != nil || selectingAll { cancelSelectAll(); allMatching = nil; selection = [] }
                }) else { return }
                show(history.changeMessage(.deleteCategory(id), result: result))
            } catch { show("操作未完成：分类已变化，请重试", failed: true) }
        }
    }
    /// 拖动剪贴板只放随机令牌，目标与全选身份留在模型里：其他应用拿不到记录，跨页全选也不把整批ID写入剪贴板，by AI.Coding。
    private var drag: (token: String, ids: [ClipID], selectAll: UUID?)?
    /// 从已选行开始拖作用于完整目标（含跨页全选），与右键一致；否则只拖该行。多选时各行取到同一令牌。
    func dragToken(for id: ClipID) -> String {
        let selected = isChecked(id)
        let ids = selected ? targetIDs : [id], selectAll = selected ? selectAllID : nil
        if let drag, drag.ids == ids, drag.selectAll == selectAll { return drag.token }
        let token = UUID().uuidString
        drag = (token, ids, selectAll)
        return token
    }
    /// 放下只加入分类，不移出其他分类；全部已在其中只提示。全选过期、收集中由 apply 拒绝，by AI.Coding。
    @discardableResult func drop(_ tokens: [String], into categoryID: String) -> Bool {
        guard history.canDisplayContents, let drag, tokens.contains(drag.token),
              let category = history.categories.first(where: { $0.id == categoryID }) else { return false }
        self.drag = nil
        guard !membershipsFailed else { show("分类读取失败，请重试后再操作", failed: true); return false }
        if drag.ids.allSatisfy({ categoryIDs(of: $0).contains(categoryID) }) { show("已在“\(category.name)”中"); return true }
        setCategory(drag.ids, categoryID, true, selectAll: drag.selectAll)
        return true
    }
    /// 内容隐藏时不允许盲改；提交前移出待删记录，by AI.Coding。
    /// 全选收集中拒绝批量写入；作用于全选时预览版本须与收集版本一致，过期则中止并提示重选，by AI.Coding。
    private func apply(_ change: HistoryChange, _ ids: [ClipID], _ selectAll: UUID? = nil, inferSelectAll: Bool = true) {
        guard !ids.isEmpty, !changing, history.canDisplayContents else { return }
        guard !selectingAll else { show("正在选择全部…"); return }
        // 携带的全选已作废（历史变化、换条件、取消或关闭）则拒绝，不当作局部操作提交。
        if let selectAll, selectAll != selectAllID || allMatching != ids { show("全选结果已过期，请重新选择", failed: true); return }
        let collected = inferSelectAll && allMatching == ids ? allMatchingValidity : nil
        let identity = collected == nil ? nil : selectAllID
        // 跨页集合有修订保护。页内操作只复核涉及的行，其他记录被复制不应阻断操作。
        guard !loading, let queryID = publishedSearch?.request.queryID else { return }
        let currentSelection = selection
        var versions: [ClipID: String] = [:]
        if collected == nil {
            let targets = Set(ids)
            for row in rows where targets.contains(row.id) { versions[row.id] = row.outputFingerprint }
            guard versions.count == targets.count else { show("记录已变化，请重新选择", failed: true); return }
        }
        changing = true
        Task {
            defer { changing = false }
            do {
                // 异步预览或确认期间改选，旧全选操作不能继续提交，也不能清除新选择。
                @MainActor func stillSelected() -> Bool {
                    history.canDisplayContents && !loading && queryID == publishedSearch?.request.queryID &&
                    (identity == nil ? selection == currentSelection : identity == selectAllID)
                }
                guard let result = try await history.commit(change, matching: versions,
                                                            selection: collected, isCurrent: { _ in stillSelected() },
                                                            confirm: { await ChangeConfirmation.confirm($0, parent: Self.window) && stillSelected() }, willApply: {
                    // 自身写入引起的变更事件不再提示全选过期。
                    if collected != nil { allMatching = nil; selection = [] }
                    if case .delete(let ids) = change { allMatching = nil; selection.subtract(ids) }
                }, didApply: {
                    // 只在提交成功后清理目标草稿。撤销恢复库中原名，不重放删除前未提交的输入。
                    if case .delete(let ids) = change { names.removeDeleted(ids) }
                }) else { return }
                if case .delete = change {
                    canUndo = history.canUndoDeletion
                    show(result.removed == 1 ? "已删除 1 条" : "已删除 \(result.removed) 条", undo: canUndo)
                } else { show(history.changeMessage(change, result: result)) }
            } catch StoreError.stalePreview where collected != nil {
                if identity == selectAllID { clearSelection(); reload(background: true) }
                show("全选结果已过期，请重新选择", failed: true)
            } catch StoreError.notFound {
                // 目标在确认期间到期，不继续沿用已失效的选择。
                clearSelection(); reload()
                show("记录已删除或过期，请重新选择", failed: true)
            } catch { show("操作未完成：记录已变化，请重试", failed: true) }
        }
    }
    func undoDelete() {
        guard canUndo else { return }
        Task {
            canUndo = false
            if await history.restoreDeleted() { show("已撤销删除") } else { show(history.undoFailureMessage, failed: true) }
        }
    }
    private func persistName(_ id: ClipID, _ title: String) async throws {
        do { try await store.renameClip(id: id, title: title) }
        catch StoreError.invalidSettings {
            // 存储先校验名称。超长等无效输入也可能属于已到期记录，只在这条失败路径复查。
            _ = try await store.metadata(id: id, at: clock.now())
            throw StoreError.invalidSettings
        }
    }
    @discardableResult func rename(_ id: ClipID, _ title: String) async -> Bool {
        let draftID = names.drafts[id]?.id
        do { try await persistName(id, title); return true }
        catch StoreError.notFound {
            if let draftID, names.drafts[id]?.id == draftID { names.drafts[id] = nil }
            show("记录已删除或过期，未保存名称", failed: true)
            return false
        } catch { show(HistoryViewModel.renameFailure, failed: true); return false }
    }
    /// 按记录保留输入。离开检查器、切行或翻页都不注销窗口的保存确认。
    func changeName(_ row: ClipSummary, to text: String) {
        var draft = names.drafts[row.id] ?? NameDraft(row.title)
        draft.text = text
        let first = names.drafts.isEmpty
        names.update(row.id, draft)
        guard first, !names.drafts.isEmpty else { return }
        history.surfaceEdits.register(namesDraftID, surface: .manager, draft: .init(title: "名称修改", dirty: { [weak self] in
            self?.names.drafts.isEmpty == false
        }, save: { [weak self] in
            guard let self else { return false }
            // 逐条尝试，不让失效记录或单条输入错误阻止其他名称落库。仍有草稿才阻止关闭。
            for id in Array(self.names.drafts.keys) where self.names.drafts[id]?.pending.isEmpty == true {
                await self.saveName(id)
            }
            return self.names.drafts.isEmpty
        }, discard: { [weak self] in self?.names.drafts.removeAll() }))
    }
    /// 保存结果只确认这次提交的文本；等待期间新输入的内容仍是草稿。
    @discardableResult func saveName(_ id: ClipID) async -> Bool {
        guard var draft = names.drafts[id] else { return true }
        let original = draft.current
        guard let name = draft.submit(current: original) else {
            names.update(id, draft)
            return draft.pending.isEmpty
        }
        names.update(id, draft)
        let saved = await rename(id, name)
        guard var latest = names.drafts[id], latest.id == draft.id else { return saved }
        latest.finished(name)
        if saved {
            latest.current = name.isEmpty ? nil : name
            // 事件刷新有防抖，成功后立即展示已保存标题，避免短暂跳回旧值。
            if let index = rows.firstIndex(where: { $0.id == id }), rows[index].title != latest.current {
                rows[index].title = latest.current
            }
        }
        names.update(id, latest)
        return saved
    }

    /// 再次点加号恢复失焦的浮层，只有新草稿才采用下一个默认颜色。
    func beginNewCategory() {
        guard !newCategory.saving, !history.surfaceEdits.resolving else { return }
        if newCategory.color.isEmpty {
            newCategory.initialColor = history.nextCategoryColor
            newCategory.color = newCategory.initialColor
        }
        newCategory.shown = true
        history.surfaceEdits.register(newCategoryDraftID, surface: .manager, draft: .init(title: "分类名称", dirty: { [weak self] in
            guard let self else { return false }
            return self.newCategory.saving || !self.newCategory.name.isEmpty || self.newCategory.color != self.newCategory.initialColor
        }, save: { [weak self] in await self?.saveNewCategory() ?? false },
           discard: { [weak self] in self?.cancelNewCategory() }))
    }
    /// 显式取消或创建成功时才释放分类草稿。
    func cancelNewCategory() {
        guard !newCategory.saving else { return }
        newCategory = .init()
        history.surfaceEdits.remove(newCategoryDraftID)
    }
    /// 失败在原弹层显示错误，切换窗口时也等待实际写入结果。
    @discardableResult func saveNewCategory() async -> Bool {
        guard !newCategory.saving else { return false }
        newCategory.saving = true; newCategory.error = ""
        let failure = await createCategory(newCategory.name, color: newCategory.color)
        newCategory.saving = false
        if let failure { newCategory.error = failure; newCategory.shown = true; return false }
        cancelNewCategory()
        return true
    }
    /// 新建分类：名称去空白，重复由存储拒绝；返回失败原因，由分类编辑弹窗就地显示，by AI.Coding。
    func createCategory(_ name: String, color: String? = nil) async -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "请输入分类名称" }
        // 面板隐藏时不会走可见刷新，创建后立即更新共享分类，侧栏、in:解析与下一个默认颜色随之生效，by AI.Coding。
        do { _ = try await store.createCategory(name: name, colorHex: color ?? history.nextCategoryColor); await history.reloadCategories(); return nil }
        catch { return HistoryViewModel.categoryFailure(error) }
    }
    /// 只有仍存在的自定义分类可以编辑；浮层失焦后的重复入口保留未保存草稿。
    func beginCategoryRename(_ category: ClipCategory) {
        guard !savingCategory, !history.surfaceEdits.resolving,
              history.categories.contains(where: { $0.id == category.id }) else { return }
        if let previous = categoryBeingEdited,
           categoryName != previous.name || categoryColor != previous.colorHex {
            categoryEditorShown = true; return
        }
        scope = .category(category.id)
        categoryBeingEdited = category; categoryName = category.name; categoryColor = category.colorHex
        categoryError = ""; categoryEditorShown = true
        history.surfaceEdits.register(categoryDraftID, surface: .manager, draft: .init(title: "分类修改", dirty: { [weak self] in
            guard let self else { return false }
            return self.savingCategory || self.categoryName != category.name || self.categoryColor != category.colorHex
        }, save: { [weak self] in await self?.saveCategoryRename() ?? false }, discard: { [weak self] in self?.cancelCategoryRename() }))
    }
    /// 取消只释放草稿，名称、颜色与分类归属均不写入。
    func cancelCategoryRename() {
        guard !savingCategory else { return }
        categoryEditorShown = false; categoryBeingEdited = nil
        history.surfaceEdits.remove(categoryDraftID)
    }
    /// 使用同一存储校验并立即刷新共享分类，底栏隐藏时也能同步新名称。
    @discardableResult func saveCategoryRename() async -> Bool {
        guard let category = categoryBeingEdited, !savingCategory else { return false }
        savingCategory = true; categoryError = ""
        defer { savingCategory = false }
        do {
            try await store.renameCategory(id: category.id, name: categoryName, colorHex: categoryColor)
            await history.reloadCategories()
            categoryEditorShown = false; categoryBeingEdited = nil
            history.surfaceEdits.remove(categoryDraftID)
            return true
        } catch { categoryError = HistoryViewModel.categoryFailure(error); categoryEditorShown = true; return false }
    }
    func beginEdit(_ id: ClipID) {
        guard history.canDisplayContents, editor == nil else { return }
        Task {
            do {
                let content = try await store.detail(id: id, at: clock.now())
                guard history.canDisplayContents, isUnexpired(content.summary) else { revalidateVisibleContent(); return }
                guard let editor = ClipContentEditorState(detail: content) else { show(ContentEditError.unsupportedContent.message, failed: true); return }
                self.editor = editor
                await editor.detectLanguage()
            } catch { show(ClipContentEditorState.loadFailure, failed: true) }
        }
    }
    func saveEdit() {
        guard let editor, let saving = editor.save(to: store) else { return }
        Task {
            guard await saving.value else { return }
            if self.editor === editor { self.editor = nil }
            show("内容已保存")
        }
    }
    func discardEdit() { if editor?.saving != true { editor = nil } }
    /// 名称草稿：提交按存储规则规范化后显示；有提交在途时任何回写都不覆盖输入框，写入结束（成功或失败）才移出；
    /// 只有名称输入框观察逐字更新，避免键入时刷新整个表格与文件预览，by AI.Coding。
    @MainActor final class NameEdits: ObservableObject {
        @Published fileprivate var drafts: [ClipID: NameDraft] = [:]
        func text(for row: ClipSummary) -> String { drafts[row.id]?.text ?? row.title ?? "" }
        fileprivate func removeDeleted(_ ids: [ClipID]) {
            guard !drafts.isEmpty else { return }
            for id in ids where drafts[id] != nil { drafts[id] = nil }
        }
        /// 已保存或输入还原后不再占用窗口草稿。
        fileprivate func update(_ id: ClipID, _ draft: NameDraft) {
            drafts[id] = draft.pending.isEmpty && draft.text == (draft.current ?? "") ? nil : draft
        }
        /// 离页草稿继续保留；再次出现时只同步已提交的名称基准。
        fileprivate func reconcile(_ rows: [ClipSummary]) {
            guard !drafts.isEmpty else { return }
            for row in rows {
                guard var draft = drafts[row.id], draft.current != row.title else { continue }
                let old = draft.current
                draft.titleChanged(from: old, to: row.title)
                update(row.id, draft)
            }
        }
    }
    /// 失败保留草稿。空闲时只有输入框仍是旧标题才跟随外部改名，by AI.Coding。
    struct NameDraft {
        // 撤销删除会复用记录 ID，旧提交完成时不能改动恢复后重新输入的草稿。
        let id = UUID()
        var text: String
        var current: String?
        private(set) var pending: [String] = []
        init(_ title: String?) { current = title; text = title ?? "" }
        /// 返回需写入的名称；与当前（或最后一次提交的）名称相同时不写。
        mutating func submit(current: String?) -> String? {
            text = text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
            guard text != (pending.last ?? current ?? "") else { return nil }
            pending.append(text); return text
        }
        mutating func finished(_ name: String) { if let index = pending.firstIndex(of: name) { pending.remove(at: index) } }
        mutating func titleChanged(from old: String?, to new: String?) {
            current = new
            if pending.isEmpty, text == (old ?? "") { text = new ?? "" }
        }
    }
    /// 多选汇总：类型分布、收藏数、分类条数与复制时间范围，by AI.Coding。
    struct SelectionSummary: Equatable {
        var kinds: [ClipKind: Int] = [:]
        var favorites = 0
        var categories: [String: Int] = [:]
        var earliest: Instant?
        var latest: Instant?
        var count: Int { kinds.values.reduce(0, +) }
        mutating func add(_ row: ClipSummary, categories ids: Set<String>) {
            add(kind: row.kind, favorite: row.isFavorite, copiedAt: row.lastCopiedAt, categories: ids)
        }
        /// 本页与跨页共用同一统计口径，后者无需构建包含正文的摘要。
        mutating func add(kind: ClipKind, favorite: Bool, copiedAt: Instant, categories ids: Set<String>) {
            kinds[kind, default: 0] += 1
            if favorite { favorites += 1 }
            for id in ids { categories[id, default: 0] += 1 }
            earliest = min(earliest ?? copiedAt, copiedAt)
            latest = max(latest ?? copiedAt, copiedAt)
        }
    }
    func cancelEdit() {
        guard let editor, !editor.saving else { return }
        if editor.hasChanges { editor.confirmingDiscard = true } else { self.editor = nil }
    }

    /// 窗口本地按键；文字编辑与输入法组字交还文本框。返回 true 表示已处理。
    func handleKey(code: UInt16, flags: NSEvent.ModifierFlags, editing: Bool, isRepeat: Bool = false) -> Bool {
        let flags = flags.intersection([.command, .option, .control, .shift])
        if editor != nil || !history.canDisplayContents { return false }
        if flags == [.command], code == 3 { return false } // ⌘F 由搜索框处理
        if editing { return false }
        let ids = targetIDs
        switch (flags, code) {
        // 没有选择时交还系统，⌘C 仍可复制其他控件里的文字。
        case ([], 49): return isRepeat ? (previewTask != nil || quickPreview.isVisible) : toggleQuickLook()
        case ([], 36), ([], 76), ([.command], 8): copy(ids); return !ids.isEmpty
        case ([.command], 14): if let id = selectedRow?.id { beginEdit(id) }; return true
        case ([.command], 2):
            if !ids.isEmpty { setFavorite(ids, !allFavorite(ids)) }
            return true
        case ([.command], 5): if let id = selectedRow?.id { locate?(id) }; return true
        case ([.command], 6): undoDelete(); return true
        case ([], 51), ([], 117), ([.command], 51):
            if !isRepeat, !ids.isEmpty { delete(ids) }
            return true
        case ([], 116): go(toPage: page - 1); return true
        case ([], 121): go(toPage: page + 1); return true
        case ([], 53):
            if previewTask != nil || quickPreview.isVisible { closeQuickLook(); return true }
            guard selectingAll || selection.count > 1 || allMatching != nil else { return false }
            clearSelection(); return true
        default: return false
        }
    }
}
