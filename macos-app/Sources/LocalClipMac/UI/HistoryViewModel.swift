// 主线程 UI 状态，查询/详情版本防止旧结果复活，by AI.Coding。
import AppKit
import SwiftUI
import LocalClipCore

/// 后台短间隔变更越密集，越少重建隐藏的 SwiftUI 卡片。单次操作和重新打开不继承退避。
struct HiddenRefreshCadence {
    private var previous: ContinuousClock.Instant?
    private var delay: Duration = .zero

    mutating func next(at now: ContinuousClock.Instant, base: Duration) -> Duration {
        defer { previous = now }
        guard let previous, now - previous < max(base * 2, delay) else {
            delay = base
            return base
        }
        delay = min(max(base, .milliseconds(1500)), delay * 2)
        return delay
    }
}

@MainActor public final class HistoryViewModel: ObservableObject {
    /// 主界面的未提交输入统一参与关闭与切换保护。
    let surfaceEdits = SurfaceEdits()
    public let store: HistoryStore
    public let capture: CaptureCoordinator
    public let paste: PasteCoordinator
    public let derived: DerivedContentService
    /// 卡片字符数按记录与内容指纹缓存，修改后不会复用旧值，by AI.Coding。
    let characterCounts: NSCache<NSString, NSNumber> = { let value = NSCache<NSString, NSNumber>(); value.countLimit = 256; return value }()
    /// 图片文件引用的文件数；预览文本截断时据此显示准确张数。
    let fileCounts: NSCache<NSString, NSNumber> = { let value = NSCache<NSString, NSNumber>(); value.countLimit = 200; return value }()
    /// 文本文件引用的开头内容。
    let fileTexts: NSCache<NSString, NSString> = { let value = NSCache<NSString, NSString>(); value.countLimit = 200; return value }()
    let thumbnails = ThumbnailMemoryCache()
    private var filePreviewVersions: [ClipID: FileReferencePreviewVersion] = [:]
    /// 已由后台取回文件版本后才允许缓存命中；未知/变更身份清除旧正文，by AI.Coding。
    func validateFilePreview(id: ClipID, version: FileReferencePreviewVersion?) -> Bool {
        let unchanged = version != nil && filePreviewVersions[id] == version
        if !unchanged {
            fileTexts.removeObject(forKey: id as NSString); fileCounts.removeObject(forKey: id as NSString)
            thumbnails.removeObject(forKey: id as NSString)
        }
        if filePreviewVersions.count >= 200 { filePreviewVersions.removeAll() }
        filePreviewVersions[id] = version
        return unchanged
    }
    private var thumbnailCleanup: Task<Void, Never>?
    var thumbnailCleanupDelay: Duration = .seconds(30)
    /// 单次变更保持 300ms 预热。连续变更时只合并隐藏首屏，打开面板仍立即准备。
    var hiddenRefreshDelay: Duration = .milliseconds(300)
    private var hiddenCadence = HiddenRefreshCadence()
    private var hiddenRefresh: Task<Void, Never>?
    private(set) var hiddenRefreshGeneration = UUID()
    private(set) var preparingFirstScreen = false
    private var hiddenRefreshDelayed = false
    let queryState = HistoryQueryState()
    let listState = HistoryListState()
    public var query: String { get { queryState.literal } set { queryState.literal = newValue } }
    @Published public var favorites = false
    /// 置顶时失焦不自动隐藏；粘贴、Esc、关闭仍照常收起，仅本次运行有效。
    @Published public var pinned = false
    /// 置顶期间用户可能已切换应用；由宿主在粘贴前重取当前前台应用与焦点。
    public var refreshPinnedTarget: (() -> Void)?
    /// 采集到来源时通知历史管理窗口，未知来源才重读来源列表，by AI.Coding。
    var onCaptureSource: ((SourceAttribution) -> Void)?
    /// 未置顶沿用打开面板时记住的目标；置顶时以粘贴这一刻的前台应用为准。
    private func pasteTarget() -> TargetToken? {
        if pinned { refreshPinnedTarget?() }
        return target
    }
    @Published public var categoryID: String?
    @Published public private(set) var categories: [ClipCategory] = []
    @Published public var categoryFilters: Set<String> = []
    @Published public var sourceFilter: String?
    @Published public var dateFilterEnabled = false
    /// 同一筛选状态用于图标与预布局预算，分类条件也属于筛选，by AI.Coding。
    var hasFilterSelection: Bool { sourceFilter != nil || dateFilterEnabled || !categoryFilters.isEmpty }
    /// 筛选按钮显示的生效条件数：来源、日期、多分类各计一项。
    var filterCount: Int { (sourceFilter != nil ? 1 : 0) + (dateFilterEnabled ? 1 : 0) + (categoryFilters.isEmpty ? 0 : 1) }
    @Published public var dateFrom = Date()
    @Published public var dateUntil = Date()
    @Published public var showingFilters = false {
        didSet {
            if showingFilters && !oldValue { requestSourceSuggestions() }
            if oldValue && !showingFilters { rememberNativePopoverDismissal() }
        }
    }
    @Published public private(set) var sourceSuggestions: [SourceAttribution] = []
    public var selectedIDs: Set<ClipID> { listState.current.selectedIDs }
    public var pickedSelection: [ClipID] { listState.current.selectionOrder }
    @Published public var categoryColor = "34C759"
    @Published public var actualPanelHeight = 340.0
    @Published public var dragActive = false
    @Published public private(set) var draggedIDs: Set<ClipID> = []
    @Published public var richPreview: NSAttributedString?
    private var anchorID: ClipID?
    private var dragSelection: (ids: [ClipID], index: Int)?
    private let quickPreview: QuickPreview
    /// 预览窗口挂在历史面板下作为子窗口，由宿主提供面板，by AI.Coding。
    public var previewParent: (() -> NSWindow?)?
    var previewWindowVisible: Bool { quickPreview.isVisible }
    public var focusResults: (() -> Void)?
    public var settingsChanged: (() -> Void)?
    public var resizePanel: ((Double, Bool) -> Void)?
    @Published public var kind: ClipKind?
    // 查询、删除与到期共用发布入口，编辑目标消失时同步释放按键归属，by AI.Coding。
    public private(set) var items: [ClipSummary] {
        get { listState[\.items] }
        set {
            listState[\.items] = newValue
            itemIDs = Set(newValue.map(\.id))
            if let renamingID, !itemIDs.contains(renamingID) { cancelRename(id: renamingID) }
        }
    }
    /// 与items同步的ID集合；卡片任务与选择检查O(1)，全选大量历史时不逐项线性扫描，by AI.Coding。
    private var itemIDs: Set<ClipID> = []
    public func contains(_ id: ClipID) -> Bool { itemIDs.contains(id) }
    public private(set) var selectedID: ClipID? { get { listState[\.selectedID] } set { listState[\.selectedID] = newValue } }
    public private(set) var selectedMetadata: ClipMetadata? { get { listState.selectedMetadata } set { listState.selectedMetadata = newValue } }
    @Published public private(set) var detailLoading = false
    /// 详情读取超过100ms才显示等待；更快完成不闪转圈，by AI.Coding。
    @Published private(set) var detailSlow = false
    /// 详情读取失败，状态槽提供重试，by AI.Coding。
    @Published private(set) var detailFailed = false
    private var detailSlowTask: Task<Void, Never>?
    /// Space打开的预览随方向键换选跟随；点击卡片与显式详情入口沿用换卡关闭，by AI.Coding。
    var previewFollowsSelection = false
    #if DEBUG
    /// 测试注入详情读取延迟，验证等待反馈与请求代次，by AI.Coding。
    var detailDelayForTesting: Duration = .zero
    #endif
    @Published public private(set) var detail: ClipDetail?
    @Published public private(set) var image: NSImage?
    /// 识别结果与正文高亮随详情同批发布，弹窗首帧即最终内容与尺寸，by AI.Coding。
    @Published private(set) var detailInspection: ContentInspector.Inspection?
    @Published private(set) var detailHighlight: SyntaxHighlight?
    @Published private(set) var detailEditable = false
    @Published public private(set) var previewMessage = ""
    @Published public var status = "准备中"
    /// 错误与警告直接赋值message，默认按失败级别显示；只有notice()降为短暂通知，by AI.Coding。
    @Published public var message = "" {
        didSet {
            if messageSeverity != .failure { messageSeverity = .failure }
            // 新操作或手动关闭接管状态槽，旧授权检查不能清掉后来的消息，by AI.Coding。
            waitingForPastePermission = false
            permissionNoticeTask?.cancel(); permissionNoticeTask = nil
        }
    }
    private var waitingForPastePermission = false
    private var permissionNoticeTask: Task<Void, Never>?
    enum MessageSeverity { case notice, failure }
    @Published private(set) var messageSeverity = MessageSeverity.failure
    private var noticeClear: Task<Void, Never>?
    /// 成功提示只在状态槽短暂显示后恢复状态；错误与警告保留到下一次操作或点按关闭，by AI.Coding。
    func notice(_ text: String) {
        message = text; messageSeverity = .notice; noticeClear?.cancel()
        noticeClear = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            // 同文字的新错误不能被旧通知计时器清掉。
            guard let self, !Task.isCancelled, self.message == text, self.messageSeverity == .notice else { return }
            self.message = ""
        }
    }
    /// 状态槽弹窗内关闭错误全文；通知和状态不受影响。
    func dismissMessage() { if messageSeverity == .failure { message = "" }; showingStatusDetail = false }
    /// 焦点提示所需的第一响应者归类，由宿主随窗口第一响应者变化同步更新，by AI.Coding。
    enum HistoryFocus { case search, results, other }
    @Published var historyFocus = HistoryFocus.other
    /// 状态槽全文弹窗；与筛选同样属于自有浮层，Esc和点击归属一致，by AI.Coding。
    @Published var showingStatusDetail = false {
        didSet { if oldValue && !showingStatusDetail { rememberNativePopoverDismissal() } }
    }
    /// 工具栏状态槽单条内容；按优先级取最高一条，低优先级动作另有入口，by AI.Coding。
    struct StatusEntry: Equatable {
        enum Level: Int, Comparable { case failure = 1, monitoring, queue, notice, hint
            static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue } }
        var level: Level
        var text: String
    }
    /// 紧凑工具栏中保留回车的动作；完整目标名仍用于帮助与读屏。
    var shortReturnHint: String? {
        switch historyFocus {
        case .search: return "↩ 进入结果"
        case .results where selectedID != nil: return "↩ " + settings.defaultAction.historyOutputVerb
        default: return nil
        }
    }
    /// 错误 → 监控异常 → 队列 → 通知 → 焦点提示；隐藏内容时文案均不含正文，by AI.Coding。
    func statusEntry(queryEmpty: Bool) -> StatusEntry? {
        if !message.isEmpty, messageSeverity == .failure { return .init(level: .failure, text: message) }
        if capture.capacityBlocked { return .init(level: .failure, text: HistoryView.statusLabel("容量已满")) }
        if let problem = queryProblems.first { return .init(level: .failure, text: queryProblems.count > 1 ? queryProblems.joined(separator: "；") : problem) }
        if detailFailed { return .init(level: .failure, text: "预览未能读取 · 重试") }
        if recordingPaused || status != "正常" {
            return .init(level: .monitoring, text: HistoryView.statusLabel(recordingPaused && status == "正常" ? "用户暂停" : status))
        }
        if let queue = pasteQueueStatus { return .init(level: .queue, text: queue) }
        if !message.isEmpty { return .init(level: .notice, text: message) }
        if detailSlow { return .init(level: .notice, text: "正在准备预览…") }
        switch historyFocus {
        case .search where !queryEmpty: return shortReturnHint.map { .init(level: .hint, text: $0) }
        case .results where selectedID != nil:
            return .init(level: .hint, text: settings.defaultAction == .directPaste ? "↩ 粘贴到 \(MacApplicationClient.targetName(target))" : "↩ 复制")
        default: return nil
        }
    }
    /// 成功结果静默或短提示；回退、失败与智能粘贴降级保留原因，by AI.Coding。
    private func showPasteResult(_ outcome: PasteOutcome) {
        let result = outcome.result
        if case .fallback(.permissionRequired) = outcome {
            message = result.message
            waitingForPastePermission = true
            refreshPastePermissionNotice()
            return
        }
        if let notice = paste.smartPasteNotice { message = result.message + "；" + notice; return }
        switch result {
        case .copied: notice("已复制")
        case .commandSent: notice(result.message)
        case .filesCopied(let text): notice(text)
        case .fallback, .failed: message = result.message
        }
    }
    /// 仅可见且仍有授权警告时检查权限；隐藏后停止，重开立即复核，by AI.Coding。
    private func refreshPastePermissionNotice() {
        permissionNoticeTask?.cancel(); permissionNoticeTask = nil
        guard waitingForPastePermission, panelVisible else { return }
        if paste.pastePermissionGranted { message = ""; return }
        permissionNoticeTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                guard let self, self.panelVisible, self.waitingForPastePermission else { return }
                // 授权成功只撤销已过时的警告，不能向旧目标自动补发粘贴。
                if self.paste.pastePermissionGranted { self.message = ""; return }
            }
        }
    }
    public private(set) var loading: Bool { get { listState[\.loading] } set { listState[\.loading] = newValue } }
    @Published public private(set) var confirmingChange = false
    /// 非nil时历史面板显示确认浮层；回答只经answerPanelConfirmation一次，by AI.Coding。
    @Published private(set) var panelConfirmation: ChangeConfirmationCopy?
    private var panelConfirmationAnswer: CheckedContinuation<Bool, Never>?
    struct ScrollRestoration: Equatable { var generation = UUID(); var offset: CGFloat }
    private(set) var scrollRestoration: ScrollRestoration? { get { listState[\.scrollRestoration] } set { listState[\.scrollRestoration] = newValue } }
    private var viewportPageSize = 50
    private var historyViewport: CGFloat = 0
    private var historyStride: CGFloat = HistoryView.cardSide(height: 340) + HistoryView.cardSpacing
    private var scrollAnchor: (id: ClipID, relative: CGFloat)?
    private var historyOffset: CGFloat = 0
    private var started = false
    private var paging: Task<Void, Never>?
    private var pendingPageNavigation: (selection: ClipID?, extend: Bool)?
    @Published public private(set) var settings = SettingsSnapshot() {
        didSet {
            // 所有设置来源共用隐藏撤销边界，不能只覆盖设置窗口入口，by AI.Coding。
            if settings.excludeFromSharing != oldValue.excludeFromSharing { quickPreview.setSharing(excluded: settings.excludeFromSharing) }
            if settings.hideContents && !oldValue.hideContents {
                showingDetail = false; invalidateDetail(); cancelImageText()
            }
            if settings.hideContents != oldValue.hideContents || settings.retentionDays != oldValue.retentionDays { refreshQueuePreview() }
            if settings.defaultFormat != oldValue.defaultFormat, pasteQueueActive, queueOriginalID != nil {
                // 切换默认格式只更新当前项的选项，不自动输出，也不抹掉回执或内容变更警告。
                if pasteQueueWarning == Self.queueFormatMessage { pasteQueueWarning = nil }
                if pasteQueueNeedsOriginal, pasteQueueWarning == nil { pasteQueueWarning = Self.queueFormatMessage }
                pasteQueueChanged?()
            }
            if settings.imageTextSearchSince != oldValue.imageTextSearchSince || settings.hideContents != oldValue.hideContents { syncImageTextIndex() }
        }
    }
    @Published public private(set) var usage: StorageUsage?
    /// 历史输出文件占用；不计入历史容量，单独展示与清理，by AI.Coding。
    @Published public private(set) var dragFilesBytes: Int64?
    @Published public var target: TargetToken?
    /// 面板显示周期标识，供文件预览重新校验与GUI探针；不再驱动搜索框焦点，by AI.Coding。
    @Published public var focusRequest = UUID()
    /// 仅此令牌把搜索框设为第一响应者（打开面板、⌘F），by AI.Coding。
    @Published public var searchFocusRequest = UUID()
    /// 搜索框创建时登记，结果区键入可同步转入，by AI.Coding。
    weak var searchField: NSSearchField?
    /// 同步设为第一响应者，调用方随后放行原事件，首键经field editor与输入法处理，by AI.Coding。
    @discardableResult func focusSearchSynchronously() -> Bool {
        guard let field = searchField, let window = field.window else { return false }
        return window.makeFirstResponder(field)
    }
    /// Esc分级：面板内确认 → 自有弹窗 → 清空搜索词（焦点回结果）→ 返回true表示应关闭面板；输入法候选由调用方先放行，by AI.Coding。
    func handleEscape() -> Bool {
        cancelPanelImageText()
        if panelConfirmation != nil { answerPanelConfirmation(false) }
        else if quickPreview.isVisible { quickPreview.close(); previewFollowsSelection = false }
        else if showingCategoryEditor { showingCategoryEditor = false }
        else if showingFilters { showingFilters = false }
        else if showingStatusDetail { showingStatusDetail = false }
        else if showingDetail { showingDetail = false }
        else if listState.queryStatus.collecting { cancelBulkSelection() }
        else if !queryState.literal.isEmpty { queryState.literal = ""; searchChanged(); focusResults?() }
        else { return true }
        return false
    }
    /// 所有详情入口共享隐藏条件；隐藏是视觉策略，不禁止普通复制，by AI.Coding。
    public var canDisplayContents: Bool { !settings.hideContents }
    /// 卡片预览读取统一由ViewModel传递时间，不让视图直接选择真实时钟，by AI.Coding。
    func previewDetail(id: ClipID) async throws -> ClipDetail { try await store.detail(id: id, at: clock.now()) }
    /// 卡片和管理行共用副本回退；返回前校验记录仍可见且文件内容未换代。
    func fallbackFileCardPreview(_ detail: ClipDetail?) async -> FileCardPreview {
        guard let detail, !Task.isCancelled, canDisplayContents else { return .unavailable }
        let saved = detail.savedFileCopyIndexes.contains(0) ? try? await store.exportAccess(id: detail.summary.id) : nil
        let preview = await FileCardPreview.fallback(item: detail.payload.items.first, savedCopy: saved)
        guard !Task.isCancelled, let current = try? await previewMetadata(id: detail.summary.id),
              !Task.isCancelled, canDisplayContents,
              FileDetailStatus.Key(current.summary) == FileDetailStatus.Key(detail.summary) else { return .unavailable }
        return preview
    }
    /// 预览发布前仍复查持久可见性。
    func previewMetadata(id: ClipID) async throws -> ClipMetadata { try await store.metadata(id: id, at: clock.now()) }
    /// 只读取轻量字符数，不向视图暴露存储调用细节。
    func previewCharacterCount(id: ClipID) async throws -> Int? { try await store.textCharacterCount(id: id, at: clock.now()) }
    /// 图片主表示的已保存字节数；只读计数列，不加载正文。单张图片顺带读≤256KB前缀解析像素，失败只缺像素，by AI.Coding。
    func previewImageSize(id: ClipID) async throws -> (bytes: Int64, items: Int, pixels: PixelSize?)? {
        guard let size = try await store.imageByteCount(id: id, at: clock.now()) else { return nil }
        // 卡片离屏取消后不再排队读前缀，避免快速滚动时作废读取拖慢可见卡片。
        guard size.items == 1, !Task.isCancelled, let header = try? await store.imageHeaderPrefix(id: id, at: clock.now()), !Task.isCancelled else { return (size.bytes, size.items, nil) }
        let pixels = await Task.detached(priority: .utility) { ThumbnailRenderer.pixelSize(header: header) }.value
        return (size.bytes, size.items, pixels)
    }
    @Published public var showingDetail = false {
        didSet {
            if oldValue && !showingDetail {
                rememberNativePopoverDismissal(); previewFollowsSelection = false
                if panelVisible, imageTextOrigin == .detail { cancelImageText() }
            }
            if showingDetail && !canDisplayContents { showingDetail = false; return }
            if showingDetail, let editor = contentEditor {
                if !editor.hasChanges && !editor.saving { discardContentEdit() }
                else { showingDetail = false; requestCancelContentEdit() }
            }
        }
    }
    private var contentGeneration = UUID()
    private var transformMenuRequest = UUID()
    private var transformMenu: TransformMenuController?
    #if DEBUG
    /// 测试替换最后的窗口展示步骤，真实请求与取消流程仍执行，不弹窗、不激活应用，by AI.Coding。
    var presentTransformMenuForTesting: ((TransformMenuController, NSWindow, NSPoint) -> Void)?
    #endif
    private var dismissedPopoverClickSequence = false
    private var dismissedPopoverEventTime: TimeInterval?
    /// AppKit可能先关闭transient浮层再派发原点击；记住该事件，防止同一次按下穿透。
    private func rememberNativePopoverDismissal() {
        guard let event = NSApp?.currentEvent, event.type == .leftMouseDown, event.window is ClipPanel else { return }
        dismissedPopoverClickSequence = true; dismissedPopoverEventTime = event.timestamp
    }
    /// 浮层外的左键只关闭浮层；同一双击序列的后续按下也消费，避免误粘贴。
    func dismissPopoverForBackdropClick(count: Int, timestamp: TimeInterval? = nil) -> Bool {
        if count <= 1, timestamp == nil || timestamp != dismissedPopoverEventTime { dismissedPopoverClickSequence = false }
        if dismissedPopoverClickSequence { return true }
        guard contentEditorPresented || showingDetail || showingFilters || showingStatusDetail || showingCategoryEditor || transformMenu != nil else { return false }
        dismissedPopoverClickSequence = true
        dismissedPopoverEventTime = timestamp
        if contentEditorPresented { requestCancelContentEdit(); return true }
        if showingCategoryEditor && savingCategory { return true }
        if showingDetail { showingDetail = false }
        if showingFilters { showingFilters = false }
        if showingStatusDetail { showingStatusDetail = false }
        if showingCategoryEditor { showingCategoryEditor = false }
        transformMenu?.close()
        return true
    }
    private var quickLookTask: Task<Void, Never>?
    @Published public var showingCategoryEditor = false {
        didSet { if oldValue && !showingCategoryEditor { rememberNativePopoverDismissal() } }
    }
    @Published public private(set) var categoryBeingEdited: ClipCategory?
    @Published public var categoryDraft = ""
    @Published public private(set) var categoryError = ""
    @Published public private(set) var savingCategory = false
    private var queryID = UUID()
    #if DEBUG
    var guiQueryGeneration: UUID { queryID }
    private(set) var historyWindowQueryCount = 0
    private(set) var historyWindowRefreshCount = 0
    /// 验收包只通过生产持久化设置更新采集策略，by AI.Coding。
    func guiApplySettings(_ value: SettingsSnapshot) { settings = value; capture.updatePolicy(value) }
    #endif
    private var detailID = UUID()
    private var cursor: SearchCursor? { get { listState[\.cursor] } set { listState[\.cursor] = newValue } }
    private var searching: Task<Void, Never>?
    #if DEBUG
    /// 静默测试在结果产生后控制回写时机，发布版本不包含此钩子，by AI.Coding。
    var queryResultForTesting: (() async -> Void)?
    var bulkRequestForTesting: (() async -> Void)?
    #endif
    private var queryPending = false
    /// 输入身份不随时钟推进。已发布请求保留解析后的绝对日期，所有续页只换游标和页长。
    private struct SearchInput: Equatable {
        let literal: String
        let favorites: Bool
        let kind: ClipKind?
        let categories: Set<String>
        let source: String?
        let from: Date?
        let until: Date?
    }
    private var currentInput: SearchInput {
        .init(literal: query, favorites: favorites, kind: kind, categories: activeCategories, source: sourceFilter,
              from: dateFilterEnabled ? dateFrom : nil, until: dateFilterEnabled ? dateUntil : nil)
    }
    private var activeInput: SearchInput?
    private var locatedInput: SearchInput?
    private var publishedSearch: (input: SearchInput, request: SearchRequest, revision: Int64, generation: Int64)?
    /// 只标记已读取过命中片段的卡片。跳尾/全选的远端摘要留到进入视口时读取。
    private var matchedContextIDs = Set<ClipID>()
    private var contextRead: (ids: Set<ClipID>, task: Task<Void, Never>)?
    private var resultsMatchInput: Bool {
        guard !listState.queryStatus.switching, !listState.queryStatus.failed else { return false }
        guard let publishedSearch else {
            // 尚未打开历史时允许调用方直接指定记录，界面没有可用的旧选择。
            return !started && !queryPending && items.isEmpty && query.isEmpty
        }
        return publishedSearch.input == currentInput
    }
    /// 同一查询的普通预取不阻塞现有卡片。换范围与跨页收集期间不提交旧选择。
    var canActOnResults: Bool { resultsMatchInput && !listState.queryStatus.collecting && (publishedSearch == nil || !items.isEmpty) }
    private var delayedLoading: Task<Void, Never>?
    var historyBusy: Bool { queryPending || paging != nil || loading }
    private var detailing: Task<Void, Never>?
    private var metadataTask: Task<Void, Never>?
    private var selectionGeneration = UUID()
    private var pendingDeletion: Set<ClipID> = []
    private var changingHistory = false
    /// 在途破坏性操作可能稍后显示确认，主界面此时不得提前释放。
    var surfaceOperationPending: Bool { changingHistory || savingCategory }
    private var subscription: Task<Void, Never>?
    private var indexRepair: Task<Void, Never>?
    private var indexRepairNeedsPass = false
    private var visibilityDeadline: Task<Void, Never>?
    private let clock: any ClipClock
    private var savingSettings = false
    /// 连按暂停和恢复时，以最后一次操作为准，界面上的已保存状态仍由持久化结果决定。
    private var pendingRecordingPause: Bool?
    /// 从点击暂停到对应的设置成功提交，迟到的旧设置和保存失败都不能重新启用采集。
    private var manualPauseRequest: UUID?
    private func requestManualPause() {
        manualPauseRequest = UUID()
        capture.requestPause()
    }
    private func effectiveSettings(_ value: SettingsSnapshot) -> SettingsSnapshot {
        guard manualPauseRequest != nil else { return value }
        var paused = value
        paused.captureEnabled = false
        return paused
    }
    @Published public private(set) var recordUndoQuery: String?
    /// 最近一次变更后存储是否仍有可撤销删除，供菜单禁用状态使用，by AI.Coding。
    @Published public private(set) var canUndoDeletion = false
    public var canUndoFromSearch: Bool { recordUndoQuery != nil && recordUndoQuery == query }
    private var pendingSettingsEdits: [(inout SettingsSnapshot) -> Void] = []
    @Published private(set) var automaticUpdateMessage: String?
    @Published private var automaticUpdatesPaused = false
    private var queuedAutomaticUpdates: Bool?
    private var automaticUpdateRequest = UUID()
    /// 停止请求立即在会话生效，启用须等该请求持久化成功。
    var automaticUpdatesEnabled: Bool { settings.autoCheckUpdates && !automaticUpdatesPaused }
    var automaticUpdatesChanged: ((Bool) -> Void)?
    // 随下一批设置保存一起消费，连续点击清除只需一次事务。
    private var pendingImageTextClear = false
    // 编辑sheet跟随父面板显示，隐藏期间仅保留草稿，不留下独立可见窗口，by AI.Coding。
    @Published public private(set) var panelVisible = true
    private(set) var hiddenChanges = false
    private var settingsVisible = false
    private var sourcesNeeded = false
    private var sourcesTask: Task<Void, Never>?
    private var cheapMetadataTask: Task<Void, Error>?
    private var cheapMetadataGeneration = UUID()
    private var metadataNeedsRetry = false
    private struct CaptureNotice: Equatable { var reason: SkipReason; var at: Instant }
    @Published private var captureNotice: CaptureNotice?
    public nonisolated static let categoryDragType = "local.localclip.history-item"
    private var dragAccesses: [ClipExportAccess] = []
    private var dragFileSessions: [ImageDragSession] = []
    private var internalCategoryDrop = false
    private var dragCleanup: Task<Void, Never>?
    /// 导出元数据与预览共用注入时钟，by AI.Coding。
    var previewClock: any ClipClock { clock }
    private var categoryDrag: (token: String, ids: [ClipID], expiresAt: Instant)?
    /// 参数为是否淡出：用户关闭淡出，粘贴与入队立即隐藏，by AI.Coding。
    public var closePanel: ((Bool) -> Void)?
    /// 入场位移（pt），由面板显示驱动；减弱动态效果时保持0，by AI.Coding。
    @Published var panelEntrance: CGFloat = 0
    /// 修饰键恰好等于快速粘贴修饰键时显示⌘N角标，by AI.Coding。
    @Published var quickBadgesVisible = false
    /// 追加页读取失败时“更多历史”显示重试；下一次读取开始即清除，by AI.Coding。
    @Published private(set) var loadMoreFailed = false
    public var openSettings: (() -> Void)?
    /// 打开历史管理窗口并选中给定记录；空数组只打开窗口，by AI.Coding。
    public var openHistoryManager: (([ClipID]) -> Void)?
    var revealInHistoryManager: ((ClipID, [ClipID]) -> Void)?
    public var quitApplication: (() -> Void)?
    public var registerShortcut: ((Shortcut) -> Bool)?
    /// 粘贴队列快捷键只在队列进行中注册；由宿主接到系统全局快捷键，by AI.Coding。
    public var registerQueueShortcut: ((Shortcut) -> Bool)?
    public var unregisterQueueShortcut: (() -> Void)?
    /// 快速切换浮层快捷键（热键 id 3）；配置非 nil 时注册，清空时注销，by AI.Coding。
    public var registerQuickSwitchShortcut: ((Shortcut) -> Bool)?
    public var unregisterQuickSwitchShortcut: (() -> Void)?
    public var pasteQueueChanged: (() -> Void)?
    /// 第二个参数表示失败；回退（内容已复制）与失败使用不同图标，by AI.Coding。
    public var showPasteFeedback: ((String, Bool) -> Void)?
    /// 将单条记录钉在屏幕上；由宿主控制器接管生命周期，不绑定底部面板，by AI.Coding。
    public var pinToScreen: ((ClipID) -> Void)?
    public var panelInteractionChanged: (() -> Void)?
    public convenience init(store: HistoryStore, capture: CaptureCoordinator, paste: PasteCoordinator, derived: DerivedContentService, clock: any ClipClock = SystemClock()) {
        self.init(store: store, capture: capture, paste: paste, derived: derived, clock: clock, quickPreview: QuickPreview())
    }
    init(store: HistoryStore, capture: CaptureCoordinator, paste: PasteCoordinator, derived: DerivedContentService, clock: any ClipClock = SystemClock(), quickPreview: QuickPreview) {
        self.store = store; self.capture = capture; self.paste = paste; self.derived = derived; self.clock = clock
        self.quickPreview = quickPreview
        quickPreview.onPin = { [weak self] id in self?.pinClip(id) }
    }
    /// 隐藏内容时不创建悬浮卡片，其他情况交由独立控制器按 ID 去重处理，by AI.Coding。
    func pinClip(_ id: ClipID) {
        guard canDisplayContents else { return }
        pinToScreen?(id)
    }
    /// 列表先刷新；来源和空间仅在相关入口读取，事实仍来自存储，by AI.Coding。
    public func start(resumeCapture: Bool = false) async throws {
        settings = try await store.settings()
        configureHistoryViewport(width: historyViewport, cardWidth: HistoryView.cardSide(height: settings.panelHeight))
        categories = try await store.categories()
        capture.onState = { [weak self] state in self?.acceptCaptureState(state) }
        capture.onSourcePending = { [weak self] source in
            self?.onCaptureSource?(source)
            guard let self, !self.sourceSuggestions.contains(where: { $0.bundleID == source.bundleID }) else { return }
            self.sourcesNeeded = true
        }
        // 持久变更流已负责刷新，避免同一次采集同时触发两轮查询和布局。
        try await capture.start(resumeCapture: resumeCapture); settings = capture.policy; status = capture.state
        let stream = await store.events()
        subscription = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                // 新图片提交后在后台识别，不阻塞采集与查询；索引自身的写入只会命中运行中的任务而不重启。
                if case .changed = event {
                    self.prefixSources = nil
                    self.syncImageTextIndex(); self.refreshQueuePreview()
                    if self.listState.queryStatus.collecting {
                        self.cancelBulkSelection(); self.message = "历史已变化，请重新选择"
                    }
                }
                if case .derived = event {
                    if await self.store.longTextRepairPending { self.resumeIndexRepair() }
                    if self.settingsVisible { await self.refreshUsage() }
                    continue
                }
                if case .unavailable(.corruptPayload) = event {
                    self.capture.requestPause()
                    self.message = "数据库完整性检查失败，已暂停采集，请备份后重启"
                    continue
                }
                if case .unavailable = event { self.message = "提交后存储不可用，请重启。已提交操作不会重放。" }
                // 删除可能来自历史管理窗口；面板的⌘Z入口跟随存储里的真实撤销状态，by AI.Coding。
                self.assignIfChanged(\.canUndoDeletion, await self.store.undoAvailable())
                if await self.store.longTextRepairPending { self.resumeIndexRepair() }
                if !self.panelVisible {
                    self.hiddenChanges = true
                    let delay: Duration
                    if case .changed = event { delay = self.hiddenCadence.next(at: .now, base: self.hiddenRefreshDelay) }
                    else { delay = self.hiddenRefreshDelay }
                    self.prepareHiddenFirstScreen(after: delay)
                    // 历史管理窗口可在面板隐藏时增删分类；只刷新共享分类，不改面板筛选与选择，by AI.Coding。
                    await self.reloadCategories()
                    do { self.acceptSettings(try await self.store.settings()) }
                    catch { self.message = "存储状态读取失败" }
                    if self.settingsVisible { await self.refreshUsage() }
                    continue
                }
                // 不让全表元数据扫描挡住新卡片；保留原窗口与详情，by AI.Coding。
                self.refresh()
                let metadata = self.prepareEventMetadata()
                do {
                    try await metadata.value
                    if self.showingFilters { self.requestSourceSuggestions() }
                    if self.settingsVisible { await self.searching?.value; await self.refreshUsage() }
                }
                catch { self.message = "存储状态读取失败" }
            }
        }
        started = true
        // 启动期间的设置只在新策略和事件订阅就绪后保存，避免与自动恢复争用版本，by AI.Coding。
        if !pendingSettingsEdits.isEmpty || queuedAutomaticUpdates != nil {
            let edits = pendingSettingsEdits; pendingSettingsEdits.removeAll()
            updateSettings { value in for edit in edits { edit(&value) } }
        }
        // 启动时面板隐藏：直接备好首次打开的首屏与图片，by AI.Coding。
        if panelVisible { refresh() } else { prepareHiddenFirstScreen() }
        if showingFilters { requestSourceSuggestions() }
        syncImageTextIndex()
        resumeIndexRepair()
    }

    /// 旧库补建和释放空间后的重试复用同一任务，避免与前台查询争抢连续的写事务。
    private func resumeIndexRepair() {
        guard indexRepair == nil else {
            indexRepairNeedsPass = true
            return
        }
        indexRepair = Task { [weak self] in
            defer {
                // 当前任务最后一批结束时收到唤醒，也保留新一轮处理机会。
                let restart = self?.indexRepairNeedsPass == true && !Task.isCancelled
                self?.indexRepairNeedsPass = false
                self?.indexRepair = nil
                if restart { self?.resumeIndexRepair() }
            }
            while let self, !Task.isCancelled {
                do { if try await self.store.rebuildSearchIndex() == 0 { return } }
                catch { return }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }
    /// 打开面板显示第一张卡片：回到最左并选中首项；隐藏期间有新记录或首屏仍在准备时，随后的刷新也选中新的首项，by AI.Coding。
    func showFirstCard() {
        let needsScroll = historyOffset != 0 || scrollRestoration?.offset != 0
        scrollAnchor = nil; historyOffset = 0; firstCardPending = firstCardPending || hiddenChanges
        listState.update {
            // 已在最左侧时不再向 SwiftUI 发布新的滚动代次。仍复核首卡选择和元数据。
            if needsScroll { scrollRestoration = .init(offset: 0) }
            select(items.first?.id)
        }
    }
    private var firstCardPending = false
    /// 隐藏时把下次打开的首帧备好：回到首卡、只取最新首屏并预解码其图片，打开不再先露出旧列表，by AI.Coding。
    private func prepareHiddenFirstScreen(after delay: Duration = .zero) {
        guard started, !panelVisible else { return }
        hiddenRefresh?.cancel()
        let generation = UUID(); hiddenRefreshGeneration = generation; preparingFirstScreen = true; hiddenRefreshDelayed = delay > .zero
        hiddenRefresh = Task { [weak self] in
            defer { if self?.hiddenRefreshGeneration == generation { self?.preparingFirstScreen = false; self?.hiddenRefreshDelayed = false; self?.hiddenRefresh = nil } }
            if delay > .zero { do { try await Task.sleep(for: delay) } catch { return } }
            guard let self, !Task.isCancelled, !self.panelVisible else { return }
            self.hiddenRefreshDelayed = false
            self.hiddenChanges = false; self.firstCardPending = true
            // 隐藏期间可能删除了筛选中的分类：先过廉价元数据屏障裁剪筛选，再取首屏，by AI.Coding。
            _ = self.prepareEventMetadata(); self.showFirstCard(); self.refresh()
            await self.searching?.value
            guard !Task.isCancelled, !self.panelVisible else { return }
            await self.prewarmFirstScreenThumbnails()
            // 常驻后台时首屏仍会换代，不能只依靠关闭窗口时的那一次清理。
            // 关闭后的宽限期由原任务负责。新首屏就绪后再回收离屏图片，防止抢占打开路径。
            guard !Task.isCancelled, !self.panelVisible, self.hiddenRefreshGeneration == generation,
                  self.thumbnailCleanup == nil, !self.items.isEmpty, self.thumbnails.byteCount > 0 else { return }
            let before = self.thumbnails.byteCount
            self.thumbnails.retainOnly(Set(self.items.prefix(self.viewportPageSize).map(\.id)))
            if self.thumbnails.byteCount < before { await self.store.releaseThumbnailMemoryCache() }
        }
    }
    /// 首屏图片在隐藏期间解码进内存缓存，打开首帧直接命中而不经过加载占位；文件预览仍按每次打开的代次校验，by AI.Coding。
    private func prewarmFirstScreenThumbnails() async {
        for item in items.prefix(viewportPageSize) where item.kind == .image || item.kind == .mixed {
            guard !Task.isCancelled, !panelVisible else { return }
            let key = item.id as NSString
            guard thumbnails.object(forKey: key) == nil else { continue }
            let result = await derived.thumbnail(id: item.id)
            guard contains(item.id), case .image(let data) = result, let image = ThumbnailPreviewState(result).image else { continue }
            thumbnails.setObject(image, forKey: key, encodedBytes: data.count)
        }
    }
    /// 打开前首屏仍在准备时立即开始（跳过静默等待）并至多等待timeout；超时由打开后的首屏刷新兜底，by AI.Coding。
    func awaitHiddenFirstScreen(timeout: Duration) async {
        guard started, !panelVisible else { return }
        if hiddenChanges || hiddenRefreshDelayed { prepareHiddenFirstScreen() }
        let deadline = ContinuousClock.now + timeout
        // ponytail: 2ms轮询至多80ms，与历史管理窗口等待加载同一做法；需要更精确时改为续体通知。
        while preparingFirstScreen, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(2)) } catch { return }
        }
    }
    public func panelVisibilityChanged(_ visible: Bool, forPaste: Bool = false) {
        hiddenCadence = HiddenRefreshCadence()
        panelVisible = visible
        refreshPastePermissionNotice()
        thumbnailCleanup?.cancel(); thumbnailCleanup = nil
        hiddenRefresh?.cancel()
        if !visible {
            cancelContextRead()
            cancelBulkSelection()
            if !forPaste { cancelPanelImageText() }
            // 尚未打开的编辑请求与Space预览不在隐藏面板上弹出；已经输入的草稿保留到下次打开。
            contentEditRequest = UUID(); if quickLookTask != nil { endQuickLook() }
            answerPanelConfirmation(false)
            quickPreview.close()
            transformMenuRequest = UUID(); transformMenu?.close()
            cancelRename()
            let delay = thumbnailCleanupDelay
            thumbnailCleanup = Task { [weak self] in
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, !Task.isCancelled, !self.panelVisible else { return }
                // 仅释放可再生的离屏缓存；重开总回到首卡，保留首屏而非关闭前所在屏，by AI.Coding。
                self.thumbnails.retainOnly(Set(self.items.prefix(self.viewportPageSize).map(\.id)))
                self.thumbnailCleanup = nil
                await self.store.releaseThumbnailMemoryCache()
            }
            // 等关闭淡出结束再替换列表，淡出期间画面不跳变，by AI.Coding。
            prepareHiddenFirstScreen(after: hiddenRefreshDelay)
        }
        guard visible else { return }
        // 隐藏期间已备好首屏时不再查询；来源建议留到打开筛选时读取，by AI.Coding。
        guard hiddenChanges else { return }
        hiddenChanges = false
        refresh()
        let metadata = prepareEventMetadata()
        Task {
            do {
                try await metadata.value
                if showingFilters || sourcesNeeded { requestSourceSuggestions() }
            }
            catch { message = "存储状态读取失败" }
        }
    }
    /// 同值不发送Published通知，减少无关界面的重新计算，by AI.Coding。
    private func assignIfChanged<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<HistoryViewModel, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }
    /// 状态文字相同时仍发布新的忽略原因/时间，供非Observable采集器更新提示，by AI.Coding。
    private func acceptCaptureState(_ value: String) {
        assignIfChanged(\.status, value)
        assignIfChanged(\.captureNotice, capture.lastIgnored.map { CaptureNotice(reason: $0.0, at: $0.1) })
    }
    /// 仅廉价事实在SQL前完成，分类裁剪与查询签名一致；来源/空间不进入此屏障，by AI.Coding。
    private func prepareEventMetadata() -> Task<Void, Error> {
        let generation = UUID(); cheapMetadataGeneration = generation
        let task = Task { [weak self] in
            guard let self else { return }
            // 完成的屏障不保留失败；旧任务不能清除更新任务，重试仍先校正廉价事实，by AI.Coding。
            defer { if self.cheapMetadataGeneration == generation { self.cheapMetadataTask = nil } }
            do {
                self.assignIfChanged(\.categories, try await self.store.categories()); self.pruneCategoryFilters()
                self.acceptSettings(try await self.store.settings())
                if self.cheapMetadataGeneration == generation { self.metadataNeedsRetry = false }
            } catch {
                if self.cheapMetadataGeneration == generation { self.metadataNeedsRetry = true }
                throw error
            }
        }
        cheapMetadataTask = task
        return task
    }
    /// 策略改变才通知采集器，保留既有暂停与队列规则，by AI.Coding。
    private func acceptSettings(_ stored: SettingsSnapshot) {
        guard stored.revision >= settings.revision else { return }
        let value = effectiveSettings(stored)
        guard value != settings else { return }
        // 名称元数据不递增策略版本，不能清除正在持久化的即时暂停，by AI.Coding。
        let policyChanged = value.revision != settings.revision
        assignIfChanged(\.settings, value)
        if policyChanged { capture.updatePolicy(value) }
    }

    /// 候选进程启动恢复可能改变容量、设置或过期记录；旧进程重新持锁后再采用持久状态。
    func refreshAfterManualHandoff() async {
        do {
            let stored = try await store.settings()
            let restoreManualPause = !settings.captureEnabled && stored.captureEnabled
            // 失败候选可能已经持久化了启动时恢复采集。原会话未结束，必须继续尊重其暂停意图。
            if restoreManualPause { requestManualPause() }
            acceptSettings(stored)
            if restoreManualPause { setCaptureEnabled(false) }
            await reloadCategories()
            prefixSources = nil
            refresh()
        } catch {
            message = "重新读取历史状态失败"
        }
    }

    func restoreQueueShortcutAfterManualHandoff() {
        guard pasteQueueActive, let shortcut = activeQueueShortcut else { return }
        if registerQueueShortcut?(shortcut) != true { message = "无法重新注册粘贴队列快捷键" }
    }
    /// 合并来源读取并等列表发布；隐藏时保留失效标记到下一次打开，by AI.Coding。
    private func requestSourceSuggestions() {
        sourcesNeeded = true
        guard started, panelVisible || showingFilters, sourcesTask == nil else { return }
        sourcesTask = Task { [weak self] in
            guard let self else { return }
            defer { self.sourcesTask = nil }
            while self.sourcesNeeded, !Task.isCancelled, self.panelVisible || self.showingFilters {
                self.sourcesNeeded = false
                await self.searching?.value
                do { self.assignIfChanged(\.sourceSuggestions, try await self.store.sources()) }
                catch { self.message = "来源读取失败" }
            }
        }
    }
    /// 设置窗口显示时读取真实占用，不让后台捕获重复全量计量，by AI.Coding。
    public func settingsVisibilityChanged(_ visible: Bool) {
        settingsVisible = visible
        if visible { Task { await refreshUsage() } }
    }
    /// 所有空间发布复用同值检查；失败不伪造释放结果，by AI.Coding。
    private func refreshUsage() async {
        do { assignIfChanged(\.usage, try await store.usage()); assignIfChanged(\.dragFilesBytes, try await store.dragFilesBytes()) }
        catch { message = "空间计量失败" }
    }
    /// 手动清理历史输出文件；失败时如实提示，计量以实际剩余为准，by AI.Coding。
    public func clearDragFiles() {
        Task {
            do { try await store.clearDragFiles(); notice("已清理历史输出文件") }
            catch { message = "历史输出文件清理未完成，请检查访问权限" }
            await refreshUsage()
        }
    }
    /// 更新输入立即作废旧queryID，防抖20ms给检索和绘制保留延迟预算。
    /// 输入防抖；点击筛选是一次性动作，不等防抖直接查询，by AI.Coding。
    public func searchChanged(debounce: Bool = true) {
        // 同一在途请求合并分类行的多个属性观察，不打断定位或重复查询，by AI.Coding。
        if locatedInput == currentInput { return }
        if queryPending, activeInput == currentInput { return }
        if let recordUndoQuery, recordUndoQuery != query { self.recordUndoQuery = nil }
        search(debounce: debounce)
    }
    /// 捕获/删除/到期刷新不额外防抖。
    public func refresh() { search(debounce: false, preserveWindow: true) }
    /// 搜索框前缀条件与筛选面板合成一份请求；同一维度前缀优先，前缀不写回面板，清空搜索框即失效，by AI.Coding。
    private var parsedQuery: ParsedQuery {
        SearchQueryParser.parse(query, sources: querySources, categories: categories, now: clock.now())
    }
    private func searchRequest(_ parsed: ParsedQuery, queryID: UUID = UUID(), pageSize: Int = 50) -> SearchRequest {
        let bounds = dateBounds
        return SearchRequest(parsed.literal, favorites: favorites || parsed.favorites, kind: parsed.kind ?? kind, queryID: queryID, pageSize: pageSize,
                             categoryIDs: parsed.categoryIDs.isEmpty ? activeCategories : parsed.categoryIDs, sourceBundleID: parsed.sourceBundleID ?? sourceFilter,
                             from: parsed.from ?? (parsed.until == nil ? bounds?.0 : nil), until: parsed.until ?? (parsed.from == nil ? bounds?.1 : nil), sort: .manual)
    }
    /// app:前缀需要来源列表；面板未加载时按需读取一次，后续翻页沿用同一份，by AI.Coding。
    private var querySources: [SourceAttribution] { prefixSources ?? sourceSuggestions }
    private var prefixSources: [SourceAttribution]?
    /// 状态行显示的前缀条件与无法应用的原因；只在变化时发布，输入其他字符不重建列表，by AI.Coding。
    @Published public private(set) var queryConditions: [String] = []
    @Published public private(set) var queryProblems: [String] = []
    /// 每个查询所有者独立计时；旧加载任务不能向新查询发布，by AI.Coding。
    private func beginQueryLoading(_ generation: UUID) {
        cancelContextRead()
        queryPending = true; delayedLoading?.cancel()
        delayedLoading = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard let self, generation == self.queryID, self.queryPending else { return }
            self.loading = true
        }
    }
    /// 查询乱序保护与清晰加载/失败状态。
    private func search(debounce: Bool, preserveWindow requested: Bool = false) {
        locatedInput = nil
        cancelBulkSelection()
        let preserveWindow = requested && (publishedSearch == nil || resultsMatchInput)
        #if DEBUG
        if requested { historyWindowRefreshCount += 1 }
        #endif
        // 隐藏期间有新增的重开总回到首卡：只查首屏，不逐页读到旧窗口尾部，by AI.Coding。
        let keepsWindow = preserveWindow && !firstCardPending
        let windowSize = keepsWindow ? max(viewportPageSize, items.count) : viewportPageSize
        let previousSelection = selectedID
        let selectionAtStart = selectionGeneration
        let previousIndex = items.firstIndex { $0.id == previousSelection } ?? 0
        let tailCandidates = keepsWindow ? items.suffix(50).map(\.id) : []
        let previousSelections = keepsWindow ? selectedIDs.union(Set(previousSelection.map { [$0] } ?? [])) : []
        searching?.cancel(); paging?.cancel(); paging = nil; pendingPageNavigation = nil; queryID = UUID(); let id = queryID
        if !preserveWindow { scrollAnchor = nil; historyOffset = 0 }
        activeInput = currentInput; beginQueryLoading(id)
        if !preserveWindow {
            listState.queryStatus.update(switching: true)
            contentEditRequest = UUID(); transformMenuRequest = UUID(); transformMenu?.close()
            cancelPanelImageText()
        }
        searching = Task { [weak self] in
            guard let self else { return }
            defer {
                // 范围切换标记只由接管查询结束时清除；变更作废查询不提前露出新范围空提示，by AI.Coding。
                if id == queryID { queryPending = false; delayedLoading?.cancel(); delayedLoading = nil; listState.queryStatus.update(switching: false) }
            }
            do {
                // 服务P95约57ms；输入防抖缩至20ms，避免单防抖就耗尽100ms预算。
                if debounce { try await Task.sleep(for: .milliseconds(20)) }
                let metadata = cheapMetadataTask ?? (metadataNeedsRetry ? prepareEventMetadata() : nil)
                try await metadata?.value
                try Task.checkCancellation()
                guard id == queryID else { return }
                // 廉价元数据裁剪完成后才固定请求，避免已删分类发布旧空结果，by AI.Coding。
                if prefixSources == nil, query.range(of: "(^|\\s)app:", options: [.regularExpression, .caseInsensitive]) != nil {
                    let sources = try await store.sources()
                    guard id == queryID, !Task.isCancelled else { return }
                    prefixSources = sources
                    assignIfChanged(\.sourceSuggestions, sources)
                }
                guard id == queryID else { return }
                let input = currentInput, parsed = parsedQuery
                assignIfChanged(\.queryConditions, parsed.labels); assignIfChanged(\.queryProblems, parsed.problems)
                activeInput = input
                // 无效范围不能降级成全部历史，也不能通过快捷键操作上一次的选择，by AI.Coding。
                guard parsed.blockingProblems.isEmpty else {
                    publishedSearch = nil
                    listState.update {
                        loading = false; items = []; cursor = nil; select(nil)
                        listState.queryStatus.update(failed: false)
                    }
                    return
                }
                let request = searchRequest(parsed, queryID: id, pageSize: keepsWindow ? min(50, max(viewportPageSize, windowSize)) : viewportPageSize)
                let started = ContinuousClock.now
                #if DEBUG
                historyWindowQueryCount += 1
                #endif
                let previousWindow = max(windowSize, viewportPageSize)
                let page: SearchPage
                var contextIDs = Set<ClipID>()
                if keepsWindow, !tailCandidates.isEmpty, previousWindow > 50 || !request.literal.isEmpty {
                    // 大窗口和带词查询一次定位全部锚点，避免每页重新排名。另保留视口内的命中上下文。
                    let start = scrollAnchor.flatMap { anchor in items.firstIndex { $0.id == anchor.id } } ?? 0
                    contextIDs = Set(items.dropFirst(start).prefix(viewportPageSize + 1).map(\.id))
                    if let previousSelection { contextIDs.insert(previousSelection) }
                    page = try await store.historyWindow(request, minimum: previousWindow, selected: previousSelections,
                                                         tail: tailCandidates, contextIDs: contextIDs)
                } else {
                    // 首屏与普通浏览继续使用有界读取，无须扫描整库来定位已有的首卡。
                    var first = try await store.search(request)
                    if let cursor = first.next, let tail = tailCandidates.last,
                       !first.items.contains(where: { $0.id == tail }) || !previousSelections.isSubset(of: Set(first.items.map(\.id))) {
                        // 仅普通浏览额外探测一屏，常见的头部插入无需扫描全库；更远的锚点交由一次定位处理。
                        var extra = request; extra.cursor = cursor; extra.pageSize = viewportPageSize
                        let second = try await store.search(extra)
                        let ids = Set(first.items.map(\.id) + second.items.map(\.id))
                        if second.next != nil, !ids.contains(tail) || !previousSelections.isSubset(of: ids) {
                            page = try await store.historyWindow(request, minimum: previousWindow, selected: previousSelections, tail: tailCandidates)
                        } else {
                            var anchors = previousSelections
                            if let surviving = tailCandidates.last(where: ids.contains) { anchors.insert(surviving) }
                            let plan = planHistoryWindow(pages: [first, second], windowSize: previousWindow, anchors: anchors)
                            first.items = plan.items; first.next = plan.cursor
                            page = first
                        }
                    } else { page = first }
                }
                #if DEBUG
                await queryResultForTesting?()
                #endif
                try Task.checkCancellation()
                if settings.timingEnabled { StageTiming.record("history_query", since: started, count: page.items.count) }
                guard !Task.isCancelled, queryID == page.queryID, input == currentInput else { return }
                // 存储按修订和图片文字代次拒绝旧游标；发布前仍防御重复记录。
                var seen = Set<ClipID>()
                var visible = page.items.filter { isVisible($0) && seen.insert($0.id).inserted }
                // 识别结果可把旧尾卡提前，同时将用户刚选的另一张卡挤出窗口。
                // 仅当请求尚未带上这份新选择且有后续页时重取，已消失的旧目标不会触发循环。
                if keepsWindow, page.next != nil,
                   pickedSelection.contains(where: { !previousSelections.contains($0) && !seen.contains($0) }) {
                    refresh()
                    return
                }
                let clearedWhileLoading = selectionAtStart != selectionGeneration && selectedID == nil && pickedSelection.isEmpty
                if !request.literal.isEmpty {
                    contextIDs.formUnion(page.items.prefix(50).map(\.id))
                    if keepsWindow, let publishedSearch, publishedSearch.request.literal.utf8.elementsEqual(request.literal.utf8),
                       publishedSearch.generation == page.derivedGeneration, visible.count > 50 {
                        reuseMatchContexts(in: &visible, loaded: &contextIDs)
                    }
                } else { contextIDs.removeAll() }
                matchedContextIDs = contextIDs
                // 新记录插入头部时保留正在浏览的卡片与卡内偏移，不用旧像素位置显示别的记录，by AI.Coding。
                if preserveWindow, !cardReorderAnimationPending, historyOffset > 0,
                   let anchor = scrollAnchor, let index = visible.firstIndex(where: { $0.id == anchor.id }) {
                    let offset = max(0, HistoryView.cardInset + CGFloat(index) * historyStride + anchor.relative)
                    if abs(offset - historyOffset) > 0.5 { scrollRestoration = .init(offset: offset) }
                }
                publishedSearch = (input, request, page.revision, page.derivedGeneration)
                listState.update {
                    if !preserveWindow {
                        listState.replace(nil)
                        anchorID = nil
                        scrollAnchor = nil; historyOffset = 0
                        scrollRestoration = .init(offset: 0)
                        listState[\.scrollEpoch] += 1
                    }
                    if cardReorderAnimationPending {
                        listState[\.reorderRevision] += 1; cardReorderAnimationPending = false
                    }
                    items = visible; cursor = page.next; loading = false; listState.queryStatus.update(failed: false)
                    if preserveWindow {
                        // 用本轮实际可见行裁剪最新选择，不再逐项查询元数据。
                        listState.retain(itemIDs)
                        if firstCardPending { firstCardPending = false; select(items.first?.id) }
                        else if !clearedWhileLoading { selectAfterPruning(fallback: items.isEmpty ? nil : items[min(previousIndex, items.count - 1)].id) }
                    } else {
                        firstCardPending = false; select(items.first?.id)
                    }
                }
                queryPending = false
                if let scrollAnchor, let start = items.firstIndex(where: { $0.id == scrollAnchor.id }) {
                    loadViewportContexts(start: start)
                }
                scheduleVisibilityDeadline()
                fillHistoryViewport()
                if sourcesNeeded { requestSourceSuggestions() }
            } catch StoreError.invalidCursor { if id == queryID { refresh() } }
            catch is CancellationError { /* 旧输入取消无需报错。 */ }
            catch {
                guard id == queryID else { return }
                publishedSearch = nil
                listState.update { loading = false; items = []; cursor = nil; select(nil) }; listState.queryStatus.update(failed: true)
                message = error is SearchSnapshotChanged ? "历史记录持续变化，请稍后重试" : "历史查询失败，请重试"
            }
        }
    }
    public var hasMore: Bool { cursor != nil }
    /// 同词刷新只复用正文、标题、来源和识别代次均未变化的片段，避免一次插入让已读的深页退回正文开头。
    private func reuseMatchContexts(in rows: inout [ClipSummary], loaded: inout Set<ClipID>) {
        var indices: [ClipID: Int] = [:]
        for (index, item) in items.enumerated() where matchedContextIDs.contains(item.id) { indices[item.id] = index }
        for index in rows.indices {
            let row = rows[index]
            guard !loaded.contains(row.id), let oldIndex = indices[row.id] else { continue }
            let old = items[oldIndex]
            guard row.contentFingerprint != nil, old.contentFingerprint == row.contentFingerprint,
                  old.preview == row.preview, old.title == row.title, old.source == row.source else { continue }
            rows[index].context = old.context
            loaded.insert(row.id)
        }
    }
    private func cancelContextRead() {
        contextRead?.task.cancel()
        contextRead = nil
    }
    /// 只补一屏尚未解析的卡片。按 ID 筛选后才匹配，既不重排整库，也不改变分页和选择。
    private func loadViewportContexts(start: Int) {
        guard panelVisible, canDisplayContents, !queryPending, let publishedSearch,
              publishedSearch.input == currentInput, !publishedSearch.request.literal.isEmpty else { return }
        let window = start..<min(start + min(viewportPageSize + 1, 50), items.count)
        let ids = Set(items[window].compactMap { matchedContextIDs.contains($0.id) ? nil : $0.id })
        guard contextRead?.ids != ids else { return }
        cancelContextRead()
        guard !ids.isEmpty else { return }
        let task = Task { [weak self, store] in
            defer { if !Task.isCancelled { self?.contextRead = nil } }
            do {
                try await Task.sleep(for: .milliseconds(40))
                var request = publishedSearch.request
                request.cursor = nil; request.offset = 0; request.pageSize = ids.count
                let page = try await store.search(request, onlyIDs: ids)
                guard let self, !Task.isCancelled, self.panelVisible, self.canDisplayContents,
                      self.queryID == page.queryID, self.currentInput == publishedSearch.input,
                      page.revision == publishedSearch.revision, page.derivedGeneration == publishedSearch.generation else { return }
                let contexts = Dictionary(uniqueKeysWithValues: page.items.map { ($0.id, $0.context) })
                var rows = self.items, changed = false
                for index in window where rows.indices.contains(index) {
                    let row = rows[index]
                    guard let value = contexts[row.id], self.isVisible(row) else { continue }
                    self.matchedContextIDs.insert(row.id)
                    guard row.context != value else { continue }
                    rows[index].context = value; changed = true
                }
                // 只改命中片段，卡片身份和顺序不变，不重建全窗口 ID 集合。
                if changed { self.listState[\.items] = rows }
            } catch { /* 不用补充片段的读取失败覆盖已有搜索结果；再次滚动可重试。 */ }
        }
        contextRead = (ids, task)
    }
    /// 首屏只读足够填满可见区域的摘要；尺寸变化只补不足，不截断浏览窗口或选择，by AI.Coding。
    func configureHistoryViewport(width: CGFloat, cardWidth: CGFloat) {
        guard width.isFinite, cardWidth.isFinite, width > 48, cardWidth > 0 else { return }
        historyViewport = width; historyStride = cardWidth + HistoryView.cardSpacing
        viewportPageSize = min(50, max(1, Int(ceil((width - 2 * HistoryView.cardInset + HistoryView.cardSpacing) / historyStride))))
        fillHistoryViewport()
    }
    /// 发布后复核最新视口；补屏查询只取缺少的行，零偏移也不会一直留空，by AI.Coding。
    private func fillHistoryViewport() {
        if started, !historyBusy, hasMore, items.count < viewportPageSize { loadMore(advanceSelection: false, pageSize: viewportPageSize - items.count) }
    }
    /// 只在实际滚动后预读一屏距离内的下一批；首屏布局/卡片appear不能级联加载，by AI.Coding。
    func historyScrolled(offset: CGFloat, epoch: Int) {
        // 已移除列表的排队回调不能污染新查询的锚点或触发额外分页，by AI.Coding。
        guard epoch == listState.snapshot.scrollEpoch else { return }
        guard historyViewport > 0, offset.isFinite else { return }
        historyOffset = max(0, offset)
        if !items.isEmpty {
            let index = min(items.count - 1, max(0, Int(floor((historyOffset - HistoryView.cardInset) / historyStride))))
            scrollAnchor = (items[index].id, historyOffset - (HistoryView.cardInset + CGFloat(index) * historyStride))
            loadViewportContexts(start: index)
        }
        guard historyOffset > 1, !dragActive, !historyBusy, hasMore else { return }
        let end = 2 * HistoryView.cardInset + CGFloat(items.count) * historyStride - HistoryView.cardSpacing
        if end - (historyOffset + historyViewport) < historyViewport { loadMore() }
    }
    /// 分页携带同输入和storeRevision；失效时重新查询。
    public func loadMore() { loadMore(advanceSelection:false) }
    /// 键盘到达页尾时延续选择，不能把第50条当成历史终点。
    private func loadMore(advanceSelection:Bool, extend: Bool = false, pageSize: Int? = nil) {
        guard let cursor, let publishedSearch, publishedSearch.input == currentInput else { return }
        if historyBusy {
            // 预读正在进行时记住页尾方向键，页面返回后继续选择，不要求用户再按一次，by AI.Coding。
            if advanceSelection, paging != nil { pendingPageNavigation = (selectedID, extend) }
            return
        }
        let id = queryID; loading = true; loadMoreFailed = false
        let previousCount = items.count, previousSelection = selectedID
        var request = publishedSearch.request
        request.cursor = cursor; request.pageSize = pageSize ?? min(50, max(8, viewportPageSize * 2))
        // 一个在途分页任务合并连续滚动；查询切换立即取消，旧页不能混入新筛选，by AI.Coding。
        paging = Task {
            do {
                let started = ContinuousClock.now
                let page = try await store.search(request)
                if settings.timingEnabled { StageTiming.record("history_query", since: started, count: page.items.count) }
                guard !Task.isCancelled, id == queryID else { return }
                guard publishedSearch.input == currentInput else { paging = nil; loading = false; return }
                var seen = Set(items.map(\.id))
                if !request.literal.isEmpty { matchedContextIDs.formUnion(page.items.map(\.id)) }
                listState.update {
                    items += page.items.filter { isVisible($0) && seen.insert($0.id).inserted }; self.cursor = page.next; loading = false
                    let queued = pendingPageNavigation; pendingPageNavigation = nil; paging = nil
                    let advance = (advanceSelection && selectedID == previousSelection) || (queued != nil && queued?.selection == selectedID)
                    if advance, items.count > previousCount { if queued?.extend ?? extend { choose(items[previousCount].id, modifiers: .shift) } else { select(items[previousCount].id, keepDetail: previewFollowsSelection) } }
                }
                scheduleVisibilityDeadline()
                fillHistoryViewport()
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled, id == queryID else { return }
                loading = false
                // 游标失效会自动重查当前窗口，成功后仍能正常续页。
                if (error as? StoreError) != .invalidCursor { loadMoreFailed = true }
                refresh()
            }
        }
    }
    /// 高亮立即更新；快速连续选择取消旧元数据请求，完整正文仅在详情打开时读取。
    public func select(_ id: ClipID?, preserveSelection: Bool = false, keepDetail: Bool = false) {
        guard !dragActive else { return }
        cancelBulkSelection()
        if !preserveSelection { listState.replace(id); anchorID = id }
        if selectedID == id {
            guard let id else { return }
            // 同一ID仅元数据变化时保留正文；内容变化时重载详情，避免复制或检视旧版本。
            metadataTask?.cancel()
            let generation = selectionGeneration
            metadataTask = Task {
                guard let latest = try? await store.metadata(id: id, at: clock.now()),
                      !Task.isCancelled, selectedID == id, generation == selectionGeneration else { return }
                selectedMetadata = latest
                if var detail, detail.summary.id == id {
                    if !FileDetailStatus.sameContent(detail.summary, latest.summary) {
                        invalidateDetail(); if showingDetail { loadDetail() }
                    } else { detail.summary = latest.summary; detail.categoryIDs = latest.categoryIDs; detail.revision = latest.revision; self.detail = detail }
                }
            }
            return
        }
        // 普通选卡同步关闭旧详情，显式详情入口随后打开目标，避免视图异步回调误关闭新弹窗。
        if showingDetail && !keepDetail { showingDetail = false }
        // Space打开的预览窗口与Quick Look一致随方向键换选；其它换选关闭窗口，by AI.Coding。
        let followPreview = keepDetail && previewFollowsSelection && quickPreview.isVisible
        invalidateSelection(keepPreview: followPreview); selectedID = id
        guard let id else { if followPreview { quickPreview.close() }; return }
        if followPreview { quickLook() }
        let generation = selectionGeneration
        metadataTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: .milliseconds(25))
                let metadata = try await store.metadata(id: id, at: clock.now())
                guard !Task.isCancelled, generation == selectionGeneration, selectedID == id,
                      isVisible(metadata.summary) else { return }
                selectedMetadata = metadata
            } catch is CancellationError { }
            catch { if generation == selectionGeneration { selectedMetadata = nil } }
        }
        if showingDetail { loadDetail() }
    }
    /// 明确打开指定卡片详情；不依赖主队列与 SwiftUI onChange 的先后顺序，by AI.Coding。
    func showDetail(id: ClipID) {
        guard canActOnResults, canDisplayContents, contains(id), !dragActive else { return }
        select(id); previewFollowsSelection = false; showingDetail = true
        detailVisibilityChanged()
    }
    /// 详情显示才加载完整格式；关闭时释放大内容，保留轻量选择状态。
    public func detailVisibilityChanged() {
        panelInteractionChanged?()
        // 关闭详情只是释放预览；从详情接续的转换不应被视为记录失效而取消，by AI.Coding。
        if showingDetail { loadDetail() } else { invalidateDetail(cancelTransformMenu: false, keepPreview: true) }
    }
    private func loadDetail() {
        guard canDisplayContents, let id = selectedID, !pendingDeletion.contains(id) else { return }
        if detail?.summary.id == id { return }
        invalidateDetail(); detailLoading = true
        let generation = detailID
        detailSlowTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard let self, !Task.isCancelled, generation == detailID, detailLoading else { return }
            detailSlow = true
        }
        detailing = Task { [weak self] in
            guard let self else { return }
            do {
                #if DEBUG
                if detailDelayForTesting > .zero { try await Task.sleep(for: detailDelayForTesting) }
                #endif
                let detail = try await store.detail(id: id, at: clock.now())
                guard !Task.isCancelled, generation == detailID, canDisplayContents, selectedID == id, showingDetail else { return }
                guard isVisible(detail.summary) else { revalidateVisibleContent(); return }
                // 正文高亮、识别结果与原图都在弹出前备好；弹窗只在详情发布后出现，不先显示加载态再撑高，by AI.Coding。
                let content = try await ClipDetailContent.load(detail)
                guard !Task.isCancelled, generation == detailID, canDisplayContents, selectedID == id else { return }
                let latest = try await store.metadata(id: id, at: clock.now())
                guard generation == detailID, canDisplayContents, selectedID == id, isVisible(latest.summary), !pendingDeletion.contains(id) else { return }
                // 异步高亮期间正文可能被编辑，旧详情不能在新摘要之后发布，by AI.Coding。
                guard FileDetailStatus.sameContent(detail.summary, latest.summary) else {
                    invalidateDetail(); if showingDetail { loadDetail() }; return
                }
                richPreview = content.richPreview; detailInspection = content.inspection; detailHighlight = content.highlight
                if detail.summary.kind == .image || detail.summary.kind == .mixed {
                    image = content.image
                    if image == nil { previewMessage = "原图预览不可用或超过40MP；原始格式仍保留" }
                }
                detailEditable = content.editable
                self.detail = detail; detailLoading = false; detailSlowTask?.cancel(); detailSlow = false
            } catch { if generation == detailID { invalidateDetail(); detailFailed = !(error is CancellationError) } }
        }
    }
    /// 存储变更/删除作废两个请求世代，不让旧详情或旧元数据重新覆盖当前选择。
    private func invalidateSelection(keepPreview: Bool = false) {
        metadataTask?.cancel(); metadataTask = nil; selectionGeneration = UUID(); selectedMetadata = nil
        invalidateDetail(keepPreview: keepPreview)
    }
    /// 数据变更使派生内容与转换一起失效；单纯收起详情只释放预览，by AI.Coding。
    /// keepPreview：仅收起详情弹窗时保留预览窗口与待弹出的预览，换卡或内容变化仍一并关闭，by AI.Coding。
    private func invalidateDetail(cancelTransformMenu: Bool = true, keepPreview: Bool = false) {
        detailing?.cancel(); detailing = nil; detailID = UUID()
        if !keepPreview { quickLookTask?.cancel(); quickLookTask = nil; contentGeneration = UUID(); quickPreview.close() }
        // 选择/内容变更仍关闭旧转换；详情移交焦点的延迟回调不能销毁新菜单，by AI.Coding。
        if cancelTransformMenu { transformMenuRequest = UUID(); transformMenu?.close() }
        if detailEditable { detailEditable = false }
        if detail != nil { detail = nil }; if image != nil { image = nil }; if richPreview != nil { richPreview = nil }
        if detailInspection != nil { detailInspection = nil }; if detailHighlight != nil { detailHighlight = nil }
        if !previewMessage.isEmpty { previewMessage = "" }; if detailLoading { detailLoading = false }
        if !keepPreview || quickLookTask == nil { detailSlowTask?.cancel(); detailSlowTask = nil; if detailSlow { detailSlow = false } }
        if detailFailed { detailFailed = false }
    }
    /// 状态槽“重试”：保持详情打开意图，重新读取当前选择，by AI.Coding。
    func retryDetail() {
        guard showingDetail else { return }
        loadDetail()
    }
    /// 已发布卡片与详情也必须在到期边界消失，不能等待每分钟物理清理。
    private func isVisible(_ item: ClipSummary) -> Bool {
        !pendingDeletion.contains(item.id) && (settings.retentionDays == 0 || item.isProtected || item.retentionAnchor > clock.now() - Int64(settings.retentionDays) * dayMS)
    }
    /// 主选项失效时先聚焦仍选中的卡片，整组选项都消失才选相邻卡片，by AI.Coding。
    private func selectAfterPruning(fallback: ClipID?) {
        let picks = pickedSelection
        guard let first = picks.first else { select(fallback); return }
        let focus = selectedID.flatMap { picks.contains($0) ? $0 : nil } ?? first
        if let anchorID, !contains(anchorID) { self.anchorID = focus }
        select(focus, preserveSelection: true)
    }
    /// 唤醒和精确截止任务复查内存状态；所有异步发布同时调用相同规则。
    func revalidateVisibleContent() {
        refreshQueuePreview()
        let previousIDs = itemIDs
        if items.contains(where: { !isVisible($0) }) { items.removeAll { !isVisible($0) } }
        listState.remove(previousIDs.subtracting(itemIDs).union(pendingDeletion))
        if let detail, !isVisible(detail.summary) { invalidateDetail() }
        if let selectedID, !contains(selectedID) { selectAfterPruning(fallback: items.first?.id) }
        // 本页到期后重新取第一页，让更旧但仍有效的收藏不会困在不可见的下一页。
        if previousIDs.count != items.count { refresh() }
        scheduleVisibilityDeadline()
    }
    /// 只安排当前可见普通内容的最近期限，避免持续轮询全库。
    private func scheduleVisibilityDeadline() {
        visibilityDeadline?.cancel(); visibilityDeadline = nil
        guard settings.retentionDays > 0 else { return }
        let ordinary = items.filter { !$0.isProtected }
        guard let deadline = ordinary.map({ $0.retentionAnchor + Int64(settings.retentionDays) * dayMS }).min() else { return }
        let delay = deadline - clock.now()
        if delay <= 0 { revalidateVisibleContent(); return }
        visibilityDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.revalidateVisibleContent()
        }
    }
    /// 搜索上下键选择记录后进入结果，下一次Return可直接执行；空结果或查询中保留输入焦点，by AI.Coding。
    func navigateFromSearch(_ delta: Int) {
        guard resultsMatchInput, !queryPending, !items.isEmpty, !dragActive else { return }
        navigate(delta)
        focusResults?()
    }
    /// 搜索焦点中的方向键导航与默认Enter操作。
    public func navigate(_ delta: Int) {
        guard resultsMatchInput, !items.isEmpty else { return }
        cancelBulkSelection()
        let current = items.firstIndex { $0.id == selectedID } ?? 0
        if delta > 0, current == items.count - 1, hasMore { loadMore(advanceSelection:true); return }
        select(items[min(items.count - 1, max(0, current + delta))].id, keepDetail: previewFollowsSelection)
    }
    // 在创建任务前占用入口，连续按键与双击共享同一个状态，by AI.Coding。
    private(set) var panelPasteInProgress = false
    /// 按配置动作执行；输出状态不会写成目标已接收。
    public func perform(_ format: OutputFormat? = nil, action: PasteAction? = nil, transform: TextTransform? = nil, join: JoinStyle = .newline, ids: [ClipID]? = nil) {
        let ids = ids ?? pickedSelection
        guard canActOnResults, !panelPasteInProgress, !ids.isEmpty,
              publishedSearch == nil || ids.allSatisfy({ contains($0) }) else { return }
        let input = currentInput, fingerprints = outputFingerprints(for: ids)
        panelPasteInProgress = true
        Task {
            defer { panelPasteInProgress = false }
            // 显式标注主线程闭包，供异步输出前后复核输入和所选记录，by AI.Coding。
            let isCurrent: @MainActor @Sendable () -> Bool = {
                self.canActOnResults && input == self.currentInput
                    && (self.publishedSearch == nil || ids.allSatisfy { self.contains($0) })
            }
            guard isCurrent() else { return }
            let request = PasteRequest(ids: ids, format: format ?? settings.defaultFormat, action: action ?? settings.defaultAction,
                                       target: pasteTarget(), transform: transform, join: join)
            let outcome = await outputOutcome(request, expectedFingerprints: fingerprints, isCurrent: isCurrent)
            showPasteResult(outcome)
            notifyPasteResult(outcome.result)
        }
    }
    /// 输出并记录使用；面板与历史管理窗口共用，结果提示由调用方决定，by AI.Coding。
    func output(_ request: PasteRequest, expectedFingerprints: [ClipID: String] = [:],
                validateSelection: (@MainActor () async throws -> Void)? = nil,
                isCurrent: @MainActor () -> Bool = { true }) async -> PasteResult {
        await outputOutcome(request, expectedFingerprints: expectedFingerprints,
                            validateSelection: validateSelection, isCurrent: isCurrent).result
    }
    /// 钉住窗口需要区分原记录失效，完成的输出仍经由面板共用的使用记录流程。
    func outputOutcome(_ request: PasteRequest, expectedFingerprints: [ClipID: String] = [:],
                       validateSelection: (@MainActor () async throws -> Void)? = nil,
                       willRecordUse: @MainActor () -> Void = {},
                       isCurrent: @MainActor () -> Bool = { true }) async -> PasteOutcome {
        let outcome = await paste.performOutcome(request, expectedFingerprints: expectedFingerprints,
                                                validateSelection: validateSelection, isCurrent: isCurrent)
        await recordUse(request.ids, outcome.result, willRecordUse: willRecordUse)
        return outcome
    }
    /// 按完整选择检查，不能由当前主卡片代表其它所选项目，by AI.Coding。
    func canCopyAsText(_ ids: Set<ClipID>) async -> Bool {
        (try? await store.canCopyAsText(ids, at: clock.now())) == true
    }
    private var renameGeneration = UUID()
    private var renameTask: Task<Void, Never>?
    @Published public private(set) var renamingID: ClipID?
    @Published private(set) var contentEditor: ClipContentEditorState?
    private var contentEditRequest = UUID()
    /// 隐藏面板或内容时只保留草稿，不能继续拦截历史复制等快捷键，by AI.Coding。
    var contentEditorPresented: Bool { contentEditor != nil && canDisplayContents && panelVisible }
    /// 所选记录的快捷键入口复用菜单编辑行为，多选时不任取一项，by AI.Coding。
    func editSelectedContent() {
        guard selectedIDs.count == 1, let id = selectedID else { return }
        beginContentEdit(id)
    }
    /// 读取完整载荷后再显示编辑器，原卡片双击粘贴和标题重命名保持原样，by AI.Coding。
    func beginContentEdit(_ id: ClipID) {
        guard canActOnResults else { return }
        if let existing = contentEditor {
            if existing.id == id { return }
            if !existing.hasChanges && !existing.saving { discardContentEdit() }
            else { requestCancelContentEdit(); return }
        }
        guard canDisplayContents, panelVisible, !dragActive, contains(id), contentEditor == nil else { return }
        cancelRename(); showingDetail = false; showingCategoryEditor = false; showingFilters = false; showingStatusDetail = false
        let request = UUID(); contentEditRequest = request
        Task {
            do {
                let detail = try await store.detail(id: id, at: clock.now())
                guard request == contentEditRequest, panelVisible, canDisplayContents, contains(id), contentEditor == nil else { return }
                guard let editor = ClipContentEditorState(detail: detail) else { message = ContentEditError.unsupportedContent.message; return }
                contentEditor = editor
                panelInteractionChanged?()
                await editor.detectLanguage()
            } catch { if request == contentEditRequest { message = ClipContentEditorState.loadFailure } }
        }
    }
    /// 取消有修改时先确认，失焦或列表刷新不删除草稿，by AI.Coding。
    func requestCancelContentEdit() {
        guard let editor = contentEditor, !editor.saving else { return }
        if editor.hasChanges { editor.confirmingDiscard = true } else { discardContentEdit() }
    }
    /// 明确放弃后释放草稿，不向存储发送写操作，by AI.Coding。
    func discardContentEdit() {
        guard contentEditor?.saving != true else { return }
        contentEditor = nil; contentEditRequest = UUID(); panelInteractionChanged?()
    }
    /// 保存失败保留草稿和错误；只在原子提交成功后关闭编辑器，by AI.Coding。
    func saveContentEdit() {
        guard let editor = contentEditor, let saving = editor.save(to: store) else { return }
        Task {
            guard await saving.value else { return }
            finishSavedContentEdit(editor)
            notice("内容已保存"); panelInteractionChanged?()
        }
    }
    /// 保存成功时编辑器仍处于锁定态，不能使用只允许未保存态的 discard 入口。
    func finishSavedContentEdit(_ editor: ClipContentEditorState) {
        if contentEditor === editor { contentEditor = nil; contentEditRequest = UUID(); panelInteractionChanged?() }
    }
    static let renameFailure = "重命名失败：名称需为单行且不超过1024字节，记录和容量仍须有效"
    /// 只编辑指定卡片的名称，不改变单选/多选与当前滚动窗口，by AI.Coding。
    public func beginRename(_ id: ClipID) {
        guard canActOnResults, !dragActive, contains(id), contentEditor == nil else { return }
        renameGeneration = UUID(); renamingID = id
    }
    /// 取消仅移除编辑状态，不写库，by AI.Coding。
    public func cancelRename(id: ClipID? = nil) {
        if let id, id != renamingID { return }
        renameGeneration = UUID(); renamingID = nil
    }
    /// 本地输入变动只推进草稿版本，不发布全局状态或改写已提交的名称。
    func renameDraftChanged(id: ClipID) {
        guard renamingID == id else { return }
        renameGeneration = UUID()
    }
    /// 按提交顺序保存；旧结果不得关闭用户继续编辑或再次提交的新草稿。
    public func saveRename(id: ClipID, title: String) {
        guard renamingID == id else { return }
        renameGeneration = UUID()
        let generation = renameGeneration, previous = renameTask
        renameTask = Task {
            await previous?.value
            do {
                try await store.renameClip(id: id, title: title)
                guard generation == renameGeneration else { return }
                renamingID = nil
                notice("已重命名")
            }
            catch {
                if generation == renameGeneration { message = Self.renameFailure }
            }
        }
    }
    /// 切换前等待与原入口相同的改名任务；失败继续保留编辑界面。
    func saveRenameBeforeLeaving(id: ClipID, title: String) async -> Bool {
        saveRename(id: id, title: title)
        await renameTask?.value
        return renamingID == nil
    }
    /// 只绑定操作发起时显示的版本；重复行不会导致字典初始化失败。
    func outputFingerprints(for ids: [ClipID]) -> [ClipID: String] {
        let requested = Set(ids)
        var fingerprints: [ClipID: String] = [:]
        for item in items where requested.contains(item.id) {
            fingerprints[item.id] = item.outputFingerprint
        }
        return fingerprints
    }
    /// 双击恢复原格式后向原应用焦点粘贴；Finder文件对象仍复制到其当前实际目录。
    public func doubleClick(_ id: ClipID) {
        guard canActOnResults, !panelPasteInProgress, !paste.isPerforming, contains(id) else { return }
        panelPasteInProgress = true
        if !selectedIDs.contains(id) { select(id) }
        focusResults?()
        let ids = orderedSelection, input = currentInput
        let fingerprints = outputFingerprints(for: ids)
        let rememberedTarget = pasteTarget()
        let copyFiles = rememberedTarget?.bundleID == "com.apple.finder"
            && items.allSatisfy { fingerprints[$0.id] == nil || $0.kind == .file }
        Task {
            defer { panelPasteInProgress = false }
            guard input == currentInput, canActOnResults, ids.allSatisfy({ fingerprints[$0] != nil && contains($0) }) else { return }
            let outcome = await paste.performOutcome(.init(ids: ids, format: .original, action: copyFiles ? .copy : .directPaste, target: rememberedTarget),
                                                    copyFilesToFinder: copyFiles, expectedFingerprints: fingerprints,
                                                    isCurrent: { self.canActOnResults && self.currentInput == input })
            showPasteResult(outcome)
            notifyPasteResult(outcome.result)
            await recordUse(ids, outcome.result)
        }
    }
    /// 内容已写入剪贴板的结果视为一次使用；按设置置前，失败不影响已完成的复制，by AI.Coding。
    private func recordUse(_ ids: [ClipID], _ result: PasteResult, willRecordUse: @MainActor () -> Void = {}) async {
        guard settings.moveUsedToFront else { return }
        switch result {
        case .copied, .commandSent, .filesCopied, .fallback:
            willRecordUse()
            try? await store.touch(ids: ids, at: clock.now())
        case .failed: break
        }
    }
    /// 统一粘贴/复制气泡反馈；底部面板仅提示失败、回退与智能粘贴降级，钉住卡片另提示复制结果，by AI.Coding。
    func notifyPasteResult(_ result: PasteResult, includeCopy: Bool = false) {
        // 授权向导已说明原因和操作，不再叠加同义提示，by AI.Coding。
        if AccessibilityGuide.shared.isVisible { return }
        let text = paste.smartPasteNotice.map { result.message + "；" + $0 } ?? result.message
        switch result {
        case .fallback: showPasteFeedback?(text, false)
        case .failed: showPasteFeedback?(text, true)
        case _ where paste.smartPasteNotice != nil: showPasteFeedback?(text, true)
        case .copied, .filesCopied: if includeCopy { showPasteFeedback?(text, false) }
        default: break
        }
    }
    /// 破坏性操作只能经预览和用户确认；过期token要求再次预览。
    /// 确认位置按调用来源在发起时确定，不在预览返回后读取当时的key窗口，by AI.Coding。
    public func change(_ change: HistoryChange, fromSettings: Bool = false, completion: ((Bool) -> Void)? = nil) {
        let targets: [ClipID]?
        switch change {
        case .favorite(let id, _): targets = [id]
        case .favorites(let ids, _), .category(let ids, _, _), .delete(let ids): targets = ids
        default: targets = nil
        }
        if targets != nil, !canActOnResults { completion?(false); return }
        let input = currentInput, selection = selectedIDs
        let versions = targets.map { outputFingerprints(for: $0) }
        @MainActor func stillCurrent() -> Bool {
            guard let targets else { return true }
            return input == currentInput && canActOnResults && selection == selectedIDs &&
                   versions == outputFingerprints(for: targets)
        }
        guard !changingHistory else { completion?(false); return }
        changingHistory = true
        Task {
            var succeeded = false
            defer { changingHistory = false; completion?(succeeded) }
            do {
                let result = try await commit(change, matching: versions ?? [:], isCurrent: { _ in stillCurrent() }, confirm: { preview in
                    confirmingChange = true; panelInteractionChanged?()
                    let accepted = fromSettings ? await ChangeConfirmation.confirm(preview) : await confirmInPanel(preview)
                    confirmingChange = false; panelInteractionChanged?()
                    return accepted
                }, willApply: {
                    cancelBulkSelection(); paging?.cancel(); paging = nil; pendingPageNavigation = nil
                    searching?.cancel(); delayedLoading?.cancel(); queryPending = false; queryID = UUID(); cursor = nil; loading = false
                    invalidateSelection()
                    if case .delete(let ids) = change {
                        // 确认后仅撤销被删记录，保留相邻卡片；在途旧查询也受删除集合过滤。
                        let previous = items.firstIndex(where: { $0.id == selectedID }) ?? 0
                        listState.remove(Set(ids)); pendingDeletion.formUnion(ids)
                        withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .snappy(duration: 0.2)) { items.removeAll { pendingDeletion.contains($0.id) } }
                        selectAfterPruning(fallback: items.isEmpty ? nil : items[min(previous, items.count - 1)].id)
                    } else { selectedMetadata = nil }
                }, didApply: {
                    // 提交前查询已作废；提交事件拥有刷新，不能在返回时取消新版本查询，by AI.Coding。
                    pendingDeletion.removeAll()
                })
                guard let result else { return }
                if case .delete = change { recordUndoQuery = canUndoDeletion ? query : nil }
                notice(changeMessage(change, result: result)); succeeded = true
            } catch StoreError.stalePreview {
                pendingDeletion.removeAll()
                message = "历史已变化，请重新预览并确认"
                if input == currentInput { refresh() }
            }
            catch { pendingDeletion.removeAll(); message = "变更未完成，旧内容保持或存储不可用，请检查状态"; refresh() }
        }
    }
    /// 预览→确认→提交→容量/计量/撤销收尾；面板与历史管理窗口共用，确认方式与界面反馈由调用方决定。
    /// 用户取消返回nil；willApply在提交前、didApply在提交成功后立即执行，by AI.Coding。
    func commit(_ change: HistoryChange, matching fingerprints: [ClipID: String] = [:],
                selection: SearchValidity? = nil,
                isCurrent: (ChangePreview) -> Bool = { _ in true }, confirm: (ChangePreview) async -> Bool,
                willApply: () -> Void = {}, didApply: () -> Void = {}) async throws -> ChangeResult? {
        let preview = try await store.preview(change, matching: fingerprints, validating: selection)
        // 调用方的目标集合基于旧版本时不提交，by AI.Coding。
        guard isCurrent(preview) else { throw StoreError.stalePreview }
        if preview.requiresConfirmation {
            guard await confirm(preview) else { return nil }
            guard isCurrent(preview) else { throw StoreError.stalePreview }
        }
        willApply()
        // 删除与磁盘补存的交接在协调器中完成，提交失败不丢弃原任务。
        let result = try await capture.applyHistoryChange(preview)
        // 新删除替换全局撤销包，旧的搜索框撤销资格随之失效；面板删除在返回后重新绑定，by AI.Coding。
        if case .delete = change { recordUndoQuery = nil }
        didApply()
        await capture.refreshCapacity()
        // 删除和容量/期限操作后更新计量，其他变更只在设置窗口可见时读取，by AI.Coding。
        switch change {
        case .delete, .clearOrdinary, .quota, .retention, .deleteCategory: await refreshUsage()
        default: if settingsVisible { await refreshUsage() }
        }
        canUndoDeletion = await store.undoAvailable()
        return result
    }
    /// 分类归属成功后明确目标名称；只有提交完成才报告加入成功。
    /// 结果在界面上已可见，只给简短提示；删除保留撤销入口，by AI.Coding。
    func changeMessage(_ change: HistoryChange, result: ChangeResult) -> String {
        switch change {
        case .category(_, let categoryID, true): "已加入“\(categories.first(where: { $0.id == categoryID })?.name ?? "分类")”"
        case .category(_, _, false): "已移出分类"
        case .favorite(_, let on), .favorites(_, let on): on ? "已收藏" : "已取消收藏"
        case .delete: canUndoDeletion ? "已删除 \(result.removed) 条 · ⌘Z 撤销" : "已删除 \(result.removed) 条"
        case .clearOrdinary, .retention, .quota, .deleteCategory:
            if result.removed == 0 { "已保存" }
            else if result.reclaimMeasurementAvailable { "已清理 \(result.removed) 条，释放 \(Self.bytes(result.reclaimedBytes))" }
            else { "已清理 \(result.removed) 条，释放空间暂未测得" }
        }
    }
    /// 面板内确认不新建窗口，面板frame与焦点保持不变；保留预览版本校验，by AI.Coding。
    /// 预览返回前面板已收起则视为取消，不在隐藏面板上留下确认；浮层不压在详情等自有弹窗之下。
    func confirmInPanel(_ preview: ChangePreview) async -> Bool {
        guard panelVisible else { return false }
        answerPanelConfirmation(false)
        // 与隐藏面板相同地作废在途的编辑、转换菜单与Space预览，避免晚到的弹窗压在浮层上。
        contentEditRequest = UUID(); transformMenuRequest = UUID(); transformMenu?.close()
        if quickLookTask != nil { endQuickLook() }
        if quickPreview.isVisible { quickPreview.close(); previewFollowsSelection = false }
        showingDetail = false; showingCategoryEditor = false; showingFilters = false; showingStatusDetail = false
        return await withCheckedContinuation { continuation in
            panelConfirmationAnswer = continuation
            withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .snappy(duration: 0.18)) { panelConfirmation = ChangeConfirmationCopy(preview) }
        }
    }
    /// 按钮、Return/Esc或面板隐藏只响应一次，取消不改变持久化数据，by AI.Coding。
    func answerPanelConfirmation(_ accepted: Bool) {
        guard let continuation = panelConfirmationAnswer else { return }
        panelConfirmationAnswer = nil
        withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .snappy(duration: 0.18)) { panelConfirmation = nil }
        continuation.resume(returning: accepted)
    }
    /// 键盘删除沿用同一预览/确认/事务流程，不另造直接删库入口。
    public func deleteSelected() {
        guard let id = selectedID, contains(id), !changingHistory else { return }
        change(.delete(orderedSelection))
    }
    /// 分类色板：编辑器显示顺序与新建分类的默认色轮换顺序，by AI.Coding。
    static let categoryPalette: [(hex: String, name: String)] = [("34C759", "绿色"), ("007AFF", "蓝色"), ("AF52DE", "紫色"), ("FFCC00", "黄色"), ("FF3B30", "红色"), ("8E8E93", "灰色")]
    /// 新建分类默认取首个未被使用的颜色；全部用过则按分类数取模轮换，by AI.Coding。
    var nextCategoryColor: String {
        let used = Set(categories.map { $0.colorHex.uppercased() })
        return Self.categoryPalette.first { !used.contains($0.hex) }?.hex ?? Self.categoryPalette[categories.count % Self.categoryPalette.count].hex
    }
    /// 分类在面板内编辑，只有持久化成功后才更新标签和归属入口。
    private let categorySurfaceDraftID = UUID()
    private var categoryDraftBaseline: (name: String, color: String)?
    public func editCategory(_ category: ClipCategory? = nil) {
        guard !savingCategory, !surfaceEdits.resolving else { return }
        // 双击和右键遵循同一保护规则：未保存的旧稿只能重开，不能被另一分类覆盖。
        if let baseline = categoryDraftBaseline, categoryDraft != baseline.name || categoryColor != baseline.color {
            showingCategoryEditor = true; return
        }
        categoryBeingEdited = category; categoryDraft = category?.name ?? ""; categoryColor = category?.colorHex ?? nextCategoryColor; categoryError = ""
        categoryDraftBaseline = (categoryDraft, categoryColor)
        showingDetail = false; showingCategoryEditor = true
        let initialColor = categoryColor
        surfaceEdits.register(categorySurfaceDraftID, surface: .cards, draft: .init(title: "分类修改", dirty: { [weak self] in
            guard let self else { return false }
            return self.savingCategory || self.categoryDraft != (category?.name ?? "") || self.categoryColor != initialColor
        }, save: { [weak self] in await self?.saveCategoryBeforeLeaving() ?? false }, discard: { [weak self] in self?.cancelCategoryEditor() }))
    }
    /// 明确取消分类编辑才清除草稿保护，原生浮层临时失焦不丢输入。
    func cancelCategoryEditor() { showingCategoryEditor = false; categoryDraftBaseline = nil; surfaceEdits.remove(categorySurfaceDraftID) }
    /// 只更新共享分类列表；面板筛选裁剪仍在可见刷新时进行，by AI.Coding。
    func reloadCategories() async {
        if let value = try? await store.categories() { assignIfChanged(\.categories, value) }
    }
    static func categoryFailure(_ error: Error) -> String { (error as? CategoryError)?.message ?? "分类保存失败，请检查容量或存储状态" }
    public func saveCategory() { Task { await saveCategoryBeforeLeaving() } }
    /// 返回真实保存结果，窗口切换不得早于持久化成功。
    @discardableResult func saveCategoryBeforeLeaving() async -> Bool {
        guard !savingCategory else { return false }
        let category = categoryBeingEdited, name = categoryDraft
        savingCategory = true; categoryError = ""
        defer { savingCategory = false }
        do {
                if let category {
                    try await store.renameCategory(id: category.id, name: name, colorHex: categoryColor)
                    notice("已保存分类")
                } else {
                    let created = try await store.createCategory(name: name, colorHex: categoryColor)
                    selectCategories([created.id])
                    notice("已创建分类")
                }
                showingCategoryEditor = false; categoryDraftBaseline = nil; surfaceEdits.remove(categorySurfaceDraftID); return true
        } catch { categoryError = Self.categoryFailure(error); showingCategoryEditor = true; return false }
    }
    /// 开始拖动只生成短期ID令牌，正文由公开提供者按需读取。
    public func registerDragAccess(_ access: ClipExportAccess) { dragAccesses.append(access) }
    /// 起手登记同步会话对象，不用异步URL回调，避免结束拖动时漏掉延迟创建的文件，by AI.Coding。
    func registerDragSession(_ session: ImageDragSession) { dragFileSessions.append(session) }
    /// 下次写入之前等待上一轮回收，防止同名路径复用竞争。
    func waitForDragCleanup() async { await dragCleanup?.value }
    /// 内部分类或取消只回收本次新建图片文件；失败可见，不能假报已释放。
    private func finishDragFiles(keepFiles: Bool) {
        let files = dragFileSessions.flatMap { $0.finish(keepFiles: keepFiles) }, previous = dragCleanup, store = store
        dragFileSessions.removeAll()
        guard !files.isEmpty else { return }
        dragCleanup = Task { [weak self] in
            await previous?.value
            do { try await store.removeDragFiles(files) }
            catch { self?.message = "部分拖出临时文件未能清理，可在存储设置中查看" }
        }
    }
    /// 结束拖动保持既有选择恢复；取消/内部归类释放新建文件，外部引用继续保留。
    public func finishDrag(cancelled: Bool) {
        if cancelled { for access in dragAccesses { access.cancel() }; categoryDrag = nil }
        finishDragFiles(keepFiles: !cancelled && !internalCategoryDrop)
        let wasDragging = dragActive
        dragAccesses.removeAll(); draggedIDs = []; dragActive = false
        // 手势内冻结来源；释放后按原顺序选择最近存活记录，不能保留已删除的ID/详情，by AI.Coding。
        if wasDragging {
            let visible = itemIDs
            listState.retain(visible)
            if let selectedID, visible.contains(selectedID) {
                listState.append(contentsOf: [selectedID])
                select(selectedID, preserveSelection: true)
            } else {
                var nearest: ClipID?, distance = Int.max
                if let snapshot = dragSelection {
                    for (index, id) in snapshot.ids.enumerated() where visible.contains(id) {
                        let offset = abs(index - snapshot.index)
                        if offset <= distance { nearest = id; distance = offset }
                    }
                }
                selectAfterPruning(fallback: nearest ?? items.first?.id)
            }
        }
        dragSelection = nil; dragQuerySignature = nil; panelInteractionChanged?()
        #if DEBUG
        GUIAcceptanceProbe.event(cancelled ? "drag-cancelled" : "drag-completed", self)
        #endif
    }
    /// 准备原生拖动时冻结选择和查询身份，后续内部投放必须属于同一浏览范围，by AI.Coding。
    public func prepareDrag(_ clipID: ClipID) -> String {
        internalCategoryDrop = false
        dragQuerySignature = currentInput
        if !selectedIDs.contains(clipID) { select(clipID) }
        dragSelection = (items.map(\.id), items.firstIndex { $0.id == selectedID } ?? 0)
        let token = UUID().uuidString
        categoryDrag = (token, orderedSelection, clock.now() + 60_000)
        draggedIDs = Set(orderedSelection)
        dragActive = true; panelInteractionChanged?()
        #if DEBUG
        GUIAcceptanceProbe.event("drag-started", self)
        #endif
        return token
    }
    /// 冻结来源范围，避免拖动期间切换分类后把同一批记录排入其他范围，by AI.Coding。
    private var dragQuerySignature: SearchInput?
    private(set) var reorderingCards = false
    private var cardReorderAnimationPending = false
    /// 仅当前内部会话可调整卡片；正文检索有匹配排名，不提供与排名冲突的插入反馈。
    func canReorderCards(_ token: String, relativeTo anchor: ClipID? = nil) -> Bool {
        let parsed = parsedQuery
        guard dragActive, !changingHistory, !historyBusy, !reorderingCards,
              let drag = categoryDrag, drag.token == token, clock.now() <= drag.expiresAt,
              dragQuerySignature == currentInput,
              parsed.blockingProblems.isEmpty, SearchNormalizer.normalize(parsed.literal).isEmpty else { return false }
        if let anchor, !contains(anchor) || drag.ids.contains(anchor) || pendingDeletion.contains(anchor) { return false }
        return !drag.ids.isEmpty && drag.ids.allSatisfy { contains($0) && !pendingDeletion.contains($0) }
    }
    /// 同步认领内部令牌后持久化；失败不乐观重排，也不把内部整理当成外部导出保留文件。
    func reorderCards(_ token: String, relativeTo anchor: ClipID, after: Bool) -> Bool {
        guard canReorderCards(token, relativeTo: anchor), let drag = categoryDrag else { return false }
        let request = searchRequest(parsedQuery)
        let category = request.categoryIDs.count == 1 ? request.categoryIDs.first : nil
        categoryDrag = nil; internalCategoryDrop = true; reorderingCards = true; cardReorderAnimationPending = true
        finishDragFiles(keepFiles: false)
        Task {
            defer { reorderingCards = false }
            do {
                try await store.reorderItems(drag.ids, categoryID: category, relativeTo: anchor, after: after)
                refresh()
            } catch { cardReorderAnimationPending = false; message = "卡片顺序未保存，请重试" }
        }
        return true
    }
    /// 原生拖放目标同步校验令牌，不读取正文，不接受其他应用伪造的归属ID。
    public func canDropIntoCategory(_ token: String, categoryID: String) -> Bool {
        guard dragActive, !changingHistory, let drag = categoryDrag, token == drag.token,
              clock.now() <= drag.expiresAt, !showingCategoryEditor,
              categories.contains(where: { $0.id == categoryID }) else { return false }
        return !drag.ids.isEmpty && drag.ids.allSatisfy { id in
            contains(id) && !pendingDeletion.contains(id)
        }
    }
    /// 放下时先认领令牌，再结束拖动；提交失败仍由统一变更入口报告，不把接收当保存成功。
    public func dropIntoCategory(_ token: String, categoryID: String) -> Bool {
        guard canDropIntoCategory(token, categoryID: categoryID), let drag = categoryDrag else { return false }
        categoryDrag = nil
        internalCategoryDrop = true
        finishDragFiles(keepFiles: false)
        change(.category(drag.ids, categoryID, true))
        return true
    }
    /// 分类变更只影响归属，成功后刷新查询版本，旧分页结果不能混入新分类。
    public func setCategory(_ clipID: ClipID, categoryID: String, included: Bool) {
        let ids = selectedIDs.contains(clipID) ? orderedSelection : [clipID]
        change(.category(ids, categoryID, included))
    }
    /// 只按批读取归属，不逐条加载元数据；跨批发生写入时等待新修订重查，by AI.Coding。
    func loadSelectionCategories(_ key: HistoryFooterState.CategoryKey) async {
        let footer = listState.footerState
        guard key == footer.snapshot.categoryKey, footer.snapshot.categoryCounts == nil,
              let primary = footer.snapshot.selectedID else { return }
        guard !categories.isEmpty else { footer.publishCategories([:], for: key); return }
        do {
            let ids = Array(key.ids), batchSize = 512
            var counts: [String: Int] = [:]
            for start in stride(from: 0, to: ids.count, by: batchSize) {
                try Task.checkCancellation()
                let groups = try await store.categoryMemberships(Array(ids[start..<min(start + batchSize, ids.count)]))
                for group in groups.values {
                    for category in group { counts[category, default: 0] += 1 }
                }
            }
            let latest = try await store.metadata(id: primary, at: clock.now())
            guard !Task.isCancelled, latest.revision == key.revision else { return }
            footer.publishCategories(counts, for: key)
        } catch {
            guard !Task.isCancelled, key == footer.snapshot.categoryKey else { return }
            message = "分类归属读取失败，请重新选择"
        }
    }
    /// 菜单展开后可能换选或发生其他写入，旧菜单不能作用于当前选择，by AI.Coding。
    func setSelectionCategory(_ categoryID: String, included: Bool, selection: HistoryFooterState.Snapshot) {
        guard canDisplayContents, let id = selection.selectedID, id == selectedID,
              selection.selectedIDs == selectedIDs, selection.categoryCounts != nil,
              selection.selectedMetadata?.revision == selectedMetadata?.revision else { return }
        setCategory(id, categoryID: categoryID, included: included)
    }
    /// 恢复动作同时取消定时暂停，避免按钮显示恢复却仍不记录，by AI.Coding。
    public func resumeRecording() {
        pendingRecordingPause = false
        updateSettings { $0.captureEnabled = true; $0.pauseUntil = nil }
    }
    /// 菜单和面板在采集器重建基线后才显示定时暂停结束，by AI.Coding。
    var recordingPaused: Bool {
        !settings.captureEnabled || capture.isTimedPausePending || settings.pauseUntil.map { $0 > clock.now() } == true
    }
    /// 恢复入口同时清除手动和定时暂停，暂停入口保持即时阻止采集的原有语义。
    func toggleRecording() {
        if pendingRecordingPause ?? recordingPaused { resumeRecording() }
        else { setCaptureEnabled(false) }
    }
    /// 统一清除范围筛选；搜索词保持不变，由独立清除搜索动作控制，by AI.Coding。
    public func clearHistoryFilters() {
        sourceFilter = nil; dateFilterEnabled = false; categoryFilters = []; categoryID = nil
        kind = nil; favorites = false
    }
    /// 搜索前缀由清除搜索移除，不计入可单独清除的面板筛选。
    var hasPanelHistoryFilters: Bool { favorites || kind != nil || !activeCategories.isEmpty || sourceFilter != nil || dateFilterEnabled }
    /// 面板内重置沿用常规查询切换，避免重复点击全部范围时清空列表，by AI.Coding。
    func resetVisibleHistoryFilters() {
        guard !query.isEmpty || favorites || kind != nil || !activeCategories.isEmpty || sourceFilter != nil || dateFilterEnabled else { return }
        queryState.literal = ""; clearHistoryFilters(); searchChanged(debounce: false)
    }
    /// 关闭整个浏览会话后作废旧查询并准备完整历史首屏；不影响队列和持久化数据，by AI.Coding。
    func resetHistorySession() {
        cancelBulkSelection(); publishedSearch = nil; locatedInput = nil
        cancelContextRead(); matchedContextIDs.removeAll()
        hiddenRefresh?.cancel(); searching?.cancel(); paging?.cancel(); delayedLoading?.cancel()
        queryID = UUID(); pendingPageNavigation = nil; paging = nil; searching = nil
        queryState.literal = ""; clearHistoryFilters(); queryConditions = []; queryProblems = []
        cursor = nil; items = []; listState.replace(nil); select(nil)
        firstCardPending = true; hiddenChanges = true; loading = true
        listState.queryStatus.update(switching: true)
        if !panelVisible { prepareHiddenFirstScreen() } else { refresh() }
    }
    /// 依据实际请求组合范围，前缀覆盖同维度面板条件，by AI.Coding。
    var effectiveScope: String {
        let parsed = parsedQuery
        guard parsed.blockingProblems.isEmpty else { return "条件未生效" }
        let request = searchRequest(parsed)
        var parts: [String] = []
        if !request.categoryIDs.isEmpty {
            let names = categories.filter { request.categoryIDs.contains($0.id) }.map(\.name)
            parts.append("分类：" + names.joined(separator: "、"))
        }
        if request.favoritesOnly { parts.append("收藏") }
        if let kind = request.kind { parts.append("类型：\(HistoryView.kindName(kind))") }
        if let source = request.sourceBundleID {
            parts.append("来源：" + (querySources.first { ($0.bundleID ?? "") == source }?.name ?? source))
        }
        if request.from != nil || request.until != nil {
            let dates = parsed.labels.filter { $0.hasPrefix("从 ") || $0.hasPrefix("早于 ") || $0.hasPrefix("最近 ") || $0.hasSuffix(" 天前") }
            parts.append(dates.isEmpty ? "日期筛选" : dates.joined(separator: "、"))
        }
        if !request.literal.isEmpty { parts.append("搜索：\(request.literal)") }
        return parts.isEmpty ? "全部剪贴板" : parts.joined(separator: " · ")
    }
    /// 暂停/恢复保存绝对用户意图，启动后的配置变化不能把按钮动作反转，by AI.Coding。
    public func setCaptureEnabled(_ enabled: Bool) {
        pendingRecordingPause = !enabled || (settings.pauseUntil ?? 0) > clock.now()
        if !enabled { requestManualPause() }
        updateSettings { $0.captureEnabled = enabled }
    }
    /// 关闭后，即使未能保存或旧设置迟到，本次运行也保持关闭。
    func setAutomaticUpdatesEnabled(_ enabled: Bool) {
        automaticUpdateRequest = UUID()
        queuedAutomaticUpdates = enabled
        automaticUpdateMessage = nil
        if !enabled {
            automaticUpdatesPaused = true
            automaticUpdatesChanged?(false)
        } else if !settings.autoCheckUpdates {
            automaticUpdatesPaused = true
        }
        if started && !savingSettings { updateSettings { _ in } }
    }
    /// 设置持久化成功后才更新开关与采集策略，启动期间先排队，by AI.Coding。
    public func updateSettings(_ edit: @escaping (inout SettingsSnapshot) -> Void) {
        // 启动尚未完成时不持有旧revision写库；无关编辑不会被当作暂停意图，by AI.Coding。
        if !started {
            var next = settings; edit(&next)
            if settings.captureEnabled && !next.captureEnabled && manualPauseRequest == nil { requestManualPause() }
            pendingSettingsEdits.append(edit); return
        }
        // 保存期间累计编辑，下一次合并到最新事实，最终滑块值不会被丢弃。
        guard !savingSettings else { pendingSettingsEdits.append(edit); return }
        var next = effectiveSettings(settings); edit(&next)
        let automaticUpdate = queuedAutomaticUpdates
        let updateRequest = automaticUpdateRequest
        if let automaticUpdate { next.autoCheckUpdates = automaticUpdate }
        queuedAutomaticUpdates = nil
        let clearIndex = pendingImageTextClear
        pendingImageTextClear = false
        savingSettings = true
        if settings.captureEnabled && !next.captureEnabled && manualPauseRequest == nil { requestManualPause() }
        let pauseAtStart = manualPauseRequest
        Task {
            var saved = false
            defer {
                if let automaticUpdate, updateRequest == automaticUpdateRequest {
                    if saved {
                        automaticUpdatesPaused = false
                        automaticUpdatesChanged?(automaticUpdatesEnabled)
                    } else {
                        automaticUpdateMessage = automaticUpdate ? "自动更新启用失败，请重试。" : "自动更新已在本次运行关闭，设置未保存，重启后将使用上次保存的设置。"
                    }
                }
                if clearIndex { imageTextStatus = saved ? "已清除图片文字索引" : "图片文字索引清除未完成" }
                savingSettings = false
                if !pendingSettingsEdits.isEmpty || queuedAutomaticUpdates != nil {
                    let edits = pendingSettingsEdits; pendingSettingsEdits.removeAll()
                    updateSettings { value in for edit in edits { edit(&value) } }
                } else { pendingRecordingPause = nil }
            }
            let previous = settings
            // 已隐藏入口的旧热键可能在重启时失效。只校验本次变更，保留同批暂停和隐私操作，by AI.Coding。
            let hidingIcon = previous.showMenuIcon && !next.showMenuIcon
            var shortcutWarnings: [String] = []
            if (hidingIcon || next.shortcut != previous.shortcut), registerShortcut?(next.shortcut) != true {
                next.shortcut = previous.shortcut
                if hidingIcon { next.showMenuIcon = true }
                shortcutWarnings.append(hidingIcon ? "快捷键注册冲突，菜单栏入口保留" : "快捷键注册冲突，保留原快捷键")
            }
            let previousQueueShortcut = activeQueueShortcut
            if pasteQueueActive, next.queueShortcut != previous.queueShortcut, registerQueueShortcut?(next.queueShortcut) != true {
                next.queueShortcut = previous.queueShortcut
                shortcutWarnings.append("队列快捷键注册冲突，保留原快捷键")
            }
            let replacingQueueShortcut = pasteQueueActive && next.queueShortcut != previous.queueShortcut
            if replacingQueueShortcut { activeQueueShortcut = next.queueShortcut; pendingQueueShortcut = next.queueShortcut }
            defer { pendingQueueShortcut = nil }
            if next.quickSwitcherShortcut != previous.quickSwitcherShortcut {
                if let proposed = next.quickSwitcherShortcut {
                    if registerQuickSwitchShortcut?(proposed) == false {
                        next.quickSwitcherShortcut = previous.quickSwitcherShortcut
                        shortcutWarnings.append("快速切换快捷键注册冲突，保留原快捷键")
                    }
                } else {
                    unregisterQuickSwitchShortcut?()
                }
            }
            let changingQuickSwitch = next.quickSwitcherShortcut != previous.quickSwitcherShortcut
            if !shortcutWarnings.isEmpty, next == previous, !clearIndex, automaticUpdate == nil {
                capture.updatePolicy(effectiveSettings(previous))
                message = shortcutWarnings.joined(separator: "。")
                return
            }
            do {
                let stored = try await store.updateCaptureSettings(next, clearImageText: clearIndex)
                if manualPauseRequest == pauseAtStart { manualPauseRequest = nil }
                settings = effectiveSettings(stored)
                saved = true
                capture.updatePolicy(settings); settingsChanged?()
                if !shortcutWarnings.isEmpty { message = shortcutWarnings.joined(separator: "。") + "。其他设置已保存" }
                else { notice("设置已保存") }
            } catch {
                if changingQuickSwitch {
                    if let prev = previous.quickSwitcherShortcut { _ = registerQuickSwitchShortcut?(prev) }
                    else { unregisterQuickSwitchShortcut?() }
                }
                if replacingQueueShortcut, pasteQueueActive, activeQueueShortcut == next.queueShortcut, let previousQueueShortcut {
                    if registerQueueShortcut?(previousQueueShortcut) == true { activeQueueShortcut = previousQueueShortcut }
                    else { stopPasteQueue() }
                }
                if next.shortcut != previous.shortcut { _ = registerShortcut?(previous.shortcut) }
                do {
                    let persisted = try await store.settings()
                    settings = effectiveSettings(persisted); capture.updatePolicy(settings)
                    message = manualPauseRequest == nil ? "设置保存失败，未显示为已生效" : "设置保存失败，本次会话已暂停监控"
                } catch {
                    capture.requestPause()
                    message = "存储状态不可用，采集已暂停，请重启"
                }
            }
        }
    }
    /// 清理在首轮维护（启动约60秒后）、此后每分钟和唤醒调用；导出文件仍按10分钟租约到期，所有读取入口自行检查到期。
    public func maintenance() async {
        do { try await store.cleanExports() } catch { message = "导出临时文件回收未完成，仍计入容量" }
        revalidateVisibleContent()
        do {
            let expired = try await store.expire(at: clock.now()); await capture.refreshCapacity()
            if settingsVisible || expired.removed > 0 { await refreshUsage() }
            if expired.removed > 0 { refresh() }
        }
        catch { message = "清理失败，未报告已释放" }
        // 启动只做快速检查；完整页级校验在面板隐藏时每天后台执行一次，不阻塞采集与界面，by AI.Coding。
        if !panelVisible, !checkingIntegrity, lastIntegrityCheck.map({ ContinuousClock.now - $0 > .seconds(86_400) }) ?? true {
            checkingIntegrity = true
            defer { checkingIntegrity = false }
            do {
                let healthy = try await store.integrityCheck()
                lastIntegrityCheck = ContinuousClock.now
                if !healthy {
                    capture.requestPause(); message = "数据库完整性检查失败，已暂停采集，请备份后重启"
                }
            } catch {
                // 暂时的 I/O 失败不视为损坏，也不把下一次尝试推迟一天。
                message = "数据库完整性检查未完成，将在下次维护时重试"
            }
        }
    }
    private var checkingIntegrity = false
    private var lastIntegrityCheck: ContinuousClock.Instant?
    /// 二进制容量单位与真实计量一致；零值显示数字而非“Zero KB”，by AI.Coding。
    nonisolated public static func bytes(_ value: Int64) -> String {
        guard value.magnitude >= 1024 else { return "\(value) B" }
        var size = Double(value) / 1024
        var unit = "KiB"
        for next in ["MiB", "GiB", "TiB", "PiB", "EiB"] where abs(size) >= 1024 {
            size /= 1024
            unit = next
        }
        return size.formatted(.number.precision(.fractionLength(0...2))) + " " + unit
    }
    public var ignoreDescription: String {
        guard let captureNotice else { return "" }
        let reason = captureNotice.reason, time = captureNotice.at
        let names: [SkipReason: String] = [.sensitive:"敏感/临时标记", .unsupported:"无支持格式、无效文件引用或文件promise", .tooLarge:"超过32项或50MiB", .paused:"采集暂停或配置变化", .excluded:"声明来源被排除", .changedDuringRead:"读取期间内容持续变化", .accessUnavailable:"剪贴板访问、已声明来源或正文读取失败，未记录", .busy:"处理繁忙，未记录", .selfWrite:"自身恢复，未新增历史"]
        return "最近忽略：\(names[reason] ?? reason.rawValue) · \(Date(timeIntervalSince1970: Double(time)/1000).formatted(date: .omitted, time: .shortened))"
    }
    /// 分类被删除后清理筛选身份，不能困在已经不存在的空分类中。
    private func pruneCategoryFilters() {
        let valid = Set(categories.map(\.id)), current = activeCategories
        let remaining = current.intersection(valid)
        guard remaining != current else { return }
        categoryFilters = remaining; categoryID = remaining.count == 1 ? remaining.first : nil
    }
    public var activeCategories: Set<String> { categoryFilters.isEmpty ? Set(categoryID.map { [$0] } ?? []) : categoryFilters }
    public var dateBounds: (Instant, Instant)? {
        guard dateFilterEnabled else { return nil }
        let calendar = Calendar.current
        let from = calendar.startOfDay(for: min(dateFrom, dateUntil))
        let until = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: max(dateFrom, dateUntil)))!
        return (Int64(from.timeIntervalSince1970 * 1000), Int64(until.timeIntervalSince1970 * 1000))
    }
    public var orderedSelection: [ClipID] {
        let ids = selectedIDs
        return items.filter { ids.contains($0.id) }.map(\.id)
    }
    /// Command切换单条，Shift基于稳定ID锚点扩选；原生文字编辑不进入此路径。
    public func choose(_ id: ClipID, modifiers: NSEvent.ModifierFlags = NSEvent.modifierFlags) {
        guard resultsMatchInput, contains(id), !dragActive else { return }
        cancelBulkSelection()
        focusResults?()
        if modifiers.contains(.shift), let anchorID, let start = items.firstIndex(where: { $0.id == anchorID }), let end = items.firstIndex(where: { $0.id == id }) {
            listState.append(contentsOf: items[min(start,end)...max(start,end)].map(\.id))
            select(id, preserveSelection: true)
        } else if modifiers.contains(.command) {
            let added = listState.toggle(id)
            anchorID = id; select(added ? id : orderedSelection.first, preserveSelection: true)
        } else { select(id) }
    }
    public func extendNavigation(_ delta: Int) {
        guard resultsMatchInput, let index = items.firstIndex(where: { $0.id == selectedID }), !items.isEmpty else { return }
        cancelBulkSelection()
        if index + delta >= items.count, hasMore { loadMore(advanceSelection: true, extend: true); return }
        choose(items[max(0,min(items.count-1,index+delta))].id, modifiers: .shift)
    }
    public func selectAllResults() {
        guard !queryPending, resultsMatchInput, !dragActive, !items.isEmpty else { return }
        if hasMore { loadRemainingPages(selectAll: true, extend: false) }
        else { listState.update { selectLoadedResults() } }
    }
    private func selectLoadedResults() {
        listState.append(contentsOf: items.map(\.id))
        select(items.first?.id, preserveSelection: true)
    }
    public func edgeSelection(_ last: Bool, extend: Bool) {
        guard !queryPending, resultsMatchInput, !dragActive else { return }
        if last && hasMore {
            loadRemainingPages(selectAll: false, extend: extend); return
        }
        if let id = (last ? items.last : items.first)?.id { choose(id, modifiers: extend ? .shift : []) }
    }
    /// 改选、换词、关闭和 Esc 均撤销收集，保留原窗口与选择。
    func cancelBulkSelection() {
        guard listState.queryStatus.collecting else { return }
        paging?.cancel(); paging = nil; pendingPageNavigation = nil
        listState.queryStatus.collecting = false; loading = false
    }
    /// 全选与 End 接管预取，完整收集、核验后一次性发布；旧任务没有权利清除新任务的状态。
    private func loadRemainingPages(selectAll: Bool, extend: Bool) {
        guard let publishedSearch, let next = cursor else { return }
        var request = publishedSearch.request; request.cursor = next
        paging?.cancel(); pendingPageNavigation = nil
        listState.queryStatus.collecting = true; loading = true
        paging = Task {
            do {
                #if DEBUG
                await bulkRequestForTesting?()
                #endif
                try Task.checkCancellation()
                let remaining = try await store.remainingSummaries(request)
                try Task.checkCancellation()
                var seen = itemIDs
                guard publishedSearch.input == currentInput, cursor == next,
                      remaining.revision == next.revision, remaining.derivedGeneration == next.derivedGeneration,
                      remaining.next == nil, items.allSatisfy({ isVisible($0) }),
                      remaining.items.allSatisfy({ isVisible($0) && seen.insert($0.id).inserted }) else { throw StoreError.invalidCursor }
                paging = nil; listState.queryStatus.collecting = false
                listState.update {
                    items += remaining.items; cursor = nil; loading = false
                    if selectAll { selectLoadedResults() }
                    else if let id = items.last?.id { choose(id, modifiers: extend ? .shift : []) }
                }
                scheduleVisibilityDeadline()
            } catch {
                guard !Task.isCancelled else { return }
                cancelBulkSelection()
                message = selectAll ? "结果已变化，请重新全选" : "结果已变化，请重试"
                refresh()
            }
        }
    }
    /// 类型入口切换到整个历史，清除自定义分类及收藏范围，保留字面搜索和显式来源／日期条件。
    public func selectKind(_ value: ClipKind?) {
        categoryID = nil; categoryFilters = []; favorites = false; kind = value
    }
    /// 自定义分类是独立浏览范围，任何入口都不能携带先前的内容类型。
    public func selectCategories(_ values: Set<String>) {
        kind = nil; favorites = false; categoryFilters = values
        categoryID = values.count == 1 ? values.first : nil
    }
    /// 普通点击切换单分类，Command允许分类并集；两种方式都退出类型筛选。
    public func toggleCategory(_ id: String, modifiers: NSEvent.ModifierFlags = NSEvent.modifierFlags) {
        // 普通单击只切换，不把已选分类反向取消；双击的第一次点击因此也保持原范围。
        guard modifiers.contains(.command) else { selectCategories([id]); return }
        var next = activeCategories
        if next.contains(id) { next.remove(id) } else { next.insert(id) }
        selectCategories(next)
    }
    /// 快捷键切换与分类点击使用同一范围契约。
    public func switchBoard(_ delta: Int) {
        let boards: [String?] = [nil] + categories.map { Optional($0.id) }
        let index = boards.firstIndex(of: categoryID) ?? 0
        let board = boards[(index + delta + boards.count) % boards.count]
        selectCategories(Set(board.map { [$0] } ?? []))
    }
    public func moveCategory(_ category: ClipCategory, delta: Int) {
        Task { do { try await store.moveCategory(id: category.id, delta: delta); categories = try await store.categories() } catch { message = "分类排序未保存" } }
    }
    public func moveSelected(_ delta: Int) {
        guard let categoryID, let selectedID else { return }
        Task { do { try await store.moveItem(id: selectedID, categoryID: categoryID, delta: delta) } catch { message = "记录排序未保存" } }
    }
    public func undoDeletion() {
        Task { if await restoreDeleted() { notice("已撤销删除") } else { message = undoFailureMessage } }
    }
    static let undoFailure = "不能撤销：期限、容量、策略或内容已变化"
    private(set) var undoFailureMessage = HistoryViewModel.undoFailure
    /// 撤销最近一次删除；面板与历史管理窗口共用，提示由调用方决定，by AI.Coding。
    func restoreDeleted() async -> Bool {
        do { try await store.undoDelete(); recordUndoQuery = nil; canUndoDeletion = false; pendingDeletion.removeAll(); return true }
        catch {
            // 预览之后规则仍可能改变，两处入口显示同一条具体失败原因。
            switch error {
            case StoreError.policyChanged: undoFailureMessage = "不能撤销：来源已被排除"
            case StoreError.notFound: undoFailureMessage = "不能撤销：记录或撤销期限已过"
            case StoreError.stalePreview: undoFailureMessage = "不能撤销：相同记录已重新出现"
            case StoreError.quotaExceeded: undoFailureMessage = "不能撤销：剩余容量不足"
            default: undoFailureMessage = Self.undoFailure
            }
            canUndoDeletion = false; return false
        }
    }
    /// 按当前记录 ID 一次定位并读取目标之前的卡片，不重复翻页或使用旧偏移。
    public func jumpToHistory(category: String? = nil, id: ClipID? = nil) {
        guard let wanted = id ?? selectedID else { return }
        cancelBulkSelection()
        firstCardPending = false
        searching?.cancel(); paging?.cancel(); paging = nil; pendingPageNavigation = nil
        queryID = UUID(); let generation = queryID
        let targetCategories = Set(category.map { [$0] } ?? [])
        activeInput = currentInput; beginQueryLoading(generation); listState.queryStatus.update(switching: true)
        // 定位也拥有完整查询生命周期；取消、失败和空结果都释放逻辑忙碌状态，by AI.Coding。
        searching = Task {
            defer {
                if generation == queryID { queryPending = false; delayedLoading?.cancel(); delayedLoading = nil; loading = false; listState.queryStatus.update(switching: false) }
            }
            do {
                _ = try await store.metadata(id: wanted, at: clock.now())
                try Task.checkCancellation(); guard generation == queryID else { return }
                let request = SearchRequest(queryID: generation, categoryIDs: targetCategories, sort: .manual)
                let page = try await store.historyWindow(request, minimum: request.pageSize, selected: [wanted], tail: [])
                guard !Task.isCancelled, generation == queryID else { return }
                let visible = page.items.filter(isVisible)
                guard let index = visible.firstIndex(where: { $0.id == wanted }) else { message = "记录已删除、到期或离开分类"; return }
                // 查到目标后才提交筛选；同一选择也发布独立滚动请求，by AI.Coding。
                query = ""; favorites = false; kind = nil; sourceFilter = nil; dateFilterEnabled = false
                categoryID = category; categoryFilters = targetCategories
                queryConditions = []; queryProblems = []
                activeInput = currentInput; locatedInput = currentInput; publishedSearch = (currentInput, request, page.revision, page.derivedGeneration)
                matchedContextIDs.removeAll()
                listState.update {
                    items = visible; cursor = page.next; loading = false; listState.queryStatus.update(failed: false); select(wanted)
                    scrollRestoration = .init(offset: max(0, HistoryView.cardInset + CGFloat(index) * historyStride))
                }
                focusResults?()
            } catch is CancellationError { }
            catch { if generation == queryID { message = "无法定位：记录已变化" } }
        }
    }
    /// Space开关预览：已打开则关闭，否则打开并让方向键换选跟随，by AI.Coding。
    /// 读取中再按Space取消待弹出的预览，by AI.Coding。
    func toggleQuickLook() {
        if quickLookTask != nil { endQuickLook(); previewFollowsSelection = false; return }
        if quickPreview.isVisible { quickPreview.close(); previewFollowsSelection = false; return }
        if showingDetail { showingDetail = false; return }
        previewFollowsSelection = true; quickLook()
    }
    /// “预览”菜单与Space同一入口：先选中该卡，再按相同规则打开并让方向键跟随，by AI.Coding。
    func preview(id: ClipID) {
        guard canDisplayContents, contains(id) else { return }
        select(id); previewFollowsSelection = true; quickLook()
    }
    /// 从跟随的详情弹窗换到预览窗口时，收起弹窗不结束方向键跟随，by AI.Coding。
    private func closeDetailKeepingFollow() {
        guard showingDetail else { return }
        let follows = previewFollowsSelection
        showingDetail = false; previewFollowsSelection = follows
    }
    /// 结束待弹出的预览请求并清掉它的等待反馈。
    private func endQuickLook() {
        quickLookTask?.cancel(); quickLookTask = nil
        detailSlowTask?.cancel(); detailSlowTask = nil
        if detailSlow { detailSlow = false }
    }
    /// Space按需预览；读取前后复查展示策略、选择与请求身份；等待反馈从按下起覆盖整个读取，by AI.Coding。
    /// 主界面交接前取消图片读取，收回所有只读浮层，防止异步预览迟到。
    func closeQuickLookForTransition() {
        endQuickLook(); quickPreview.close(); previewFollowsSelection = false
        showingDetail = false; showingFilters = false; showingStatusDetail = false; showingCategoryEditor = false
        transformMenu = nil
    }
    public func quickLook() {
        guard canDisplayContents, let selectedID else { return }
        endQuickLook()
        let generation = contentGeneration
        quickLookTask = Task {
            do {
                #if DEBUG
                if detailDelayForTesting > .zero { try await Task.sleep(for: detailDelayForTesting) }
                #endif
                let detail = try await store.detail(id: selectedID, at: clock.now())
                let latest = try await store.metadata(id: selectedID, at: clock.now())
                let currentSettings = try await store.settings()
                // 纯图片在等待反馈内解码原图，Space再按仍可取消；超过40MP或损坏时不分配巨大位图。
                // 多张图片逐项解码，与文件引用一样可在窗口内上一项/下一项切换；单项损坏不遮蔽其它图片。
                // 仅把Sendable图片数据带回主线程；旧版SDK的NSImage/预览条目不能跨任务传递，by AI.Coding。
                let previewItems = await QuickPreview.loadItems(detail)
                // 被取消或代次变化的旧请求不碰任何状态，等待与失败由取消方清理。
                guard !Task.isCancelled, generation == contentGeneration else { return }
                let slow = detailSlow
                endQuickLook()
                // 跟随换选时窗口仍显示上一项；本项无法预览时关闭，不能把旧内容当成新选择。
                guard canDisplayContents, panelVisible, !currentSettings.hideContents, self.selectedID == selectedID, isVisible(latest.summary) else { quickPreview.close(); return }
                // 文件与纯图片打开预览窗口（文件按内容选择正文/系统预览，图片可缩放）；其余内容沿用详情弹窗。
                if detail.payload.fileURLs != nil {
                    closeDetailKeepingFollow()
                    quickPreview.show(previewItems, clipID: selectedID, parent: previewParent?(), excludeFromSharing: settings.excludeFromSharing)
                } else if detail.summary.kind == .image {
                    closeDetailKeepingFollow()
                    guard !previewItems.isEmpty else { quickPreview.close(); message = "图片预览不可用：数据无法解码或超过40MP，原始数据已保留"; return }
                    quickPreview.show(previewItems, clipID: selectedID, parent: previewParent?(), excludeFromSharing: settings.excludeFromSharing)
                } else {
                    quickPreview.close()
                    showingDetail = true; detailVisibilityChanged()
                    // 已经显示等待时接续到详情读取，不在两段读取之间熄灭。
                    if slow, detailLoading { detailSlow = true }
                }
            } catch {
                guard !Task.isCancelled, generation == contentGeneration else { return }
                endQuickLook(); quickPreview.close(); message = "预览不可用，记录已变化"
            }
        }
        detailSlowTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard let self, !Task.isCancelled, generation == contentGeneration, quickLookTask != nil else { return }
            detailSlow = true
        }
    }
    // MARK: F19 连续粘贴队列：只存在内存里，按选择顺序每按一次快捷键粘贴下一项，by AI.Coding。
    @Published public private(set) var pasteQueue: [ClipID] = []
    @Published public private(set) var pasteQueuePosition = 0
    /// 发布处理中状态，浮窗在重试在途时禁用确认/重试按钮，不静默吞掉点击。
    @Published private(set) var pasteQueueBusy = false
    @Published private(set) var pasteQueueProcessingItem: Int?
    @Published private(set) var pasteQueueRetryAfterChange = false
    private var pasteQueueGeneration = UUID()
    private var pasteQueueTask: Task<Void, Never>?
    private var activeQueueShortcut: Shortcut?
    private var pendingQueueShortcut: Shortcut?
    private var pasteQueueIdle: Task<Void, Never>?
    public var pasteQueueActive: Bool { pasteQueuePosition < pasteQueue.count }
    /// 意图直接粘贴却只完成复制（权限/目标回退）：停在当前项，等用户手动粘贴后确认或重试；再按快捷键不覆盖剪贴板，by AI.Coding。
    @Published public private(set) var pasteQueueAwaiting = false {
        didSet {
            // 结束、替换队列或完成当前项时，不再观察旧收据。
            if !pasteQueueAwaiting { clearQueueReceipt() }
        }
    }
    /// 当前项已记过一次使用；重试或确认不重复增加复制次数。
    private var pasteQueueRecordedPosition: Int?
    /// 进入等待时的原因；再按快捷键的提醒保留它，用户仍知道重试前该先处理什么。
    private var pasteQueueAwaitingMessage = ""
    private var queueReceipt: WriteReceipt?
    private var queueReceiptWatch: Task<Void, Never>?
    private static let queueClipboardChanged = "剪贴板已变化，请重试当前项"
    private static let queueFormatMessage = "此项没有纯文本，请选择原格式或跳过"
    /// 原格式只绑定这一次遇到的无文本项，手动回退后仍允许按原格式重试。
    @Published private var queueOriginalID: ClipID?
    var pasteQueueNeedsOriginal: Bool {
        pasteQueueActive && !pasteQueueAwaiting && !pasteQueueModified && settings.defaultFormat == .plainText
            && queueOriginalID == pasteQueue[pasteQueuePosition]
    }
    /// 宿主显示队列浮窗时，开始与每步成功只更新浮窗，失败与回退写入浮窗警告，不另弹提示，by AI.Coding。
    public var showsQueuePanel = false
    @Published private(set) var pasteQueueWarning: String?
    /// 队列只保存 ID 和当时确认的指纹，仅为当前项保留一行摘要。
    private var queueFingerprints: [ClipID: String] = [:]
    private struct QueuePreview: Equatable {
        let id: ClipID
        let fingerprint: String
        let title: String
        let isFileReference: Bool
        let hasFileCopies: Bool
        let expiresAt: Instant?
    }
    @Published private var queuePreview: QueuePreview?
    private var queuePreviewTask: Task<Void, Never>?
    private var queuePreviewDeadline: Task<Void, Never>?
    private static let modifiedQueueMessage = "下一项已修改，请确认新版或跳过此项"
    var pasteQueueModified: Bool {
        guard !pasteQueueAwaiting, let preview = currentQueuePreview else { return false }
        return preview.fingerprint != queueFingerprints[preview.id]
    }
    private var currentQueuePreview: QueuePreview? {
        guard pasteQueueActive, let preview = queuePreview, preview.id == pasteQueue[pasteQueuePosition],
              preview.expiresAt.map({ clock.now() < $0 }) ?? true else { return nil }
        return preview
    }
    var pasteQueueNextSummary: String {
        if !canDisplayContents { return "内容已隐藏" }
        guard let preview = currentQueuePreview else { return "—" }
        if pasteQueueAwaiting, preview.fingerprint != queueFingerprints[preview.id] { return "已复制的版本已修改" }
        return preview.title
    }
    /// 有历史副本时交付已确认的字节，其余文件保留对原件的引用。
    var pasteQueueFileSourceHint: String? {
        guard !pasteQueueAwaiting, let preview = currentQueuePreview, preview.isFileReference else { return nil }
        return preview.hasFileCopies ? "有历史副本的文件使用已确认版本，其余使用当前原件。" : "原文件可读时，将使用当前原文件。"
    }
    private func publishQueuePreview(_ summary: ClipSummary?) {
        let preview = summary.flatMap { item -> QueuePreview? in
            guard let fingerprint = item.outputFingerprint, isVisible(item) else { return nil }
            // 自定义名称可能未变，修改后展示新正文首行供确认。
            let title = fingerprint == queueFingerprints[item.id] ? HistoryView.displayTitle(item)
                : item.preview.split(whereSeparator: \.isNewline).first.map(String.init) ?? HistoryView.kindName(item.kind)
            let expires = settings.retentionDays > 0 && !item.isProtected ? item.retentionAnchor + Int64(settings.retentionDays) * dayMS : nil
            return .init(id: item.id, fingerprint: fingerprint, title: canDisplayContents ? title : "",
                         isFileReference: item.kind == .file || item.kind == .mixed,
                         hasFileCopies: item.fileCopyVersions?.isEmpty == false, expiresAt: expires)
        }
        guard preview != queuePreview else { return }
        let previousFileHint = pasteQueueFileSourceHint
        queuePreview = preview
        // 面板换页后，队列当前项可能已经不在列表的到期定时器范围内。
        queuePreviewDeadline?.cancel(); queuePreviewDeadline = nil
        if let expires = preview?.expiresAt {
            let delay = expires - clock.now()
            queuePreviewDeadline = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(max(0, delay))) } catch { return }
                self?.refreshQueuePreview()
            }
        }
        if pasteQueueModified { queueFeedback(Self.modifiedQueueMessage, failed: true) }
        else if pasteQueueWarning == Self.modifiedQueueMessage { pasteQueueWarning = nil; pasteQueueChanged?() }
        else if previousFileHint != pasteQueueFileSourceHint { pasteQueueChanged?() }
    }
    /// 列表可能已经隐藏或换页，订阅存储变化时单独复查浮窗当前项。
    func refreshQueuePreview() {
        queuePreviewTask?.cancel()
        guard pasteQueueActive else { return }
        // 有存储事件时立即撤下过期提示，未采集的新复制由等待期间的计数复查兜底。
        checkQueueReceiptGeneration()
        if !canDisplayContents { queuePreview = nil; queuePreviewDeadline?.cancel() }
        let id = pasteQueue[pasteQueuePosition], generation = pasteQueueGeneration
        queuePreviewTask = Task { [weak self, store, clock] in
            let summary = try? await store.metadata(id: id, at: clock.now()).summary
            guard let self, !Task.isCancelled, generation == pasteQueueGeneration, pasteQueueActive,
                  pasteQueue[pasteQueuePosition] == id else { return }
            publishQueuePreview(summary)
        }
    }
    /// 只确认浮窗显示的这个版本，实际输出仍需下一次快捷键并重新复查。
    func acceptModifiedQueueItem() {
        guard !pasteQueueBusy, pasteQueueModified, canDisplayContents, let preview = queuePreview, !preview.title.isEmpty else { return }
        queueOriginalID = nil
        pasteQueueRetryAfterChange = false
        queueFingerprints[preview.id] = preview.fingerprint
        touchPasteQueue()
        queueFeedback("已确认新版，按快捷键\(pasteQueueActionLabel)", failed: false)
    }
    /// 已修改的内容必须明确选择使用新版或跳过，by AI.Coding。
    func skipModifiedQueueItem() {
        guard !pasteQueueBusy, pasteQueueModified else { return }
        skipQueueItem("已跳过修改项")
    }
    /// 只跳过当前无法提供纯文本的项目，重复点击不能推进下一项。
    func skipUnconvertibleQueueItem() {
        guard !pasteQueueBusy, pasteQueueNeedsOriginal else { return }
        skipQueueItem("已跳过无文本项目")
    }
    /// 跳过不写剪贴板，不在同一次操作里输出下一项，by AI.Coding。
    private func skipQueueItem(_ message: String) {
        queueOriginalID = nil
        pasteQueueRetryAfterChange = false
        pasteQueuePosition += 1
        guard pasteQueueActive else { stopPasteQueue(); return }
        touchPasteQueue(); refreshQueuePreview()
        queueFeedback(message, failed: false)
    }
    var pasteQueueShortcutLabel: String { HotKeyService.label(activeQueueShortcut ?? settings.queueShortcut) }
    var pasteQueueActionLabel: String { settings.defaultAction == .copy ? "复制下一项" : "粘贴下一项" }
    /// note：成功时仍需留在浮窗里的说明（如中途跳过的项），不改变成功/失败语义，by AI.Coding。
    private func queueFeedback(_ text: String, failed: Bool, note: String? = nil) {
        guard showsQueuePanel, pasteQueueActive else { showPasteFeedback?(text, failed); return }
        pasteQueueWarning = failed ? text : note; pasteQueueChanged?()
    }
    /// 面板和浮窗共享有效动作，手动回退时不把已失效的收据当成当前剪贴板。
    public var pasteQueueStatus: String? {
        guard pasteQueueActive else { return nil }
        if let item = pasteQueueProcessingItem { return "正在处理第 \(item) 项" }
        if pasteQueueModified { return Self.modifiedQueueMessage }
        if pasteQueueNeedsOriginal { return Self.queueFormatMessage }
        if pasteQueueAwaiting, queueReceipt == nil { return Self.queueClipboardChanged }
        if pasteQueueAwaiting { return "粘贴队列 \(pasteQueuePosition)/\(pasteQueue.count) · 当前项已复制，等待手动粘贴后确认" }
        if pasteQueueRetryAfterChange { return "本项未完成 · \(pasteQueueShortcutLabel) 重试当前项" }
        return "粘贴队列 \(pasteQueuePosition)/\(pasteQueue.count) · \(pasteQueueShortcutLabel) \(pasteQueueActionLabel)"
    }
    static let pasteQueueAwaitingReminder = "等待确认，快捷键不会覆盖当前项"
    /// 只保留当前手动等待项的收据；取消旧任务后它不得影响后续粘贴。
    private func clearQueueReceipt() {
        queueReceiptWatch?.cancel(); queueReceiptWatch = nil; queueReceipt = nil
    }
    /// 回退后的存储写入也可能耗时，发布提示时与再次按键时都要验证写入标记。
    private func showQueueWait(reminder: Bool = false, note: String = "") {
        guard let receipt = queueReceipt, paste.stillOwns(receipt) else {
            clearQueueReceipt()
            queueFeedback(Self.queueClipboardChanged + note, failed: true)
            return
        }
        queueFeedback(pasteQueueAwaitingMessage + (reminder ? "；" + Self.pasteQueueAwaitingReminder : note), failed: true)
    }
    /// 计数变化即撤下手动粘贴指令，不读取新内容，也不在显式重试过程中打断反馈。
    private func checkQueueReceiptGeneration() {
        guard !pasteQueueBusy, let receipt = queueReceipt, paste.clipboardChangeCount != receipt.count else { return }
        clearQueueReceipt()
        queueFeedback(Self.queueClipboardChanged, failed: true)
    }
    /// 只在等待手动确认时低频检查变化计数，即使暂停采集也能撤下过期的 ⌘V 提示，by AI.Coding。
    private func watchQueueReceipt(_ receipt: WriteReceipt?, note: String) {
        clearQueueReceipt(); queueReceipt = receipt
        showQueueWait(note: note)
        guard queueReceipt != nil else { return }
        queueReceiptWatch = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                checkQueueReceiptGeneration()
            }
        }
    }
    /// 新队列替换旧队列；快捷键注册失败（冲突）则不启动，by AI.Coding。
    public func startPasteQueue(_ ids: [ClipID]) {
        guard canActOnResults, ids.count >= 2 else { return }
        let fingerprints = outputFingerprints(for: ids)
        guard ids.allSatisfy({ fingerprints[$0] != nil }) else { message = "队列内容已变化，请重新选择"; return }
        let shortcut = pendingQueueShortcut ?? settings.queueShortcut
        guard registerQueueShortcut?(shortcut) == true else {
            message = "队列快捷键 \(HotKeyService.label(settings.queueShortcut)) 注册冲突，请在设置 › 粘贴中更换"; showPasteFeedback?(message, true); return
        }
        pasteQueueTask?.cancel(); pasteQueueTask = nil; pasteQueueGeneration = UUID(); pasteQueueBusy = false
        pasteQueueProcessingItem = nil; pasteQueueRetryAfterChange = false
        activeQueueShortcut = shortcut
        queuePreviewTask?.cancel(); queueFingerprints = fingerprints; queueOriginalID = nil
        pasteQueue = ids; pasteQueuePosition = 0; pasteQueueWarning = nil; pasteQueueAwaiting = false; pasteQueueRecordedPosition = nil; touchPasteQueue()
        publishQueuePreview(items.first { $0.id == ids[0] })
        closePanel?(false)
        queueFeedback("已加入粘贴队列 0/\(ids.count) · \(pasteQueueShortcutLabel) \(pasteQueueActionLabel)", failed: false)
        pasteQueueChanged?()
    }
    /// 停止使尚未发布的请求失效；不能撤回已发出的系统命令，by AI.Coding。
    public func stopPasteQueue() {
        pasteQueueTask?.cancel(); pasteQueueTask = nil; pasteQueueGeneration = UUID(); pasteQueueBusy = false
        pasteQueueProcessingItem = nil; pasteQueueRetryAfterChange = false
        activeQueueShortcut = nil
        guard !pasteQueue.isEmpty else { return }
        queuePreviewTask?.cancel(); queuePreviewTask = nil; queuePreview = nil; queueFingerprints = [:]; queueOriginalID = nil
        queuePreviewDeadline?.cancel(); queuePreviewDeadline = nil
        pasteQueue = []; pasteQueuePosition = 0; pasteQueueWarning = nil; pasteQueueAwaiting = false; pasteQueueRecordedPosition = nil
        pasteQueueIdle?.cancel(); pasteQueueIdle = nil
        unregisterQueueShortcut?(); pasteQueueChanged?()
    }
    /// 10分钟没有按键自动结束，避免快捷键长期占用。
    private func touchPasteQueue() {
        pasteQueueIdle?.cancel()
        pasteQueueIdle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(600))
            guard !Task.isCancelled else { return }
            self?.stopPasteQueue()
        }
    }
    /// 在按键当次同步固定前台应用与焦点；处理中再按忽略，不排队。
    /// 粘贴事件单独指定 ⌘，无需等待队列快捷键的修饰键松开，by AI.Coding。
    /// retry：用户明确重试或本次使用原格式；当前项已失效时只跳过并说明，不顺带粘贴下一项。
    public func pasteQueueNext(target: TargetToken?, retry: Bool = false) {
        pasteQueueNext(retry: retry) { target }
    }
    /// 前台身份的系统调用也可能耗时。先记住按键时的代次，再解析目标，复制模式完全跳过解析。
    func pasteQueueNext(retry: Bool = false, resolveTarget: () -> TargetToken?) {
        guard pasteQueueActive, !pasteQueueBusy else { return }
        // 上一行的重试按钮可能尚未从视图移除，不让重复点击误触下一行。
        guard !retry || pasteQueueAwaiting || pasteQueueNeedsOriginal || pasteQueueRetryAfterChange else { return }
        if pasteQueueModified { touchPasteQueue(); queueFeedback(Self.modifiedQueueMessage, failed: true); return }
        if pasteQueueAwaiting, !retry { touchPasteQueue(); showQueueWait(reminder: true); return }
        if pasteQueueNeedsOriginal, !retry { touchPasteQueue(); queueFeedback(Self.queueFormatMessage, failed: true); return }
        // 接受请求时立即固定代次，独立会话内的 AX 查询和跳过失效项都不能更新这个基准。
        let initialCount = paste.clipboardChangeCount
        let intended = settings.defaultAction
        let target = intended == .directPaste ? resolveTarget() : nil
        guard intended == .copy || target != nil else { queueFeedback("请先切换到要粘贴的应用", failed: true); return }
        pasteQueueBusy = true; touchPasteQueue()
        if pasteQueueRetryAfterChange { pasteQueueRetryAfterChange = false; pasteQueueWarning = nil }
        // 请求开始时固定用户原始动作与格式，避免异步处理中设置变化影响本次操作。
        let generation = pasteQueueGeneration, ids = pasteQueue
        let format: OutputFormat = retry && queueOriginalID == ids[pasteQueuePosition] ? .original : settings.defaultFormat
        // 在创建任务之前固定会话，跳过已删除项时也不能改投另一个焦点。
        let session = paste.queueSession(for: target, action: intended)
        pasteQueueTask = Task { [weak self] in
            guard let self else { return }
            let processing = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard let self, !Task.isCancelled, generation == pasteQueueGeneration, pasteQueueActive else { return }
                pasteQueueProcessingItem = pasteQueuePosition + 1; pasteQueueChanged?()
            }
            defer {
                processing.cancel()
                if generation == pasteQueueGeneration {
                    pasteQueueBusy = false; pasteQueueTask = nil
                    if pasteQueueProcessingItem != nil { pasteQueueProcessingItem = nil; pasteQueueChanged?() }
                }
            }
            guard !Task.isCancelled, generation == pasteQueueGeneration else { return }
            var skipped: [Int] = [], shown = false
            while pasteQueuePosition < ids.count {
                let index = pasteQueuePosition, id = ids[index]
                guard let fingerprint = queueFingerprints[id] else { queueFeedback("队列内容已变化，请重新选择", failed: true); return }
                var fallbackReceipt: WriteReceipt?
                let outcome = await paste.performOutcome(.init(ids: [id], format: format, action: intended, target: target),
                                                        session: session, expectedFingerprints: [id: fingerprint],
                                                        useQueueFileVersions: true,
                                                        expectedChangeCount: initialCount, onFallback: { fallbackReceipt = $0 })
                guard !Task.isCancelled, generation == pasteQueueGeneration else { return }
                // 仅确实缺少文本表示时提供本次原格式选择，损坏、过期和权限失败各走原分支。
                if format == .plainText, case .failed(.plainTextUnavailable) = outcome {
                    pasteQueueAwaiting = false; queueOriginalID = id
                    // 处理期间可能已切回原格式。保留当前位置，等待用户再次按键。
                    if pasteQueueModified { queueFeedback(Self.modifiedQueueMessage, failed: true) }
                    else if pasteQueueNeedsOriginal { queueFeedback(Self.queueFormatMessage, failed: true) }
                    else { queueFeedback("已切换为原格式，请重试当前项", failed: false) }
                    refreshQueuePreview()
                    return
                }
                if case .failed(.changedContent) = outcome {
                    pasteQueueAwaiting = false; queueOriginalID = nil
                    refreshQueuePreview()
                    await queuePreviewTask?.value
                    guard !Task.isCancelled, generation == pasteQueueGeneration else { return }
                    if !pasteQueueModified { queueFeedback("队列内容已变化，请重新确认", failed: true) }
                    else if showsQueuePanel, pasteQueueWarning != Self.modifiedQueueMessage {
                        queueFeedback(Self.modifiedQueueMessage, failed: true)
                    }
                    return
                }
                if case .failed(.missingContent) = outcome {
                    pasteQueuePosition += 1; pasteQueueAwaiting = false; queueOriginalID = nil; skipped.append(index + 1)
                    if retry { break } else { continue }
                }
                if case .failed(let failure) = outcome, failure.clipboardChanged, !pasteQueueAwaiting {
                    // 外部复制没有改变当前选项；保留进度，重新确认目标后仍可重试本项。
                    pasteQueueRetryAfterChange = true
                    queueFeedback("剪贴板已变化，本项未完成。确认目标后重试当前项（\(pasteQueuePosition)/\(ids.count)）", failed: true)
                    return
                }
                // 只有已发送粘贴指令或用户本就选择仅复制才推进；本该粘贴却只复制时停在当前项等待确认；明确失败留在当前项，快捷键可直接重试。
                let awaiting: Bool
                switch outcome {
                case .copied: awaiting = false
                case .fallback: awaiting = true
                case .commandSent, .filesCopied, .failed: awaiting = false
                }
                if case .failed = outcome { } else if !awaiting { queueOriginalID = nil; pasteQueuePosition += 1 }
                if case .failed = outcome { } else if pasteQueueRecordedPosition != index {
                    pasteQueueRecordedPosition = index; await recordUse([id], outcome.result)
                }
                guard !Task.isCancelled, generation == pasteQueueGeneration else { return }
                // 记录使用后再显示确认按钮，按钮出现时请求已可确认。
                pasteQueueAwaiting = awaiting
                let progress = "\(pasteQueuePosition)/\(ids.count)"
                let skippedNote = skipped.isEmpty ? nil : "第 \(skipped.map(String.init).joined(separator: "、")) 项已不存在，已跳过"
                let skippedText = skippedNote.map { "（\($0)）" } ?? ""
                switch outcome {
                case .commandSent: queueFeedback(outcome.result.message + " \(progress)" + skippedText, failed: false, note: skippedNote)
                case .copied: queueFeedback("已复制 \(progress)" + skippedText, failed: false, note: skippedNote)
                case .fallback(let reason):
                    // 权限回退的通用说明是“重新打开历史”；队列里改为指向重试按钮。
                    let next = switch reason {
                    case .permissionRequired: "请授予当前LocalClip辅助功能权限后点“重试当前项”"
                    case .other(let message): message
                    }
                    pasteQueueAwaitingMessage = "当前项已复制，\(next)（\(progress)）"
                    watchQueueReceipt(fallbackReceipt, note: skippedText)
                default: queueFeedback(outcome.result.message + "（\(progress)）" + skippedText, failed: true)
                }
                shown = true; break
            }
            if !shown, !skipped.isEmpty { queueFeedback("第 \(skipped.map(String.init).joined(separator: "、")) 项已不存在，已跳过", failed: true) }
            if !pasteQueueActive { stopPasteQueue() } else { refreshQueuePreview(); pasteQueueChanged?() }
        }
    }
    /// 用户确认已手动粘贴等待中的当前项：只推进一次，不再写剪贴板或记使用，by AI.Coding。
    public func confirmPasteQueueManualPaste() {
        guard pasteQueueActive, pasteQueueAwaiting, !pasteQueueBusy else { return }
        pasteQueueAwaiting = false; queueOriginalID = nil; pasteQueuePosition += 1; touchPasteQueue()
        queueFeedback("已确认手动粘贴 \(pasteQueuePosition)/\(pasteQueue.count)", failed: false)
        if !pasteQueueActive { stopPasteQueue() } else { refreshQueuePreview(); pasteQueueChanged?() }
    }
    // MARK: A2 图片文字搜索：后台索引与手动“复制图中文字”分开控制，关闭本功能不影响手动识别，by AI.Coding。
    /// 管理窗口只在打开期间接收合并后的索引变化，普通历史事件仍使用原有通道。
    var onImageTextIndexed: (() -> Void)?
    private var imageTextRefresh: Task<Void, Never>?
    private(set) lazy var imageTextIndexer: ImageTextIndexer = {
        let indexer = ImageTextIndexer(store: store); indexer.clock = clock
        indexer.onIndexed = { [weak self] in self?.scheduleImageTextRefresh() }
        indexer.onStatus = { [weak self] status in
            guard let self else { return }
            imageTextStatus = status; imageTextIndexing = imageTextIndexer.backfilling
        }
        return indexer
    }()
    /// 连续识别合并刷新。到期只查询当下输入，沿用常规窗口刷新以保留选择、滚动锚点与分页校验。
    private func scheduleImageTextRefresh() {
        guard imageTextRefresh == nil else { return }
        imageTextRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            imageTextRefresh = nil
            guard settings.imageTextSearchSince != nil, !settings.hideContents else { return }
            onImageTextIndexed?()
            guard !query.isEmpty, !parsedQuery.literal.isEmpty else { return }
            // 关闭面板时不做全文查询，保留搜索词时由重新打开流程刷新。
            guard panelVisible else { hiddenChanges = true; return }
            if listState.queryStatus.collecting { message = "结果已变化，请重新选择" }
            refresh()
        }
    }
    @Published public private(set) var imageTextStatus: String?
    /// 只反映用户触发的补建；自动处理新图片在后台进行，不让按钮闪烁。
    @Published public private(set) var imageTextIndexing = false
    public var imageTextSearchAvailable: Bool { store.imageTextReady }
    /// 开启时记下时间：之后复制的图片自动识别；已有图片只在用户点“为已有图片建立索引”时处理。
    public func setImageTextSearch(_ enabled: Bool) {
        let now = clock.now(); imageTextIndexer.halted = false
        updateSettings { $0.imageTextSearchSince = enabled ? ($0.imageTextSearchSince ?? now) : nil }
    }
    public func indexExistingImages() {
        guard store.imageTextReady, let since = settings.imageTextSearchSince, !settings.hideContents else { return }
        imageTextIndexer.start(since: since, backfill: true); imageTextIndexing = true
    }
    public func stopImageTextIndexing() { imageTextIndexer.stop(); imageTextIndexing = false }
    /// 清除随设置队列串行提交，上一批尚未完成的停用操作仍然生效。
    public func clearImageTextIndex() {
        imageTextRefresh?.cancel(); imageTextRefresh = nil
        imageTextIndexer.stop(status: nil); imageTextIndexing = false; imageTextIndexer.halted = false
        // 开启状态下清除：先把起点移到现在，已清除的图片不会被自动重新识别；需要时再点“为已有图片建立索引”。
        // 闭包作用于最新设置：用户同时关闭功能时保持关闭，不会被清除操作重新打开。
        let now = clock.now()
        pendingImageTextClear = true
        updateSettings { if $0.imageTextSearchSince != nil { $0.imageTextSearchSince = now } }
    }
    /// 关闭、隐藏内容或派生表不可用时停止并丢弃在途结果；开启时只自动处理开启后的新图片，运行中重复调用不重启。
    func syncImageTextIndex() {
        guard store.imageTextReady, let since = settings.imageTextSearchSince, !settings.hideContents else {
            imageTextRefresh?.cancel(); imageTextRefresh = nil
            imageTextIndexer.stop(status: nil); assignIfChanged(\.imageTextIndexing, false); return
        }
        imageTextIndexer.start(since: since, backfill: false)
        assignIfChanged(\.imageTextIndexing, imageTextIndexer.backfilling)
    }
    // 内部只读任务句柄让并发回归等待真实完成，不用固定sleep猜测识别时序。
    private(set) var imageTextTask: Task<Void, Never>?
    private enum ImageTextOrigin { case card, detail, manager }
    private var imageTextOrigin: ImageTextOrigin?
    private var imageTextGeneration = UUID()
    /// 可控识别边界用于验证延迟完成；生产仍使用本地Vision识别，by AI.Coding。
    var recognizeImageText: @Sendable (ClipboardPayload) async throws -> [String] = { try await ImageTextRecognizer.recognize($0) }
    /// 面板关闭或 Esc 只撤销由面板发起的识别，by AI.Coding。
    func cancelPanelImageText() {
        if imageTextOrigin == .card || imageTextOrigin == .detail { cancelImageText() }
    }
    private func cancelImageText() {
        imageTextTask?.cancel(); imageTextTask = nil
        imageTextOrigin = nil; imageTextGeneration = UUID()
        if message == "正在识别图中文字…" { message = "" }
    }
    public func copyImageText(id: ClipID, fromDetail: Bool = false, action: PasteAction = .copy) {
        recognizeText(id: id, origin: fromDetail ? .detail : .card, action: action)
    }
    func copyImageTextFromManager(id: ClipID) {
        recognizeText(id: id, origin: .manager, action: .copy)
    }
    /// 按下时读取修饰键，识别期间松开 ⌥ 不改变本次动作，by AI.Coding。
    func pasteImageText(id: ClipID, fromDetail: Bool = false, modifiers: NSEvent.ModifierFlags = NSApp?.currentEvent?.modifierFlags ?? NSEvent.modifierFlags) {
        copyImageText(id: id, fromDetail: fromDetail, action: modifiers.contains(.option) ? .copy : .directPaste)
    }
    private func recognizeText(id: ClipID, origin: ImageTextOrigin, action: PasteAction) {
        let input = currentInput
        @MainActor func canRecognize() -> Bool {
            if origin == .manager { return true }
            guard currentInput == input else { return false }
            // 首屏还未发布时，显式给定的 ID 不依赖任何旧选择。
            if publishedSearch == nil, items.isEmpty, query.isEmpty,
               !listState.queryStatus.switching, !listState.queryStatus.failed { return true }
            return canActOnResults && contains(id)
        }
        guard canDisplayContents, canRecognize() else { return }
        cancelImageText()
        imageTextOrigin = origin
        let generation = imageTextGeneration, clipboardCount = paste.clipboardChangeCount
        let target = action == .directPaste ? pasteTarget() : nil
        notice("正在识别图中文字…")
        imageTextTask = Task { [weak self] in
            guard let self else { return }
            defer { if generation == imageTextGeneration { imageTextOrigin = nil } }
            do {
                let payload = try await store.loadPayload(id: id, at: clock.now())
                try Task.checkCancellation()
                let lines = try await recognizeImageText(payload)
                let metadata = try await store.metadata(id: id, at: clock.now())
                let currentSettings = try await store.settings()
                try Task.checkCancellation()
                guard generation == imageTextGeneration, canDisplayContents, canRecognize(),
                      !currentSettings.hideContents, isVisible(metadata.summary) else { return }
                let text = lines.joined(separator: "\n")
                if action == .directPaste {
                    let outcome = await paste.pasteTextOutcome(text, target: target, expectedChangeCount: clipboardCount)
                    try Task.checkCancellation()
                    showPasteResult(outcome)
                    notifyPasteResult(outcome.result)
                } else {
                    let result = paste.copyText(text, expectedChangeCount: clipboardCount)
                    if result == .copied {
                        let confirmation = "已复制图中文字（\(lines.count) 行）"
                        notice(confirmation); showPasteFeedback?(confirmation, false)
                    } else {
                        message = result.message; showPasteFeedback?(result.message, true)
                    }
                }
            } catch is CancellationError { if generation == imageTextGeneration, message == "正在识别图中文字…" { message = "" } }
            catch let error as ImageTextRecognizer.Failure { if generation == imageTextGeneration && canDisplayContents { message = error.message; showPasteFeedback?(error.message, true) } }
            catch { if generation == imageTextGeneration && canDisplayContents { message = "识别失败，记录已变化"; showPasteFeedback?(message, true) } }
        }
    }
    /// 两列转换菜单按需读取所选内容并逐项判定；不适用置灰，按住⌥沿用仅复制，by AI.Coding。
    public func showTransformMenu(ids explicit: [ClipID]? = nil, atSelectedCard: Bool = false) {
        let ids = explicit ?? orderedSelection
        guard canActOnResults, canDisplayContents, panelVisible, !ids.isEmpty else { return }
        // 主动完成详情到转换的交接，不把新菜单挂在即将关闭的详情浮窗上，by AI.Coding。
        if showingDetail { showingDetail = false; detailVisibilityChanged() }
        transformMenu?.close()
        transformMenuRequest = UUID()
        let request = transformMenuRequest
        Task {
            var records: [ClipboardPayload] = []
            do {
                try await OutputBudget.preflight(ids, store: store, at: clock.now(), transform: true)
                for id in ids { try Task.checkCancellation(); records.append(try await store.loadPayload(id: id, at: clock.now())) }
            } catch is OutputBudget { message = OutputBudget.message; return }
            catch let error as TransformError { message = error.message; return }
            catch { message = "转换不可用，记录已变化"; return }
            let (available, reason) = await Task.detached { Self.transformAvailability(records) }.value
            // 转换使用自己的请求代次；内容/选择失效仍会撤销，单纯释放详情预览不会误取消。
            guard canActOnResults, canDisplayContents, panelVisible, request == transformMenuRequest,
                  explicit != nil || ids == orderedSelection else { return }
            // ⌘T在所选卡片左上角弹出；鼠标入口在指针处弹出。
            let view = HistoryDragBridge.DragView.view(for: ids[0])
            guard let parent = view?.window ?? (atSelectedCard ? nil : NSApp.keyWindow) else { return }
            var point = NSEvent.mouseLocation
            if atSelectedCard, let view {
                point = parent.convertPoint(toScreen: view.convert(NSPoint(x: 12, y: view.isFlipped ? 12 : view.bounds.height - 12), to: nil))
            }
            let menu = makeTransformMenu(ids: ids, available: available, reason: reason)
            menu.onDismiss = { [weak self] in
                self?.rememberNativePopoverDismissal()
                self?.transformMenu = nil
            }
            menu.onParentClick = { [weak self] event in self?.dismissPopoverForBackdropClick(count: event.clickCount, timestamp: event.timestamp) ?? false }
            transformMenu = menu
            #if DEBUG
            if let presentTransformMenuForTesting { presentTransformMenuForTesting(menu, parent, point); return }
            #endif
            menu.present(parent: parent, at: point)
        }
    }
    /// 构造菜单与显示窗口分离；鼠标/键盘共用原有转换管线，也可用fake客户端安静验证，by AI.Coding。
    func makeTransformMenu(ids: [ClipID], available: Set<TextTransform>, reason: String?) -> TransformMenuController {
        let action = settings.defaultAction
        return TransformMenuController(available: available, reason: reason, allowsCopyOnly: action == .directPaste) { [weak self] transform, copyOnly in
            self?.perform(.plainText, action: copyOnly ? .copy : action, transform: transform, ids: ids)
        }
    }
    /// 转换菜单的可用项与整体不可用原因；文件记录的纯文本只是路径，与图片一样不提供转换，by AI.Coding。
    nonisolated static func transformAvailability(_ records: [ClipboardPayload]) -> (Set<TextTransform>, String?) {
        guard !records.contains(where: \.hasFileReferences), let text = try? OutputComposer.combine(records, format: .plainText).plainText else { return ([], "所选内容不含文本，无法转换") }
        guard text.utf8.count <= TextTransform.byteLimit else { return ([], "内容过大（超过 4 MiB），无法转换") }
        return (TextTransform.applicableTransforms(text), nil)
    }
    /// 单项记录另存为文件，缓存文件导出历史副本，富文本与链接沿用已有格式，by AI.Coding。
    public func saveSelectedToFile() {
        guard canActOnResults, let selectedID, let expected = outputFingerprints(for: [selectedID])[selectedID] else { return }
        Task {
            do {
                let access = try await store.exportAccess(id: selectedID)
                let summary = try await store.metadata(id: selectedID, at: clock.now()).summary
                guard summary.outputFingerprint == expected else { throw StoreError.stalePreview }
                let items = try await Task.detached { try access.itemTypes() }.value
                guard items.count == 1, let types = items.first else { message = "多项记录请拖到Finder，每项生成一个文件"; return }
                if types.contains(SupportedType.fileURL) {
                    guard let name = try await Task.detached(operation: { try access.savedFileName(index: 0) }).value else {
                        message = "这条文件记录没有历史副本，可将可用的原文件拖到Finder"; return
                    }
                    guard canActOnResults, self.selectedID == selectedID else { return }
                    let panel = NSSavePanel()
                    panel.canCreateDirectories = true; panel.isExtensionHidden = false
                    panel.nameFieldStringValue = name
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    // 保存确认后再读取副本，记录失效时不写入目标。
                    try await Task.detached { try access.savedFileData(index: 0).write(to: url, options: .atomic) }.value
                    return
                }
                var options: [(title: String, fileExtension: String, data: @Sendable () throws -> Data)] = []
                if let plan = try await ContentExportProvider.plan(access: access, index: 0, types: types) {
                    options.append(("自动（.\(plan.fileExtension)）", plan.fileExtension, { try ContentExportProvider.data(plan, access: access, index: 0, types: types) }))
                    // 富文本另可选择其余格式；自动方案已覆盖的格式不重复列出。
                    let rich = types.contains(SupportedType.rtf) || types.contains(SupportedType.html)
                    if rich, case .original = plan.format {
                        options.append(("纯文本（.txt）", "txt", { try ContentExportProvider.data(.init(fileType: SupportedType.string, fileExtension: "txt", format: .plain("txt")), access: access, index: 0, types: types) }))
                    }
                    for (type, ext, title) in [(SupportedType.rtf, "rtf", "RTF（.rtf）"), (SupportedType.html, "html", "HTML（.html）")] where types.contains(type) && plan.fileExtension != ext {
                        options.append((title, ext, { try access.itemData(index: 0, type: type) }))
                    }
                }
                // 链接（含纯文本网址）默认存为.webloc，纯文本网址另保留文本格式可选，by AI.Coding。
                if types.contains(SupportedType.url) || (summary.kind == .url && types.contains(SupportedType.string)) {
                    let type = types.contains(SupportedType.url) ? SupportedType.url : SupportedType.string
                    options.insert(("链接（.webloc）", "webloc", { try ContentExportProvider.webLocationData(access: access, type: type) }), at: 0)
                }
                guard !options.isEmpty else { message = "该记录没有可存储的内容"; return }
                guard canActOnResults, self.selectedID == selectedID else { return }
                let panel = NSSavePanel()
                panel.canCreateDirectories = true; panel.isExtensionHidden = false
                panel.nameFieldStringValue = ContentInspector.fileName(base: ContentInspector.exportBaseName(title: summary.title, copiedAt: summary.lastCopiedAt), index: nil, fileExtension: options[0].fileExtension)
                let picker = SaveFormatPicker(panel: panel, extensions: options.map(\.fileExtension))
                if options.count > 1 {
                    let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 220, height: 26))
                    popup.addItems(withTitles: options.map(\.title)); popup.target = picker; popup.action = #selector(SaveFormatPicker.changed(_:))
                    panel.accessoryView = popup
                }
                guard panel.runModal() == .OK, let url = panel.url else { return }
                let chosen = options[(panel.accessoryView as? NSPopUpButton)?.indexOfSelectedItem ?? 0].data
                withExtendedLifetime(picker) {}
                // 用户已在保存面板确认覆盖；原子写入不留下半截文件。
                try await Task.detached {
                    let data = try chosen()
                    try access.checkValid()
                    try data.write(to: url, options: .atomic)
                }.value
            } catch { message = "存储失败，记录已变化或目标不可写" }
        }
    }
    /// 用户明确选择单个对象再打开，混合记录不会自动打开所有资源。
    /// 可打开对象：文件引用，否则声明的网址；纯文本网址没有public.url表示，按同一识别规则回退，by AI.Coding。
    static func openTargets(_ payload: ClipboardPayload) -> [URL] {
        let declared = payload.items.flatMap { $0.representations }.filter { $0.type == SupportedType.url }.compactMap { String(data: $0.data, encoding: .utf8).flatMap(URL.init(string:)) }.filter { ["http","https","mailto"].contains($0.scheme?.lowercased() ?? "") }
        return payload.fileURLs ?? (declared.isEmpty && payload.kind == .url ? payload.plainText.flatMap(ClipboardPayload.webLink).map { [$0] } ?? [] : declared)
    }
    public func openSelected(reveal: Bool = false, withApplication: Bool = false) {
        guard canActOnResults, canDisplayContents, let selectedID, let expected = outputFingerprints(for: [selectedID])[selectedID] else { return }
        let visibility = contentGeneration
        Task {
            do {
                let payload = try await store.loadPayload(id: selectedID, at: clock.now())
                guard canActOnResults, canDisplayContents, visibility == contentGeneration, self.selectedID == selectedID else { return }
                let urls = Self.openTargets(payload)
                guard !urls.isEmpty else { message = "没有可打开的链接或文件"; return }
                var url = urls[0]
                if urls.count > 1 { let picker = NSAlert(); picker.messageText = "选择要打开的对象"; let popup = NSPopUpButton(frame: NSRect(x:0,y:0,width:400,height:26)); popup.addItems(withTitles: urls.map { $0.isFileURL ? $0.lastPathComponent : $0.absoluteString }); picker.accessoryView = popup; picker.addButton(withTitle:"打开"); picker.addButton(withTitle:"取消"); guard picker.runModal() == .alertFirstButtonReturn else { return }; url = urls[popup.indexOfSelectedItem] }
                if url.isFileURL {
                    let exists = await Task.detached(priority: .utility) { [url] in
                        FileManager.default.fileExists(atPath: url.path)
                    }.value
                    guard canActOnResults, canDisplayContents, visibility == contentGeneration, self.selectedID == selectedID else { return }
                    guard exists else { message = "原文件已移动或删除，找不到可打开的文件"; return }
                }
                var application: URL?
                if !reveal, withApplication, url.isFileURL {
                    let picker = NSOpenPanel()
                    picker.allowedContentTypes = [.application]
                    picker.directoryURL = URL(fileURLWithPath: "/Applications")
                    guard picker.runModal() == .OK, let app = picker.url else { return }
                    application = app
                }
                // 路径探测及原生选择器均可耗时，交给系统前才核对记录的当前身份和期限。
                let current = try await store.metadata(id: selectedID, at: clock.now()).summary
                guard current.outputFingerprint == expected, isVisible(current), canActOnResults,
                      canDisplayContents, visibility == contentGeneration,
                      self.selectedID == selectedID else { throw StoreError.stalePreview }
                if reveal && url.isFileURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                else if let app = application {
                    NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init()) { [weak self] _, error in let failed = error != nil; Task { @MainActor in if failed { self?.message = "指定应用未能打开对象" } } }
                } else if !NSWorkspace.shared.open(url) { message = "系统未能打开对象，请检查关联应用" }
            } catch { message = "打开失败，记录已变化" }
        }
    }

}
/// 切换格式时同步修改文件名扩展名，保存面板的覆盖确认针对最终文件名，by AI.Coding。
private final class SaveFormatPicker: NSObject {
    let panel: NSSavePanel
    let extensions: [String]
    init(panel: NSSavePanel, extensions: [String]) { self.panel = panel; self.extensions = extensions }
    @MainActor @objc func changed(_ sender: NSPopUpButton) {
        panel.nameFieldStringValue = (panel.nameFieldStringValue as NSString).deletingPathExtension + "." + extensions[sender.indexOfSelectedItem]
    }
}
