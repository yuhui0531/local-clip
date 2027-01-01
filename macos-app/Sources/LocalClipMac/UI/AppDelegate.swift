// 正式菜单栏、面板、依赖组装与生命周期；无 mock 入口，by AI.Coding。
import AppKit
import SwiftUI
import Carbon
import ApplicationServices
import OSLog
import LocalClipCore
@MainActor final class ClipPanel: NSPanel {
    /// Esc与取消命令：先经模型分级处理，最后才收起面板，by AI.Coding。
    var onCancel: () -> Void = {}
    /// 标准关闭命令直接收起，不受搜索词或弹窗分级影响，by AI.Coding。
    var onClose: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    /// 标准取消命令也关闭历史，不依赖搜索框是否处于编辑状态。
    override func cancelOperation(_ sender: Any?) { onCancel() }
    /// 无标题栏面板也支持标准关闭命令，沿用收起而非销毁历史窗口，by AI.Coding。
    override func performClose(_ sender: Any?) {
        guard attachedSheet == nil, NSApp.modalWindow == nil else { return }
        onClose()
    }
    /// AppKit 默认按 closable 样式禁用关闭项；本面板虽无标题栏，仍有安全收起动作。
    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(NSWindow.performClose(_:)) { return attachedSheet == nil && NSApp.modalWindow == nil }
        return super.validateMenuItem(menuItem)
    }
    /// 非文本第一响应者未消费按键时，窗口兜底处理Esc。
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancelOperation(nil) }
        else { super.keyDown(with: event) }
    }
}
@MainActor public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var status: NSStatusItem?
    private var panel: NSPanel?
    private var settingsWindow: NSWindow?
    private var managerWindow: HistoryManagerWindow?
    private var manager: HistoryManagerModel?
    /// 主界面共享单一目标；轻量浏览状态独立于可释放的窗口，by AI.Coding。
    private var activeSurface: AppSurface?
    private var requestedSurface: AppSurface?
    private var surfaceRequestID = UUID()
    private var closingHistorySession = false
    private var surfaceTask: Task<Void, Never>?
    private let surfaceAnimator = SurfaceAnimator()
    private var surfaceConfirmation: SurfaceConfirmation?
    private var managerBrowsing: HistoryManagerModel.BrowsingState?
    private var settingsSection = SettingsSection.general
    // Release 基准也走真实请求和布局；提交探针代替窗口置前，by AI.Coding。
    private var hiddenSurfaceTest = false
    private var historySubmissionForTesting: ((ContinuousClock.Instant) -> Void)?
    #if DEBUG
    var surfaceWindowsForTesting: (NSWindow?, NSWindow?, NSWindow?) { (panel, settingsWindow, managerWindow) }
    var surfaceManagerForTesting: HistoryManagerModel? { manager }
    var configureManagerForTesting: ((HistoryManagerModel) -> Void)?
    var surfaceChoiceForTesting: ((String) async -> SurfaceEdits.Choice)?
    /// 测试控制已确认关闭后的释放时序，窗口保持隐藏，by AI.Coding。
    var beforeCloseReleaseForTesting: (() async -> Void)?
    func switchSurfaceForTesting(_ surface: AppSurface?) { requestSurface(surface) }
    #endif
    func configureSurfacesForTesting(_ history: HistoryViewModel, onSubmission: ((ContinuousClock.Instant) -> Void)? = nil) {
        model = history; captureCoordinator = history.capture; hiddenSurfaceTest = true
        historySubmissionForTesting = onSubmission
        history.closePanel = { [weak self] animated in
            if animated { self?.requestSurface(nil) } else { self?.dismissHistory(animated: false) }
        }
    }
    func toggleHistoryForTesting() { toggleHistory() }

    // 隐藏开关仅由测试配置入口设置，应用运行时入口不会设置它，by AI.Coding。
    private var presentsSurfaces: Bool { !hiddenSurfaceTest }

    private var feedbackPanel: NSPanel?
    private var feedbackTask: Task<Void, Never>?
    private var model: HistoryViewModel?
    private let applications = MacApplicationClient()
    private let hotkeys = HotKeyService()
    private let login = LoginItemService()
    private var lastExternal: TargetToken?
    private var keyboardMonitor: Any?
    private var flagsMonitor: Any?
    /// 粘贴队列常驻浮窗：非激活、不成为key，只有“结束”按钮接收点击，by AI.Coding。
    private var queuePanel: NSPanel?
    private var queueFade: Task<Void, Never>?
    /// 钉在屏幕上的悬浮卡片控制器：独立于底部面板和历史管理窗口存活，by AI.Coding。
    private var pinnedClips: PinnedClipController?
    /// 独立快捷键唤出的快速切换浮层控制器，by AI.Coding。
    private var quickSwitcher: QuickSwitcherController?
    private var activatedObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var clockObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    private var panelScreenID: NSNumber?
    private var maintenance: Task<Void, Never>?
    private var focusObservers: [NSObjectProtocol] = []
    private var focusDismissal: Task<Void, Never>?
    private var focusState = HistoryPanelFocusState()
    private var outsideClickMonitor: Any?
    private var localClickMonitor: Any?
    private var focusObservation: NSKeyValueObservation?
    /// 面板是否处于打开状态；淡出期间窗口仍可见但已视为关闭，by AI.Coding。
    private var panelPresented = false
    /// 每次显示或关闭递增；旧淡出结束时代次已变则不隐藏重新打开的面板，by AI.Coding。
    private var panelAnimationGeneration = 0
    private var panelFade: Task<Void, Never>?
    var requestTermination: () -> Void = { AppDelegate.requestAppKitTermination() }
    /// AppKit 可能在 terminate 内运行嵌套事件循环，不能占着主队列等待其异步退出回执。
    static func requestAppKitTermination(onReturn: (@MainActor @Sendable () -> Void)? = nil) {
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                NSApp.terminate(nil)
                onReturn?()
            }
        }
    }
    private let instances = SingleInstanceService()
    private weak var captureCoordinator: CaptureCoordinator?
    private var terminationTask: Task<Void, Never>?
    private var startup: Task<Void, Never>?
    private var storeStartup: Task<Void, Never>?
    private var storageStartupFailed = false
    private var modelStartup: Task<Void, Never>?
    private var launchDatabasePrefetched = false
    private enum ManualRelaunch: Equatable { case preparing, approved }
    private var manualRelaunch: ManualRelaunch?
    private var manualRelaunchReply: ((Bool) -> Void)?
    private var incomingHandoff: SingleInstanceService.IncomingHandoff?
    private var incomingHandoffFailed = false
    private var storageYieldedForHandoff = false
    private var deferredVersionReopen = false
    private var sourceObserver: SourceApplicationObserver?
    /// Release始终使用自有Application Support，忽略测试环境覆盖。
    public static func storageLocation() -> URL {
        #if DEBUG
        if let root = GUIAcceptanceProbe.configuration?["root"] { return URL(fileURLWithPath: root, isDirectory: true) }
        if let override = ProcessInfo.processInfo.environment["LOCALCLIP_DATA_DIR"], !override.isEmpty { return URL(fileURLWithPath: override, isDirectory: true) }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LocalClip-LocalEdition", isDirectory: true)
    }
    /// 在任何历史读写/采集/菜单栏/快捷键之前等待旧进程退出，并持有进程锁。
    public func applicationDidFinishLaunching(_ notification: Notification) {
        // 所有运行入口均维持后台工具身份，验收包也不切成普通应用。
        NSApp.setActivationPolicy(.accessory)
        startup = Task { [weak self] in
            guard let self else { return }
            do {
                if let incoming = try instances.incomingHandoff() {
                    incomingHandoff = incoming
                    try await instances.takeOver(incoming)
                } else {
                    try await instances.takeOver()
                }
                guard !Task.isCancelled else { return }
                startServices()
            } catch SingleInstanceService.StartupError.superseded {
                NSApp.terminate(nil)
            } catch {
                guard !Task.isCancelled else { return }
                if CommandLine.arguments.contains(ManualHandoffSession.argument) {
                    incomingHandoffFailed = true
                    requestTermination()
                    return
                }
                let alert = NSAlert(); alert.messageText = "LocalClip无法接替旧实例"
                alert.informativeText = (error as? SingleInstanceService.StartupError)?.message ?? "启动未完成，未开启采集或存储"
                alert.runModal(); NSApp.terminate(nil)
            }
        }
    }
    /// 获得独占启动权限后自动监听，恢复与隐私检查仍先于正文采集，by AI.Coding。
    private func startServices() {
        guard storeStartup == nil else { return }
        storageStartupFailed = false
        if status == nil { makeMenu() } else { updateMenu() }
        let location = Self.storageLocation()
        let initialSettings = SettingsSnapshot()
        let prefetch = !launchDatabasePrefetched
        launchDatabasePrefetched = true
        storeStartup = Task { [weak self] in
            await self?.openAndConfigureServices(location: location, initialSettings: initialSettings, prefetch: prefetch)
        }
    }
    /// SQLite 开库与必要校验在后台执行，退出取消后即使校验成功也不发布存储或启动采集。
    nonisolated static func openStoreForLaunch(_ location: URL, initialSettings: SettingsSnapshot, prefetch: Bool,
                                             make: @Sendable @escaping (URL, SettingsSnapshot, Bool) throws -> HistoryStore = {
                                                 try HistoryStore(location: $0, initialSettings: $1, prefetchForAppLaunch: $2, extractor: ContentDecoder.extract)
                                             }) async throws -> HistoryStore {
        let opening = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try make(location, initialSettings, prefetch)
        }
        return try await withTaskCancellationHandler {
            let store = try await opening.value
            try Task.checkCancellation()
            return store
        } onCancel: { opening.cancel() }
    }
    /// 系统剪贴板、窗口和快捷键仍在主线程组装，采集完成初始隐私基线后才发布服务。
    private func openAndConfigureServices(location: URL, initialSettings: SettingsSnapshot, prefetch: Bool) async {
        defer { storeStartup = nil }
        do {
            let allowsMigration = incomingHandoff == nil
            let store = try await Self.openStoreForLaunch(location, initialSettings: initialSettings, prefetch: prefetch) {
                try HistoryStore(location: $0, initialSettings: $1, prefetchForAppLaunch: $2,
                                 allowSchemaChanges: allowsMigration, extractor: ContentDecoder.extract)
            }
            try Task.checkCancellation()
            if incomingHandoff?.cancelled == true { throw ManualHandoffSession.Failure.cancelled }
            let access: NativePasteboardAccess
            #if DEBUG
            if GUIAcceptanceProbe.usesExternalPasteboard { access = NativePasteboardAccess() }
            else if let name = GUIAcceptanceProbe.configuration?["board"] { access = NativePasteboardAccess(NSPasteboard(name: .init(name))) }
            else { access = NativePasteboardAccess() }
            #else
            access = NativePasteboardAccess()
            #endif
            let sources = SourceApplicationObserver(changeCount: { access.count })
            sourceObserver = sources
            let board = MacPasteboardClient(access: access, inferFrontmostForEvents: true, observedSource: { sources.source(for: $0) })
            // 缺省交由原生采集器优先使用事件；保留本机明确关闭的兼容设置。
            let useLocalEvents = CFPreferencesCopyValue("UsePasteboardChangeEvents" as CFString,
                kCFPreferencesCurrentApplication, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost) as? Bool
            let capture = CaptureCoordinator(board: board, store: store, preferChangeEvents: useLocalEvents)
            if !Self.isolatedRun, UpdateInstaller.isUpdateLaunch {
                capture.beforeMonitoring = { try await UpdateInstaller.confirmStartup() }
            } else if let incoming = incomingHandoff {
                capture.beforeMonitoring = { [weak self] in
                    try await incoming.session.awaitCaptureApproval(for: getpid(), from: incoming.parent)
                    incoming.session.remove()
                    self?.incomingHandoff = nil
                }
            }
            captureCoordinator = capture
            // 前台暂停按实际区间收尾，不把展示用的来源推断当作可靠排除标记。
            sources.onDeactivate = { [weak capture] in capture?.applicationDidDeactivate($0) }
            let paste = PasteCoordinator(board: board, applications: applications, store: store, capture: capture)
            let model = HistoryViewModel(store: store, capture: capture, paste: paste, derived: DerivedContentService(store: store))
            lastExternal = applications.target()
            // 在首次查询前提供屏幕尺寸；SwiftUI随后用实际视口修正，不先读固定50条，by AI.Coding。
            model.configureHistoryViewport(width: NSScreen.main?.frame.width ?? 1400, cardWidth: HistoryView.cardSide(height: initialSettings.panelHeight))
            model.panelVisibilityChanged(false)
            model.closePanel = { [weak self] animated in
                if animated { self?.requestSurface(nil) } else { self?.dismissHistory(animated: false) }
            }
            // 非激活面板不抢前台；置顶时前台应用即当前要粘贴的目标，by AI.Coding。
            model.refreshPinnedTarget = { [weak self, weak model] in
                guard let self, let model, let target = self.applications.target() else { return }
                self.lastExternal = target; self.applications.rememberFocus(for: target); model.target = target
            }
            model.panelInteractionChanged = { [weak self] in self?.scheduleFocusDismissal() }
            model.openSettings = { [weak self] in self?.showSettings() }
            model.openHistoryManager = { [weak self] ids in self?.showHistoryManager(reveal: ids) }
            model.revealInHistoryManager = { [weak self] anchor, ids in self?.showHistoryManager(reveal: ids, anchor: anchor) }
            model.quitApplication = { [weak self] in self?.quitApplication(nil) }
            model.registerShortcut = { [weak self] in
                guard let self, !self.storageYieldedForHandoff else { return false }
                return self.hotkeys.register($0)
            }
            model.focusResults = { [weak self] in guard let panel = self?.panel else { return }; panel.makeFirstResponder(panel) }
            model.previewParent = { [weak self] in self?.panel }
            model.settingsChanged = { [weak self] in self?.applyAppearanceSettings() }
            if !Self.isolatedRun { model.automaticUpdatesChanged = { UpdateChecker.shared.automaticUpdatesChanged(enabled: $0) } }
            model.resizePanel = { [weak self] height, persist in self?.resizeHistory(height, persist: persist) }
            model.showPasteFeedback = { [weak self] message, failed in self?.showPasteFeedback(message, failed: failed) }
            let pinnedController = PinnedClipController(
                store: store,
                initialSettings: initialSettings,
                onCopy: { [weak self] id in await self?.copyPinnedClip(id) ?? .failed(.other("应用尚未就绪")) },
                onPaste: { [weak self] id in await self?.pastePinnedClip(id) ?? .failed(.other("应用尚未就绪")) },
                onFeedback: { [weak self] message, failed in self?.showPasteFeedback(message, failed: failed) }
            )
            pinnedClips = pinnedController
            model.pinToScreen = { [weak self] id in self?.pinnedClips?.pin(id) }
            let switcher = QuickSwitcherController(
                store: store,
                derived: model.derived,
                initialSettings: initialSettings,
                peekTarget: { [weak self] in self?.applications.target() },
                captureTarget: { [weak self] in
                    guard let self else { return nil }
                    let target = self.applications.target()
                    if let target { self.lastExternal = target; self.applications.rememberFocus(for: target) }
                    else { self.applications.rememberFocus(for: nil) }
                    return target
                },
                isSecureInput: { [weak self] target in self?.applications.isSecureInputFocused(in: target) ?? false },
                caretRect: { [weak self] target in self?.applications.focusedCaretRect(in: target) },
                onBeforePresent: { [weak self] in
                    if self?.panelPresented == true { self?.dismissHistory(animated: false) }
                },
                onPaste: { [weak self] clips, target, format in
                    await self?.pasteFromQuickSwitcher(clips: clips, target: target, format: format) ?? .failed("应用尚未就绪")
                },
                onFeedback: { [weak self] message, failed in self?.showPasteFeedback(message, failed: failed) }
            )
            switcher.onPinFromPreview = { [weak self] id in self?.pinnedClips?.pin(id) }
            quickSwitcher = switcher
            paste.closePanel = { [weak self] _ in self?.dismissHistory(animated: false, forPaste: true) }
            let copyJournal = location.appendingPathComponent("FinderCopyJournal", isDirectory: true)
            paste.copyJournal = copyJournal
            hotkeys.onInvoke = { [weak self] in self?.toggleHistory() }
            model.registerQueueShortcut = { [weak self] in
                guard let self, !self.storageYieldedForHandoff else { return false }
                return self.hotkeys.registerQueue($0)
            }
            model.unregisterQueueShortcut = { [weak self] in self?.hotkeys.unregisterQueue() }
            model.registerQuickSwitchShortcut = { [weak self] in
                guard let self, !self.storageYieldedForHandoff else { return false }
                return self.hotkeys.registerQuickSwitch($0)
            }
            model.unregisterQuickSwitchShortcut = { [weak self] in self?.hotkeys.unregisterQuickSwitch() }
            model.pasteQueueChanged = { [weak self] in self?.updateMenu(); self?.updateQueuePanel() }
            model.showsQueuePanel = true
            hotkeys.onQueueInvoke = { [weak self] in self?.pasteQueueNext() }
            hotkeys.onQuickSwitchInvoke = { [weak self] in self?.quickSwitcher?.invoke() }
            modelStartup = Task {
                do {
                    // 手动暂停只作用于上一轮运行，定时暂停和隐私规则由采集器保留，by AI.Coding。
                    try await model.start(resumeCapture: true)
                    guard !Task.isCancelled else { model.capture.stop(); return }
                    self.model = model
                    self.pinnedClips?.start(initialSettings: model.settings)
                    self.quickSwitcher?.start(initialSettings: model.settings)
                    observeLifecycle(); installKeyboard()
                    startMaintenance(for: model)
                    // 上次进程崩溃遗留的已登记Finder复制暂存；后台执行，不阻塞回执与采集。
                    Task.detached(priority: .utility) { CopyStagingJournal.recover(copyJournal) }
                    if !Self.isolatedRun { Task.detached(priority: .utility) { PreviewDocumentLease.recoverInterrupted() } }
                    if !Self.isolatedRun { UpdateChecker.shared.startupFinished() }
                    if !hotkeys.register(model.settings.shortcut) { model.message = "快捷键注册冲突，菜单栏仍可使用" }
                    if let quick = model.settings.quickSwitcherShortcut, !hotkeys.registerQuickSwitch(quick) {
                        model.message = "快速切换快捷键注册冲突，请在设置 › 粘贴中更换"
                    }
                    applyAppearanceSettings(); updateMenu()
                    // 再次打开应用触发接替时，新进程完成启动后继续展示用户请求的历史。
                    if !deferredVersionReopen, CommandLine.arguments.contains("--show-history") { showHistory() }
                    // 首次启动引导开启辅助功能并检查新版本；隔离验收进程不弹出、不联网。
                    if !Self.isolatedRun {
                        AccessibilityGuide.shared.showOnFirstLaunch()
                        UpdateChecker.shared.onChange = { [weak self] in self?.updateMenu() }
                        UpdateChecker.shared.checkIfDue(enabled: model.automaticUpdatesEnabled)
                    }
                    #if DEBUG
                    GUIAcceptanceProbe.attach(model: model, board: access, show: { [weak self] in self?.showHistory() }, hide: { [weak self] in self?.dismissHistory(animated: false) })
                    GUIAcceptanceProbe.commands = ["fade": { [weak self] in self?.dismissHistory() }, "manager": { [weak self] in self?.showHistoryManager() },
                                                   "close-manager": { [weak self] in self?.managerWindow?.performClose(nil) },
                                                   "detail": { model.showingDetail.toggle() }, "filters": { model.showingFilters.toggle() },
                                                   "ax": { GUIAcceptanceProbe.write(["trusted": AXIsProcessTrusted(), "target": self.applications.target().map { "\($0.pid)" } ?? ""], "ax.json") },
                                                   "queue": { model.startPasteQueue(Array(model.items.filter { $0.kind == .text }.prefix(3).map(\.id))) },
                                                   "queue-next": { [weak self] in self?.pasteQueueNext() }, "queue-retry": { [weak self] in self?.pasteQueueNext(retry: true) },
                                                   "queue-confirm": { model.confirmPasteQueueManualPaste() }, "queue-stop": { model.stopPasteQueue() },
                                                   "feedback": { [weak self] in self?.showPasteFeedback("已复制，请手动粘贴", failed: false) },
                                                   "light": { model.updateSettings { $0.appearance = .light } }, "dark": { model.updateSettings { $0.appearance = .dark } },
                                                   "backdrop": { GUIAcceptanceProbe.showBackdrop() }, "quiet": { GUIAcceptanceProbe.quiet.toggle() },
                                                   "transform": { if let id = model.items.first(where: { $0.kind == .text })?.id { model.select(id); model.showTransformMenu(atSelectedCard: true) } }]
                    #endif
                    consumeDeferredVersionReopen(reopenInstalledApplication)
                    // 等首屏查询完成再隐藏预热；若用户已经打开，则复用其面板，不重复创建或夺取焦点。
                    let preparationDeadline = ContinuousClock.now + .seconds(2)
                    while (model.historyBusy || model.preparingFirstScreen) && panel == nil && ContinuousClock.now < preparationDeadline && !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(20))
                    }
                    if !Task.isCancelled, !model.historyBusy, panel == nil {
                        let rect = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 1400, height: 380)
                        prepareHistoryPanel(frame: rect, height: Self.clampedPanelHeight(model.settings.panelHeight, screenHeight: rect.height))
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    model.capture.stop()
                    pinnedClips?.stop(); pinnedClips = nil
                    quickSwitcher?.stop(); quickSwitcher = nil
                    sourceObserver?.stop(); sourceObserver = nil
                    handleStorageStartupFailure(error)
                }
            }
        } catch {
            guard !Task.isCancelled else { return }
            handleStorageStartupFailure(error)
        }
    }

    private func startMaintenance(for model: HistoryViewModel) {
        maintenance = Task { [weak self, weak model] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard let self, let model, !Task.isCancelled else { break }
                guard !self.storageYieldedForHandoff else { continue }
                await model.maintenance()
                if !Self.isolatedRun {
                    // 更新残留补偿在每轮维护重试；会话活跃时跳过，不阻塞采集与界面。
                    await UpdateChecker.shared.maintain()
                    UpdateChecker.shared.checkIfDue(enabled: model.automaticUpdatesEnabled)
                }
            }
        }
    }

    private func handleStorageStartupFailure(_ error: any Error) {
        storageStartupFailed = true; updateMenu()
        if incomingHandoff != nil {
            incomingHandoffFailed = true
            requestTermination()
            return
        }
        // 更新启动失败时由仍持有会话锁的安装器处理回滚，不能在待还原的数据目录中重试。
        if !Self.isolatedRun, UpdateInstaller.isUpdateLaunch { quitApplication(nil); return }
        switch promptToRetryStorage(error) {
        case .retry:
            // 结束本次模态调用后再进入启动流程，连续重试不叠加调用栈，by AI.Coding。
            Task { [weak self] in self?.startServices() }
        case .quit: quitApplication(nil)
        case .stopShowing: break
        case .revealDirectory, .showAgain: assertionFailure("Unexpected storage prompt outcome")
        }
    }

    nonisolated static func storageOpenFailureMessage(_ error: any Error) -> String {
        switch error as? StoreError {
        case .incompatibleSchema:
            return "数据库版本与当前 LocalClip 不兼容。请使用支持该版本的 LocalClip。"
        case .corruptPayload:
            return "数据库完整性检查未通过。请检查或备份数据目录后重试。"
        case .invalidSettings:
            return "历史库中的设置无效，已停止采集和自动清理。请先备份整个数据目录，再修复设置或恢复已知正常的备份。"
        case .diskFull:
            return "磁盘空间不足，无法打开数据库。请释放磁盘空间后重试。"
        default:
            return "无法读写数据库。请检查磁盘和数据目录的访问权限后重试。"
        }
    }

    enum StoragePromptAction: Equatable { case retry, revealDirectory, quit, showAgain, stopShowing }
    private static let storageLogger = Logger(subsystem: "local.localclip", category: "StorageRecovery")

    /// 非按钮返回值只能重新显示或停止弹窗，不能触发退出，by AI.Coding。
    nonisolated static func storagePromptAction(response: Int, consecutiveUnexpected: Int) -> StoragePromptAction {
        switch response {
        case NSApplication.ModalResponse.alertFirstButtonReturn.rawValue: return .retry
        case NSApplication.ModalResponse.alertSecondButtonReturn.rawValue: return .revealDirectory
        case NSApplication.ModalResponse.alertThirdButtonReturn.rawValue: return .quit
        default: return consecutiveUnexpected >= 2 ? .stopShowing : .showAgain
        }
    }

    /// 访达切走焦点后使用新的模态窗口；限制异常返回的重试次数，by AI.Coding。
    private func promptToRetryStorage(_ error: any Error) -> StoragePromptAction {
        var consecutiveUnexpected = 0
        while true {
            let alert = NSAlert()
            alert.messageText = "LocalClip 无法打开存储"
            alert.informativeText = Self.storageOpenFailureMessage(error)
            alert.addButton(withTitle: "重试")
            alert.addButton(withTitle: "在访达中显示数据目录")
            alert.addButton(withTitle: "退出").keyEquivalent = "\u{1b}"
            let response = alert.runModal().rawValue
            Self.storageLogger.notice("\(response, privacy: .public)")
            let action = Self.storagePromptAction(response: response, consecutiveUnexpected: consecutiveUnexpected)
            switch action {
            case .revealDirectory:
                consecutiveUnexpected = 0
                NSWorkspace.shared.activateFileViewerSelecting([Self.storageLocation()])
                NSApp.activate()
            case .showAgain: consecutiveUnexpected += 1
            case .retry, .quit, .stopShowing: return action
            }
        }
    }
    /// 同版本再次打开直接显示历史；只有磁盘上已安装新版本时才启动新实例接替，by AI.Coding。
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        reopenInstalledApplication()
        return false
    }
    private func reopenInstalledApplication() {
        let installed = NSDictionary(contentsOf: Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
        let changed = Self.installedVersionChanged(running: Bundle.main.infoDictionary, installed: installed)
        handleInstalledVersionReopen(changed: changed, openCurrent: { requestSurface(activeSurface ?? .cards) }) {
            guard installed?[ManualHandoffSession.versionKey] as? Int == ManualHandoffSession.version else {
                let alert = NSAlert(); alert.messageText = "此安装包不支持运行中接替"
                alert.informativeText = "当前实例仍在运行。如需使用刚安装的版本，请先退出 LocalClip，再打开应用。"
                alert.runModal()
                return
            }
            beginManualRelaunch(openReplacement: { await self.transferToReplacement() }) {
                let alert = NSAlert(); alert.messageText = "LocalClip新实例启动失败"
                alert.informativeText = self.storageYieldedForHandoff
                    ? "原实例未能重新获得历史存储锁。请退出 LocalClip 后重新打开应用。"
                    : "原实例继续运行，请重新打开应用。"
                alert.runModal()
            }
        }
    }
    /// 后台开库尚未就绪时只记住换包重开意图，由启动完成后的同一入口重新判断磁盘版本。
    func handleInstalledVersionReopen(changed: Bool, openCurrent: () -> Void, replace: () -> Void) {
        guard manualRelaunch == nil else { return }
        if !changed { openCurrent() }
        else if model == nil { deferredVersionReopen = true }
        else { replace() }
    }
    @discardableResult func consumeDeferredVersionReopen(_ replay: () -> Void) -> Bool {
        guard model != nil, deferredVersionReopen else { return false }
        deferredVersionReopen = false
        replay()
        return true
    }
    /// 老实例先结束可取消的草稿确认并排空采集，再执行接管协议。
    @discardableResult func beginManualRelaunch(openReplacement: @escaping @MainActor () async -> Bool,
                                               onLaunchFailure: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        guard model != nil, manualRelaunch == nil, terminationTask == nil, canPrepareTermination,
              UpdateChecker.shared.phase != .installing else { return nil }
        manualRelaunch = .preparing
        let preparation = Task {
            let owners = Self.windowFamily([panel, managerWindow, settingsWindow, queuePanel, quickSwitcher?.window]
                + (pinnedClips?.windows ?? [])).map { ($0, $0.ignoresMouseEvents) }
            owners.forEach { $0.0.ignoresMouseEvents = true }
            guard await resolveTerminationDrafts() else {
                owners.forEach { $0.0.ignoresMouseEvents = $0.1 }
                finishManualRelaunch(approved: false)
                return
            }
            let capture = captureCoordinator
            let resumeMonitoring = await capture?.prepareForManualRelaunch() ?? false
            let launched = await openReplacement()
            if !launched, resumeMonitoring, !storageYieldedForHandoff { capture?.resumeAfterFailedRelaunch() }
            owners.forEach { $0.0.ignoresMouseEvents = $0.1 }
            finishManualRelaunch(approved: launched)
            if !launched { onLaunchFailure() }
        }
        terminationTask = preparation
        return preparation
    }
    /// 接替请求可能先于创建结果到达。已有 AppKit 退出回调时直接回复，避免再次发起退出。
    private func finishManualRelaunch(approved: Bool) {
        let deferredReply = manualRelaunchReply
        manualRelaunchReply = nil
        manualRelaunch = approved ? .approved : nil
        terminationTask = nil
        if let deferredReply { deferredReply(approved) }
        else if approved { requestTermination() }
    }
    private func transferToReplacement() async -> Bool {
        guard let model, let session = try? instances.beginHandoff() else { return false }
        var keepReservation = false
        defer { if !keepReservation { instances.endHandoff(session) } }
        guard let replacement = await Self.openReplacement(arguments: session.arguments) else { return false }
        let launched = await session.transfer(to: replacement) {
            storageYieldedForHandoff = true
            hotkeys.stop()
            await model.store.pauseForManualHandoff()
            try instances.yieldStoreForHandoff()
        }
        if launched {
            // 保留预留锁直至旧进程真正退出，防止第三个进程打断已确认接替。
            // 候选已核验的最终批准由它读取和清理，即使旧进程先退出也有效。
            keepReservation = true
        } else if storageYieldedForHandoff {
            do {
                try await instances.restoreStoreAfterHandoff()
                await model.store.resumeAfterManualHandoff()
                await model.refreshAfterManualHandoff()
                storageYieldedForHandoff = false
                applyAppearanceSettings()
                model.restoreQueueShortcutAfterManualHandoff()
            } catch {
                model.message = "历史存储锁未恢复，监控保持停止"
            }
        }
        return launched
    }

    private static func openReplacement(arguments: [String]) async -> ManualHandoffSession.Peer? {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.arguments = ["--show-history"] + arguments
        return await ManualHandoffSession.awaitLaunch { complete in
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { application, error in
                Task { @MainActor in
                    if error == nil, let application, !application.isTerminated,
                       application.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                        complete(.init(pid: application.processIdentifier,
                            isAlive: { !application.isTerminated }, requestExit: { _ = application.terminate() }))
                    } else { complete(nil) }
                }
            }
        }
    }
    /// 读不到磁盘版本时按未变化处理，避免误杀当前实例。
    static func installedVersionChanged(running: [String: Any]?, installed: [String: Any]?) -> Bool {
        guard let installed else { return false }
        let key = { (info: [String: Any]?) in "\(info?["CFBundleShortVersionString"] ?? "")-\(info?["CFBundleVersion"] ?? "")" }
        return key(running) != key(installed)
    }
    /// 菜单栏始终保留，即使快捷键或权限不可用。
    private func makeMenu() {
        NSApp.mainMenu = makeMainMenu()
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // 与应用图标同一符号，模板渲染随菜单栏明暗；暂停时按系统禁用样式变淡，by AI.Coding。
        status?.button?.image = NSImage(systemSymbolName: "square.on.square", accessibilityDescription: "LocalClip")?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        status?.button?.appearsDisabled = model?.settings.captureEnabled == false
        updateMenu()
    }
    /// 文本编辑快捷键由原生响应链处理；历史快捷键仍先经过本地监视器。
    func makeMainMenu() -> NSMenu {
        let menu = NSMenu()
        let application = NSMenuItem(title: "LocalClip", action: nil, keyEquivalent: "")
        let applicationMenu = NSMenu(title: "LocalClip")
        let quit = applicationMenu.addItem(withTitle: "退出 LocalClip", action: #selector(quitApplication(_:)), keyEquivalent: "q")
        quit.target = self; application.submenu = applicationMenu; menu.addItem(application)
        let edit = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "编辑")
        for (title, action, key, modifiers) in [
            ("撤销", "undo:", "z", NSEvent.ModifierFlags.command),
            ("重做", "redo:", "z", [.command, .shift]),
            ("剪切", "cut:", "x", .command),
            ("复制", "copy:", "c", .command),
            ("粘贴", "paste:", "v", .command),
            ("全选", "selectAll:", "a", .command)
        ] {
            let item = editMenu.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
        }
        edit.submenu = editMenu; menu.addItem(edit)
        // 标准窗口响应链关闭当前窗口，历史面板保留其既有生命周期。
        let window = NSMenuItem(title: "窗口", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "窗口")
        windowMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let manage = windowMenu.addItem(withTitle: "历史管理…", action: #selector(showHistoryManagerFromMenu), keyEquivalent: "h")
        manage.keyEquivalentModifierMask = [.command, .option]; manage.target = self
        window.submenu = windowMenu; menu.addItem(window)
        return menu
    }
    /// 状态在打开菜单前同步，所有操作指向真实服务。
    private func updateMenu() { status?.menu = makeStatusMenu() }
    /// 菜单构造统一图标尺寸且不创建系统状态项，退出路由可在无窗口测试中验证，by AI.Coding。
    func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()
        // 参照应用菜单：关于与更新在最前，设置其次，状态与常用操作居中，退出最后；每项均配 SF Symbols，by AI.Coding。
        let about = menu.addItem(withTitle: "关于 LocalClip", action: #selector(showAbout), keyEquivalent: ""); about.target = self
        about.image = Self.statusMenuIcon("info.circle")
        // 即使已有待安装的版本，也允许手动检查是否已有更新的签名包。
        if let release = UpdateChecker.shared.available {
            let title = UpdateChecker.shared.phase == .ready ? "安装并重启 · \(release.version)…" : "更新 \(release.version)…"
            let update = menu.addItem(withTitle: title, action: #selector(openUpdate), keyEquivalent: ""); update.target = self
            update.image = Self.statusMenuIcon("arrow.down.circle")
            update.isEnabled = !UpdateChecker.shared.checking && UpdateChecker.shared.phase != .installing
        }
        if UpdateChecker.shared.available == nil || UpdateChecker.shared.phase == .ready {
            let check = menu.addItem(withTitle: "", action: #selector(checkForUpdates), keyEquivalent: ""); check.target = self
            check.image = Self.statusMenuIcon("arrow.triangle.2.circlepath")
            updateCheckItem(check)
        }
        menu.addItem(.separator())
        let settings = menu.addItem(withTitle: "设置…", action: #selector(showSettings), keyEquivalent: ","); settings.target = self
        settings.image = Self.statusMenuIcon("gearshape")
        settings.isEnabled = model != nil
        menu.addItem(.separator())
        // 原生分区标题显示面向用户的状态，与面板用词一致，by AI.Coding。
        menu.addItem(.sectionHeader(title: statusMenuTitle))
        let show = menu.addItem(withTitle: "打开历史", action: #selector(showHistory), keyEquivalent: ""); show.target = self
        show.image = Self.statusMenuIcon("clock.arrow.circlepath")
        show.isEnabled = model != nil
        let manage = menu.addItem(withTitle: "历史管理…", action: #selector(showHistoryManagerFromMenu), keyEquivalent: "h"); manage.target = self
        manage.keyEquivalentModifierMask = [.command, .option]
        manage.image = Self.statusMenuIcon("tablecells")
        manage.isEnabled = model != nil
        let pause = menu.addItem(withTitle: "", action: #selector(toggleCapture), keyEquivalent: ""); pause.target = self
        updateCaptureItem(pause)
        if let model, model.pasteQueueActive {
            let queue = menu.addItem(withTitle: "结束粘贴队列（\(model.pasteQueuePosition)/\(model.pasteQueue.count)）", action: #selector(stopPasteQueue), keyEquivalent: ""); queue.target = self
            queue.image = Self.statusMenuIcon("list.number")
        }
        menu.addItem(.separator())
        // 菜单栏非激活窗口不依赖外部应用的响应链，by AI.Coding。
        let quit = menu.addItem(withTitle: "退出 LocalClip", action: #selector(quitApplication(_:)), keyEquivalent: "q")
        quit.target = self
        quit.image = Self.statusMenuIcon("power")
        // 检查中项需真实置灰，不能被自动启用覆盖。
        menu.autoenablesItems = false
        menu.delegate = self; return menu
    }
    /// 菜单图标统一为 16pt 模板画布；按离屏可见边界校正至约 14pt，保留符号比例及系统着色，by AI.Coding。
    private static func statusMenuIcon(_ symbol: String) -> NSImage? {
        guard let source = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .regular)) else { return nil }
        let side: CGFloat = 16
        // SF Symbols 自带留白不同；宽表格和列表补偿留白，循环箭头缩小，避免只统一画布而视觉大小不一。
        let opticalScale: CGFloat
        switch symbol {
        case "tablecells", "list.number": opticalScale = 1.10
        case "arrow.triangle.2.circlepath": opticalScale = 0.92
        case "gearshape", "clock.arrow.circlepath": opticalScale = 0.98
        default: opticalScale = 1
        }
        let scale = side / max(source.size.width, source.size.height) * opticalScale
        let size = NSSize(width: source.size.width * scale, height: source.size.height * scale)
        let opticalOffset: CGFloat = symbol == "clock.arrow.circlepath" ? 0.85 : symbol == "arrow.triangle.2.circlepath" ? 0.35 : 0
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { bounds in
            source.draw(in: NSRect(x: (bounds.width - size.width) / 2 + opticalOffset, y: (bounds.height - size.height) / 2,
                                  width: size.width, height: size.height))
            return true
        }
        image.isTemplate = true
        return image
    }
    private func updateCheckItem(_ item: NSMenuItem) {
        let updates = UpdateChecker.shared
        item.title = updates.phase == .downloading ? "正在下载更新…" : updates.checking ? "正在检查更新…" : "检查更新…"
        item.isEnabled = !updates.checking && updates.phase != .installing
    }
    /// 菜单栏应用可能处于后台；先激活应用，系统关于窗口才会出现在当前应用窗口之前，by AI.Coding。
    @objc private func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(nil)
    }
    /// 用户显式触发，结果用模态弹框告知；设置页按钮仍在页内显示结果，二者共用同一检查流程，by AI.Coding。
    @objc private func checkForUpdates() {
        guard manualRelaunch == nil else { return }
        Task { [weak self] in
            let updates = UpdateChecker.shared
            // 发现新版本即告知并转入后台下载；下载结果等首个弹框关闭后再弹，避免模态叠加。
            var foundAlert: Task<Void, Never>?
            await updates.check(manual: true) { release in
                foundAlert = Task { @MainActor in
                    let alert = NSAlert()
                    alert.messageText = "发现新版本 \(release.version)"
                    alert.informativeText = "当前版本 \(UpdateChecker.currentVersion)。正在后台下载并验签，完成后会提示安装并重启。"
                    alert.addButton(withTitle: "好"); alert.addButton(withTitle: "查看发布页")
                    if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(release.page) }
                }
            }
            await foundAlert?.value
            let alert = NSAlert()
            var primary: (() -> Void)?
            if let release = updates.available {
                switch updates.phase {
                case .ready:
                    alert.messageText = "LocalClip \(release.version) 已下载"
                    if let result = updates.manualResult {
                        alert.informativeText = result
                        alert.addButton(withTitle: "好")
                        break
                    }
                    alert.informativeText = "安装后自动重启，历史与设置会保留。"
                    alert.addButton(withTitle: "安装并重启"); alert.addButton(withTitle: "稍后")
                    primary = { [weak self] in
                        guard let self, self.manualRelaunch == nil else { return }
                        Task { await updates.installAndRestart() }
                    }
                case .manualOnly:
                    alert.messageText = "发现新版本 \(release.version)"
                    alert.informativeText = "此版本尚未提供签名更新包，请从发布页手动安装。"
                    alert.addButton(withTitle: "查看发布页"); alert.addButton(withTitle: "稍后")
                    primary = { NSWorkspace.shared.open(release.page) }
                case let .failed(message):
                    alert.alertStyle = .warning; alert.messageText = "更新下载失败"; alert.informativeText = message
                default: return
                }
            } else if let result = updates.manualResult {
                let latest = result == "已是最新版本"
                alert.alertStyle = latest ? .informational : .warning
                alert.messageText = latest ? "LocalClip 已是最新版本" : "检查更新失败"
                alert.informativeText = latest ? "当前版本 \(UpdateChecker.currentVersion)。" : "请检查网络连接后重试。"
            } else { return }
            self?.updateMenu()
            if alert.runModal() == .alertFirstButtonReturn { primary?() }
        }
    }
    /// 菜单与设置共享唯一显式安装入口，下载中只展示设置状态，by AI.Coding。
    @objc private func openUpdate() {
        guard manualRelaunch == nil else { return }
        if UpdateChecker.shared.phase == .ready { Task { await UpdateChecker.shared.installAndRestart() } }
        else { showSettings() }
    }
    /// 隔离验收进程不弹授权向导、不访问网络。
    private static var isolatedRun: Bool {
        #if DEBUG
        GUIAcceptanceProbe.configuration != nil
        #else
        false
        #endif
    }
    private var statusMenuTitle: String {
        if storageYieldedForHandoff { return manualRelaunch == nil ? "LocalClip · 存储未就绪" : "LocalClip · 正在接替" }
        return "LocalClip · " + HistoryView.statusLabel(model?.capture.state ?? (storageStartupFailed ? "存储未就绪" : "准备中"))
    }
    /// 暂停与继续入口复用统一菜单图标，状态更新不改变图标占位，by AI.Coding。
    private func updateCaptureItem(_ item: NSMenuItem) {
        item.isEnabled = model != nil
        guard model != nil else {
            item.title = "正在准备监控…"; item.image = Self.statusMenuIcon("clock")
            return
        }
        let paused = model?.recordingPaused == true
        item.title = paused ? "开始监控" : "停止监控"
        item.image = Self.statusMenuIcon(paused ? "play.circle" : "pause.circle")
    }
    /// 按键时只取前台身份，队列接受请求后才在独立会话里记焦点，by AI.Coding。
    /// retry：浮窗“重试当前项”或“本次用原格式”；浮窗不激活，前台仍是用户的目标应用。
    private func pasteQueueNext(retry: Bool = false) {
        guard let model, model.pasteQueueActive, !model.pasteQueueBusy, !model.paste.isPerforming else { return }
        model.pasteQueueNext(retry: retry) {
            let target = applications.target()
            if let target { lastExternal = target }
            return target
        }
    }
    @objc private func stopPasteQueue() { model?.stopPasteQueue() }
    /// 钉住卡片内复制：沿用统一输出与使用记录管线，by AI.Coding。
    private func copyPinnedClip(_ id: ClipID) async -> PasteOutcome {
        guard let model else { return .failed(.other("应用尚未就绪")) }
        guard let fingerprint = pinnedClips?.summary(for: id)?.outputFingerprint else { return .failed(.other("请等待卡片加载完成")) }
        let outcome = await model.outputOutcome(.init(ids: [id], format: model.settings.defaultFormat, action: .copy),
                                               expectedFingerprints: [id: fingerprint])
        model.notifyPasteResult(outcome.result, includeCopy: true)
        return outcome
    }
    /// 钉住卡片内粘贴：非激活浮窗不抢前台，粘贴前像队列一样重新记录当前前台应用与焦点，by AI.Coding。
    private func pastePinnedClip(_ id: ClipID) async -> PasteOutcome {
        guard let model else { return .failed(.other("应用尚未就绪")) }
        guard !model.paste.isPerforming else { return .failed(.other("正在粘贴，请稍后重试")) }
        let target = applications.target()
        if let target { lastExternal = target; applications.rememberFocus(for: target) }
        guard let fingerprint = pinnedClips?.summary(for: id)?.outputFingerprint else { return .failed(.other("请等待卡片加载完成")) }
        let outcome = await model.outputOutcome(.init(ids: [id], format: model.settings.defaultFormat, action: .directPaste, target: target),
                                               expectedFingerprints: [id: fingerprint])
        model.notifyPasteResult(outcome.result, includeCopy: true)
        return outcome
    }
    /// 快速切换浮层粘贴：沿用统一输出与使用记录管线，多选时按点击顺序合并粘贴，by AI.Coding。
    private func pasteFromQuickSwitcher(clips: [ClipSummary], target: TargetToken?, format: OutputFormat?) async -> PasteResult {
        guard let model else { return .failed("应用尚未就绪") }
        var fingerprints: [ClipID: String] = [:]
        for clip in clips { fingerprints[clip.id] = clip.outputFingerprint }
        guard fingerprints.count == clips.count else { return .failed("记录已变化，请重新选择") }
        let result = await model.output(.init(ids: clips.map(\.id), format: format ?? model.settings.defaultFormat,
                                              action: .directPaste, target: target, join: .newline),
                                        expectedFingerprints: fingerprints)
        model.notifyPasteResult(result, includeCopy: true)
        return result
    }
    /// 同一快捷键按实际可见状态切换；关闭不刷新历史或重记粘贴目标。
    private func toggleHistory() {
        let began = model?.settings.timingEnabled == true ? ContinuousClock.now : nil
        requestSurface((requestedSurface ?? activeSurface) == .cards ? nil : .cards, historyToggleBegan: began)
    }
    /// 记住外部目标后展示面板，铺满当前显示器底边，禁止拖动和缩放。
    @objc public func showHistory() { requestSurface(.cards) }
    /// 卡片布局与目标记忆沿用原逻辑，透明度由统一切换器控制。
    private func presentHistory(toggleBegan: ContinuousClock.Instant?) {
        guard let model else { return }
        let began = ContinuousClock.now
        applications.timingEnabled = model.settings.timingEnabled
        // 这里测到窗口提交而非首帧；首帧继续由GUI探针记录，by AI.Coding。
        defer { if model.settings.timingEnabled { StageTiming.record("show_history_submitted", since: began, count: 1) } }
        focusState.ownedInteraction()
        focusDismissal?.cancel()
        if model.showingDetail { model.showingDetail = false }
        if model.showingCategoryEditor { model.showingCategoryEditor = false }
        if presentsSurfaces {
            if let target = applications.target() {
                lastExternal = target
                // 必须先取外部输入控件身份，再把非激活面板搜索框设为key。
                applications.rememberFocus(for: target)
            } else if panel?.isKeyWindow != true {
                applications.rememberFocus(for: nil)
            }
        }
        let screen = presentsSurfaces ? targetScreen() : NSScreen.main
        let rect = screen?.frame ?? NSRect(x: 0, y: 0, width: 1400, height: 380)
        let panelHeight = Self.clampedPanelHeight(model.settings.panelHeight, screenHeight: rect.height)
        model.configureHistoryViewport(width: rect.width, cardWidth: HistoryView.cardSide(height: panelHeight))
        if panel?.isVisible != true { model.showFirstCard() }
        model.panelVisibilityChanged(true)
        if model.target != lastExternal { model.target = lastExternal }
        model.revalidateVisibleContent()
        if model.items.isEmpty && !model.historyBusy { model.refresh() }
        // 显示周期与入场起点必须在挂载/布局前确定；首帧后改代次会重启文件预览并再次请求焦点，by AI.Coding。
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if model.actualPanelHeight != panelHeight { model.actualPanelHeight = panelHeight }
        // 呼出时焦点在结果区（默认选中首张卡片）；直接键入仍由结果区转入搜索框，⌘F 单独聚焦搜索，by AI.Coding。
        model.focusRequest = UUID()
        if panel?.isVisible != true { model.panelEntrance = reduceMotion ? 0 : 12 }
        prepareHistoryPanel(frame: rect, height: panelHeight)
        if let panel {
            panelScreenID = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            panel.sharingType = model.settings.excludeFromSharing ? .none : .readOnly
            placePanel(to: screen)
            // 窗口frame一次定为最终值不移动；内容在窗口内位移12pt并淡入，减弱动态效果时直接显示。
            // 起始位移先于首帧布局写入，随后的动画才有起点，by AI.Coding。
            panelAnimationGeneration += 1; panelFade?.cancel(); panelFade = nil
            panel.ignoresMouseEvents = false
            if !panel.isVisible { panel.alphaValue = 0 }
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.contentView?.displayIfNeeded()
            panelPresented = true
            if presentsSurfaces {
                panel.makeKeyAndOrderFront(nil)
                if let toggleBegan { StageTiming.record("toggle_history_submitted", since: toggleBegan, count: 1) }
            } else if let toggleBegan {
                historySubmissionForTesting?(toggleBegan)
            }
            // 上次关闭时若停在搜索框，重新呼出也回到结果区。
            panel.makeFirstResponder(panel)
            // 置前后的首次提交（窗口服务器同步）立即完成，不占用随后淡入与位移动画的前几帧，by AI.Coding。
            CATransaction.flush()
            if model.panelEntrance != 0 { withAnimation(.timingCurve(0.2, 0.9, 0.3, 1, duration: 0.18)) { model.panelEntrance = 0 } }
        }
    }
    /// 只创建、布局隐藏面板，不置前、不变更目标应用；首屏成本不留到用户第一次点击，by AI.Coding。
    private func prepareHistoryPanel(frame rect: NSRect, height panelHeight: CGFloat) {
        guard panel == nil, let model else { return }
        let began = ContinuousClock.now
        model.actualPanelHeight = panelHeight
        let initialFrame = NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: panelHeight)
        // 非激活面板保留外部应用身份与文档焦点；搜索框仍可成为key接收键盘。
        // 先确定最终屏幕尺寸再挂载SwiftUI，避免1400pt初始布局到全宽的可见跳变。
        let panel = ClipPanel(contentRect: initialFrame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = "LocalClip"; panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.isMovable = false; panel.isMovableByWindowBackground = false
        panel.animationBehavior = .none
        // 底部覆盖Dock所在区域，避免按钮被Dock遮挡；关闭面板即恢复原桌面。
        panel.isReleasedWhenClosed = false; panel.level = .statusBar; panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        // 窗口尺寸由屏幕和高度设置唯一决定，不让SwiftUI固有尺寸改变内容视口。
        let host = CategoryDropHostingView(rootView: HistoryView(model: model), model: model)
        host.sizingOptions = []
        panel.contentView = host; panel.minSize = NSSize(width: 680, height: 280)
        panel.onCancel = { [weak self] in if self?.model?.handleEscape() != false { self?.requestSurface(nil) } }
        panel.onClose = { [weak self] in self?.requestSurface(nil) }
        self.panel = panel
        focusObservation = Self.observeHistoryFocus(of: panel, model: model)
        panel.alphaValue = 0
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.contentView?.displayIfNeeded()
        if model.settings.timingEnabled { StageTiming.record("history_panel_prepared", since: began, count: model.items.count) }
    }
    /// 面板高度限制在280–520pt，且不超过所在屏幕。
    private static func clampedPanelHeight(_ height: Double, screenHeight: CGFloat) -> Double { min(max(280, height), min(520, screenHeight)) }
    /// 使用物理显示器frame而不是visibleFrame，让侧边Dock也不会缩短面板宽度。
    private func placePanel(to screen: NSScreen?) {
        guard let panel, let rect = screen?.frame else { return }
        // 紧凑布局380pt，只有尺寸确实变化才重排；隐藏阶段不触发显示更新。
        let frame = NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: Self.clampedPanelHeight(model?.actualPanelHeight ?? model?.settings.panelHeight ?? 340, screenHeight: rect.height))
        if panel.frame != frame { panel.setFrame(frame, display: panel.isVisible) }
    }
    /// 外部焦点所在窗口优先决定显示器，取不到时才回退鼠标位置。
    private func targetScreen() -> NSScreen? {
        if let target = applications.target() ?? lastExternal, applications.permitted {
            let app = AXUIElementCreateApplication(target.pid)
            AXUIElementSetMessagingTimeout(app, 0.1)
            var window: CFTypeRef?
            if AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success, let window, CFGetTypeID(window) == AXUIElementGetTypeID() {
                let element = unsafeDowncast(window, to: AXUIElement.self)
                var position: CFTypeRef?, size: CFTypeRef?
                if AXUIElementCopyAttributeValue(element,kAXPositionAttribute as CFString,&position) == .success, AXUIElementCopyAttributeValue(element,kAXSizeAttribute as CFString,&size) == .success, let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() {
                    var point = CGPoint.zero; var dimensions = CGSize.zero
                    if AXValueGetValue(unsafeDowncast(position,to: AXValue.self),.cgPoint,&point), AXValueGetValue(unsafeDowncast(size,to: AXValue.self),.cgSize,&dimensions) {
                        let top = NSScreen.screens.first?.frame.maxY ?? 0
                        let rect = NSRect(x:point.x,y:top-point.y-dimensions.height,width:dimensions.width,height:dimensions.height)
                        return NSScreen.screens.max { $0.frame.intersection(rect).width * $0.frame.intersection(rect).height < $1.frame.intersection(rect).width * $1.frame.intersection(rect).height }
                    }
                }
            }
        }
        return NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
    }
    /// 调高只改变底部固定面板尺寸，结束手势后持久化一次。
    private func resizeHistory(_ height: Double, persist: Bool) {
        guard let model else { return }
        model.actualPanelHeight = Self.clampedPanelHeight(height, screenHeight: panel?.screen?.frame.height ?? 520)
        placePanel(to: panel?.screen)
        if persist { model.updateSettings { $0.panelHeight = model.actualPanelHeight } }
    }
    /// 隐藏图标必须仍有已注册快捷键；共享设置使用系统公开窗口属性。
    private func applyAppearanceSettings() {
        guard let model, !storageYieldedForHandoff else { return }
        // 应用级外观覆盖同时作用于历史、设置及后续创建的窗口；nil恢复跟随系统。
        switch model.settings.appearance {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        let registered = hotkeys.register(model.settings.shortcut)
        status?.isVisible = model.settings.showMenuIcon || !registered
        status?.button?.appearsDisabled = !model.settings.captureEnabled
        if !registered { model.message = "快捷键冲突，菜单栏入口保留" }
        if let quick = model.settings.quickSwitcherShortcut {
            if !hotkeys.registerQuickSwitch(quick) { model.message = "快速切换快捷键注册冲突，请在设置 › 粘贴中更换" }
        } else {
            hotkeys.unregisterQuickSwitch()
        }
        updateWindowSharing(model.settings.excludeFromSharing)
        pinnedClips?.applySettings(model.settings)
        quickSwitcher?.applySettings(model.settings)
        model.actualPanelHeight = model.settings.panelHeight; placePanel(to: panel?.screen)
    }
    func updateWindowSharing(_ exclude: Bool) {
        Self.applySharing(exclude, to: [panel, queuePanel, settingsWindow, managerWindow, feedbackPanel, quickSwitcher?.window] + (pinnedClips?.windows ?? []))
    }
    static func applySharing(_ exclude: Bool, to windows: [NSWindow?]) {
        for window in windowFamily(windows) { window.sharingType = exclude ? .none : .readOnly }
    }
    private static func windowFamily(_ windows: [NSWindow?]) -> [NSWindow] {
        var pending = windows.compactMap { $0 }, visited = Set<ObjectIdentifier>()
        var result: [NSWindow] = []
        while let window = pending.popLast() {
            guard visited.insert(ObjectIdentifier(window)).inserted else { continue }
            result.append(window)
            pending.append(contentsOf: window.childWindows ?? [])
            if let sheet = window.attachedSheet { pending.append(sheet) }
        }
        return result
    }
    /// 隐藏历史和其详情，不激活旧目标，也不改变系统剪贴板。
    private func dismissHistory(animated: Bool = true, resetSession: Bool = true, forPaste: Bool = false) {
        guard panelPresented else { return }
        panelPresented = false
        if resetSession { closingHistorySession = true }
        if activeSurface == .cards { activeSurface = nil; requestedSurface = nil }
        focusState.reset()
        model?.panelVisibilityChanged(false, forPaste: forPaste)
        focusDismissal?.cancel(); model?.showingDetail = false; model?.showingCategoryEditor = false; model?.showingFilters = false; model?.showingStatusDetail = false
        panelAnimationGeneration += 1; panelFade?.cancel(); panelFade = nil
        if model?.quickBadgesVisible == true { model?.quickBadgesVisible = false }
        if let panel {
            // 用户关闭淡出0.12s且期间不接收鼠标；粘贴与入队立即隐藏，by AI.Coding。
            if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && panel.isVisible {
                let generation = panelAnimationGeneration
                panel.ignoresMouseEvents = true
                // 不用异步动画completion：其闭包跨并发边界，严格并发检查下无法编译，by AI.Coding。
                NSAnimationContext.runAnimationGroup({ $0.duration = 0.12; panel.animator().alphaValue = 0 }, completionHandler: nil)
                panelFade = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(120))
                    guard let self else { return }
                    Self.finishPanelFade(panel, generation: generation, current: self.panelAnimationGeneration)
                    if resetSession && generation == self.panelAnimationGeneration { self.model?.resetHistorySession(); self.closingHistorySession = false }
                }
            } else {
                Self.finishPanelFade(panel, generation: panelAnimationGeneration, current: panelAnimationGeneration)
                if resetSession { model?.resetHistorySession(); closingHistorySession = false }
            }
        }
        #if DEBUG
        if let model { GUIAcceptanceProbe.event("panel-dismissed", model) }
        #endif
    }
    /// key窗口切换稳定后核对整个面板交互，菜单/详情临时接管焦点不能误关闭。
    private func scheduleFocusDismissal(externalInteraction: Bool = false, at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if externalInteraction { focusState.externalInteraction(at: time) }
        focusDismissal?.cancel()
        guard let panel, panelPresented, requestedSurface == nil || requestedSurface == .cards else { return }
        focusDismissal = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(60)) } catch { return }
            guard let self, !Task.isCancelled, self.panelPresented, self.requestedSurface == nil || self.requestedSurface == .cards else { return }
            let ownsKey = Self.ownsHistoryWindow(NSApp.keyWindow, panel: panel,
                settings: self.settingsWindow, feedback: self.feedbackPanel,
                showingDetail: self.model?.showingDetail == true,
                showingCategoryEditor: self.model?.showingCategoryEditor == true,
                showingFilters: self.model?.showingFilters == true || self.model?.showingStatusDetail == true,
                showingContentEditor: self.model?.contentEditorPresented == true, queue: self.queuePanel, manager: self.managerWindow,
                pinned: self.pinnedClips?.windows ?? [], quickSwitcher: self.quickSwitcher?.window)
            // 有未提交输入时外部点击只移开焦点，不能绕过显式关闭的保存保护。
            guard self.model?.surfaceEdits.hasChanges(.cards) != true, self.model?.surfaceEdits.resolving != true else { return }
            guard self.focusState.shouldDismiss(panelIsKey: panel.isKeyWindow, ownsKeyWindow: ownsKey,
                dragging: self.model?.dragActive == true, confirming: self.model?.confirmingChange == true || self.model?.contentEditorPresented == true,
                hasModal: NSApp.modalWindow != nil, pinned: self.model?.pinned == true) else { return }
            self.dismissHistory()
        }
    }
    static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        (flags.contains(.command) ? UInt32(cmdKey) : 0) | (flags.contains(.option) ? UInt32(optionKey) : 0) | (flags.contains(.control) ? UInt32(controlKey) : 0) | (flags.contains(.shift) ? UInt32(shiftKey) : 0)
    }
    /// 修饰键恰好等于设置中的快速粘贴修饰键才显示角标；多按或少按都不显示，by AI.Coding。
    static func showsQuickBadges(_ flags: NSEvent.ModifierFlags, quickModifiers: UInt32) -> Bool {
        quickModifiers != 0 && carbonModifiers(flags.intersection([.command, .option, .control, .shift])) == quickModifiers
    }
    /// 淡出结束只在代次未变时隐藏并复原；重新打开已递增代次，旧结束不得隐藏面板，by AI.Coding。
    static func finishPanelFade(_ panel: NSWindow, generation: Int, current: Int) {
        guard generation == current else { return }
        panel.orderOut(nil); panel.alphaValue = 1; panel.ignoresMouseEvents = false
    }
    /// 父子窗口与自有弹窗共享面板交互，设置、反馈、队列、历史管理、钉住窗口与快速切换浮层均不属于历史面板，by AI.Coding。
    static func ownsHistoryWindow(_ window: NSWindow?, panel: NSWindow?, settings: NSWindow?,
                                  feedback: NSWindow?, showingDetail: Bool,
                                  showingCategoryEditor: Bool, showingFilters: Bool,
                                  showingContentEditor: Bool = false, queue: NSWindow? = nil, manager: NSWindow? = nil,
                                  pinned: [NSWindow] = [], quickSwitcher: NSWindow? = nil) -> Bool {
        guard let window, !ownedBy(window, manager), !ownedBy(window, quickSwitcher), !pinned.contains(where: { ownedBy(window, $0) }) else { return false }
        var owner: NSWindow? = window
        while let value = owner {
            if value is PinnedClipWindow || value is QuickSwitcherPanel { return false }
            if value === panel { return true }
            owner = value.sheetParent ?? value.parent
        }
        return (showingDetail || showingCategoryEditor || showingFilters || showingContentEditor) && window.isVisible && window !== settings && window !== feedback && window !== queue
    }
    /// 窗口本身或其附页、子窗口归属于owner，by AI.Coding。
    static func ownedBy(_ window: NSWindow?, _ owner: NSWindow?) -> Bool {
        guard let owner else { return false }
        var current = window
        while let value = current {
            if value === owner { return true }
            current = value.sheetParent ?? value.parent
        }
        return false
    }
    /// 管理窗口里可编辑文字、或只读文字已有选区时，⌘C/⌫等按键交给文本视图，by AI.Coding。
    static func managerTextOwnsKeys(_ responder: NSResponder?) -> Bool {
        guard let text = responder as? NSTextView else { return false }
        return text.isEditable || text.selectedRange().length > 0
    }
    /// 所有退出入口共用系统终止请求，测试替换请求而不终止任何真实应用，by AI.Coding。
    @objc func quitApplication(_ sender: Any?) {
        if terminationTask == nil { requestTermination() }
    }
    /// 面板快捷键入口不依赖隐藏的状态项，by AI.Coding。
    func handleQuitShortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard flags == [.command], event.charactersIgnoringModifiers?.lowercased() == "q" else { return false }
        quitApplication(nil); return true
    }
    /// 自有弹窗保留焦点，但文字复制/删除与确认按键仍由其原生响应者处理，by AI.Coding。
    static func routesHistoryShortcuts(_ eventWindow: NSWindow?, panel: NSWindow,
                                      confirming: Bool, hasModal: Bool) -> Bool {
        !confirming && !hasModal && (eventWindow === panel || (eventWindow == nil && panel.isKeyWindow))
    }
    /// Space/Return/方向键由已聚焦的原生控件处理；结果响应者和搜索编辑器保留历史导航。
    /// 不依赖SwiftUI内部控件类名，也不查询其他应用的AX树，by AI.Coding。
    static func preservesFocusedControlKeys(_ event: NSEvent, firstResponder: NSResponder?, resultsResponder: NSResponder) -> Bool {
        guard let firstResponder, firstResponder !== resultsResponder, !(firstResponder is NSTextView) else { return false }
        return event.modifierFlags.intersection([.command, .control, .option]).isEmpty
    }
    /// 结果区无⌘⌃⌥的可打印字符转入搜索；Space、Return、Delete、Tab、Esc、方向与功能键保留原含义，by AI.Coding。
    static func forwardsToSearch(_ event: NSEvent, editing: Bool) -> Bool {
        guard !editing, event.type == .keyDown, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              ![UInt16(49), 36, 76, 51, 117, 48, 53, 123, 124, 125, 126, 115, 119, 116, 121].contains(event.keyCode),
              let characters = event.characters, !characters.isEmpty else { return false }
        return characters.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value) }
    }
    /// 仅搜索框的原生field editor可借用记录快捷键，其他文字编辑仍由原控件处理，by AI.Coding。
    static func isHistorySearchEditor(_ responder: NSResponder?) -> Bool {
        guard let editor = responder as? NSTextView, editor.isEditable, editor.isFieldEditor else { return false }
        return editor.delegate is NSSearchField
    }
    /// 搜索框无文字选区时保留所选历史的⌘C；组字和文字选区交给原生编辑器，by AI.Coding。
    static func copiesRecordFromSearch(_ event: NSEvent, responder: NSResponder?, model: HistoryViewModel) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command], event.keyCode == 8,
              isHistorySearchEditor(responder), let editor = responder as? NSTextView, !editor.hasMarkedText(),
              !editor.selectedRanges.contains(where: { $0.rangeValue.length > 0 }), model.selectedID != nil,
              model.canActOnResults else { return false }
        model.perform(action: .copy); return true
    }
    /// 状态槽焦点提示的归类：搜索编辑器、结果响应者，其余控件不提示，by AI.Coding。
    static func historyFocus(_ responder: NSResponder?, panel: NSWindow) -> HistoryViewModel.HistoryFocus {
        // 搜索框成为第一响应者后由field editor接管，KVO只通知前一步，两者都算搜索焦点。
        if isHistorySearchEditor(responder) || responder is NSSearchField { return .search }
        return responder == nil || responder === panel ? .results : .other
    }
    /// 第一响应者变化时同步改写焦点归类，状态槽提示在同一渲染周期更新，by AI.Coding。
    static func observeHistoryFocus(of panel: NSWindow, model: HistoryViewModel) -> NSKeyValueObservation {
        panel.observe(\.firstResponder, options: [.initial, .new]) { [weak model] panel, _ in
            MainActor.assumeIsolated {
                // field editor接管瞬间尚未挂代理，沿用刚交出焦点的控件归类；之后不会再收到通知。
                if let editor = panel.firstResponder as? NSTextView, editor.isFieldEditor, editor.delegate == nil { return }
                let focus = historyFocus(panel.firstResponder, panel: panel)
                if model?.historyFocus != focus { model?.historyFocus = focus }
            }
        }
    }
    /// 搜索和结果共享明确的记录动作；不接管复制、全选、撤销及输入法候选，by AI.Coding。
    static func handleRecordCommand(_ event: NSEvent, responder: NSResponder?, model: HistoryViewModel) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command],
              [UInt16(5), 31, 14, 34, 17, 15].contains(event.keyCode) else { return false }
        let editor = responder as? NSTextView
        guard editor?.hasMarkedText() != true,
              editor?.isEditable != true || isHistorySearchEditor(responder) else { return false }
        // 搜索结果尚未更新时不对旧记录执行新开放的快捷键。
        guard model.canActOnResults else { return true }
        switch event.keyCode {
        case 5: model.jumpToHistory()
        case 31: model.openSelected()
        case 14: model.editSelectedContent()
        case 34: if model.canDisplayContents, model.selectedID != nil { model.showingDetail.toggle() }
        case 17: model.showTransformMenu(atSelectedCard: true)
        case 15: if let id = model.selectedID { model.beginRename(id) }
        default: return false
        }
        return true
    }
    /// 队列进行中固定在当前屏幕右下角显示进度、下一项与“结束”；结束或耗尽后淡出，by AI.Coding。
    private func updateQueuePanel() {
        guard let model else { return }
        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.0 : 0.15
        guard model.pasteQueueActive else {
            guard let panel = queuePanel, panel.isVisible else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = duration; panel.animator().alphaValue = 0 }, completionHandler: nil)
            queueFade = Task { try? await Task.sleep(for: .seconds(duration)); if !Task.isCancelled { panel.orderOut(nil) } }
            return
        }
        queueFade?.cancel()
        if queuePanel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 260, height: 90), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
            panel.isReleasedWhenClosed = false; panel.hidesOnDeactivate = false; panel.becomesKeyOnlyIfNeeded = true
            panel.level = .statusBar; panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            panel.contentView = Self.queueHost(model: model) { [weak self] in self?.pasteQueueNext(retry: true) }; queuePanel = panel
        }
        guard let panel = queuePanel, let host = panel.contentView else { return }
        panel.sharingType = model.settings.excludeFromSharing ? .none : .readOnly
        let size = host.fittingSize
        if let screen = NSScreen.main {
            let rect = screen.visibleFrame
            panel.setFrame(NSRect(x: rect.maxX - size.width - 16, y: rect.minY + 16, width: size.width, height: size.height), display: true)
        }
        if !panel.isVisible || panel.alphaValue < 1 {
            if !panel.isVisible { panel.alphaValue = 0 }
            panel.orderFrontRegardless()
            // 首次置前的窗口服务器同步立即完成，不吞掉淡入的前几帧（与历史面板相同），by AI.Coding。
            CATransaction.flush()
            NSAnimationContext.runAnimationGroup { $0.duration = duration; panel.animator().alphaValue = 1 }
        }
    }
    /// 只保留固有尺寸：浮窗按 fittingSize 定尺寸，不让内容反向约束窗口。清空全部选项时 fittingSize 恒为 0，浮窗是 0×0 看不见，by AI.Coding。
    static func queueHost(model: HistoryViewModel, retry: @escaping () -> Void) -> NSHostingView<PasteQueueView> {
        let host = NSHostingView(rootView: PasteQueueView(model: model, retry: retry)); host.sizingOptions = [.intrinsicContentSize]
        return host
    }
    /// 粘贴回退显示短暂非激活提示，不让关闭历史面板隐藏失败原因。
    private func showPasteFeedback(_ message: String, failed: Bool) {
        feedbackTask?.cancel()
        if feedbackPanel == nil {
            let feedback = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 44), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            feedback.isOpaque = false; feedback.backgroundColor = .clear; feedback.hasShadow = true
            feedback.isReleasedWhenClosed = false; feedback.hidesOnDeactivate = false; feedback.ignoresMouseEvents = true
            feedback.level = .statusBar; feedback.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            feedback.sharingType = model?.settings.excludeFromSharing == true ? .none : .readOnly
            feedbackPanel = feedback
        }
        let host = NSHostingView(rootView: PasteFeedbackView(message: message, failed: failed))
        feedbackPanel?.contentView = host
        let size = host.fittingSize
        if let screen = panel?.screen ?? NSScreen.main {
            let rect = screen.visibleFrame
            let y = panel?.isVisible == true ? (panel?.frame.maxY ?? rect.minY) + 12 : rect.minY + 24
            feedbackPanel?.setFrame(NSRect(x: rect.midX - size.width / 2, y: min(y, rect.maxY - size.height - 16), width: size.width, height: size.height), display: true)
        }
        // orderFront不激活应用，也不把反馈窗口设为key；淡入淡出避免突兀出现。
        feedbackPanel?.alphaValue = 0
        feedbackPanel?.orderFrontRegardless()
        CATransaction.flush()
        NSAnimationContext.runAnimationGroup {
            $0.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.15
            feedbackPanel?.animator().alphaValue = 1
        }
        feedbackTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let panel = self?.feedbackPanel else { return }
            // 不用异步动画接口：其闭包跨并发边界，严格并发检查下无法编译，by AI.Coding。
            let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.0 : 0.25
            NSAnimationContext.runAnimationGroup({ $0.duration = duration; panel.animator().alphaValue = 0 }, completionHandler: nil)
            try? await Task.sleep(for: .seconds(duration))
            if !Task.isCancelled { panel.orderOut(nil) }
        }
    }
    /// 设置使用可取消、失焦隐藏的窗口，不改变已记住的面板目标，by AI.Coding。
    /// 所有入口只提交目标，保护、准备、动画与释放在一处完成。
    @objc public func showSettings() { requestSurface(.settings) }
    @objc private func showHistoryManagerFromMenu() { showHistoryManager() }
    func showHistoryManager(reveal ids: [ClipID] = [], anchor: ClipID? = nil) { requestSurface(.manager, reveal: ids, revealAnchor: anchor) }

    /// 已有确认不接受排队；草稿确认期间冻结原目标。普通动画则允许随时改向。
    private func requestSurface(_ destination: AppSurface?, reveal ids: [ClipID] = [], revealAnchor: ClipID? = nil,
                                historyToggleBegan: ContinuousClock.Instant? = nil) {
        guard let model, terminationTask == nil, !model.surfaceEdits.resolving else { return }
        let windows = [managerWindow, settingsWindow, panel].compactMap { $0 }
        let contentEditor = manager?.editor ?? (model.contentEditorPresented ? model.contentEditor : nil)
        let editingWindow = manager?.editor != nil ? managerWindow : panel
        let editingSheet = contentEditor != nil ? editingWindow?.attachedSheet : nil
        if let modal = NSApp.modalWindow ?? windows.compactMap({ $0.attachedSheet }).first,
           modal !== editingSheet || contentEditor?.confirmingDiscard == true || modal.attachedSheet != nil {
            if presentsSurfaces { Self.presentWithoutActivation(modal) }; return
        }
        guard !model.confirmingChange, manager?.editor?.confirmingDiscard != true,
              model.contentEditor?.confirmingDiscard != true else { return }
        guard !model.surfaceOperationPending, manager?.surfaceOperationPending != true, contentEditor?.saving != true else { return }
        if destination == activeSurface, destination == requestedSurface, let destination, let window = window(for: destination), window.alphaValue >= 1 {
            if presentsSurfaces { Self.presentWithoutActivation(window) }
            if destination == .manager, !ids.isEmpty { manager?.reveal(ids, anchor: revealAnchor) }
            return
        }
        // 已确认关闭但淡出未结束时，新呼出先隐藏旧帧并接管重置，by AI.Coding。
        if destination != nil && closingHistorySession {
            panelAnimationGeneration += 1; panelFade?.cancel(); panel?.orderOut(nil)
            panelPresented = false; model.panelVisibilityChanged(false); model.resetHistorySession()
            closingHistorySession = false
        }
        let origin = activeSurface
        if origin == .cards, destination != .cards { model.cancelPanelImageText() }
        let request = UUID(); surfaceRequestID = request
        surfaceTask?.cancel()
        surfaceTask = Task { [weak self] in
            // 连续同步请求可能在任务开始前取消旧任务，旧任务连确认也不得发起。
            guard let self, self.terminationTask == nil, !Task.isCancelled, request == self.surfaceRequestID else { return }
            if let origin, origin != destination {
                let owner = editingSheet ?? self.window(for: origin)
                let contentDraftID = self.registerEditor(contentEditor, in: origin, model: model)
                defer { if let contentDraftID { model.surfaceEdits.remove(contentDraftID) } }
                let sourceWindow = self.window(for: origin)
                sourceWindow?.ignoresMouseEvents = true
                let accepted = await model.surfaceEdits.resolve(origin) { title in
                    guard let owner else { return .cancel }
                    return await self.confirmLeaving(title, owner: owner, closing: destination == nil)
                }
                guard accepted, !Task.isCancelled, request == self.surfaceRequestID else {
                    sourceWindow?.ignoresMouseEvents = false; return
                }
                self.manager?.discardEdit(); model.discardContentEdit()
                // 准备目标期间保留原画面，但禁止继续修改已通过保护检查的输入。
                self.window(for: origin)?.ignoresMouseEvents = true
            }
            guard !Task.isCancelled, request == self.surfaceRequestID else { return }
            if destination == nil { self.closingHistorySession = true }
            self.requestedSurface = destination
            await self.prepareSurface(destination, reveal: ids, revealAnchor: revealAnchor, request: request, historyToggleBegan: historyToggleBegan)
        }
    }
    private func registerEditor(_ editor: ClipContentEditorState?, in surface: AppSurface, model: HistoryViewModel) -> UUID? {
        guard let editor else { return nil }
        let id = UUID()
        model.surfaceEdits.register(id, surface: surface, draft: .init(title: "内容修改", dirty: { editor.hasChanges }, save: {
            guard let saving = editor.save(to: model.store), await saving.value else { return false }
            if self.manager?.editor === editor { self.manager?.editor = nil }
            model.finishSavedContentEdit(editor)
            return true
        }, discard: {}))
        return id
    }
    /// 未提交编辑的保存结果决定是否继续；取消后恢复原来的第一响应者。
    private func confirmLeaving(_ title: String, owner: NSWindow?, closing: Bool) async -> SurfaceEdits.Choice {
        #if DEBUG
        if let surfaceChoiceForTesting { return await surfaceChoiceForTesting(title) }
        #endif
        guard let owner, owner.isVisible else {
            guard presentsSurfaces, terminationTask != nil else { return .cancel }
            let alert = NSAlert()
            alert.window.sharingType = model?.settings.excludeFromSharing == true ? .none : .readOnly
            alert.messageText = "\(title)尚未保存"
            alert.addButton(withTitle: "保存并退出"); alert.addButton(withTitle: "放弃修改")
            alert.addButton(withTitle: "取消退出").keyEquivalent = "\u{1b}"
            switch alert.runModal() { case .alertFirstButtonReturn: return .save; case .alertSecondButtonReturn: return .discard; default: return .cancel }
        }
        let responder = owner.firstResponder
        // 底栏面板不能承载系统Sheet：系统会为较高的确认框移动父窗，产生整条面板弹跳。
        if owner === panel {
            let confirmation = SurfaceConfirmation(title: title, closing: closing)
            surfaceConfirmation = confirmation
            defer { surfaceConfirmation = nil }
            // 气泡只指向正在编辑的文字输入（重命名框或内容编辑气泡）；焦点在其他视图时居中，by AI.Coding。
            let anchor = [NSApp.keyWindow?.firstResponder, responder].lazy.compactMap { $0 as? NSTextView }.first { !Self.isHistorySearchEditor($0) }
            return await confirmation.present(for: owner, anchor: anchor, visible: presentsSurfaces)
        }
        let alert = NSAlert(); alert.messageText = "\(title)尚未保存"
        alert.informativeText = "保存后继续，或放弃本次修改。"
        alert.addButton(withTitle: closing ? "保存并关闭" : "保存并继续")
        alert.addButton(withTitle: "放弃修改")
        alert.addButton(withTitle: closing ? "取消关闭" : "取消切换").keyEquivalent = "\u{1b}"
        alert.window.sharingType = owner.sharingType
        let response = await alert.beginSheetModal(for: owner)
        if let responder { owner.makeFirstResponder(responder) }
        switch response { case .alertFirstButtonReturn: return .save; case .alertSecondButtonReturn: return .discard; default: return .cancel }
    }
    /// 仅供窗口路由使用，不将预览浮层误认成主窗口。
    private func window(for surface: AppSurface) -> NSWindow? {
        switch surface { case .cards: panel; case .settings: settingsWindow; case .manager: managerWindow }
    }
    /// 后台应用的普通orderFront可能排在前台应用后面；最终前置须明确忽略应用激活状态。
    /// 不激活NSApp、不提升窗口常驻层级，外部应用之后仍可正常覆盖本窗口。
    static func presentWithoutActivation(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }
    /// 新窗口先完成布局。历史管理随即显示加载状态，首页结果返回后再填表，by AI.Coding。
    private func prepareSurface(_ destination: AppSurface?, reveal ids: [ClipID], revealAnchor: ClipID?,
                                request: UUID, historyToggleBegan: ContinuousClock.Instant?) async {
        guard let model else { return }
        let target: NSWindow?
        switch destination {
        case .manager:
            target = managerWindow ?? makeHistoryManager(model)
            if !ids.isEmpty { manager?.reveal(ids, anchor: revealAnchor) }
        case .settings: target = settingsWindow ?? makeSettings(model)
        case .cards: target = nil
        case nil: target = nil
        }
        if let target, !target.isVisible {
            target.alphaValue = 0; target.ignoresMouseEvents = true
            target.contentView?.layoutSubtreeIfNeeded()
            if presentsSurfaces { target.orderFrontRegardless() }
            target.contentView?.displayIfNeeded()
        }
        // 隐藏期间的首屏准备未完成时至多等80ms，首帧即最新列表；超时由打开后的首屏刷新兜底，by AI.Coding。
        if destination == .cards, panel?.isVisible != true { await model.awaitHiddenFirstScreen(timeout: .milliseconds(80)) }
        // 未预热的界面仍需给首次布局留出稳定帧，by AI.Coding。
        if destination == .settings || (destination == .cards && panel == nil) {
            do { try await Task.sleep(for: .milliseconds(32)) } catch { return }
        }
        guard !Task.isCancelled, request == surfaceRequestID else { return }
        manager?.closeQuickLook()
        if destination != .cards { model.closeQuickLookForTransition() }
        if destination == .cards { presentHistory(toggleBegan: historyToggleBegan) }
        let current = destination.flatMap { window(for: $0) }
        if let current, presentsSurfaces {
            Self.presentWithoutActivation(current)
        }
        activeSurface = destination
        #if DEBUG
        // 静默测试可暂停关闭释放，验证新目标接管已确认关闭，by AI.Coding。
        if destination == nil, let beforeCloseReleaseForTesting {
            await beforeCloseReleaseForTesting()
            guard !Task.isCancelled, request == surfaceRequestID else { return }
        }
        #endif
        for window in [panel, settingsWindow, managerWindow].compactMap({ $0 }) { window.ignoresMouseEvents = window !== current }
        let transitions = [panel, settingsWindow, managerWindow].compactMap { $0 }.filter(\.isVisible).map { ($0, $0 === current ? 1.0 : 0.0) }
        surfaceAnimator.animate(transitions, reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, cardsEntrance: destination == .cards ? current : nil) { [weak self] in
            guard let self, request == self.surfaceRequestID else { return }
            self.releaseSurfaces(except: destination)
        }
    }
    /// 释放退出的窗口和异步任务；只保留明确约定的浏览条件。
    private func releaseSurfaces(except destination: AppSurface?) {
        if destination != .cards {
            dismissHistory(animated: false, resetSession: false); model?.surfaceEdits.removeAll(.cards)
            // 窗口切换保留上下文；整个浏览会话关闭后才重置，by AI.Coding。
            if destination == nil { model?.resetHistorySession(); closingHistorySession = false }
        }
        if destination != .manager, let window = managerWindow {
            managerBrowsing = manager?.browsingState
            manager?.stop(); manager = nil; managerWindow = nil
            window.onClose = nil; window.close()
            // 主动清空托管根视图，避免 SwiftUI 图缓存继续持有旧管理模型。
            (window.contentViewController as? NSHostingController<AnyView>)?.rootView = AnyView(EmptyView())
            window.contentViewController = nil; window.contentView = nil
            model?.surfaceEdits.removeAll(.manager)
        }
        if destination != .settings, let window = settingsWindow {
            settingsWindow = nil; window.close()
            (window.contentView as? NSHostingView<AnyView>)?.rootView = AnyView(EmptyView())
            window.contentView = nil
            model?.settingsVisibilityChanged(false); model?.surfaceEdits.removeAll(.settings)
        }
    }
    /// 设置窗口非激活、关闭即释放；仅恢复最后访问的分组。
    private func makeSettings(_ model: HistoryViewModel) -> SettingsWindow {
        let window = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 500), styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        window.delegate = window; window.title = "LocalClip 设置"; window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false; window.isFloatingPanel = false; window.level = .normal; window.animationBehavior = .none
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.requestClose = { [weak self] in self?.requestSurface(nil) }
        var view = SettingsView(model: model, login: login, section: settingsSection, fitWindow: { [weak window] in window?.fitContent(height: $0) })
        view.sectionChanged = { [weak self] in self?.settingsSection = $0 }
        let host = NSHostingView(rootView: AnyView(view)); host.sizingOptions = []
        window.contentView = host; window.center(); settingsWindow = window
        Self.applySharing(model.settings.excludeFromSharing, to: [window])
        model.settingsVisibilityChanged(true)
        return window
    }
    /// 管理窗口复用非激活面板能力，保持外部应用菜单和焦点身份。
    private func makeHistoryManager(_ model: HistoryViewModel) -> HistoryManagerWindow {
        let manager = HistoryManagerModel(history: model)
        #if DEBUG
        configureManagerForTesting?(manager)
        #endif
        if let managerBrowsing { manager.restoreBrowsing(managerBrowsing) }
        manager.locate = { [weak self] id in self?.showHistory(); self?.model?.jumpToHistory(id: id) }
        let host = NSHostingController(rootView: AnyView(HistoryManagerView(model: manager, history: model)))
        host.sceneBridgingOptions = [.toolbars, .title]; host.sizingOptions = []
        let window = HistoryManagerWindow(content: host)
        manager.previewParent = { [weak window] in window }
        window.requestClose = { [weak self] in self?.requestSurface(nil) }
        managerWindow = window; self.manager = manager
        Self.applySharing(model.settings.excludeFromSharing, to: [window])
        manager.start(); window.applyInspectorIdealWidth()
        return window
    }
    /// 按点击时的状态保存明确意图，恢复仍从新计数开始，by AI.Coding。
    @objc private func toggleCapture() {
        guard manualRelaunch == nil else { return }
        model?.toggleRecording()
    }
    /// 外部前台身份由系统公开事件更新，不用于复制来源归因。
    private func observeLifecycle() {
        // 非激活面板返回同一个外部应用时可能没有激活/失去key通知；鼠标点击明确结束交互。
        // 全局监视仅观察点击，不读取按键、不拦截外部事件，也不需要输入监控授权，by AI.Coding。
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            let time = event.timestamp
            MainActor.assumeIsolated { self?.scheduleFocusDismissal(externalInteraction: true, at: time) }
        }
        // 全局监视不接收本应用事件；面板真实重入和点击设置由本地监视区分，by AI.Coding。
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            guard let self, let panel = self.panel, self.panelPresented else { return event }
            if Self.ownsHistoryWindow(event.window, panel: panel, settings: self.settingsWindow, feedback: self.feedbackPanel,
                showingDetail: self.model?.showingDetail == true, showingCategoryEditor: self.model?.showingCategoryEditor == true,
                showingFilters: self.model?.showingFilters == true || self.model?.showingStatusDetail == true, showingContentEditor: self.model?.contentEditorPresented == true, queue: self.queuePanel, manager: self.managerWindow,
                pinned: self.pinnedClips?.windows ?? [], quickSwitcher: self.quickSwitcher?.window) {
                // 迟到的旧输入不能取消较新的外部关闭任务，by AI.Coding。
                if self.focusState.ownedInteraction(at: event.timestamp) { self.focusDismissal?.cancel() }
            } else if event.window != nil {
                self.scheduleFocusDismissal(externalInteraction: true, at: event.timestamp)
            }
            return event
        }
        // 非激活面板不能用NSApp.isActive判断失焦；观察自己的key窗口转移。
        for name in [NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification, NSWindow.willCloseNotification] {
            focusObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleFocusDismissal() }
            })
        }
        focusObservers.append(NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] notification in
            guard let menu = notification.object as? NSMenu else { return }
            let identity = ObjectIdentifier(menu)
            MainActor.assumeIsolated {
                guard let self else { return }
                self.focusState.menuBegan(identity); self.scheduleFocusDismissal()
            }
        })
        focusObservers.append(NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] notification in
            guard let menu = notification.object as? NSMenu else { return }
            let identity = ObjectIdentifier(menu)
            MainActor.assumeIsolated {
                guard let self else { return }
                self.focusState.menuEnded(identity)
                self.scheduleFocusDismissal()
            }
        })
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let screen = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber) == self.panelScreenID } ?? NSScreen.main
                self.placePanel(to: screen)
            }
        }
        activatedObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            let activated = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let activatedPID = activated?.processIdentifier, activatedBundleID = activated?.bundleIdentifier
            MainActor.assumeIsolated {
                if self?.storageYieldedForHandoff == false { self?.model?.capture.applicationDidActivate(activatedBundleID) }
                guard let self, activatedPID != ProcessInfo.processInfo.processIdentifier else { return }
                if let target = self.applications.target() {
                    // 外部应用切换使旧面板的目标失效；不能沿用旧textarea去抢焦点粘贴。
                    if let previous = self.model?.target,
                       previous.pid != target.pid || previous.bundleID != target.bundleID || previous.launchedAt != target.launchedAt {
                        self.model?.target = nil
                        self.applications.rememberFocus(for: nil)
                    }
                    self.lastExternal = target
                } else {
                    // 外部目标身份缺失时不能在下次打开沿用旧应用，by AI.Coding。
                    self.lastExternal = nil
                    self.model?.target = nil; self.applications.rememberFocus(for: nil)
                }
                // 隐藏面板只需要外部激活事实，不能依赖可用于粘贴的bundle/启动身份，by AI.Coding。
                self.scheduleFocusDismissal(externalInteraction: true)
            }
        }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if self?.storageYieldedForHandoff == false { self?.model?.capture.prepareForSleep() }
            }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.storageYieldedForHandoff, let model = self.model else { return }
                model.capture.resumeAfterWake()
                self.pinnedClips?.revalidateExpirations()
                self.manager?.revalidateVisibleContent()
                Task { await model.maintenance() }
            }
        }
        clockObserver = NotificationCenter.default.addObserver(forName: .NSSystemClockDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.manager?.revalidateVisibleContent() }
        }
    }
    /// 仅面板本地按键；Esc优先关闭，其余组合输入交给输入法，不使用全局监听。
    private func installKeyboard() {
        // 修饰键变化只切换角标显示，不消费事件，by AI.Coding。
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self, self.panelPresented, let model = self.model else { return event }
            let visible = Self.showsQuickBadges(event.modifierFlags, quickModifiers: model.settings.quickModifiers)
            if model.quickBadgesVisible != visible { model.quickBadgesVisible = visible }
            return event
        }
        keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // 本地Cmd-Q先于历史/IME分支，也适用于只有设置窗口或菜单图标隐藏时，by AI.Coding。
            if self.handleQuitShortcut(event) { return nil }
            if let eventWindow = event.window, eventWindow.ignoresMouseEvents { return nil }
            if self.terminationTask != nil { return event }
            // 子确认窗自行处理Return/Esc/Tab，不能落入卡片重命名或内容编辑的快捷键分支。
            if event.window is SurfaceConfirmation.Panel { return event }
            // 钉住的悬浮卡片与快速切换浮层各自独立处理本地按键，不由历史面板劫持，by AI.Coding。
            if event.window is PinnedClipWindow { return event }
            if event.window is QuickSwitcherPanel || self.quickSwitcher?.owns(event.window) == true { return event }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if modifiers == [.command], event.keyCode == 13,
               event.window === self.settingsWindow || event.window === self.managerWindow || event.window === self.panel {
                self.requestSurface(nil); return nil
            }
            // 管理窗口按键：附页、文字编辑与输入法组字交还系统，其余由窗口模型处理，by AI.Coding。
            // 附页按窗口归属认领，不再落入面板编辑器分支保存或取消另一份草稿，by AI.Coding。
            if let window = self.managerWindow, Self.ownedBy(event.window, window), let manager = self.manager {
                let editor = event.window?.firstResponder as? NSTextView
                if editor?.hasMarkedText() == true { return event }
                if event.window !== window {
                    // 编辑附页补上编辑器宣称的⌘↩保存；⌘S与Esc由附页自身处理，确认附页保持原生按键，by AI.Coding。
                    let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
                    if manager.editor != nil, flags == [.command], event.keyCode == 36 || event.keyCode == 76 { manager.saveEdit(); return nil }
                    return event
                }
                guard window.attachedSheet == nil else { return event }
                return manager.handleKey(code: event.keyCode, flags: event.modifierFlags, editing: Self.managerTextOwnsKeys(editor), isRepeat: event.isARepeat) ? nil : event
            }
            // 编辑器接管文字按键；Esc优先收起页内放弃确认或取消编辑，⌘S/⌘↩显式保存，IME候选期间交给文本域，by AI.Coding。
            if let editorState = self.model?.contentEditor, self.model?.contentEditorPresented == true {
                let textEditor = event.window?.firstResponder as? NSTextView
                // ⌘W 与取消编辑共用草稿保护，不能绕过未保存确认关闭弹窗。
                if event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command],
                   event.keyCode == 13, event.window !== self.settingsWindow {
                    if textEditor?.hasMarkedText() != true { self.model?.requestCancelContentEdit() }
                    return nil
                }
                if textEditor?.hasMarkedText() == true { return event }
                if event.keyCode == 53 {
                    if editorState.confirmingDiscard { editorState.confirmingDiscard = false }
                    else { self.model?.requestCancelContentEdit() }
                    return nil
                }
                let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
                if flags == [.command], (event.keyCode == 1 || event.keyCode == 36 || event.keyCode == 76) {
                    if editorState.canSave { self.model?.saveContentEdit() }
                    return nil
                }
                return event
            }
            // 淡出中的面板不再接收按键，避免改动搜索词或触发历史操作，by AI.Coding。
            if let panel = self.panel, !self.panelPresented, panel.isVisible, event.window === panel { return nil }
            guard let panel = self.panel, self.panelPresented, let model = self.model,
                  Self.ownsHistoryWindow(event.window, panel: panel, settings: self.settingsWindow, feedback: self.feedbackPanel,
                      showingDetail: model.showingDetail, showingCategoryEditor: model.showingCategoryEditor,
                      showingFilters: model.showingFilters || model.showingStatusDetail, showingContentEditor: model.contentEditorPresented, queue: self.queuePanel, manager: self.managerWindow,
                      pinned: self.pinnedClips?.windows ?? [], quickSwitcher: self.quickSwitcher?.window) || (event.window == nil && panel.isKeyWindow) else { return event }
            self.focusState.ownedInteraction(at: event.timestamp)
            // 面板内确认期间按键只作答：Return确认、Esc取消，其余不进入搜索或历史操作；输入法组字时先交给候选，by AI.Coding。
            if model.panelConfirmation != nil {
                if (panel.firstResponder as? NSTextView)?.hasMarkedText() == true { return event }
                switch event.keyCode {
                case 36, 76: model.answerPanelConfirmation(true)
                case 53: model.answerPanelConfirmation(false)
                default: break
                }
                return nil
            }
            // 弹窗归属只用于保留交互，不能把详情文字或确认按钮按键当作历史操作，by AI.Coding。
            guard Self.routesHistoryShortcuts(event.window, panel: panel,
                confirming: model.confirmingChange, hasModal: NSApp.modalWindow != nil) else { return event }
            // 名称编辑的提交/撤销与IME交给文本域，绝不触发粘贴或板内快捷键，by AI.Coding。
            if model.renamingID != nil {
                let editor = panel.firstResponder as? NSTextView
                if editor?.hasMarkedText() == true { return event }
                if event.keyCode == 53 { model.cancelRename(); return nil }
                return event
            }
            // 输入法取消候选优先于面板关闭，和原生搜索框保持相同规则，by AI.Coding。
            let editor = panel.firstResponder as? NSTextView
            if editor?.hasMarkedText() == true { return event }
            if event.keyCode == 53 {
                if model.handleEscape() { self.dismissHistory() }
                return nil
            }
            if model.showingCategoryEditor || model.showingFilters || model.showingStatusDetail { return event }
            let flags = event.modifierFlags.intersection([.command,.option,.control,.shift])
            let editing = editor?.isEditable == true
            if flags == [.command], event.keyCode == 3 {
                model.searchFocusRequest = UUID(); return nil
            }
            // Tab/Shift-Tab和已聚焦控件的激活键交给原生焦点链，避免Space误开预览、Return误粘贴。
            if event.keyCode == 48 { return event }
            if Self.preservesFocusedControlKeys(event, firstResponder: panel.firstResponder, resultsResponder: panel) { return event }
            if flags == [.shift], [UInt16(36),76].contains(event.keyCode) {
                if model.canActOnResults { model.perform(.plainText, action: .directPaste) }
                return nil
            }
            let carbon = Self.carbonModifiers(flags)
            if carbon == model.settings.boardModifiers {
                if event.keyCode == 123 || event.keyCode == 124 { model.switchBoard(event.keyCode == 123 ? -1 : 1); return nil }
                if event.keyCode == 45 { model.editCategory(); return nil }
            }
            if carbon == model.settings.quickModifiers, let number = [UInt16(18),19,20,21,23,22,26,28,25].firstIndex(of: event.keyCode), model.items.indices.contains(number) {
                guard model.canActOnResults else { return nil }
                model.select(model.items[number].id); model.perform(action: .directPaste); return nil
            }
            // ⌘, 是macOS打开设置的通用快捷键，面板内同样生效，by AI.Coding。
            if flags == [.command], event.keyCode == 43 { model.openSettings?(); return nil }
            if flags == [.command, .option], event.keyCode == 4 { model.openHistoryManager?([]); return nil }
            // 搜索文字未改变且最后动作是记录删除时，仍可撤销该记录。
            if flags == [.command], event.keyCode == 6, editing, model.canUndoFromSearch { model.undoDeletion(); return nil }
            if Self.copiesRecordFromSearch(event, responder: panel.firstResponder, model: model) { return nil }
            if Self.handleRecordCommand(event, responder: panel.firstResponder, model: model) { return nil }
            if flags == [.command] && !editing {
                switch event.keyCode {
                case 0: if model.canActOnResults { model.selectAllResults() }; return nil
                case 8: if model.canActOnResults { model.perform(action: .copy) }; return nil
                case 6: model.undoDeletion(); return nil
                default: return event
                }
            }
            if !flags.intersection([.command,.control,.option]).isEmpty { return event }
            // 结果区键入同步转入搜索框后放行原事件，由field editor与输入法接收首键，不手动派发keyDown，by AI.Coding。
            if event.window === panel, panel.firstResponder == nil || panel.firstResponder === panel, Self.forwardsToSearch(event, editing: editing) {
                model.focusSearchSynchronously(); return event
            }
            if !editing {
                if event.keyCode == 49 { if model.canActOnResults { model.toggleQuickLook() }; return nil }
                if event.keyCode == 115 || event.keyCode == 119 { model.edgeSelection(event.keyCode == 119, extend: flags.contains(.shift)); return nil }
                if flags.contains(.shift), [UInt16(123),124,125,126].contains(event.keyCode) { model.extendNavigation([UInt16(123),126].contains(event.keyCode) ? -1 : 1); return nil }
            }
            if event.keyCode == 51 || event.keyCode == 117 {
                // 搜索框即使为空也只处理文字编辑；切到结果区后才允许删除历史。
                if editing { return event }
                // 隐藏内容时不盲删不可见记录，普通复制/粘贴契约保持，by AI.Coding。
                guard !event.isARepeat, model.canDisplayContents, model.canActOnResults else { return nil }
                model.deleteSelected(); return nil
            }
            switch event.keyCode {
            case 36, 76: if editing { model.focusResults?() } else if model.canActOnResults { model.perform() }; return nil
            case 125, 126:
                let delta = event.keyCode == 125 ? 1 : -1
                if flags.isEmpty, Self.isHistorySearchEditor(panel.firstResponder) { model.navigateFromSearch(delta) }
                else { model.navigate(delta) }
                return nil
            case 123, 124:
                if let editor = self.panel?.firstResponder as? NSTextView, !editor.string.isEmpty { return event }
                model.navigate(event.keyCode == 123 ? -1 : 1); return nil
            default: return event
            }
        }
    }
    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        decideTermination { sender.reply(toApplicationShouldTerminate: $0) }
    }

    /// 菜单、系统接替和更新安装均由 AppKit 进入此处。异步确认期间只保留首次退出请求的回执。
    func decideTermination(reply: @escaping (Bool) -> Void) -> NSApplication.TerminateReply {
        if incomingHandoffFailed { return .terminateNow }
        if let incoming = incomingHandoff, !incoming.cancelled { return .terminateCancel }
        if manualRelaunch == .approved { return .terminateNow }
        if manualRelaunch == .preparing {
            if manualRelaunchReply == nil { manualRelaunchReply = reply }
            return .terminateLater
        }
        if terminationTask != nil { return .terminateLater }
        if let opening = storeStartup, !storageStartupFailed {
            opening.cancel()
            terminationTask = Task {
                // 等待 SQLite 打开的事务收尾，退出期间不会启动其余服务或释放实例锁。
                await opening.value
                terminationTask = nil
                reply(true)
            }
            return .terminateLater
        }
        guard canPrepareTermination else { return .terminateCancel }
        let hasDrafts = model?.surfaceEdits.hasChanges() == true || model?.contentEditor?.hasChanges == true ||
            manager?.editor?.hasChanges == true
        guard hasDrafts || captureCoordinator?.hasPendingWork == true else { return .terminateNow }
        terminationTask = Task {
            // 确认、保存和采集收尾之间不再允许改动已核对的草稿。新确认窗自行接收输入。
            let owners = Self.windowFamily([panel, managerWindow, settingsWindow]).map { ($0, $0.ignoresMouseEvents) }
            owners.forEach { $0.0.ignoresMouseEvents = true }
            @MainActor func finish(_ accepted: Bool) {
                owners.forEach { $0.0.ignoresMouseEvents = $0.1 }
                self.terminationTask = nil
                reply(accepted)
            }
            guard await resolveTerminationDrafts() else { finish(false); return }
            if let capture = captureCoordinator, capture.hasPendingWork {
                await capture.drainForTermination { finish(true) }
            } else {
                finish(true)
            }
        }
        return .terminateLater
    }

    /// 正常退出和手动接替共用草稿与进行中操作的保护条件。
    private var canPrepareTermination: Bool {
        model?.surfaceEdits.resolving != true && model?.surfaceOperationPending != true &&
            model?.contentEditor?.saving != true && manager?.surfaceOperationPending != true &&
            model?.confirmingChange != true && surfaceConfirmation == nil
    }

    private func resolveTerminationDrafts() async -> Bool {
        guard let model else { return true }
        // 内容编辑可在面板失焦时暂时隐藏，退出仍须覆盖这份草稿。
        let registrations = [registerEditor(model.contentEditor, in: .cards, model: model),
                             registerEditor(manager?.editor, in: .manager, model: model)].compactMap { $0 }
        defer { registrations.forEach { model.surfaceEdits.remove($0) } }
        guard model.surfaceEdits.hasChanges() else { return true }
        let owner = activeSurface.flatMap { window(for: $0) }
        let sheet = owner?.attachedSheet
        guard sheet == nil || (manager?.editor != nil && owner === managerWindow && sheet?.attachedSheet == nil) else { return false }
        return await model.surfaceEdits.resolve(nil) { title in
            await self.confirmLeaving(title, owner: sheet ?? owner, closing: true)
        }
    }

    /// 退出释放系统注册；未完成写入靠原子提交协议恢复。
    public func applicationWillTerminate(_ notification: Notification) {
        surfaceConfirmation?.cancelImmediately()
        surfaceTask?.cancel(); surfaceAnimator.cancel()
        manager?.stop(); model?.surfaceEdits.removeAll(.cards); model?.surfaceEdits.removeAll(.manager); model?.surfaceEdits.removeAll(.settings)
        sourceObserver?.stop(); sourceObserver = nil
        startup?.cancel(); storeStartup?.cancel(); modelStartup?.cancel()
        captureCoordinator?.stop(); maintenance?.cancel(); hotkeys.stop()
        feedbackTask?.cancel(); feedbackPanel?.orderOut(nil); queueFade?.cancel(); queuePanel?.orderOut(nil)
        pinnedClips?.stop(); pinnedClips = nil
        quickSwitcher?.stop(); quickSwitcher = nil
        focusDismissal?.cancel()
        for observer in focusObservers { NotificationCenter.default.removeObserver(observer) }
        focusObservers.removeAll()
        if let keyboardMonitor { NSEvent.removeMonitor(keyboardMonitor) }
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
        if let activatedObserver { NSWorkspace.shared.notificationCenter.removeObserver(activatedObserver) }
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        if let clockObserver { NotificationCenter.default.removeObserver(clockObserver) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    }
}
extension AppDelegate: NSMenuDelegate {
    /// 打开菜单时反映真实状态，而不是创建时的开关值。
    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.items.first(where: \.isSectionHeader)?.title = statusMenuTitle
        // 可选队列/更新项不会改变采集动作身份，by AI.Coding。
        if let capture = menu.items.first(where: { $0.action == #selector(toggleCapture) }) { updateCaptureItem(capture) }
        if let check = menu.items.first(where: { $0.action == #selector(checkForUpdates) }) { updateCheckItem(check) }
    }
}

/// 紧凑胶囊提示：宽度随文字，图标区分“已复制需手动粘贴”与失败，by AI.Coding。
/// 队列浮窗内容：进度、下一项一行摘要（隐藏内容时不显示正文）、快捷键与失败原因，by AI.Coding。
struct PasteQueueView: View {
    @ObservedObject var model: HistoryViewModel
    var retry: () -> Void = {}
    /// 明确区分等待确认、需要选择格式和正常输出，避免引导用户反复触发同一失败，by AI.Coding。
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "list.number").foregroundStyle(Color.accentColor)
                Text("粘贴队列 \(model.pasteQueuePosition)/\(model.pasteQueue.count)").font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 4)
                Button("结束") { model.stopPasteQueue() }.controlSize(.small).accessibilityLabel("结束粘贴队列")
            }
            Text((model.pasteQueueAwaiting ? "当前项：" : "下一项：") + model.pasteQueueNextSummary).font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
            if let hint = model.pasteQueueFileSourceHint { Text(hint).font(.system(size: 11)).foregroundStyle(.secondary) }
            if let item = model.pasteQueueProcessingItem {
                Text("正在处理第 \(item) 项").font(.system(size: 11)).foregroundStyle(.secondary)
            } else if model.pasteQueueModified {
                HStack(spacing: 6) {
                    Button("使用新版") { model.acceptModifiedQueueItem() }.disabled(!model.canDisplayContents)
                    Button("跳过此项") { model.skipModifiedQueueItem() }
                }.controlSize(.small).disabled(model.pasteQueueBusy)
            } else if model.pasteQueueNeedsOriginal {
                // 复用显式重试的前台捕获路径，只允许当前项临时使用原格式。
                HStack(spacing: 6) {
                    Button("本次用原格式", action: retry)
                    Button("跳过此项") { model.skipUnconvertibleQueueItem() }
                }.controlSize(.small).disabled(model.pasteQueueBusy)
            } else if model.pasteQueueAwaiting {
                // 等待确认：快捷键不再覆盖剪贴板，由用户选择重试或确认已手动粘贴，by AI.Coding。
                HStack(spacing: 6) {
                    Button("重试当前项", action: retry)
                    Button("已手动粘贴，继续") { model.confirmPasteQueueManualPaste() }
                }.controlSize(.small).disabled(model.pasteQueueBusy)
            } else if model.pasteQueueRetryAfterChange {
                Button("重试当前项", action: retry).controlSize(.small).disabled(model.pasteQueueBusy)
                    .help("确认目标后点按此处，或按 \(model.pasteQueueShortcutLabel) 重试")
            } else {
                Text("\(model.pasteQueueShortcutLabel) \(model.pasteQueueActionLabel)").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if let warning = model.pasteQueueWarning {
                // 保留警告图标的提示色，正文使用系统主色以保证浅色材质下的可读性。
                Label { Text(warning) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    .font(.system(size: 12)).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(12).frame(width: 260, alignment: .leading)
            .floatingSurface()
            .padding(1)
    }
}
struct PasteFeedbackView: View {
    let message: String
    let failed: Bool
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: failed ? "exclamationmark.triangle.fill" : "doc.on.clipboard.fill")
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(failed ? Color.orange : Color.accentColor)
            Text(message).font(.system(size: 13, weight: .medium)).frame(maxWidth: 380, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        }.padding(.horizontal, 16).padding(.vertical, 11)
            .fixedSize()
            .floatingSurface()
            .padding(1)
    }
}
