// 钉在屏幕上的悬浮卡片控制器：独立于底部面板和历史管理，按 ClipID 去重、上限 5 个、独立复核与到期，by AI.Coding。
import AppKit
import LocalClipCore

@MainActor final class PinnedClipController {
    static let maxCount = 5

    enum PinOutcome: Equatable {
        case pinned
        case alreadyPinned
        case limitReached
        case hiddenContents
    }

    private final class Entry {
        let id: ClipID
        let window: PinnedClipWindow
        var summary: ClipSummary?
        var generation = UUID()
        var loadTask: Task<Void, Never>?
        var expirationTask: Task<Void, Never>?
        var expirationDeadline: Instant?
        var hasPlacedInitialSize = false
        var actionBusy = false

        init(id: ClipID, window: PinnedClipWindow) {
            self.id = id
            self.window = window
        }
    }

    private let store: any HistoryRepository
    private let clock: any ClipClock
    private let onCopy: (ClipID) async -> PasteOutcome
    private let onPaste: (ClipID) async -> PasteOutcome
    private let onFeedback: (String, Bool) -> Void
    private let sleep: @Sendable (Duration) async throws -> Void

    /// 测试设为 false 使窗口保持隐藏，不触发置前或桌面副作用，by AI.Coding。
    var presentsWindows = true

    private(set) var settings: SettingsSnapshot
    private var entries: [ClipID: Entry] = [:]
    private var pinnedOrder: [ClipID] = []
    private var cascadeStep = 0
    private var subscription: Task<Void, Never>?
    private var revalidationTask: Task<Void, Never>?

    var pinnedIDs: [ClipID] { pinnedOrder }
    var count: Int { pinnedOrder.count }
    var windows: [NSWindow] { pinnedOrder.compactMap { entries[$0]?.window } }

    init(store: any HistoryRepository,
         clock: any ClipClock = SystemClock(),
         initialSettings: SettingsSnapshot = SettingsSnapshot(),
         onCopy: @escaping (ClipID) async -> PasteOutcome,
         onPaste: @escaping (ClipID) async -> PasteOutcome,
         onFeedback: @escaping (String, Bool) -> Void = { _, _ in },
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.store = store
        self.clock = clock
        self.settings = initialSettings
        self.onCopy = onCopy
        self.onPaste = onPaste
        self.onFeedback = onFeedback
        self.sleep = sleep
    }

    func window(for id: ClipID) -> PinnedClipWindow? { entries[id]?.window }
    func summary(for id: ClipID) -> ClipSummary? { entries[id]?.summary }
    func expirationDeadline(for id: ClipID) -> Instant? { entries[id]?.expirationDeadline }

