// 钉在屏幕上的悬浮卡片静默回归：使用隐藏窗口、临时/假存储与假客户端，无桌面副作用，by AI.Coding。
import AppKit
import Foundation
import Testing
@testable import LocalClipCore
@testable import LocalClipMac

/// 线程安全的可变测试时钟，验证独立到期而不依赖系统时间漂移，by AI.Coding。
private final class PinnedMutableClock: ClipClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Instant
    init(_ initial: Instant) { current = initial }
    func now() -> Instant { lock.withLock { current } }
    func set(_ value: Instant) { lock.withLock { current = value } }
    func advance(by ms: Instant) { lock.withLock { current += ms } }
}

/// 可挂起加载的假存储：验证“隐藏内容”开启时取消在途读取、清空正文且不复活窗口，by AI.Coding。
private actor SuspendingPinnedStore: HistoryRepository {
    private var storedSettings: SettingsSnapshot
    private var records: [ClipID: ClipDetail] = [:]
    private var continuations: [UUID: AsyncStream<HistoryEvent>.Continuation] = [:]
    private var detailGate: CheckedContinuation<Void, Never>?
    private var detailStartedContinuation: CheckedContinuation<Void, Never>?
    private var detailStarted = false
    private(set) var detailCancelled = false
    private(set) var detailCalls = 0
    var suspendNextDetail = false

    init(settings: SettingsSnapshot = SettingsSnapshot()) {
        storedSettings = settings
    }

    func put(_ detail: ClipDetail) {
        records[detail.summary.id] = detail
    }

    func setSuspendNextDetail(_ value: Bool) {
        suspendNextDetail = value
        detailStarted = false
    }

    func waitForDetailStart() async {
        if detailStarted { return }
        await withCheckedContinuation { detailStartedContinuation = $0 }
    }

    func releaseDetail() {
        detailGate?.resume()
        detailGate = nil
    }

    func emit(_ event: HistoryEvent) {
        for continuation in continuations.values { continuation.yield(event) }
    }

    func setSettings(_ value: SettingsSnapshot, notify: Bool = true) {
        storedSettings = value
        if notify { emit(.settings(value.revision)) }
    }

    func ingest(_ snapshot: ClipboardSnapshot, at: Instant) async throws -> IngestResult { .skipped(.unsupported) }
    func search(_ request: SearchRequest) async throws -> SearchPage { .init(queryID: request.queryID, revision: 0, items: [], next: nil) }
    func detail(id: ClipID, at: Instant) async throws -> ClipDetail {
        detailCalls += 1
        if suspendNextDetail {
            suspendNextDetail = false
            detailStarted = true
            detailStartedContinuation?.resume()
            detailStartedContinuation = nil
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    detailGate = continuation
                }
            } onCancel: {
                Task { await self.markDetailCancelled() }
            }
            if Task.isCancelled { throw CancellationError() }
        }
        guard let value = records[id] else { throw StoreError.notFound }
        return value
    }

    private func markDetailCancelled() {
        detailCancelled = true
        detailGate?.resume()
        detailGate = nil
    }

    func metadata(id: ClipID, at: Instant) async throws -> ClipMetadata {
        guard let value = records[id] else { throw StoreError.notFound }
        return ClipMetadata(summary: value.summary, categoryIDs: value.categoryIDs, hasTextRepresentations: value.payload.plainText != nil, revision: value.revision)
    }

    func loadPayload(id: ClipID, at: Instant) async throws -> ClipboardPayload {
        guard let value = records[id] else { throw StoreError.notFound }
        return value.payload
    }

    func settings() async throws -> SettingsSnapshot { storedSettings }
    func preview(_ change: HistoryChange) async throws -> ChangePreview { throw StoreError.unavailable }
    func apply(_ token: UUID) async throws -> ChangeResult { throw StoreError.unavailable }
    func expire(at: Instant) async throws -> ChangeResult { .init(removed: 0, reclaimedBytes: 0, revision: 0) }
    func usage() async throws -> StorageUsage { .init(measuredTotal: 0, favoritePayload: 0, normalPayload: 0, common: 0, pending: 0, temporary: 0) }
    func canCapture() async throws -> Bool { true }
    func updateCaptureSettings(_ settings: SettingsSnapshot) async throws -> SettingsSnapshot {
        storedSettings = settings
        emit(.settings(settings.revision))
        return settings
    }
    func events() async -> AsyncStream<HistoryEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            continuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id) }
            }
        }
    }
    private func removeContinuation(_ id: UUID) { continuations.removeValue(forKey: id) }
    func recover() async throws -> RecoveryReport { .init(revision: 0, pendingBytes: 0) }
}

