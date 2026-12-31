// 快速切换浮层静默回归：覆盖切换、直选、松开判定、松开过快、⌘多选点击顺序、预览、定位降级、安全输入与窗口归属，by AI.Coding。
import AppKit
import Carbon
import Foundation
import ImageIO
import Testing
@testable import LocalClipCore
@testable import LocalClipMac

@MainActor private final class FakeQuickSwitcherPreview: ClipPreviewPresenting {
    var isVisible = false
    var shownItems: [QuickPreview.Item] = []
    var shownClipID: ClipID?
    weak var shownParent: NSWindow?
    var excludedFromSharing = false
    var closeCount = 0
    var fakeWindow: NSWindow?

    var previewWindow: NSWindow? { fakeWindow }

    func show(_ values: [QuickPreview.Item], parent: NSWindow?, excludeFromSharing: Bool) {
        show(values, clipID: nil, parent: parent, excludeFromSharing: excludeFromSharing)
    }

    func show(_ values: [QuickPreview.Item], clipID: ClipID?, parent: NSWindow?, excludeFromSharing: Bool) {
        shownItems = values
        shownClipID = clipID
        shownParent = parent
        excludedFromSharing = excludeFromSharing
        isVisible = true
    }

    func close() {
        closeCount += 1
        isVisible = false
    }

    func setSharing(excluded: Bool) {
        excludedFromSharing = excluded
    }
}

@MainActor private final class QuickSwitcherFakePasteboard: PasteboardClient {
    var changeCount = 0
    var lastPayload: ClipboardPayload?
    var lastReceipt: WriteReceipt?

    func capture(after: Int, policy: SettingsSnapshot) -> CaptureOutcome { .noChange }

    func write(_ payload: ClipboardPayload, fingerprint: String) -> WriteReceipt {
        changeCount += 1
        lastPayload = payload
        let receipt = WriteReceipt(count: changeCount, fingerprint: fingerprint, successful: true)
        lastReceipt = receipt
        return receipt
    }

    func matches(_ receipt: WriteReceipt) -> Bool {
        lastReceipt == receipt && changeCount == receipt.count
    }
}

@MainActor private final class QuickSwitcherFakeApplications: ApplicationClient {
    var permitted = true
    var pasteFailureReason: String? = nil
    var currentTarget = TargetToken(pid: 4242, bundleID: "local.fixture.editor", launchedAt: 1000)
    var sentTargets: [TargetToken] = []

    func requestPastePermission() {}
    func target() -> TargetToken? { currentTarget }
    func pasteTargetKind(_ target: TargetToken) -> PasteTargetKind { .text }
    func isAlive(_ target: TargetToken) -> Bool { target == currentTarget }
    func isFrontmost(_ target: TargetToken) -> Bool { target == currentTarget }
    func activate(_ target: TargetToken) -> Bool { target == currentTarget }
    func restorePasteFocus(_ target: TargetToken) -> Bool { target == currentTarget }
    func isPasteFocusReady(_ target: TargetToken) -> Bool { target == currentTarget }
    func sendPaste(_ target: TargetToken, ifClipboardUnchanged stillValid: () -> Bool) -> Bool {
        guard permitted, stillValid(), target == currentTarget else { return false }
        sentTargets.append(target)
        return true
    }
}

@MainActor private final class VisibleSwitcherProbeWindow: NSWindow {
    override var isVisible: Bool { true }
}

@MainActor struct QuickSwitcherTests {
    /// ⌃⌘V：controlKey (4096) | cmdKey (256) = 4352, keyCode 9 = V
    private let ctrlCmdV = Shortcut(keyCode: 9, modifiers: UInt32(controlKey | cmdKey))

    private func wait(_ predicate: () -> Bool, timeout: Duration = .seconds(5)) async throws {
        let deadline = ContinuousClock.now + timeout
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(predicate())
    }

