// 独立快捷键唤出的快速切换浮层控制器：本地键鼠监听、松开粘贴/过快降级、⌘点击顺序多选与空格预览，by AI.Coding。
import AppKit
import Carbon
import SwiftUI
import LocalClipCore

@MainActor final class QuickSwitcherController {
    static let maxItems = 9
    static let digitKeyCodes: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28, 25]

    let state = QuickSwitcherState()
    let images: QuickSwitcherImages
    private var pendingHoverID: ClipID?
    private var previewTarget: ClipID? { didSet { state.previewID = previewTarget } }
    private var manualPreview = false
    private var dwellTask: Task<Void, Never>?
    static let dwellDelay: Duration = .milliseconds(500)

    private let store: HistoryStore
    private let clock: any ClipClock
    private let preview: any ClipPreviewPresenting
    private let peekTarget: () -> TargetToken?
    private let captureTarget: () -> TargetToken?
    private let isSecureInput: (TargetToken?) -> Bool
    private let caretRect: (TargetToken?) -> NSRect?
    private let mouseLocation: () -> NSPoint?
    private let screensProvider: () -> ([QuickSwitcherScreen], Int)
    private let modifierFlagsProvider: () -> NSEvent.ModifierFlags
    private let onBeforePresent: () -> Void
    private let onPaste: ([ClipSummary], TargetToken?, OutputFormat?) async -> PasteResult
    private let onFeedback: (String, Bool) -> Void

    /// 测试设为 false 使窗口保持隐藏，不置前、不注册本地全局监视，无桌面副作用，by AI.Coding。
    var presentsWindows = true
    var onPinFromPreview: ((ClipID) -> Void)? {
        didSet { (preview as? QuickPreview)?.onPin = onPinFromPreview }
    }

    private(set) var settings: SettingsSnapshot
    private(set) var isPresented = false
    private(set) var confirmOnModifierRelease = false
    private(set) var lastPlacement: QuickSwitcherPlacement?
    private(set) var window: QuickSwitcherPanel?

    var items: [ClipSummary] { state.items }
    var selectedID: ClipID? { state.selectedID }
    var pickedSelection: [ClipID] { state.pickedSelection }
    var isPreviewVisible: Bool { preview.isVisible }

    private var activeShortcut: Shortcut?
    private var sessionTarget: TargetToken?
    private var loadTask: Task<Void, Never>?
    private var loadGeneration = UUID()
    private var pendingAdvanceCount = 0
    private var previewTask: Task<Void, Never>?
    private var previewGeneration = UUID()
    private var pasteTask: Task<Void, Never>?
    private(set) var pasting = false
    private var subscription: Task<Void, Never>?
    private var localEventMonitor: Any?
    private var resignKeyObserver: NSObjectProtocol?
    private var activateAppObserver: NSObjectProtocol?

    init(store: HistoryStore,
         derived: DerivedContentService? = nil,
         clock: any ClipClock = SystemClock(),
         initialSettings: SettingsSnapshot = SettingsSnapshot(),
         preview: any ClipPreviewPresenting = QuickPreview(),
         peekTarget: (() -> TargetToken?)? = nil,
         captureTarget: @escaping () -> TargetToken?,
         isSecureInput: @escaping (TargetToken?) -> Bool = { _ in false },
         caretRect: @escaping (TargetToken?) -> NSRect? = { _ in nil },
         mouseLocation: @escaping () -> NSPoint? = { NSEvent.mouseLocation },
         screensProvider: @escaping () -> ([QuickSwitcherScreen], Int) = { QuickSwitcherController.systemScreens() },
         modifierFlagsProvider: @escaping () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags },
         onBeforePresent: @escaping () -> Void = {},
         onPaste: @escaping ([ClipSummary], TargetToken?, OutputFormat?) async -> PasteResult,
         onFeedback: @escaping (String, Bool) -> Void = { _, _ in }) {
        self.images = QuickSwitcherImages(derived: derived ?? DerivedContentService(store: store, clock: clock))
        self.store = store
        self.clock = clock
        self.settings = initialSettings
        self.preview = preview
        self.peekTarget = peekTarget ?? captureTarget
        self.captureTarget = captureTarget
        self.isSecureInput = isSecureInput
        self.caretRect = caretRect
        self.mouseLocation = mouseLocation
        self.screensProvider = screensProvider
        self.modifierFlagsProvider = modifierFlagsProvider
        self.onBeforePresent = onBeforePresent
        self.onPaste = onPaste
        self.onFeedback = onFeedback
        state.hideContents = initialSettings.hideContents
    }

    static func systemScreens() -> ([QuickSwitcherScreen], Int) {
        let screens = NSScreen.screens
        let mapped = screens.map { QuickSwitcherScreen(frame: $0.frame, visibleFrame: $0.visibleFrame) }
        let mainIndex = NSScreen.main.flatMap { main in screens.firstIndex(where: { $0 === main }) } ?? 0
        return (mapped, mainIndex)
    }

    static func modifierFlags(for carbonModifiers: UInt32) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if carbonModifiers & UInt32(cmdKey) != 0 { flags.insert(.command) }
        if carbonModifiers & UInt32(optionKey) != 0 { flags.insert(.option) }
        if carbonModifiers & UInt32(controlKey) != 0 { flags.insert(.control) }
        if carbonModifiers & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        return flags
    }

    /// 热键要求的修饰键全部松开才返回 true；多修饰键松开其中一个时不提前触发粘贴，by AI.Coding。
    static func allHotkeyModifiersReleased(_ flags: NSEvent.ModifierFlags, shortcut: Shortcut) -> Bool {
        let required = modifierFlags(for: shortcut.modifiers)
        guard !required.isEmpty else { return true }
        return flags.intersection(required).isEmpty
    }

    func start(initialSettings: SettingsSnapshot? = nil) {
        if let initialSettings { applySettings(initialSettings) }
        guard subscription == nil else { return }
        subscription = Task { [weak self] in
            guard let store = self?.store else { return }
            let stream = await store.events()
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                if case .settings = event, let updated = try? await self.store.settings() {
                    guard !Task.isCancelled else { return }
                    self.applySettings(updated)
                }
            }
        }
    }

    /// 退出清理：取消所有任务、移除本地监听与观察者并释放浮层与预览窗口，by AI.Coding。
    func stop() {
        subscription?.cancel()
        subscription = nil
        cancel()
        if let panel = window {
            panel.onCancel = {}
            panel.orderOut(nil)
            panel.close()
            (panel.contentView as? NSHostingView<AnyView>)?.rootView = AnyView(EmptyView())
            panel.contentView = nil
        }
        window = nil
    }

    func applySettings(_ newSettings: SettingsSnapshot) {
        let wasHidden = settings.hideContents
        settings = newSettings
        state.hideContents = newSettings.hideContents
        setSharing(excluded: newSettings.excludeFromSharing)
        if newSettings.hideContents {
            cancelPreview()
            images.reset()
        } else if wasHidden, isPresented {
            startPreviews()
        }
        if newSettings.quickSwitcherShortcut == nil, isPresented {
            cancel()
        }
    }

    func setSharing(excluded: Bool) {
        AppDelegate.applySharing(excluded, to: [window])
        preview.setSharing(excluded: excluded)
    }

    func owns(_ candidate: NSWindow?) -> Bool {
        guard let candidate else { return false }
        if AppDelegate.ownedBy(candidate, window) { return true }
        if let previewWindow = preview.previewWindow, AppDelegate.ownedBy(candidate, previewWindow) { return true }
        return false
    }

    /// Carbon 热键 id 3 回调：上一次输出结束后才能重新捕获目标，by AI.Coding。
    func invoke() {
        // 避免弹出无法响应松键的浮层，也不缓存请求在另一个输入位置补发。
        guard !pasting else { onFeedback("上一次粘贴仍在处理中，请稍后重试", true); return }
        if isPresented {
            selectNext()
            return
        }
        guard let shortcut = settings.quickSwitcherShortcut else { return }
        if loadTask != nil {
            pendingAdvanceCount += 1
            return
        }

        let peeked = peekTarget()
        if isSecureInput(peeked) {
            onFeedback("当前处于安全输入状态，已暂停快速切换", true)
            return
        }

        let target = captureTarget()
        let capturedCaret = caretRect(target)
        let capturedMouse = mouseLocation()
        activeShortcut = shortcut
        sessionTarget = target
        pendingAdvanceCount = 0

        let generation = UUID()
        loadGeneration = generation
        loadTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.loadGeneration == generation { self.loadTask = nil }
            }
            do {
                if let latest = try? await self.store.settings() {
                    guard !Task.isCancelled, self.loadGeneration == generation else { return }
                    self.settings = latest
                    self.state.hideContents = latest.hideContents
                }
                guard let resolvedShortcut = self.settings.quickSwitcherShortcut else { return }
                let page = try await self.store.search(SearchRequest(pageSize: Self.maxItems * 2, sort: .recentDesc))
                guard !Task.isCancelled, self.loadGeneration == generation else { return }

                let now = self.clock.now()
                var seen = Set<ClipID>()
                let visible = Array(page.items.filter {
                    PinnedClipController.isVisible($0, retentionDays: self.settings.retentionDays, at: now) && seen.insert($0.id).inserted
                }.prefix(Self.maxItems))

                guard !visible.isEmpty else {
                    self.onFeedback("暂无可粘贴的剪贴板记录", false)
                    self.sessionTarget = nil
                    self.activeShortcut = nil
                    return
                }

                let initialIndex = self.pendingAdvanceCount % visible.count
                self.pendingAdvanceCount = 0
                self.activeShortcut = resolvedShortcut
                self.present(items: visible,
                             initialIndex: initialIndex,
                             shortcut: resolvedShortcut,
                             target: target,
                             caretRect: capturedCaret,
                             mouseLocation: capturedMouse)
            } catch is CancellationError {
            } catch {
                guard self.loadGeneration == generation else { return }
                self.onFeedback("无法读取剪贴板历史", true)
                self.sessionTarget = nil
                self.activeShortcut = nil
            }
        }
    }

    func selectNext() {
        let currentItems = state.items
        guard !currentItems.isEmpty else { return }
        let currentIndex = currentItems.firstIndex { $0.id == state.selectedID } ?? 0
        selectIndex((currentIndex + 1) % currentItems.count)
    }

    func selectPrevious() {
        let currentItems = state.items
        guard !currentItems.isEmpty else { return }
        let currentIndex = currentItems.firstIndex { $0.id == state.selectedID } ?? 0
        selectIndex((currentIndex - 1 + currentItems.count) % currentItems.count)
    }

    func selectNumber(_ number: Int) {
        let index = number - 1
        guard state.items.indices.contains(index) else { return }
        selectIndex(index)
    }

    /// 热键步进、⇧上一项、↑/↓ 与 1–9 只移动高亮光标（selectedID），不修改点选序列（selectionOrder），by AI.Coding。
    func selectIndex(_ index: Int) {
        let currentItems = state.items
        guard currentItems.indices.contains(index) else { return }
        let id = currentItems[index].id
        state.listState[\.selectedID] = id
        followSelection()
    }

    /// 浮层可见期间，按住热键修饰键或 ⌘ 单击均判定为点选，by AI.Coding。
    private func isPickClick(modifiers: NSEvent.ModifierFlags) -> Bool {
        let relevant = modifiers.intersection([.command, .option, .control, .shift])
        if relevant.contains(.command) { return true }
        guard let shortcut = activeShortcut ?? settings.quickSwitcherShortcut else { return false }
        let hotkeyMods = Self.modifierFlags(for: shortcut.modifiers)
        return !hotkeyMods.isEmpty && !relevant.intersection(hotkeyMods).isEmpty
    }

    /// 点选只切换 selectionOrder（追加/移除并前移后续序号）且把高亮移到该项；无修饰键单击仅移动高亮，双击立即粘贴该项，by AI.Coding。
    func choose(_ id: ClipID, modifiers: NSEvent.ModifierFlags, clickCount: Int = 1) {
        guard isPresented, state.items.contains(where: { $0.id == id }) else { return }
        if isPickClick(modifiers: modifiers) {
            state.listState.update {
                _ = state.listState.toggle(id)
                state.listState[\.selectedID] = id
            }
            followSelection()
            return
        }
        state.listState[\.selectedID] = id
        if clickCount >= 2 {
            confirmPaste(ids: [id])
        } else {
            followSelection()
        }
    }

    /// 空格键开关预览：复用 QuickPreview 实例；隐藏内容开启时禁用预览，by AI.Coding。
    func togglePreview() {
        guard isPresented else { return }
        if previewTask != nil || preview.isVisible {
            cancelPreview()
            return
        }
        guard !settings.hideContents, let id = state.selectedID else { return }
        cancelPreview()
        previewTarget = id
        manualPreview = true
        openPreview(for: id)
    }

    /// selectionOrder 非空时按点选顺序合并粘贴，否则粘贴当前高亮项；双击可显式指定单条立即粘贴，by AI.Coding。
    func confirmPaste(format: OutputFormat? = nil, ids explicitIDs: [ClipID]? = nil) {
        guard isPresented, !pasting else { return }
        let ids = explicitIDs ?? (!state.pickedSelection.isEmpty ? state.pickedSelection : (state.selectedID.map { [$0] } ?? []))
        guard !ids.isEmpty else {
            cancel()
            return
        }
        // 在关闭浮层清空列表之前，冻结每条记录实际显示的版本与点击顺序。
        let clips = ids.compactMap { id in items.first { $0.id == id } }
        guard clips.count == ids.count else { cancel(); return }
        let target = sessionTarget
        pasting = true
        dismiss()
        pasteTask = Task { [weak self] in
            guard let self else { return }
            defer { self.pasting = false }
            _ = await self.onPaste(clips, target, format)
        }
    }

    func cancel() {
        loadGeneration = UUID()
        loadTask?.cancel()
        loadTask = nil
        pendingAdvanceCount = 0
        dismiss()
    }

    /// 本地键盘处理：⇧+主键上一项、↑/↓ 导航、1–9 直选、空格预览、Return 确认、Esc 取消，by AI.Coding。
    @discardableResult
    func handleKeyDown(_ event: NSEvent) -> Bool {
        guard isPresented else { return false }
        let code = event.keyCode
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let hotkey = activeShortcut ?? settings.quickSwitcherShortcut
        let hotkeyMods = hotkey.map { Self.modifierFlags(for: $0.modifiers) } ?? []

        // Esc 取消快速切换（同时关闭预览）
        if code == 53 {
            cancel()
            return true
        }

        // Return / 小键盘 Enter 确认粘贴（⇧Return 纯文本）
        if code == 36 || code == 76 {
            let plain = flags == [.shift]
            confirmPaste(format: plain ? .plainText : nil)
            return true
        }

        // 空格开关预览（按住热键修饰键或无修饰键均可用）
        if code == 49, flags.isEmpty || flags.subtracting(hotkeyMods).isEmpty {
            togglePreview()
            return true
        }

        // ⇧ + 热键主键 → 上一项（不匹配 Carbon 热键，由浮层本地 keyDown 处理）；匹配热键本身 → 下一项
        if let hotkey, UInt32(code) == hotkey.keyCode {
            if flags.contains(.shift), flags.subtracting(hotkeyMods.union(.shift)).isEmpty {
                selectPrevious()
                return true
            }
            if flags == hotkeyMods || (!confirmOnModifierRelease && flags.isEmpty) {
                selectNext()
                return true
            }
        }

        // ↑ / ↓ 切换
        if code == 126 {
            selectPrevious()
            return true
        }
        if code == 125 {
            selectNext()
            return true
        }

        // 数字键 1–9 直接选中（支持无修饰键、按住热键修饰键或快捷粘贴修饰键）
        if let index = Self.digitKeyCodes.firstIndex(of: code),
           flags.isEmpty || flags.subtracting(hotkeyMods).isEmpty || AppDelegate.carbonModifiers(flags) == settings.quickModifiers {
            selectNumber(index + 1)
            return true
        }

        return false
    }

    /// 本地 flagsChanged：处于按住模式且热键修饰键全部松开时直接粘贴，by AI.Coding。
    @discardableResult
    func handleFlagsChanged(_ flags: NSEvent.ModifierFlags) -> Bool {
        guard isPresented, confirmOnModifierRelease, let shortcut = activeShortcut ?? settings.quickSwitcherShortcut else { return false }
        guard Self.allHotkeyModifiersReleased(flags, shortcut: shortcut) else { return false }
        confirmPaste()
        return true
    }

    private func present(items: [ClipSummary],
                         initialIndex: Int,
                         shortcut: Shortcut,
                         target: TargetToken?,
                         caretRect: NSRect?,
                         mouseLocation: NSPoint?) {
        let initialID = items[initialIndex].id
        state.hideContents = settings.hideContents
        state.targetName = target.map { MacApplicationClient.targetName($0) } ?? ""
        state.shortcutLabel = HotKeyService.label(shortcut)
        state.listState.update {
            state.listState[\.items] = items
            state.listState.replace(nil)
            state.listState[\.selectedID] = initialID
        }

        // 显示浮层时立即读取当前修饰键：已全部松开则保持打开、改由 Return 确认，不自动粘贴，by AI.Coding。
        let currentFlags = modifierFlagsProvider()
        let releasedTooFast = Self.allHotkeyModifiersReleased(currentFlags, shortcut: shortcut)
        confirmOnModifierRelease = !releasedTooFast
        state.confirmOnModifierRelease = confirmOnModifierRelease

        let panel = ensurePanel()
        panel.sharingType = settings.excludeFromSharing ? .none : .readOnly
        panel.contentView?.layoutSubtreeIfNeeded()
        let fitting = panel.contentView?.fittingSize ?? NSSize(width: QuickSwitcherView.panelWidth, height: 320)
        let panelSize = NSSize(width: QuickSwitcherView.panelWidth, height: max(96, fitting.height))

        let (screens, mainIndex) = screensProvider()
        let placement = QuickSwitcherPositioner.place(
            panelSize: panelSize,
            caretRect: caretRect,
            mouseLocation: mouseLocation,
            screens: screens,
            mainScreenIndex: mainIndex
        )
        lastPlacement = placement
        panel.setFrame(placement.frame, display: presentsWindows)

        onBeforePresent()
        isPresented = true
        startPreviews()

        if presentsWindows {
            installMonitors(for: panel)
            panel.makeKeyAndOrderFront(nil)
            panel.orderFrontRegardless()
            CATransaction.flush()
        }
    }

    private func startPreviews() {
        guard !settings.hideContents else { return }
        images.load(items: items)
        followSelection()
    }

    private func followSelection() {
        cancelDwell()
        guard !settings.hideContents, let id = selectedID else { return }
        if manualPreview && (preview.isVisible || previewTask != nil) {
            previewTarget = id
            openPreview(for: id)
        } else if previewTarget != id || (!preview.isVisible && previewTask == nil) {
            cancelPreview()
            previewTarget = id
            schedulePreview(for: id)
        }
    }

    func hover(_ id: ClipID, entered: Bool) {
        guard isPresented, !settings.hideContents else { return }
        if entered {
            guard pendingHoverID != id else { return }
            if previewTarget == id, pendingHoverID == nil, dwellTask != nil { return }
            // 鼠标只是候选。停留满时才替换已显示或正在读取的预览，包括空格手动打开的预览。
            cancelDwell()
            if previewTarget == id, previewTask != nil || preview.isVisible { return }
            pendingHoverID = id
            schedulePreview(for: id)
        } else if pendingHoverID == id {
            cancelDwell()
            // 键盘停留尚未到期就被鼠标打断时，继续为高亮项计时。已打开的预览可移入滚动。
            if let selectedID, previewTarget == selectedID, !preview.isVisible, previewTask == nil {
                schedulePreview(for: selectedID)
            }
        }
    }

    private func cancelDwell() {
        dwellTask?.cancel()
        dwellTask = nil
        pendingHoverID = nil
    }

    private func schedulePreview(for id: ClipID) {
        dwellTask = Task { [weak self] in
            do { try await Task.sleep(for: Self.dwellDelay) } catch { return }
            guard !Task.isCancelled, let self, isPresented, !settings.hideContents else { return }
            dwellTask = nil
            if pendingHoverID == id {
                pendingHoverID = nil
                manualPreview = false
                previewTarget = id
            }
            openPreview(for: id)
        }
    }

    private func ensurePanel() -> QuickSwitcherPanel {
        if let existing = window { return existing }
        let panel = QuickSwitcherPanel()
        panel.onCancel = { [weak self] in self?.cancel() }
        let view = QuickSwitcherView(state: state, images: images, onHover: { [weak self] id, entered in
            self?.hover(id, entered: entered)
        }) { [weak self] id, flags, clickCount in
            self?.choose(id, modifiers: flags, clickCount: clickCount)
        }
        let host = NSHostingView(rootView: AnyView(view))
        host.sizingOptions = [.intrinsicContentSize]
        panel.contentView = host
        window = panel
        return panel
    }

    private func dismiss() {
        images.reset()
        cancelPreview()
        removeMonitors()
        isPresented = false
        confirmOnModifierRelease = false
        state.confirmOnModifierRelease = false
        sessionTarget = nil
        activeShortcut = nil
        state.listState.update {
            state.listState.replace(nil)
            state.listState[\.selectedID] = nil
        }
        window?.orderOut(nil)
    }

    private func openPreview(for id: ClipID) {
        guard !settings.hideContents, let selected = items.first(where: { $0.id == id }) else { cancelPreview(); return }
        previewTask?.cancel()
        let generation = UUID()
        previewGeneration = generation
        previewTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.previewGeneration == generation { self.previewTask = nil }
            }
            do {
                if [.image, .file, .mixed].contains(selected.kind) {
                    let source = try await QuickSwitcherPreview(store: self.store, clock: self.clock, id: id)
                    guard source.index.metadata.summary.outputFingerprint == selected.outputFingerprint else {
                        throw StoreError.stalePreview
                    }
                    let first = try await source.load(0, maxPixelSize: self.preview.previewPixelSize(parent: self.window))
                    let current = try await source.validate()
                    guard !Task.isCancelled, self.previewGeneration == generation else { return }
                    guard self.isPresented, !self.settings.hideContents, self.previewTarget == id else {
                        self.preview.close(); return
                    }
                    self.preview.show(first, source: source, parent: self.window,
                                      excludeFromSharing: self.settings.excludeFromSharing || current.excludeFromSharing)
                    return
                }
                let detail = try await self.store.detail(id: id, at: self.clock.now())
                try Task.checkCancellation()
                guard detail.summary.outputFingerprint == selected.outputFingerprint else { throw StoreError.stalePreview }
                let previewItems = await QuickPreview.loadPreviewItems(detail)
                try Task.checkCancellation()
                let latest = try await self.store.metadata(id: id, at: self.clock.now())
                let currentSettings = try await self.store.settings()
                guard !Task.isCancelled, self.previewGeneration == generation else { return }
                guard self.isPresented, !self.settings.hideContents, !currentSettings.hideContents,
                      self.previewTarget == id,
                      latest.summary.outputFingerprint == detail.summary.outputFingerprint,
                      PinnedClipController.isVisible(latest.summary, retentionDays: currentSettings.retentionDays, at: self.clock.now()) else {
                    self.preview.close()
                    return
                }
                guard !previewItems.isEmpty else {
                    self.preview.close()
                    return
                }
                self.preview.show(previewItems, clipID: id, parent: self.window,
                                  excludeFromSharing: self.settings.excludeFromSharing || currentSettings.excludeFromSharing)
            } catch is CancellationError {
            } catch {
                guard self.previewGeneration == generation else { return }
                self.preview.close()
            }
        }
    }

    private func cancelPreview() {
        cancelDwell()
        previewTarget = nil
        manualPreview = false
        previewGeneration = UUID()
        previewTask?.cancel()
        previewTask = nil
        preview.close()
    }

    private func installMonitors(for panel: QuickSwitcherPanel) {
        removeMonitors()
        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, self.isPresented else { return event }
            let owned = self.owns(event.window) || (event.window == nil && self.window?.isKeyWindow == true)
            guard owned else { return event }
            switch event.type {
            case .keyDown:
                return self.handleKeyDown(event) ? nil : event
            case .flagsChanged:
                _ = self.handleFlagsChanged(event.modifierFlags)
                return event
            default:
                return event
            }
        }
        resignKeyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isPresented else { return }
                if !self.owns(NSApp.keyWindow) {
                    self.cancel()
                }
            }
        }
        activateAppObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app?.processIdentifier
            MainActor.assumeIsolated {
                guard let self, self.isPresented, pid != ProcessInfo.processInfo.processIdentifier else { return }
                self.cancel()
            }
        }
    }

    private func removeMonitors() {
        if let localEventMonitor { NSEvent.removeMonitor(localEventMonitor) }
        localEventMonitor = nil
        if let resignKeyObserver { NotificationCenter.default.removeObserver(resignKeyObserver) }
        resignKeyObserver = nil
        if let activateAppObserver { NSWorkspace.shared.notificationCenter.removeObserver(activateAppObserver) }
        activateAppObserver = nil
    }
}