/// 可切换前台目标的假应用客户端，验证钉住窗口粘贴前重新捕获当前前台应用，by AI.Coding。
@MainActor private final class SwitchingTargetApplications: ApplicationClient {
    var permitted = true
    var current: TargetToken?
    var pasteTargets: [TargetToken] = []
    var pasteFailureReason: String? { nil }
    func requestPastePermission() {}
    func target() -> TargetToken? { current }
    func pasteTargetKind(_ target: TargetToken) -> PasteTargetKind { .text }
    func isAlive(_ target: TargetToken) -> Bool { true }
    func isFrontmost(_ target: TargetToken) -> Bool { current == target }
    func activate(_ target: TargetToken) -> Bool { current == target }
    func restorePasteFocus(_ target: TargetToken) -> Bool { current == target }
    func isPasteFocusReady(_ target: TargetToken) -> Bool { current == target }
    func sendPaste(_ target: TargetToken, ifClipboardUnchanged stillValid: () -> Bool) -> Bool {
        guard stillValid(), permitted, current == target else { return false }
        pasteTargets.append(target)
        return true
    }
}

@MainActor private final class VisiblePinnedProbeWindow: NSWindow {
    override var isVisible: Bool { true }
}

@MainActor struct PinnedClipTests {
    private func wait(_ predicate: () -> Bool, timeout: Duration = .seconds(5)) async throws {
        let deadline = ContinuousClock.now + timeout
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(predicate())
    }

    private func insertText(_ text: String, into store: HistoryStore, at timestamp: Instant) async throws -> ClipID {
        let payload = ClipboardPayload([.init([.init(SupportedType.string, Data(text.utf8))], plainText: text)])
        guard case .inserted(let id) = try await store.ingest(.init(payload: payload), at: timestamp) else {
            throw StoreError.ioFailure
        }
        return id
    }

    /// 按 ClipID 去重、上限 5 个、窗口属性符合非激活浮动面板规范且保持隐藏，by AI.Coding。
    @Test func deduplicatesAndEnforcesMaxFiveLimit() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let now = SystemClock().now()
        var ids: [ClipID] = []
        for index in 0..<6 {
            ids.append(try await insertText("pinned-item-\(index)", into: store, at: now + Int64(index)))
        }

        var feedbacks: [(String, Bool)] = []
        let controller = PinnedClipController(
            store: store,
            onCopy: { _ in .copied },
            onPaste: { _ in .commandSent },
            onFeedback: { feedbacks.append(($0, $1)) }
        )
        controller.presentsWindows = false
        defer { controller.stop() }

        for index in 0..<5 {
            #expect(controller.pin(ids[index]) == .pinned)
        }
        #expect(controller.count == 5)
        #expect(controller.pin(ids[0]) == .alreadyPinned)
        #expect(controller.count == 5)
        #expect(controller.pin(ids[5]) == .limitReached)
        #expect(controller.count == 5)
        #expect(feedbacks.last?.0.contains("5") == true && feedbacks.last?.1 == true)

        let firstWindow = try #require(controller.window(for: ids[0]))
        #expect(firstWindow.styleMask.contains(.nonactivatingPanel))
        #expect(firstWindow.styleMask.contains(.resizable))
        #expect(firstWindow.level == .floating)
        #expect(firstWindow.collectionBehavior == [.canJoinAllSpaces, .fullScreenAuxiliary])
        #expect(!firstWindow.hidesOnDeactivate)
        #expect(!firstWindow.isVisible)