    private func keyEvent(code: UInt16, flags: NSEvent.ModifierFlags = [], characters: String = "") throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: flags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: code
        ))
    }

    private func makeStoreWithItems(count: Int, root: URL) async throws -> (HistoryStore, [ClipID]) {
        var settings = SettingsSnapshot()
        settings.quickSwitcherShortcut = ctrlCmdV
        let store = try HistoryStore(location: root, initialSettings: settings)
        let base = SystemClock().now() - 10_000
        var inserted: [ClipID] = []
        for index in 0..<count {
            let text = "item-\(index)"
            let payload = ClipboardPayload([.init([.init(SupportedType.string, Data(text.utf8))], plainText: text)])
            guard case .inserted(let id) = try await store.ingest(.init(payload: payload), at: base + Int64(index * 10)) else {
                throw StoreError.ioFailure
            }
            inserted.append(id)
        }
        // recentDesc 返回最新在前，因此按最新倒序返回 ID 供断言对齐，by AI.Coding。
        return (store, inserted.reversed())
    }

    /// 首次唤出只载入最近 9 条，再次触发热键下一项、⇧+主键上一项、↑/↓ 切换且首尾环绕，by AI.Coding。
    @Test func switchingCyclesForwardBackwardAndWraps() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, recentIDs) = try await makeStoreWithItems(count: 12, root: root)
        let settings = try await store.settings()

        var heldFlags: NSEvent.ModifierFlags = [.control, .command]
        let controller = QuickSwitcherController(
            store: store,
            initialSettings: settings,
            preview: FakeQuickSwitcherPreview(),
            captureTarget: { TargetToken(pid: 100, bundleID: "local.fixture.app", launchedAt: 1) },
            modifierFlagsProvider: { heldFlags },
            onPaste: { _, _, _ in .commandSent }
        )
        controller.presentsWindows = false
        defer { controller.stop() }

        controller.invoke()
        try await wait { controller.isPresented }

        #expect(controller.items.count == 9)
        #expect(controller.items.map(\.id) == Array(recentIDs.prefix(9)))
        #expect(controller.selectedID == recentIDs[0])
        #expect(controller.confirmOnModifierRelease)

        // 浮层可见时再次触发热键 = 下一项
        controller.invoke()
        #expect(controller.selectedID == recentIDs[1])
        controller.invoke()
        #expect(controller.selectedID == recentIDs[2])

        // ⇧ + 热键主键（本地 keyDown）= 上一项
        #expect(controller.handleKeyDown(try keyEvent(code: 9, flags: [.control, .command, .shift])))
        #expect(controller.selectedID == recentIDs[1])
        #expect(controller.handleKeyDown(try keyEvent(code: 9, flags: [.control, .command, .shift])))
        #expect(controller.selectedID == recentIDs[0])
        // 顶部继续上一项环绕到第 9 项
        #expect(controller.handleKeyDown(try keyEvent(code: 9, flags: [.control, .command, .shift])))
        #expect(controller.selectedID == recentIDs[8])
        // 底部继续热键环绕回第 1 项
        controller.invoke()
        #expect(controller.selectedID == recentIDs[0])

        // ↑ / ↓ 同样切换
        #expect(controller.handleKeyDown(try keyEvent(code: 125)))
        #expect(controller.selectedID == recentIDs[1])
        #expect(controller.handleKeyDown(try keyEvent(code: 126)))
        #expect(controller.selectedID == recentIDs[0])

        heldFlags = []
    }

    /// 1–9 数字键直接选中对应条目；超范围数字键保持当前选择不变，by AI.Coding。
    @Test func directNumberSelectionOneThroughNine() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, recentIDs) = try await makeStoreWithItems(count: 5, root: root)
        let settings = try await store.settings()

        let controller = QuickSwitcherController(
            store: store,
            initialSettings: settings,
            preview: FakeQuickSwitcherPreview(),
            captureTarget: { TargetToken(pid: 100, bundleID: "local.fixture.app", launchedAt: 1) },
            modifierFlagsProvider: { [.control, .command] },
            onPaste: { _, _, _ in .commandSent }
        )
        controller.presentsWindows = false
        defer { controller.stop() }

        controller.invoke()
        try await wait { controller.isPresented }

        // 按住热键修饰键时按 4（keyCode 21）直选第 4 条
        #expect(controller.handleKeyDown(try keyEvent(code: 21, flags: [.control, .command])))
        #expect(controller.selectedID == recentIDs[3])

        // 无修饰键按 2（keyCode 19）直选第 2 条
        #expect(controller.handleKeyDown(try keyEvent(code: 19, flags: [])))
        #expect(controller.selectedID == recentIDs[1])

        // 按 9（keyCode 25，超过现有 5 条）保持原选中
        #expect(controller.handleKeyDown(try keyEvent(code: 25, flags: [])))
        #expect(controller.selectedID == recentIDs[1])
    }

    /// 浮层展示之后发生同 ID 编辑，不允许把未展示的新版内容发送到目标。
    @Test func switcherBindsPasteToDisplayedVersion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, _) = try await makeStoreWithItems(count: 2, root: root)
        let board = QuickSwitcherFakePasteboard(), apps = QuickSwitcherFakeApplications()
        let capture = CaptureCoordinator(board: board, store: store)
        let paste = PasteCoordinator(board: board, applications: apps, store: store, capture: capture)
        var result: PasteResult?
        let controller = QuickSwitcherController(store: store, preview: FakeQuickSwitcherPreview(),
            captureTarget: { apps.target() }, modifierFlagsProvider: { [.control, .command] },
            onPaste: { clips, target, _ in
                guard let row = clips.first, let fingerprint = row.outputFingerprint else { return .failed("无选择") }
                let outcome = await paste.perform(.init(ids: [row.id], format: .original, action: .directPaste, target: target),
                                                  expectedFingerprints: [row.id: fingerprint])
                result = outcome
                return outcome
            })
        controller.presentsWindows = false
        defer { controller.stop() }
        controller.invoke()
        try await wait { controller.isPresented }
        let id = try #require(controller.selectedID)
        let previous = try await store.loadPayload(id: id, at: SystemClock().now())
        try await store.updateText(id: id, text: "not displayed", expectedFingerprint: previous.fingerprint)
        controller.confirmPaste()
        try await wait { result != nil }
        #expect(result == .failed("内容已修改，请重新选择"))
        #expect(board.changeCount == 0)
    }

    /// 修饰键全部松开才经 PasteCoordinator.perform 粘贴；双修饰键仅松开一个不提前触发，by AI.Coding。
    @Test func modifierReleaseTriggersPasteCoordinatorOnlyWhenAllReleased() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, recentIDs) = try await makeStoreWithItems(count: 4, root: root)
        let settings = try await store.settings()

        let board = QuickSwitcherFakePasteboard()
        let apps = QuickSwitcherFakeApplications()
        let capture = CaptureCoordinator(board: board, store: store)
        let paste = PasteCoordinator(board: board, applications: apps, store: store, capture: capture)

        var pasteResults: [PasteResult] = []
        let controller = QuickSwitcherController(
            store: store,
            initialSettings: settings,
            preview: FakeQuickSwitcherPreview(),
            captureTarget: { apps.target() },
            modifierFlagsProvider: { [.control, .command] },
            onPaste: { clips, target, format in
                let ids = clips.map(\.id)
                let result = await paste.perform(.init(ids: ids, format: format ?? .original, action: .directPaste, target: target),
                                                 expectedFingerprints: Dictionary(uniqueKeysWithValues: clips.compactMap { clip in clip.outputFingerprint.map { (clip.id, $0) } }))
                pasteResults.append(result)
                return result
            }
        )
        controller.presentsWindows = false
        defer { controller.stop() }

        controller.invoke()
        try await wait { controller.isPresented }
        controller.invoke() // 切到第 2 项（recentIDs[1] = "item-2"）
        #expect(controller.selectedID == recentIDs[1])

        // 仅松开 Control、仍按住 Command：不触发粘贴
        #expect(!controller.handleFlagsChanged([.command]))
        #expect(controller.isPresented)
        #expect(pasteResults.isEmpty)

        // 全部热键修饰键松开：关闭浮层并经 PasteCoordinator 粘贴
        #expect(controller.handleFlagsChanged([]))
        #expect(!controller.isPresented)
        try await wait { pasteResults.count == 1 }
        #expect(pasteResults == [.commandSent])
        #expect(board.lastPayload?.plainText == "item-2")
        #expect(apps.sentTargets == [apps.currentTarget])
    }

    /// 上一次确认尚未结束时明确拒绝新会话，不能吃掉第二次松键或事后补发，by AI.Coding。
    @Test func busySwitcherRejectsNewSessionBeforeCapturingFocus() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, _) = try await makeStoreWithItems(count: 3, root: root)
        let apps = QuickSwitcherFakeApplications()
        var calls = 0, captures = 0, feedback: [String] = []
        var gate: CheckedContinuation<Void, Never>?
        let controller = QuickSwitcherController(
            store: store, initialSettings: try await store.settings(), preview: FakeQuickSwitcherPreview(),
            peekTarget: { apps.target() }, captureTarget: { captures += 1; return apps.target() },
            modifierFlagsProvider: { [.control, .command] },
            onPaste: { _, _, _ in
                calls += 1
                if calls == 1 { await withCheckedContinuation { gate = $0 } }
                return .commandSent
            }, onFeedback: { message, _ in feedback.append(message) })
        controller.presentsWindows = false
        defer { gate?.resume(); controller.stop() }
        controller.invoke()
        try await wait { controller.isPresented }
        #expect(controller.handleFlagsChanged([]))
        try await wait { gate != nil }
        controller.invoke()
        #expect(!controller.handleFlagsChanged([]))
        #expect(!controller.isPresented && feedback.last?.contains("上一次粘贴") == true && captures == 1)
        // 解除阻塞后仅允许下一次明确的唤起和确认。
        gate?.resume(); gate = nil
        try await wait { !controller.pasting }
        #expect(calls == 1 && !controller.isPresented)
        controller.invoke()
        try await wait { controller.isPresented }
        #expect(controller.handleFlagsChanged([]))
        try await wait { calls == 2 && !controller.pasting }
    }

    /// 松开过快：显示时修饰键已松开则保持打开，不自动粘贴；Return 确认、Esc 取消，by AI.Coding。
    @Test func releasedTooFastStaysOpenForReturnOrEscape() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, recentIDs) = try await makeStoreWithItems(count: 3, root: root)
        let settings = try await store.settings()

        var pastedBatches: [([ClipID], OutputFormat?)] = []
        let controller = QuickSwitcherController(
            store: store,
            initialSettings: settings,
            preview: FakeQuickSwitcherPreview(),
            captureTarget: { TargetToken(pid: 100, bundleID: "local.fixture.app", launchedAt: 1) },
            modifierFlagsProvider: { [] },
            onPaste: { clips, _, format in
                let ids = clips.map(\.id)
                pastedBatches.append((ids, format))
                return .commandSent
            }
        )
        controller.presentsWindows = false
        defer { controller.stop() }

        // 显示时修饰键已全部松开
        controller.invoke()
        try await wait { controller.isPresented }
        #expect(!controller.confirmOnModifierRelease)
        #expect(pastedBatches.isEmpty)

        // flagsChanged 不自动粘贴
        #expect(!controller.handleFlagsChanged([]))
        #expect(controller.isPresented)

        // 选择第 3 项后按 Return 确认粘贴
        controller.selectNumber(3)
        #expect(controller.handleKeyDown(try keyEvent(code: 36)))
        try await wait { pastedBatches.count == 1 }
        #expect(!controller.isPresented)
        #expect(pastedBatches[0].0 == [recentIDs[2]])
        #expect(pastedBatches[0].1 == nil)

        // 再次唤出后按 Esc 取消，不粘贴
        controller.invoke()
        try await wait { controller.isPresented }
        #expect(controller.handleKeyDown(try keyEvent(code: 53)))
        #expect(!controller.isPresented)
        #expect(pastedBatches.count == 1)
    }

    /// 高亮光标与点选序列分离：切到第 3 项后 ⌘ 点 1、2 仅粘贴 [1, 2]；键盘导航不改点选序列，by AI.Coding。
    @Test func commandClickMultiSelectPastesInClickOrder() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, recentIDs) = try await makeStoreWithItems(count: 5, root: root)
        let settings = try await store.settings()

        let board = QuickSwitcherFakePasteboard()
        let apps = QuickSwitcherFakeApplications()
        let capture = CaptureCoordinator(board: board, store: store)
        let paste = PasteCoordinator(board: board, applications: apps, store: store, capture: capture)

        var pastedIDs: [ClipID] = []
        let controller = QuickSwitcherController(
            store: store,
            initialSettings: settings,
            preview: FakeQuickSwitcherPreview(),
            captureTarget: { apps.target() },
            modifierFlagsProvider: { [.control, .command] },
            onPaste: { clips, target, format in
                let ids = clips.map(\.id)
                pastedIDs = ids
                return await paste.perform(.init(ids: ids, format: format ?? .original, action: .directPaste, target: target, join: .newline))
            }
        )
        controller.presentsWindows = false
        defer { controller.stop() }

        controller.invoke()
        try await wait { controller.isPresented }
        // 唤出后仅高亮第 1 项，点选序列为空
        #expect(controller.selectedID == recentIDs[0])
        #expect(controller.pickedSelection.isEmpty)

        // 热键步进到第 3 项（recentIDs[2] = "item-2"），不写入 selectionOrder
        controller.invoke()
        controller.invoke()
        #expect(controller.selectedID == recentIDs[2])
        #expect(controller.pickedSelection.isEmpty)

        // ⌘ 点选第 1 项（"item-4"）、第 2 项（"item-3"）：顺序应为 [1, 2]，不包含曾高亮的第 3 项
        controller.choose(recentIDs[0], modifiers: .command)
        #expect(controller.selectedID == recentIDs[0])
        #expect(controller.pickedSelection == [recentIDs[0]])

        controller.choose(recentIDs[1], modifiers: .command)
        #expect(controller.selectedID == recentIDs[1])
        #expect(controller.pickedSelection == [recentIDs[0], recentIDs[1]])

        // 之后用热键步进、⇧上一项、↑/↓、1–9 移动高亮，均不修改点选序列
        controller.invoke()
        #expect(controller.selectedID == recentIDs[2])
        #expect(controller.pickedSelection == [recentIDs[0], recentIDs[1]])
        #expect(controller.handleKeyDown(try keyEvent(code: 9, flags: [.control, .command, .shift])))
        #expect(controller.selectedID == recentIDs[1])
        #expect(controller.pickedSelection == [recentIDs[0], recentIDs[1]])
        #expect(controller.handleKeyDown(try keyEvent(code: 125)))
        #expect(controller.handleKeyDown(try keyEvent(code: 126)))
        #expect(controller.handleKeyDown(try keyEvent(code: 23, flags: []))) // 数字 5
        #expect(controller.selectedID == recentIDs[4])
        #expect(controller.pickedSelection == [recentIDs[0], recentIDs[1]])

        // 松开修饰键按点选顺序 [1, 2] 合并粘贴
        #expect(controller.handleFlagsChanged([]))
        try await wait { !pastedIDs.isEmpty && board.lastPayload != nil }
        #expect(pastedIDs == [recentIDs[0], recentIDs[1]])
        #expect(board.lastPayload?.plainText == "item-4\nitem-3")
    }

    /// 点选当前高亮项不会取消高亮且能获得编号，再点移除后后续序号前移，by AI.Coding。
    @Test(arguments: [false, true]) func pickingHighlightedItemPreservesHighlightAndRenumbersOnRemoval(_ hidden: Bool) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, recentIDs) = try await makeStoreWithItems(count: 4, root: root)
        var settings = try await store.settings(); settings.hideContents = hidden
        settings = try await store.updateCaptureSettings(settings)

        var pastedBatches: [[ClipID]] = []
        let controller = QuickSwitcherController(
            store: store,
            initialSettings: settings,
            preview: FakeQuickSwitcherPreview(),
            captureTarget: { TargetToken(pid: 100, bundleID: "local.fixture.app", launchedAt: 1) },
            modifierFlagsProvider: { [.control, .command] },
            onPaste: { clips, _, _ in
                let ids = clips.map(\.id)
                pastedBatches.append(ids)
                return .commandSent
            }
        )
        controller.presentsWindows = false
        defer { controller.stop() }

        controller.invoke()
        try await wait { controller.isPresented }
        // 高亮在第 1 项，此时未点选
        #expect(controller.selectedID == recentIDs[0])
        #expect(controller.pickedSelection.isEmpty)
        for confirmOnRelease in [false, true] {
            let hint = QuickSwitcherView.footerHint(pickedCount: 0, snapshot: controller.items, selected: controller.selectedID,
                                                    confirmOnRelease: confirmOnRelease, hidden: hidden, previewID: nil)
            #expect(hint.contains("空格预览") == !hidden)
            #expect(hint.contains(confirmOnRelease ? "松开粘贴" : "↩ 粘贴"))
        }

        // ⌘ 点选当前高亮项：不取消高亮，且获得编号 1
        controller.choose(recentIDs[0], modifiers: .command)
        #expect(controller.selectedID == recentIDs[0])
        #expect(controller.pickedSelection == [recentIDs[0]])

        // 追加点选第 3、第 2 项
        controller.choose(recentIDs[2], modifiers: .command)
        controller.choose(recentIDs[1], modifiers: .command)
        #expect(controller.selectedID == recentIDs[1])
        #expect(controller.pickedSelection == [recentIDs[0], recentIDs[2], recentIDs[1]])

        // 取消第 1 项：高亮移到被点项，后续序号前移为 [第3项, 第2项]
        controller.choose(recentIDs[0], modifiers: .command)
        #expect(controller.selectedID == recentIDs[0])
        #expect(controller.pickedSelection == [recentIDs[2], recentIDs[1]])
        #expect(QuickSwitcherView.rowAccessibilityValue(highlighted: true, pickOrder: nil) == "当前浏览")
        for (index, id) in controller.pickedSelection.enumerated() {
            #expect(QuickSwitcherView.rowAccessibilityValue(highlighted: controller.selectedID == id, pickOrder: index + 1) == "输出第 \(index + 1) 项")
        }

        #expect(controller.handleFlagsChanged([]))
        try await wait { pastedBatches.count == 1 }
        #expect(pastedBatches[0] == [recentIDs[2], recentIDs[1]])
    }

    /// 热键修饰键单击点选、无修饰键单击移高亮/双击立即粘贴该项、无点选时粘贴高亮项，by AI.Coding。
    @Test func hotkeyModifierPickPlainClickHighlightDoubleClickAndNoPickPaste() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        // 使用不含 ⌘ 的热键 ⌥V 验证“按住热键修饰键单击即为点选”
        let optionV = Shortcut(keyCode: 9, modifiers: UInt32(optionKey))
        var initial = SettingsSnapshot()
        initial.quickSwitcherShortcut = optionV
        let store = try HistoryStore(location: root, initialSettings: initial)
        let base = SystemClock().now() - 10_000
        var inserted: [ClipID] = []
        for index in 0..<4 {
            let text = "opt-\(index)"
            let payload = ClipboardPayload([.init([.init(SupportedType.string, Data(text.utf8))], plainText: text)])
            guard case .inserted(let id) = try await store.ingest(.init(payload: payload), at: base + Int64(index * 10)) else {
                throw StoreError.ioFailure
            }
            inserted.append(id)
        }
        let recentIDs = Array(inserted.reversed())

        var heldFlags: NSEvent.ModifierFlags = [.option]
        var pastedBatches: [[ClipID]] = []
        let controller = QuickSwitcherController(
            store: store,
            initialSettings: initial,
            preview: FakeQuickSwitcherPreview(),
            captureTarget: { TargetToken(pid: 100, bundleID: "local.fixture.app", launchedAt: 1) },
            modifierFlagsProvider: { heldFlags },
            onPaste: { clips, _, _ in
                let ids = clips.map(\.id)
                pastedBatches.append(ids)
                return .commandSent
            }
        )
        controller.presentsWindows = false
        defer { controller.stop() }

        // 1. 按住热键修饰键 ⌥ 单击即为点选；无修饰键单击只移高亮不改点选序列；无修饰键双击立即粘贴该项
        controller.invoke()
        try await wait { controller.isPresented }
        controller.choose(recentIDs[2], modifiers: .option)
        controller.choose(recentIDs[0], modifiers: .option)
        #expect(controller.selectedID == recentIDs[0])
        #expect(controller.pickedSelection == [recentIDs[2], recentIDs[0]])

        // 无修饰键单击第 4 项：仅移动高亮，不改 selectionOrder
        controller.choose(recentIDs[3], modifiers: [], clickCount: 1)
        #expect(controller.selectedID == recentIDs[3])
        #expect(controller.pickedSelection == [recentIDs[2], recentIDs[0]])
        #expect(controller.isPresented)

        // 无修饰键双击第 2 项：立即粘贴该项（不走 selectionOrder）
        controller.choose(recentIDs[1], modifiers: [], clickCount: 2)
        try await wait { pastedBatches.count == 1 }
        #expect(!controller.isPresented)
        #expect(pastedBatches[0] == [recentIDs[1]])

        // 2. 无点选时移动高亮后松开修饰键：直接粘贴当前高亮项
        heldFlags = [.option]
        controller.invoke()
        try await wait { controller.isPresented }
        controller.selectNumber(4)
        #expect(controller.selectedID == recentIDs[3])
        #expect(controller.pickedSelection.isEmpty)
        #expect(controller.handleFlagsChanged([]))
        try await wait { pastedBatches.count == 2 }
        #expect(pastedBatches[1] == [recentIDs[3]])
    }

    /// 空格开关 QuickPreview 预览；隐藏内容开启时拒绝预览并立即关闭已打开预览，by AI.Coding。
    @Test func spacePreviewAndHideContentsPrivacy() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, recentIDs) = try await makeStoreWithItems(count: 2, root: root)
        var settings = try await store.settings()
        settings.excludeFromSharing = true

        let fakePreview = FakeQuickSwitcherPreview()
        let controller = QuickSwitcherController(
            store: store,
            initialSettings: settings,
            preview: fakePreview,
            captureTarget: { TargetToken(pid: 100, bundleID: "local.fixture.app", launchedAt: 1) },
            modifierFlagsProvider: { [.control, .command] },
            onPaste: { _, _, _ in .commandSent }
        )
        controller.presentsWindows = false
        defer { controller.stop() }

        controller.invoke()
        try await wait { controller.isPresented }

        // 按住热键修饰键点空格打开预览
        #expect(controller.handleKeyDown(try keyEvent(code: 49, flags: [.control, .command])))
        try await wait { fakePreview.isVisible }
        #expect(fakePreview.shownClipID == recentIDs[0])
        #expect(fakePreview.shownParent === controller.window)
        #expect(!fakePreview.shownItems.isEmpty)

        // 再按空格关闭预览
        #expect(controller.handleKeyDown(try keyEvent(code: 49, flags: [.control, .command])))
        #expect(!fakePreview.isVisible)

        // 再次打开后开启 hideContents，应立即关闭预览且无法再按空格打开
        #expect(controller.handleKeyDown(try keyEvent(code: 49, flags: [])))
        try await wait { fakePreview.isVisible }

        var hidden = settings
        hidden.hideContents = true
        controller.applySettings(hidden)
        #expect(!fakePreview.isVisible)
        #expect(controller.state.hideContents)

        #expect(controller.handleKeyDown(try keyEvent(code: 49, flags: [])))
        try await Task.sleep(for: .milliseconds(30))
        #expect(!fakePreview.isVisible)
    }

    @Test func imageRowsAndDwellFollowFocusWithoutChangingPasteSelection() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, textIDs) = try await makeStoreWithItems(count: 1, root: root)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Fixtures/manual/sample.png")
        let png = try Data(contentsOf: fixture)
        let file = root.appendingPathComponent("preview.png")
        try png.write(to: file)
        let rawImage = ClipboardPayload([.init([.init(SupportedType.png, png)])])
        let imageFile = ClipboardPayload([.init([.init(SupportedType.fileURL, Data(file.absoluteString.utf8))])])
        let now = SystemClock().now()
        guard case .inserted(let rawID) = try await store.ingest(.init(payload: rawImage), at: now - 1),
              case .inserted(let fileID) = try await store.ingest(.init(payload: imageFile), at: now) else {
            throw StoreError.ioFailure
        }
        let fake = FakeQuickSwitcherPreview()
        let controller = QuickSwitcherController(store: store, preview: fake,
            captureTarget: { nil }, onPaste: { _, _, _ in .commandSent })
        controller.presentsWindows = false
        defer { controller.stop() }
        controller.invoke()
        try await wait { controller.isPresented }
        #expect(controller.selectedID == fileID)
        #expect(!fake.isVisible)
        try await wait { controller.images.thumbnails.count == 2 }
        try await wait { fake.isVisible && fake.shownClipID == fileID }
        guard case .image(let image, let byteCount) = fake.shownItems.first else {
            Issue.record("图片文件应显示内容预览"); return
        }
        #expect(byteCount == png.count)
        #expect(image.representations.first?.pixelsWide == 1920)
        #expect(controller.images.thumbnails[fileID]?.representations.first?.pixelsWide == 800)

        // 短暂经过其他行不能关闭键盘选中项。停留计时到期后也不能冒出已离开的预览。
        controller.hover(rawID, entered: true)
        controller.hover(rawID, entered: false)
        #expect(fake.isVisible && fake.shownClipID == fileID)
        try await Task.sleep(for: .milliseconds(550))
        #expect(fake.isVisible && fake.shownClipID == fileID)

        controller.selectNumber(3)
        #expect(controller.selectedID == textIDs[0])
        #expect(!fake.isVisible)
        controller.hover(rawID, entered: true)
        controller.hover(rawID, entered: false)
        controller.hover(fileID, entered: true)
        try await wait { fake.isVisible && fake.shownClipID == fileID }
        #expect(controller.selectedID == textIDs[0])

        controller.selectNumber(2)
        #expect(!fake.isVisible)
        try await wait { fake.isVisible && fake.shownClipID == rawID }
        controller.togglePreview()
        #expect(!fake.isVisible)
        var settings = try await store.settings()
        controller.hover(fileID, entered: true)
        settings.hideContents = true
        controller.applySettings(settings)
        try await Task.sleep(for: .milliseconds(550))
        #expect(controller.images.thumbnails.isEmpty)
        #expect(!fake.isVisible)
    }

    @Test func pointerPassingOtherRowsKeepsManualPreviewAndRespectsKeyboard() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, ids) = try await makeStoreWithItems(count: 3, root: root)
        let fake = FakeQuickSwitcherPreview()
        let controller = QuickSwitcherController(store: store, preview: fake,
            captureTarget: { nil }, onPaste: { _, _, _ in .commandSent })
        controller.presentsWindows = false
        defer { controller.stop() }
        controller.invoke()
        try await wait { controller.isPresented }
        controller.togglePreview()
        try await wait { fake.isVisible && fake.shownClipID == ids[0] }
        controller.hover(ids[1], entered: true)
        controller.hover(ids[1], entered: false)
        #expect(fake.isVisible && fake.shownClipID == ids[0])
        controller.hover(ids[1], entered: true)
        controller.selectNumber(3)
        try await wait { fake.isVisible && fake.shownClipID == ids[2] }
        try await Task.sleep(for: .milliseconds(550))
        #expect(fake.shownClipID == ids[2])
        #expect(controller.selectedID == ids[2])
    }

    @Test func mixedPreviewIncludesOriginalImagesAndTextInItemOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let png = try ImageFixtures.image(width: 1200, height: 600)
        let picture = Representation(SupportedType.png, png)
        let payload = ClipboardPayload([
            .init([picture]),
            .init([.init(SupportedType.string, Data("middle".utf8))]),
            .init([picture, .init(SupportedType.string, Data("last".utf8))])
        ])
        let now = SystemClock().now()
        guard case .inserted(let id) = try await store.ingest(.init(payload: payload), at: now) else {
            throw StoreError.ioFailure
        }
        let detail = try await store.detail(id: id, at: now)
        let items = await QuickPreview.loadPreviewItems(detail)
        let contents = items.map { item -> String in
            switch item {
            case .image(let image, _): return "image-\(image.representations.first?.pixelsWide ?? 0)"
            case .text(_, _, let text): return text
            case .file: return "file"
            }
        }
        #expect(contents == ["image-1200", "middle", "image-1200", "last"])
        let source = try await QuickSwitcherPreview(store: store, clock: SystemClock(), id: id)
        try #require(source.pages.count == 4)
        for (offset, expected) in contents.enumerated() {
            switch try await source.load(offset, maxPixelSize: 300) {
            case .image(let image, let bytes):
                #expect(expected == "image-1200")
                #expect(image.size == NSSize(width: 1200, height: 600))
                #expect(image.representations.first?.pixelsWide == 300)
                #expect(bytes == png.count)
            case .text(_, _, let text): #expect(text == expected)
            case .file: Issue.record("混合记录不应错位为文件")
            }
        }
        guard case .image(let original, _) = try await source.load(2, maxPixelSize: .max) else {
            Issue.record("放大时应重新按原始尺寸解码"); return
        }
        #expect(original.representations.first?.pixelsWide == 1200)
    }

    /// 真实 JPEG 以非图片后缀保存，覆盖两种入口、系统分类和翻页时的历史副本。
    @Test func oversizedFileNeverReachesQuickLook() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root.appendingPathComponent("history"))
        let file = root.appendingPathComponent("large.bin")
        let bytes = try ImageFixtures.image(width: 8000, height: 6000, type: SupportedType.jpeg)
        try bytes.write(to: file)
        let item = PasteboardItemValue([.init(SupportedType.fileURL, Data(file.absoluteString.utf8))])
        let now = SystemClock().now()
        guard case .inserted(let id) = try await store.ingest(.init(payload: .init([item])), at: now) else {
            throw StoreError.ioFailure
        }
        #expect(!PixelSize(width: 8000, height: 5000).exceedsPreviewLimit)
        #expect(!PixelSize(width: 5000, height: 8000).exceedsPreviewLimit)
        #expect(PixelSize(width: 53, height: 754_717).exceedsPreviewLimit) // 40,000,001
        #expect(RichContent.previewImageFile(file, savedCopy: nil) == nil)
        guard case .tooManyPixels = ThumbnailRenderer.render(fileAt: file),
              case .failure(let reason) = FilePreviewContent.classify(file) else {
            Issue.record("超限图片不能回退到 Quick Look"); return
        }
        #expect(reason.contains("40 MP"))
        let detail = try await store.detail(id: id, at: now)
        guard case .text(_, _, let warning) = await QuickPreview.loadPreviewItems(detail).first else {
            Issue.record("详细预览不应把超限文件作为普通文件返回"); return
        }
        #expect(warning.contains("40 MP"))
        let fake = FakeQuickSwitcherPreview()
        let controller = QuickSwitcherController(store: store, preview: fake,
            captureTarget: { nil }, onPaste: { _, _, _ in .commandSent })
        controller.presentsWindows = false
        defer { controller.stop() }
        controller.invoke()
        try await wait { controller.isPresented }
        for manual in [false, true] {
            if manual { controller.togglePreview() }
            try await wait { fake.isVisible && fake.shownClipID == id }
            guard case .text(_, let subtitle, let explanation) = fake.shownItems.first else {
                Issue.record("预览端只能收到超限说明"); return
            }
            #expect(explanation.contains("40 MP") && subtitle.contains("8000"))
            controller.togglePreview()
            #expect(!fake.isVisible)
        }
        controller.cancel()
        let other = root.appendingPathComponent("small.jpg")
        try ImageFixtures.image(width: 100, height: 80, type: SupportedType.jpeg).write(to: other)
        let first = PasteboardItemValue([.init(SupportedType.fileURL, Data(other.absoluteString.utf8))])
        guard case .inserted(let multiple) = try await store.ingest(.init(payload: .init([first, item])), at: now + 1)
        else { throw StoreError.ioFailure }
        let source = try await QuickSwitcherPreview(store: store, clock: SystemClock(), id: multiple)
        try #require(source.index.savedFileCopyIndexes.contains(1))
        try FileManager.default.removeItem(at: file)
        guard case .image = try await source.load(0, maxPixelSize: 400),
              case .text(_, _, let reason) = try await source.load(1, maxPixelSize: 400) else {
            Issue.record("翻页必须使用对应副本并遵守像素上限"); return
        }
        #expect(reason.contains("40 MP"))
        #expect(try await store.dragFilesBytes() == 0)
        let access = try await store.exportAccess(id: multiple)
        #expect(try access.savedFileData(index: 1) == bytes)
    }

    @Test func rotatedImageKeepsOriginalDimensionsWhenDownsampled() async throws {
        let data = try ImageFixtures.image(width: 400, height: 200, type: SupportedType.jpeg)
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let rotated = NSMutableData()
        let output = try #require(CGImageDestinationCreateWithData(rotated, SupportedType.jpeg as CFString, 1, nil))
        CGImageDestinationAddImage(output, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        try #require(CGImageDestinationFinalize(output))
        let item = PasteboardItemValue([.init(SupportedType.jpeg, rotated as Data)])
        let preview = try await PreviewReader.shared.image(item, file: false, copy: nil, index: 0, maxPixelSize: 100)
        guard case .pixels(let bitmap, let size, let bytes) = preview else {
            Issue.record("旋转图片应能下采样"); return
        }
        #expect(size == PixelSize(width: 200, height: 400))
        #expect(bitmap.width == 50 && bitmap.height == 100)
        #expect(bytes == rotated.length)
    }

    @Test func mediaIndexReadsOnlyRequestedBlobAndChecksIdentityOnPageChange() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let first = try ImageFixtures.image(width: 64, height: 48)
        let last = try ImageFixtures.image(width: 32, height: 24)
        let items = (0..<24).map { PasteboardItemValue([.init(SupportedType.png, $0 == 23 ? last : first)]) }
        let now = SystemClock().now()
        guard case .inserted(let id) = try await store.ingest(.init(payload: .init(items)), at: now)
        else { throw StoreError.ioFailure }
        // 末项损坏不影响索引、首图与列表缩略图。访问末项时必须失败。
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.run("UPDATE blobs SET payload=zeroblob(byteCount) WHERE digest=?", [.text(ContentFingerprint.hash(last))])
        try db.close()
        let source = try await QuickSwitcherPreview(store: store, clock: SystemClock(), id: id)
        #expect(source.pages.count == 24)
        guard case .image = try await source.load(0, maxPixelSize: 200),
              case .image = await DerivedContentService(store: store).switcherThumbnail(for: source.index.metadata.summary)
        else { Issue.record("首图读取不应依赖第 24 项"); return }
        do {
            _ = try await source.load(23, maxPixelSize: 200)
            Issue.record("当前项摘要损坏必须拒绝读取")
        } catch StoreError.corruptPayload {}
        let cancelled = Task { @MainActor in
            do {
                _ = try await source.load(0, maxPixelSize: 200)
                return false
            } catch is CancellationError { return true }
            catch { return false }
        }
        cancelled.cancel()
        #expect(await cancelled.value)
        let changed = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try changed.run("UPDATE clips SET contentHash='changed' WHERE id=?", [.text(id)])
        try changed.close()
        do {
            _ = try await source.load(1, maxPixelSize: 200)
            Issue.record("指纹变化后旧预览不能继续翻页")
        } catch StoreError.stalePreview {}
    }

    @Test func imageFilePreviewUsesOriginalJPEGAndVerifiedCopyWhenMissing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root.appendingPathComponent("history"))
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Fixtures/manual/sample.jpg")
        let original = try Data(contentsOf: fixture)
        let file = root.appendingPathComponent("photo.jpg")
        try original.write(to: file)
        let payload = ClipboardPayload([.init([.init(SupportedType.fileURL, Data(file.absoluteString.utf8))])])
        let now = SystemClock().now()
        guard case .inserted(let id) = try await store.ingest(.init(payload: payload), at: now) else {
            throw StoreError.ioFailure
        }
        let detail = try await store.detail(id: id, at: now)
        try #require(detail.savedFileCopyIndexes.contains(0))
        let access = try await store.exportAccess(id: id)
        for missing in [false, true] {
            if missing { try FileManager.default.removeItem(at: file) }
            let items = await QuickPreview.loadPreviewItems(detail, savedCopy: access)
            guard case .image(let image, let count) = items.first else {
                Issue.record("原件或副本应保留完整图片"); return
            }
            #expect(image.representations.first?.pixelsWide == 1920)
            #expect(image.representations.first?.pixelsHigh == 1080)
            #expect(count == original.count)
        }
    }

    @Test func pointerEntryPreviewsFullTextWithoutClickingOrChangingPasteTarget() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, _) = try await makeStoreWithItems(count: 1, root: root)
        let content = String(repeating: "这是一段需要展开阅读全文的剪贴板记录。\n", count: 90) + "正文结束"
        let text = ClipboardPayload([.init([.init(SupportedType.string, Data(content.utf8))], plainText: content)])
        let file = root.appendingPathComponent("example.txt")
        try Data("文件内容".utf8).write(to: file)
        let reference = ClipboardPayload([.init([.init(SupportedType.fileURL, Data(file.absoluteString.utf8))])])
        let now = SystemClock().now()
        guard case .inserted(let textID) = try await store.ingest(.init(payload: text), at: now - 1),
              case .inserted(let fileID) = try await store.ingest(.init(payload: reference), at: now) else {
            throw StoreError.ioFailure
        }
        let fake = FakeQuickSwitcherPreview()
        let controller = QuickSwitcherController(store: store, preview: fake,
            captureTarget: { nil }, onPaste: { _, _, _ in .commandSent })
        controller.presentsWindows = false
        defer { controller.stop() }
        controller.invoke()
        try await wait { controller.isPresented }
        try await wait { fake.isVisible && fake.shownClipID == fileID }
        guard case .file(let url, _, _) = fake.shownItems.first else {
            Issue.record("文件记录应进入文件预览"); return
        }
        #expect(url == file)
        let host = try #require(controller.window?.contentView)
        host.layoutSubtreeIfNeeded()
        func trackingRows(_ view: NSView) -> [SwitcherRowTracking.TrackingView] {
            if let row = view as? SwitcherRowTracking.TrackingView { return [row] }
            return view.subviews.flatMap { trackingRows($0) }
        }
        let rows = trackingRows(host).sorted {
            $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY
        }
        try #require(rows.count == controller.items.count)
        let index = try #require(controller.items.firstIndex { $0.id == textID })
        let row = rows[index]
        #expect(row.bounds.width > 300 && row.bounds.height > 20)
        row.updateTrackingAreas()
        #expect(row.trackingAreas.contains { $0.options.contains([.activeAlways, .mouseEnteredAndExited, .inVisibleRect]) })
        #expect(row.hitTest(.zero) == nil)
        let event = try #require(NSEvent.enterExitEvent(with: .mouseEntered, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1,
            trackingNumber: 0, userData: nil))
        #expect(QuickSwitcherController.dwellDelay == .milliseconds(500))
        let entered = ContinuousClock.now
        row.mouseEntered(with: event)
        #expect(fake.isVisible && fake.shownClipID == fileID)
        try await wait { fake.isVisible && fake.shownClipID == textID }
        #expect(entered.duration(to: .now) >= .milliseconds(500))
        controller.hover(textID, entered: false)
        #expect(fake.isVisible && fake.shownClipID == textID)
        guard case .text(_, _, let previewText) = fake.shownItems.first else {
            Issue.record("长文本应自动打开全文预览"); return
        }
        #expect(previewText == content)
        #expect(controller.selectedID == fileID)
        #expect(controller.pickedSelection.isEmpty)
        controller.cancel()
        #expect(!fake.isVisible)
    }

    @Test func largePreviewFitsBesideListOrUsesVerticalSpace() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        for x in [20, 990] {
            let panel = NSRect(x: x, y: 300, width: 368, height: 300)
            let preview = QuickSwitcherPositioner.previewFrame(beside: panel, in: screen)
            #expect(preview.size == NSSize(width: 760, height: 560))
            #expect(screen.contains(preview))
            #expect(!preview.intersects(panel))
        }
        let narrow = NSRect(x: 0, y: 0, width: 900, height: 1100)
        let panel = NSRect(x: 250, y: 620, width: 368, height: 360)
        let preview = QuickSwitcherPositioner.previewFrame(beside: panel, in: narrow)
        #expect(narrow.contains(preview))
        #expect(preview.maxY < panel.minY)
    }

    @Test func compactPreviewNeverCoversTheSwitcher() {
        for screen in [NSRect(x: 0, y: 0, width: 1024, height: 700),
                       NSRect(x: -1024, y: 80, width: 1024, height: 768)] {
            let panel = QuickSwitcherPositioner.place(panelSize: NSSize(width: 368, height: 400),
                caretRect: nil, mouseLocation: nil, screens: [.init(frame: screen, visibleFrame: screen)]).frame
            let preview = QuickSwitcherPositioner.previewFrame(beside: panel, in: screen)
            #expect(screen.contains(preview))
            #expect(preview.width == 314 && preview.height == 560)
            #expect(!preview.intersects(panel))
        }
    }

    /// 定位降级链：AX 光标矩形（含翻转与坐标转换）→ 鼠标位置 → 屏幕中心，by AI.Coding。
    @Test func positioningFallsBackFromCaretToMouseToScreenCenter() {
        let primary = QuickSwitcherScreen(frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
                                          visibleFrame: NSRect(x: 0, y: 40, width: 1440, height: 835))
        let secondary = QuickSwitcherScreen(frame: NSRect(x: 1440, y: 0, width: 1920, height: 1080),
                                            visibleFrame: NSRect(x: 1440, y: 0, width: 1920, height: 1055))
        let panelSize = NSSize(width: 368, height: 300)

        // 1. AX 坐标转换与全零矩形过滤
        let converted = MacApplicationClient.appKitRect(fromAXRect: CGRect(x: 200, y: 100, width: 2, height: 20), primaryScreenMaxY: 900)
        #expect(converted == NSRect(x: 200, y: 780, width: 2, height: 20))
        #expect(MacApplicationClient.appKitRect(fromAXRect: .zero, primaryScreenMaxY: 900) == nil)

        // 2. 光标在屏幕中上部 → 优先放在光标下方
        let caretBelow = QuickSwitcherPositioner.place(
            panelSize: panelSize,
            caretRect: NSRect(x: 300, y: 600, width: 2, height: 20),
            mouseLocation: NSPoint(x: 100, y: 100),
            screens: [primary, secondary],
            mainScreenIndex: 0
        )
        #expect(caretBelow.source == .caret)
        #expect(caretBelow.frame.maxY <= 600)
        #expect(caretBelow.frame.minX == 300)

        // 3. 光标靠近屏幕底边 → 翻转到光标上方
        let caretFlipAbove = QuickSwitcherPositioner.place(
            panelSize: panelSize,
            caretRect: NSRect(x: 300, y: 120, width: 2, height: 20),
            mouseLocation: NSPoint(x: 100, y: 100),
            screens: [primary],
            mainScreenIndex: 0
        )
        #expect(caretFlipAbove.source == .caret)
        #expect(caretFlipAbove.frame.minY >= 140)

        // 4. 光标缺失（Electron 等）或全零 → 降级到鼠标所在屏位置
        let mouseFallback = QuickSwitcherPositioner.place(
            panelSize: panelSize,
            caretRect: .zero,
            mouseLocation: NSPoint(x: 1800, y: 600),
            screens: [primary, secondary],
            mainScreenIndex: 0
        )
        #expect(mouseFallback.source == .mouse)
        #expect(secondary.visibleFrame.contains(mouseFallback.frame))

        // 5. 光标与鼠标都不可用/越界 → 降级到主屏中心
        let centerFallback = QuickSwitcherPositioner.place(
            panelSize: panelSize,
            caretRect: nil,
            mouseLocation: NSPoint(x: -5000, y: -5000),
            screens: [primary, secondary],
            mainScreenIndex: 0
        )
        #expect(centerFallback.source == .screenCenter)
        #expect(abs(centerFallback.frame.midX - primary.visibleFrame.midX) <= 1)
        #expect(abs(centerFallback.frame.midY - primary.visibleFrame.midY) <= 1)
    }

    /// 安全输入启用或焦点为 AXSecureTextField 时只提示不唤出，by AI.Coding。
    @Test func secureInputBlocksPresentationAndNotifies() async throws {
        _ = NSApplication.shared
        #expect(MacApplicationClient.isSecureInputMetadata(role: "AXTextField", subrole: "AXSecureTextField"))
        #expect(!MacApplicationClient.isSecureInputMetadata(role: "AXTextField", subrole: ""))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, _) = try await makeStoreWithItems(count: 2, root: root)
        let settings = try await store.settings()

        var feedbacks: [(String, Bool)] = []
        let controller = QuickSwitcherController(
            store: store,
            initialSettings: settings,
            preview: FakeQuickSwitcherPreview(),
            captureTarget: { TargetToken(pid: 100, bundleID: "local.fixture.app", launchedAt: 1) },
            isSecureInput: { _ in true },
            modifierFlagsProvider: { [.control, .command] },
            onPaste: { _, _, _ in .commandSent },
            onFeedback: { feedbacks.append(($0, $1)) }
        )
        controller.presentsWindows = false
        defer { controller.stop() }

        controller.invoke()
        try await Task.sleep(for: .milliseconds(30))
        #expect(!controller.isPresented)
        #expect(controller.window == nil)
        #expect(feedbacks.count == 1)
        #expect(feedbacks[0].1 == true)
        #expect(feedbacks[0].0.contains("安全输入"))
    }

    /// ownsHistoryWindow 排除快速切换浮层，applySharing 实时生效，热键 id 3 独立分派，stop 清理资源，by AI.Coding。
    @Test func windowOwnershipSharingHotKeyDispatchAndCleanup() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, _) = try await makeStoreWithItems(count: 2, root: root)
        var settings = try await store.settings()
        settings.excludeFromSharing = false

        let fakePreview = FakeQuickSwitcherPreview()
        let childPreview = VisibleSwitcherProbeWindow(contentRect: .init(x: 0, y: 0, width: 120, height: 120), styleMask: .borderless, backing: .buffered, defer: true)
        fakePreview.fakeWindow = childPreview

        let controller = QuickSwitcherController(
            store: store,
            initialSettings: settings,
            preview: fakePreview,
            captureTarget: { TargetToken(pid: 100, bundleID: "local.fixture.app", launchedAt: 1) },
            modifierFlagsProvider: { [.control, .command] },
            onPaste: { _, _, _ in .commandSent }
        )
        controller.presentsWindows = false

        controller.invoke()
        try await wait { controller.isPresented }

        let switcherWindow = try #require(controller.window)
        #expect(switcherWindow.styleMask.contains(.nonactivatingPanel))
        #expect(switcherWindow.canBecomeKey)
        #expect(!switcherWindow.canBecomeMain)
        #expect(switcherWindow.sharingType == .readOnly)
        #expect(controller.owns(switcherWindow))
        #expect(controller.owns(childPreview))

        let historyPanel = NSPanel(contentRect: .init(x: 0, y: 0, width: 200, height: 100), styleMask: .borderless, backing: .buffered, defer: true)
        #expect(!AppDelegate.ownsHistoryWindow(
            switcherWindow,
            panel: historyPanel,
            settings: nil,
            feedback: nil,
            showingDetail: true,
            showingCategoryEditor: true,
            showingFilters: true,
            showingContentEditor: true,
            quickSwitcher: switcherWindow
        ))

        // applySharing 实时生效到浮层与预览
        settings.excludeFromSharing = true
        controller.applySettings(settings)
        #expect(switcherWindow.sharingType == .none)
        #expect(fakePreview.excludedFromSharing)

        settings.excludeFromSharing = false
        controller.applySettings(settings)
        #expect(switcherWindow.sharingType == .readOnly)
        #expect(!fakePreview.excludedFromSharing)

        // HotKeyService id 3 独立分派
        let hotkeys = HotKeyService()
        var invoked = (panel: 0, queue: 0, quick: 0)
        hotkeys.onInvoke = { invoked.panel += 1 }
        hotkeys.onQueueInvoke = { invoked.queue += 1 }
        hotkeys.onQuickSwitchInvoke = { invoked.quick += 1 }
        hotkeys.dispatch(id: 1)
        hotkeys.dispatch(id: 2)
        hotkeys.dispatch(id: 3)
        #expect(invoked == (1, 1, 1))

        // stop 退出清理
        controller.stop()
        #expect(!controller.isPresented)
        #expect(controller.window == nil)
    }

    /// HistoryViewModel.updateSettings 同步注册、冲突回滚与清空注销快速切换快捷键，by AI.Coding。
    @Test func viewModelRegistersRollsBackAndUnregistersQuickSwitcherShortcut() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let board = QuickSwitcherFakePasteboard()
        let apps = QuickSwitcherFakeApplications()
        let capture = CaptureCoordinator(board: board, store: store)
        let paste = PasteCoordinator(board: board, applications: apps, store: store, capture: capture)
        let model = HistoryViewModel(store: store, capture: capture, paste: paste, derived: DerivedContentService(store: store))
        defer { model.capture.stop() }

        var registered: [Shortcut] = []
        var unregisters = 0
        var allowRegister = true
        model.registerShortcut = { _ in true }
        model.registerQuickSwitchShortcut = { shortcut in
            guard allowRegister else { return false }
            registered.append(shortcut)
            return true
        }
        model.unregisterQuickSwitchShortcut = { unregisters += 1 }

        try await model.start()
        model.capture.stop()
        // 默认开启 ⌃⌘V。
        #expect(model.settings.quickSwitcherShortcut == ctrlCmdV)

        // 改成自定义快捷键：注册并持久化
        let custom = Shortcut(keyCode: 9, modifiers: UInt32(controlKey | shiftKey))
        model.updateSettings { $0.quickSwitcherShortcut = custom }
        try await wait { model.settings.quickSwitcherShortcut == custom }
        #expect(registered == [custom])
        #expect(try await store.settings().quickSwitcherShortcut == custom)

        // 注册冲突：保留原快捷键并提示
        allowRegister = false
        let conflicting = Shortcut(keyCode: 8, modifiers: UInt32(controlKey | cmdKey))
        model.updateSettings { $0.quickSwitcherShortcut = conflicting }
        try await wait { model.message.contains("快速切换快捷键注册冲突") }
        #expect(model.settings.quickSwitcherShortcut == custom)
        #expect(try await store.settings().quickSwitcherShortcut == custom)

        // 清空为 nil：注销热键并持久化
        allowRegister = true
        model.updateSettings { $0.quickSwitcherShortcut = nil }
        try await wait { model.settings.quickSwitcherShortcut == nil }
        #expect(unregisters == 1)
        #expect(try await store.settings().quickSwitcherShortcut == nil)

        // 恢复默认：重新注册 ⌃⌘V
        model.updateSettings { $0.quickSwitcherShortcut = SettingsSnapshot.defaultQuickSwitcherShortcut }
        try await wait { model.settings.quickSwitcherShortcut == ctrlCmdV }
        #expect(registered.last == ctrlCmdV)
    }
}