    /// 订阅存储变更与设置事件；不依赖底部面板或历史管理当前列表，by AI.Coding。
    func start(initialSettings: SettingsSnapshot? = nil) {
        if let initialSettings { applySettings(initialSettings, revalidate: false) }
        guard subscription == nil else { return }
        subscription = Task { [weak self] in
            guard let store = self?.store else { return }
            let stream = await store.events()
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                switch event {
                case .changed:
                    self.revalidateAll()
                case .settings:
                    if let updated = try? await self.store.settings() {
                        guard !Task.isCancelled else { return }
                        self.applySettings(updated)
                    }
                case .unavailable:
                    self.revalidateAll()
                case .derived:
                    break
                }
            }
        }
    }

    /// 退出清理：停止事件订阅，取消全部加载与到期任务，清空正文并移除所有窗口，by AI.Coding。
    func stop() {
        subscription?.cancel()
        subscription = nil
        revalidationTask?.cancel()
        revalidationTask = nil
        clearAll()
    }

    /// 按 ClipID 去重，最多同时钉住 5 张卡片；隐藏内容时拒绝钉住，by AI.Coding。
    @discardableResult
    func pin(_ id: ClipID) -> PinOutcome {
        guard !settings.hideContents else {
            onFeedback("已开启隐藏内容，无法钉在屏幕上", true)
            return .hiddenContents
        }
        if let existing = entries[id] {
            if presentsWindows { existing.window.orderFrontRegardless() }
            return .alreadyPinned
        }
        guard entries.count < Self.maxCount else {
            onFeedback("最多同时钉住 \(Self.maxCount) 张卡片，请先关闭其他卡片", true)
            return .limitReached
        }

        let initialRect = nextFrame(size: PinnedClipWindow.defaultTextSize)
        let window = PinnedClipWindow(clipID: id, contentRect: initialRect)
        window.sharingType = settings.excludeFromSharing ? .none : .readOnly
        window.onDismiss = { [weak self] in self?.unpin(id) }
        window.onCopy = { [weak self] in self?.performAction(id: id, action: .copy) }
        window.onPaste = { [weak self] in self?.performAction(id: id, action: .directPaste) }
        window.showLoading()

        let entry = Entry(id: id, window: window)
        entries[id] = entry
        pinnedOrder.append(id)
        if presentsWindows { window.orderFrontRegardless() }
        loadContent(for: id, resizeWindow: true, attempt: 0)
        return .pinned
    }

    /// 取消单条记录的加载与到期计时，清空正文并关闭移除窗口，by AI.Coding。
    func unpin(_ id: ClipID) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        pinnedOrder.removeAll { $0 == id }
        entry.generation = UUID()
        entry.loadTask?.cancel()
        entry.loadTask = nil
        entry.expirationTask?.cancel()
        entry.expirationTask = nil
        entry.expirationDeadline = nil
        entry.window.tearDown()
    }

    /// 隐藏内容或退出时一次性清理全部钉住卡片，by AI.Coding。
    func clearAll() {
        revalidationTask?.cancel()
        revalidationTask = nil
        for id in Array(pinnedOrder) {
            unpin(id)
        }
    }

    /// 实时同步“隐藏内容”“限制共享读取”与保留期限设置，by AI.Coding。
    func applySettings(_ newSettings: SettingsSnapshot, revalidate: Bool = true) {
        let previous = settings
        settings = newSettings
        setSharing(excluded: newSettings.excludeFromSharing)
        if newSettings.hideContents {
            clearAll()
            return
        }
        if revalidate && newSettings.retentionDays != previous.retentionDays {
            revalidateExpirations()
        }
    }

    func setSharing(excluded: Bool) {
        AppDelegate.applySharing(excluded, to: windows)
    }

    /// 修订事件到达后逐条复核元数据、可见性与内容指纹；失效或删除则移除，编辑后刷新正文，by AI.Coding。
    func revalidateAll() {
        guard !pinnedOrder.isEmpty else { return }
        revalidationTask?.cancel()
        let ids = pinnedOrder
        revalidationTask = Task { [weak self] in
            guard let self else { return }
            if let currentSettings = try? await self.store.settings() {
                guard !Task.isCancelled else { return }
                self.applySettings(currentSettings, revalidate: false)
                if currentSettings.hideContents { return }
            }
            for id in ids {
                guard !Task.isCancelled else { return }
                guard self.entries[id] != nil else { continue }
                do {
                    let latest = try await self.store.metadata(id: id, at: self.clock.now())
                    guard !Task.isCancelled, let current = self.entries[id] else { continue }
                    if self.settings.hideContents { self.clearAll(); return }
                    guard Self.isVisible(latest.summary, retentionDays: self.settings.retentionDays, at: self.clock.now()) else {
                        self.unpin(id)
                        continue
                    }
                    if let previous = current.summary {
                        let contentChanged = previous.outputFingerprint != latest.summary.outputFingerprint
                        current.summary = latest.summary
                        current.window.updateHeader(summary: latest.summary)
                        self.scheduleExpiration(for: id)
                        if contentChanged {
                            self.loadContent(for: id, resizeWindow: false, attempt: 0)
                        }
                    } else if current.loadTask == nil {
                        self.loadContent(for: id, resizeWindow: !current.hasPlacedInitialSize, attempt: 0)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled { self.unpin(id) }
                }
            }
        }
    }

    /// 按当前时钟复核每条记录的独立到期状态，唤醒或保留期限缩短后立即生效，by AI.Coding。
    func revalidateExpirations() {
        let now = clock.now()
        for id in Array(pinnedOrder) {
            guard let entry = entries[id], let summary = entry.summary else { continue }
            if !Self.isVisible(summary, retentionDays: settings.retentionDays, at: now) {
                unpin(id)
            } else {
                scheduleExpiration(for: id)
            }
        }
    }

    /// 计算单条记录的独立到期时间戳；永久保留或受保护记录返回 nil，by AI.Coding。
    static func expirationDeadline(for summary: ClipSummary, retentionDays: Int) -> Instant? {
        guard retentionDays > 0, !summary.isProtected else { return nil }
        return summary.retentionAnchor + Int64(retentionDays) * dayMS
    }

    static func isVisible(_ summary: ClipSummary, retentionDays: Int, at now: Instant) -> Bool {
        guard let deadline = expirationDeadline(for: summary, retentionDays: retentionDays) else { return true }
        return now < deadline
    }

    private func loadContent(for id: ClipID, resizeWindow: Bool, attempt: Int) {
        guard let entry = entries[id], !settings.hideContents else { return }
        entry.loadTask?.cancel()
        let generation = UUID()
        entry.generation = generation
        entry.loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let currentSettings = try await self.store.settings()
                try Task.checkCancellation()
                guard self.entries[id]?.generation == generation else { return }
                self.applySettings(currentSettings, revalidate: false)
                if currentSettings.hideContents { return }

                let detail = try await self.store.detail(id: id, at: self.clock.now())
                try Task.checkCancellation()
                guard self.entries[id]?.generation == generation, !self.settings.hideContents else { return }
                guard Self.isVisible(detail.summary, retentionDays: self.settings.retentionDays, at: self.clock.now()) else {
                    self.unpin(id)
                    return
                }

                let previewItems: [QuickPreview.Item]
                let mixedImage: NSImage?
                if detail.payload.fileURLs != nil || detail.summary.kind == .image {
                    previewItems = await QuickPreview.loadItems(detail)
                    mixedImage = nil
                } else if detail.summary.kind == .mixed {
                    previewItems = []
                    let data = await Task.detached(priority: .userInitiated) { RichContent.fullImage(detail.payload) }.value
                    mixedImage = data.flatMap(NSImage.init(data:))
                } else {
                    previewItems = []
                    mixedImage = nil
                }
                try Task.checkCancellation()

                let latest = try await self.store.metadata(id: id, at: self.clock.now())
                let latestSettings = try await self.store.settings()
                try Task.checkCancellation()
                guard let current = self.entries[id], current.generation == generation else { return }
                self.applySettings(latestSettings, revalidate: false)
                if latestSettings.hideContents { return }
                guard Self.isVisible(latest.summary, retentionDays: latestSettings.retentionDays, at: self.clock.now()) else {
                    self.unpin(id)
                    return
                }
                if latest.summary.outputFingerprint != detail.summary.outputFingerprint {
                    guard attempt < 2 else { self.unpin(id); return }
                    self.loadContent(for: id, resizeWindow: resizeWindow, attempt: attempt + 1)
                    return
                }

                var resolved = detail
                resolved.summary = latest.summary
                resolved.categoryIDs = latest.categoryIDs
                resolved.revision = latest.revision
                current.summary = latest.summary
                current.loadTask = nil
                current.window.sharingType = self.settings.excludeFromSharing ? .none : .readOnly
                if resizeWindow && !current.hasPlacedInitialSize {
                    let targetSize = current.window.recommendedSize(for: resolved, previewItems: previewItems)
                    current.window.setFrame(self.resizedFrame(for: current.window.frame, to: targetSize), display: false)
                    current.hasPlacedInitialSize = true
                }
                current.window.display(detail: resolved, previewItems: previewItems, mixedImage: mixedImage)
                self.scheduleExpiration(for: id)
            } catch is CancellationError {
            } catch {
                guard self.entries[id]?.generation == generation else { return }
                self.unpin(id)
            }
        }
    }

    /// 每条钉住记录独立计算并监听到期时间，不依赖主列表当前分页，by AI.Coding。
    private func scheduleExpiration(for id: ClipID) {
        guard let entry = entries[id], let summary = entry.summary else { return }
        entry.expirationTask?.cancel()
        entry.expirationTask = nil
        let deadline = Self.expirationDeadline(for: summary, retentionDays: settings.retentionDays)
        entry.expirationDeadline = deadline
        guard let deadline else { return }
        if deadline - clock.now() <= 0 {
            unpin(id)
            return
        }
        let sleep = self.sleep
        entry.expirationTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                guard let current = self.entries[id], let currentDeadline = current.expirationDeadline else { return }
                let remaining = currentDeadline - self.clock.now()
                if remaining <= 0 {
                    self.unpin(id)
                    return
                }
                let step = min(remaining, dayMS)
                do { try await sleep(.milliseconds(step)) } catch { return }
            }
        }
    }

    private func performAction(id: ClipID, action: PasteAction) {
        guard let entry = entries[id], entry.loadTask == nil, !entry.actionBusy, !settings.hideContents else { return }
        let displayed = entry.summary?.outputFingerprint
        entry.actionBusy = true
        entry.window.setBusy(true)
        Task { [weak self] in
            guard let self else { return }
            defer {
                if self.entries[id] === entry {
                    entry.actionBusy = false
                    entry.window.setBusy(false)
                }
            }
            guard self.entries[id] === entry, entry.loadTask == nil, entry.summary?.outputFingerprint == displayed else { return }
            let outcome = action == .copy ? await self.onCopy(id) : await self.onPaste(id)
            // 只关闭本次输出对应的失效卡片；异步期间可能已取消并重新钉住。
            if self.entries[id] === entry, case .failed(.missingContent) = outcome {
                self.unpin(id)
            }
        }
    }

    private func nextFrame(size: NSSize) -> NSRect {
        let area = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let offset = CGFloat(cascadeStep % Self.maxCount) * 28
        cascadeStep += 1
        let width = min(size.width, max(280, area.width - 40))
        let height = min(size.height, max(190, area.height - 40))
        let x = min(max(area.minX + 20, area.maxX - width - 28 - offset), area.maxX - width - 12)
        let y = max(area.minY + 20, area.maxY - height - 48 - offset)
        return NSRect(x: x, y: y, width: width, height: height)
    }

    private func resizedFrame(for current: NSRect, to size: NSSize) -> NSRect {
        let area = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let width = min(size.width, max(280, area.width - 40))
        let height = min(size.height, max(190, area.height - 40))
        let x = min(max(area.minX + 12, current.minX), area.maxX - width - 12)
        let y = min(max(area.minY + 12, current.maxY - height), area.maxY - height - 12)
        return NSRect(x: x, y: y, width: width, height: height)
    }
}