        try await wait { controller.window(for: ids[0])?.displayedText == "pinned-item-0" }
        // 关闭一张后，第 6 条可以正常钉住。
        firstWindow.close()
        #expect(controller.count == 4)
        #expect(controller.window(for: ids[0]) == nil)
        #expect(controller.pin(ids[5]) == .pinned)
        #expect(controller.count == 5)
        try await wait { controller.window(for: ids[5])?.displayedText == "pinned-item-5" }
    }

    /// 复用文本高亮、ImageScrollView（含多图切换）与文件 QuickLook/代码预览，by AI.Coding。
    @Test func rendersTextImageAndFileContent() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try HistoryStore(location: root.appendingPathComponent("Store"))
        let now = SystemClock().now()

        let textID = try await insertText("let answer = 42", into: store, at: now)
        let png1 = try ImageFixtures.image(width: 24, height: 18)
        let png2 = try ImageFixtures.image(width: 32, height: 20)
        let imagePayload = ClipboardPayload([
            .init([.init(SupportedType.png, png1)]),
            .init([.init(SupportedType.png, png2)])
        ])
        guard case .inserted(let imageID) = try await store.ingest(.init(payload: imagePayload), at: now + 1) else {
            Issue.record("插入多图失败"); return
        }
        let binaryFile = root.appendingPathComponent("sample.bin")
        try Data([0, 1, 2, 0, 3]).write(to: binaryFile)
        let codeFile = root.appendingPathComponent("demo.py")
        try Data("print('pinned')\n".utf8).write(to: codeFile)
        guard case .inserted(let binID) = try await store.ingest(.init(payload: .init([.init([.init(SupportedType.fileURL, Data(binaryFile.absoluteString.utf8))])])), at: now + 2),
              case .inserted(let codeID) = try await store.ingest(.init(payload: .init([.init([.init(SupportedType.fileURL, Data(codeFile.absoluteString.utf8))])])), at: now + 3) else {
            Issue.record("插入文件失败"); return
        }

        let controller = PinnedClipController(store: store, onCopy: { _ in .copied }, onPaste: { _ in .commandSent })
        controller.presentsWindows = false
        defer { controller.stop() }

        #expect(controller.pin(textID) == .pinned)
        #expect(controller.pin(imageID) == .pinned)
        #expect(controller.pin(binID) == .pinned)
        #expect(controller.pin(codeID) == .pinned)

        try await wait {
            controller.window(for: textID)?.contentMode == .text
                && controller.window(for: imageID)?.contentMode == .image
                && controller.window(for: binID)?.contentMode == .quickLook
                && controller.window(for: codeID)?.contentMode == .fileText
        }

        let textWindow = try #require(controller.window(for: textID))
        #expect(textWindow.displayedText == "let answer = 42")

        let imageWindow = try #require(controller.window(for: imageID))
        #expect(imageWindow.usesImageScrollView)
        #expect(imageWindow.itemCount == 2)
        #expect(imageWindow.currentItemIndex == 0)
        imageWindow.showNextItem()
        #expect(imageWindow.currentItemIndex == 1)
        imageWindow.showPreviousItem()
        #expect(imageWindow.currentItemIndex == 0)

        let codeWindow = try #require(controller.window(for: codeID))
        #expect(codeWindow.displayedText == "print('pinned')\n")
    }

    /// 浮窗翻页仍输出整条记录；最小尺寸、长文件名与多项目数均使用隐藏窗口验证。
    @Test(arguments: [1, 3, 32]) func filePagesKeepWholeRecordActions(_ count: Int) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root.appendingPathComponent("Store"))
        let urls = (0..<count).map { root.appendingPathComponent("\($0)-" + String(repeating: "long-file-", count: 12) + ".txt") }
        let payload = ClipboardPayload(urls.map { .init([.init(SupportedType.fileURL, Data($0.absoluteString.utf8))]) })
        let now = SystemClock().now()
        guard case .inserted(let id) = try await store.ingest(.init(payload: payload), at: now) else {
            Issue.record("未写入文件夹具"); return
        }
        let detail = try await store.detail(id: id, at: now)
        let window = PinnedClipWindow(clipID: id, contentRect: .init(x: 0, y: 0, width: 280, height: 190))
        defer { window.tearDown() }
        let output = try OutputComposer.combine([detail.payload], format: .original)
        var copies: [Int] = [], pastes: [Int] = []
        window.onCopy = { copies.append(output.items.count) }
        window.onPaste = { pastes.append(output.items.count) }
        window.display(detail: detail, previewItems: urls.map { .file($0, hasSavedCopy: false, imageFallback: nil) }, mixedImage: nil)
        let scope = count > 1 ? "整条，记录含 \(count) 项" : ""
        func buttons(_ view: NSView) -> [NSButton] { (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons) }
        let actions = buttons(try #require(window.contentView))
        #expect(actions.contains { $0.accessibilityLabel() == "复制" + scope })
        #expect(actions.contains { $0.accessibilityLabel() == "粘贴" + scope })
        for index in 0..<count {
            if count > 1 { #expect(window.titleText.hasPrefix("预览 \(index + 1)/\(count) · ")) }
            window.performCopyAction(); window.performPasteAction(); window.showNextItem()
        }
        #expect(copies == Array(repeating: count, count: count) && pastes == copies)
        #expect(!window.isVisible)
    }

    /// 修订事件驱动逐条复核：重命名更新标题、编辑刷新正文、删除后清空并关闭窗口，by AI.Coding。
    @Test func revisionEventsRefreshEditedRenamedAndCloseDeleted() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let now = SystemClock().now()
        let id = try await insertText("before-edit", into: store, at: now)

        let controller = PinnedClipController(store: store, onCopy: { _ in .copied }, onPaste: { _ in .commandSent })
        controller.presentsWindows = false
        controller.start()
        defer { controller.stop() }

        #expect(controller.pin(id) == .pinned)
        try await wait { controller.window(for: id)?.displayedText == "before-edit" }
        let window = try #require(controller.window(for: id))
        let originalFingerprint = try #require(controller.summary(for: id)?.contentFingerprint)

        // 重命名：保留正文与窗口，仅刷新标题。
        try await store.renameClip(id: id, title: "自定义卡片标题")
        try await wait { window.titleText == "自定义卡片标题" }
        #expect(controller.count == 1)

        // 编辑正文：指纹变化后重新加载并刷新正文。
        try await store.updateText(id: id, text: "after-edit-content", expectedFingerprint: originalFingerprint)
        try await wait { window.displayedText == "after-edit-content" }
        #expect(controller.count == 1)

        // 删除记录：取消加载、清空正文、移除窗口。
        let preview = try await store.preview(.delete([id]))
        _ = try await store.apply(preview.token)
        try await wait { controller.count == 0 }
        #expect(window.displayedText == nil)
        #expect(window.contentMode == .empty)
    }

    /// 每条钉住记录独立计算到期时间：先到期的自动关闭，未到期与受保护收藏继续保留，by AI.Coding。
    @Test func independentExpirationClosesOnlyExpiredRecords() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var initialSettings = SettingsSnapshot()
        initialSettings.retentionDays = 1
        let store = try HistoryStore(location: root, initialSettings: initialSettings)
        let baseNow: Instant = 2_000_000_000_000
        let clock = PinnedMutableClock(baseNow)

        // soonID 距离到期仅剩 50ms；laterID 还有 1 天；favID 虽超期但受收藏保护。
        let soonID = try await insertText("expires-soon", into: store, at: baseNow - dayMS + 50)
        let laterID = try await insertText("expires-later", into: store, at: baseNow)
        let favID = try await insertText("favorite-protected", into: store, at: baseNow - dayMS - 1_000)
        let favPreview = try await store.preview(.favorite(favID, true))
        _ = try await store.apply(favPreview.token)

        let controller = PinnedClipController(
            store: store,
            clock: clock,
            initialSettings: initialSettings,
            onCopy: { _ in .copied },
            onPaste: { _ in .commandSent }
        )
        controller.presentsWindows = false
        controller.start(initialSettings: initialSettings)
        defer { controller.stop() }

        #expect(controller.pin(soonID) == .pinned)
        #expect(controller.pin(laterID) == .pinned)
        #expect(controller.pin(favID) == .pinned)
        try await wait {
            controller.window(for: soonID)?.displayedText == "expires-soon"
                && controller.window(for: laterID)?.displayedText == "expires-later"
                && controller.window(for: favID)?.displayedText == "favorite-protected"
        }
        #expect(controller.expirationDeadline(for: soonID) == baseNow + 50)
        #expect(controller.expirationDeadline(for: laterID) == baseNow + dayMS)
        #expect(controller.expirationDeadline(for: favID) == nil)

        // 推进时钟 80ms：soonID 独立到期计时器触发并关闭，其余两条不受影响。
        clock.advance(by: 80)
        try await wait { controller.window(for: soonID) == nil }
        #expect(controller.window(for: laterID) != nil)
        #expect(controller.window(for: favID) != nil)

        // 推进时钟超过 laterID 期限并复核：laterID 关闭，受保护的 favID 仍保留。
        clock.set(baseNow + dayMS + 10)
        controller.revalidateExpirations()
        #expect(controller.window(for: laterID) == nil)
        #expect(controller.window(for: favID) != nil)

        // 取消收藏保护后，变更事件触发复核并立即关闭已超期的 favID。
        let unfav = try await store.preview(.favorite(favID, false))
        _ = try await store.apply(unfav.token)
        try await wait { controller.count == 0 }
    }

    /// 隐藏内容开启时立即取消在途加载、清空正文、移除窗口，并阻止新钉住，by AI.Coding。
    @Test func hideContentsCancelsInFlightLoadClearsBodyAndBlocksPin() async throws {
        _ = NSApplication.shared
        let now = SystemClock().now()
        let payload = ClipboardPayload([.init([.init(SupportedType.string, Data("secret-text".utf8))], plainText: "secret-text")])
        let summary = ClipSummary(
            id: "secret-1", firstCopiedAt: now, lastCopiedAt: now, copyCount: 1,
            kind: .text, isFavorite: false, isProtected: false, source: .unknown,
            preview: "secret-text", context: "secret-text", title: nil, contentFingerprint: payload.fingerprint
        )
        let detail = ClipDetail(summary: summary, payload: payload, revision: 1)

        let fakeStore = SuspendingPinnedStore()
        await fakeStore.put(detail)
        await fakeStore.setSuspendNextDetail(true)

        let controller = PinnedClipController(store: fakeStore, onCopy: { _ in .copied }, onPaste: { _ in .commandSent })
        controller.presentsWindows = false
        controller.start()
        defer { controller.stop() }

        #expect(controller.pin("secret-1") == .pinned)
        let loadingWindow = try #require(controller.window(for: "secret-1"))
        await fakeStore.waitForDetailStart()

        // 在 detail 挂起期间开启“隐藏内容”。
        var hidden = SettingsSnapshot()
        hidden.hideContents = true
        hidden.revision = 1
        await fakeStore.setSettings(hidden)
        try await wait { controller.count == 0 }
        // 取消回调异步标记；并行负载下按超时轮询，不假设即时可见，by AI.Coding。
        let cancelDeadline = ContinuousClock.now + .seconds(5)
        while !(await fakeStore.detailCancelled), ContinuousClock.now < cancelDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await fakeStore.detailCancelled)
        #expect(!loadingWindow.hasDisplayedContent)
        #expect(loadingWindow.contentMode == .empty)

        // 放行旧挂起请求后，不得复活窗口或正文。
        await fakeStore.releaseDetail()
        try await Task.sleep(for: .milliseconds(30))
        #expect(controller.count == 0)
        #expect(loadingWindow.displayedText == nil)
        #expect(controller.pin("secret-1") == .hiddenContents)

        // 恢复显示后再钉住，完整渲染正文，随后再次开启隐藏内容应清空并移除。
        var visible = SettingsSnapshot()
        visible.hideContents = false
        visible.revision = 2
        await fakeStore.setSettings(visible)
        try await wait { !controller.settings.hideContents }
        #expect(controller.pin("secret-1") == .pinned)
        try await wait { controller.window(for: "secret-1")?.displayedText == "secret-text" }
        let shownWindow = try #require(controller.window(for: "secret-1"))

        hidden.revision = 3
        await fakeStore.setSettings(hidden)
        try await wait { controller.count == 0 }
        #expect(shownWindow.displayedText == nil)
        #expect(shownWindow.contentMode == .empty)
    }

    /// “限制共享读取”变化实时作用于所有已钉住窗口，by AI.Coding。
    @Test func sharingSettingUpdatesPinnedWindowsInRealTime() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let now = SystemClock().now()
        let id1 = try await insertText("share-1", into: store, at: now)
        let id2 = try await insertText("share-2", into: store, at: now + 1)

        let controller = PinnedClipController(store: store, onCopy: { _ in .copied }, onPaste: { _ in .commandSent })
        controller.presentsWindows = false
        controller.start()
        defer { controller.stop() }

        #expect(controller.pin(id1) == .pinned)
        #expect(controller.pin(id2) == .pinned)
        try await wait { controller.window(for: id1)?.hasDisplayedContent == true && controller.window(for: id2)?.hasDisplayedContent == true }
        #expect(controller.windows.allSatisfy { $0.sharingType == .readOnly })

        var next = try await store.settings()
        next.excludeFromSharing = true
        _ = try await store.updateCaptureSettings(next)
        try await wait { controller.windows.allSatisfy { $0.sharingType == .none } }

        AppDelegate.applySharing(false, to: controller.windows)
        #expect(controller.windows.allSatisfy { $0.sharingType == .readOnly })
    }

    /// 窗口内复制、粘贴到当前前台应用（粘贴前重新捕获目标）与关闭操作闭环，by AI.Coding。
    @Test func windowActionsCopyPasteWithRefreshedTargetAndClose() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let now = SystemClock().now()
        let id = try await insertText("action-payload", into: store, at: now)

        let raw = RawBoard()
        let board = MacPasteboardClient(access: raw)
        let apps = SwitchingTargetApplications()
        let capture = CaptureCoordinator(board: board, store: store)
        let paste = PasteCoordinator(board: board, applications: apps, store: store, capture: capture)

        let targetA = TargetToken(pid: 101, bundleID: "local.app.a", launchedAt: 10)
        let targetB = TargetToken(pid: 202, bundleID: "local.app.b", launchedAt: 20)
        apps.current = targetA

        var copyResults: [PasteResult] = []
        var pasteResults: [PasteResult] = []
        let controller = PinnedClipController(
            store: store,
            onCopy: { clipID in
                let outcome = await paste.performOutcome(.init(ids: [clipID], format: .original, action: .copy))
                copyResults.append(outcome.result)
                return outcome
            },
            onPaste: { clipID in
                // 参照 pasteQueueNext：粘贴前重新读取当前前台应用作为目标。
                let target = apps.target()
                let outcome = await paste.performOutcome(.init(ids: [clipID], format: .original, action: .directPaste, target: target))
                pasteResults.append(outcome.result)
                return outcome
            }
        )
        controller.presentsWindows = false
        defer { controller.stop() }

        #expect(controller.pin(id) == .pinned)
        try await wait { controller.window(for: id)?.displayedText == "action-payload" }
        let window = try #require(controller.window(for: id))

        // 复制：仅写入剪贴板，不发送粘贴。
        window.performCopyAction()
        try await wait { copyResults.count == 1 }
        #expect(copyResults.first == .copied)
        #expect(apps.pasteTargets.isEmpty)
        #expect(raw.items.first?[SupportedType.string].flatMap { String(data: $0, encoding: .utf8) } == "action-payload")

        // 切换前台应用后点击粘贴：必须重新捕获 targetB 而非沿用钉住时的 targetA。
        apps.current = targetB
        window.performPasteAction()
        try await wait { pasteResults.count == 1 }
        #expect(pasteResults.first == .commandSent)
        #expect(apps.pasteTargets == [targetB])

        // 关闭按钮移除窗口并清空正文。
        window.performCloseAction()
        #expect(controller.count == 0)
        #expect(window.contentMode == .empty)
    }

    /// 显示文字相同的普通失败也保留卡片，只有明确的失效结果移除它，by AI.Coding。
    @Test func pinnedActionsCloseOnlyForMissingHistory() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let id = try await insertText("pin", into: store, at: SystemClock().now())
        let missing = PasteOutcome.failed(.missingContent)
        let generic = PasteOutcome.failed(.other("内容已删除或到期，请重新选择"))
        #expect(missing.result == generic.result)

        var copies = 0
        let controller = PinnedClipController(store: store, onCopy: { _ in copies += 1; return generic }, onPaste: { _ in missing })
        controller.presentsWindows = false
        defer { controller.stop() }
        #expect(controller.pin(id) == .pinned)
        try await wait { controller.window(for: id)?.displayedText == "pin" }
        let window = try #require(controller.window(for: id))
        window.performCopyAction()
        try await wait { copies == 1 }
        #expect(controller.pinnedIDs == [id])
        window.performPasteAction()
        try await wait { controller.pinnedIDs.isEmpty }
        #expect(window.contentMode == .empty)
    }

    /// ownsHistoryWindow 排除钉住窗口及其子窗；stop 退出清理彻底移除所有窗口与正文，by AI.Coding。
    @Test func ownsHistoryWindowExcludesPinnedWindowAndStopCleansUp() async throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 120, height: 120)
        let panel = NSPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        let pinned = PinnedClipWindow(clipID: "clip-1", contentRect: frame)
        let child = VisiblePinnedProbeWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        pinned.addChildWindow(child, ordered: .above)
        defer {
            pinned.removeChildWindow(child)
            pinned.tearDown()
        }

        // 即使详情/筛选/分类/内容编辑器打开，钉住窗口及其子窗都不归历史面板所有。
        #expect(!AppDelegate.ownsHistoryWindow(
            pinned, panel: panel, settings: nil, feedback: nil,
            showingDetail: true, showingCategoryEditor: true, showingFilters: true, showingContentEditor: true
        ))
        #expect(!AppDelegate.ownsHistoryWindow(
            child, panel: panel, settings: nil, feedback: nil,
            showingDetail: true, showingCategoryEditor: true, showingFilters: true, showingContentEditor: true
        ))
        let genericPinned = VisiblePinnedProbeWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        #expect(!AppDelegate.ownsHistoryWindow(
            genericPinned, panel: panel, settings: nil, feedback: nil,
            showingDetail: true, showingCategoryEditor: false, showingFilters: false,
            pinned: [genericPinned]
        ))

        // 退出清理测试。
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let id = try await insertText("cleanup-check", into: store, at: SystemClock().now())
        let controller = PinnedClipController(store: store, onCopy: { _ in .copied }, onPaste: { _ in .commandSent })
        controller.presentsWindows = false
        controller.start()
        #expect(controller.pin(id) == .pinned)
        try await wait { controller.window(for: id)?.displayedText == "cleanup-check" }
        let createdWindow = try #require(controller.window(for: id))
        controller.stop()
        #expect(controller.count == 0)
        #expect(createdWindow.displayedText == nil)
        #expect(createdWindow.contentMode == .empty)
    }

    /// 预览窗口内“钉住”按钮触发回调且不占用空格；ViewModel.pinClip 遵守隐藏内容设置，by AI.Coding。
    @Test func quickPreviewPinButtonAndViewModelPinRespectHideContents() async throws {
        _ = NSApplication.shared
        let preview = QuickPreview()
        var pinnedFromPreview: [ClipID] = []
        preview.onPin = { pinnedFromPreview.append($0) }
        preview.configureForPinTesting(clipID: nil)
        #expect(preview.pinButtonHiddenForTesting)
        preview.configureForPinTesting(clipID: "clip-preview")
        #expect(!preview.pinButtonHiddenForTesting)
        preview.pinCurrentItem()
        #expect(pinnedFromPreview == ["clip-preview"])
        #expect(!preview.isVisible)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let board = MacPasteboardClient(access: RawBoard())
        let capture = CaptureCoordinator(board: board, store: store)
        let model = HistoryViewModel(
            store: store,
            capture: capture,
            paste: PasteCoordinator(board: board, applications: FakeApplications(), store: store, capture: capture),
            derived: DerivedContentService(store: store)
        )
        var forwarded: [ClipID] = []
        model.pinToScreen = { forwarded.append($0) }
        model.pinClip("clip-visible")
        #expect(forwarded == ["clip-visible"])

        // 走实际保存路径，Release 下也验证隐藏内容后不能再钉住，by AI.Coding。
        try await model.start()
        capture.stop()
        model.updateSettings { $0.hideContents = true }
        try await wait { model.settings.hideContents }
        try #require(model.settings.hideContents)
        model.pinClip("clip-hidden")
        #expect(forwarded == ["clip-visible"])
    }

    /// 钉住窗口成为 key 时支持 Esc 与 ⌘W 关闭，同时不干扰文字选择、⌘C 复制或输入法组字，by AI.Coding。
    @Test func pinnedWindowKeyboardDismissalPreservesSelectionAndCopy() async throws {
        _ = NSApplication.shared
        let window = PinnedClipWindow(clipID: "key-clip", contentRect: NSRect(x: 0, y: 0, width: 320, height: 220))
        defer { window.tearDown() }
        var dismissals = 0
        window.onDismiss = { dismissals += 1 }

        func keyEvent(code: UInt16, flags: NSEvent.ModifierFlags, chars: String) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: chars,
                charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code
            ))
        }

        // cancelOperation、Esc keyDown/sendEvent 均走 onDismiss。
        window.cancelOperation(nil)
        #expect(dismissals == 1)
        window.keyDown(with: try keyEvent(code: 53, flags: [], chars: "\u{1b}"))
        #expect(dismissals == 2)
        window.sendEvent(try keyEvent(code: 53, flags: [], chars: "\u{1b}"))
        #expect(dismissals == 3)

        // performClose、⌘W performKeyEquivalent/keyDown 与主菜单关闭命令均走 onDismiss。
        window.performClose(nil)
        #expect(dismissals == 4)
        #expect(window.performKeyEquivalent(with: try keyEvent(code: 13, flags: .command, chars: "w")))
        #expect(dismissals == 5)
        window.keyDown(with: try keyEvent(code: 13, flags: .command, chars: "w"))
        #expect(dismissals == 6)
        let menu = AppDelegate().makeMainMenu()
        let closeItem = try #require(menu.items.compactMap(\.submenu).flatMap(\.items).first { $0.keyEquivalent == "w" })
        #expect(NSApp.sendAction(try #require(closeItem.action), to: window, from: closeItem))
        #expect(dismissals == 7)

        // 嵌入可选择的文本视图：⌘C 复制与 ⇧→ 选区扩展不得误关窗口，选区保持完好。
        let scroll = CodeTextView.make(text: "hello pinned world", editable: false)
        let textView = try #require(scroll.documentView as? NSTextView)
        window.contentView = scroll
        #expect(window.makeFirstResponder(textView))
        textView.setSelectedRange(NSRange(location: 0, length: 5))
        #expect(!window.performKeyEquivalent(with: try keyEvent(code: 8, flags: .command, chars: "c")))
        window.sendEvent(try keyEvent(code: 124, flags: .shift, chars: ""))
        #expect(dismissals == 7)
        #expect(textView.selectedRange().length >= 5)

        // 文本视图处于输入法组字态时，Esc 与 ⌘W 交还输入法，不误关闭窗口。
        final class MarkedTextView: NSTextView {
            var marked = false
            override func hasMarkedText() -> Bool { marked }
        }
        let imeView = MarkedTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 40))
        imeView.marked = true
        window.contentView = imeView
        #expect(window.makeFirstResponder(imeView))
        #expect(!window.performKeyEquivalent(with: try keyEvent(code: 13, flags: .command, chars: "w")))
        window.sendEvent(try keyEvent(code: 53, flags: [], chars: "\u{1b}"))
        #expect(dismissals == 7)
    }

    /// 底部面板与钉住卡片共用 HistoryViewModel.notifyPasteResult：保留面板原有静默规则，同时覆盖复制反馈与 smartPasteNotice，by AI.Coding。
    @Test func notifyPasteResultSharesFeedbackRulesAcrossPanelAndPinned() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var settings = SettingsSnapshot()
        settings.smartCodeFilePaste = true; settings.smartPasteEditorBundleIDs = ["local.target"]
        let store = try HistoryStore(location: root.appendingPathComponent("Store"), initialSettings: settings)
        let raw = RawBoard()
        let board = MacPasteboardClient(access: raw)
        let apps = FakeApplications()
        apps.targetKind = .text
        let capture = CaptureCoordinator(board: board, store: store)
        let paste = PasteCoordinator(board: board, applications: apps, store: store, capture: capture)
        let model = HistoryViewModel(store: store, capture: capture, paste: paste, derived: DerivedContentService(store: store))

        var feedbacks: [(String, Bool)] = []
        model.showPasteFeedback = { feedbacks.append(($0, $1)) }

        // 底部面板默认（includeCopy: false）：仅回退与失败弹气泡，复制与粘贴成功不弹。
        model.notifyPasteResult(.copied)
        model.notifyPasteResult(.filesCopied("已复制 2 个文件"))
        model.notifyPasteResult(.commandSent)
        #expect(feedbacks.isEmpty)
        model.notifyPasteResult(.fallback("请选择目标应用后粘贴"))
        model.notifyPasteResult(.failed("复制失败，请重试"))
        #expect(feedbacks.count == 2)
        #expect(feedbacks[0].0 == PasteResult.fallback("请选择目标应用后粘贴").message && feedbacks[0].1 == false)
        #expect(feedbacks[1].0 == "复制失败，请重试" && feedbacks[1].1 == true)

        // 钉住卡片（includeCopy: true）：复制与文件复制同样弹非失败气泡，粘贴成功保持静默，且不污染面板 message。
        feedbacks.removeAll()
        model.message = ""
        model.notifyPasteResult(.copied, includeCopy: true)
        model.notifyPasteResult(.filesCopied("已复制 2 个文件"), includeCopy: true)
        model.notifyPasteResult(.commandSent, includeCopy: true)
        #expect(feedbacks.count == 2)
        #expect(feedbacks[0].0 == PasteResult.copied.message && feedbacks[0].1 == false)
        #expect(feedbacks[1].0 == "已复制 2 个文件" && feedbacks[1].1 == false)
        #expect(model.message.isEmpty)

        // 触发真实 smartPasteNotice（非 UTF-8 代码文件回退原文件）：两种入口均附加降级原因并标为失败。
        let binaryCode = root.appendingPathComponent("binary.kt")
        try Data([0, 1]).write(to: binaryCode)
        guard case .inserted(let id) = try await store.ingest(.init(payload: .init([.init([.init(SupportedType.fileURL, Data(binaryCode.absoluteString.utf8))])])), at: SystemClock().now()) else {
            Issue.record("插入测试代码文件失败"); return
        }
        let result = await paste.perform(.init(ids: [id], action: .directPaste, target: apps.remembered))
        #expect(result == .commandSent)
        let notice = try #require(paste.smartPasteNotice)

        feedbacks.removeAll()
        model.notifyPasteResult(result)
        model.notifyPasteResult(result, includeCopy: true)
        #expect(feedbacks.count == 2)
        for item in feedbacks {
            #expect(item.0 == result.message + "；" + notice)
            #expect(item.1 == true)
        }
    }
}
