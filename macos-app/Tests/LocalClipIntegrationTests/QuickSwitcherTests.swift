// 快速切换浮层静默回归：覆盖切换、直选、松开判定、松开过快、⌘多选点击顺序、预览、定位降级、安全输入与窗口归属，by AI.Coding。
import AppKit
import Carbon
import Foundation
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
            onPaste: { ids, target, format in
                let result = await paste.perform(.init(ids: ids, format: format ?? .original, action: .directPaste, target: target))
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
            onPaste: { ids, _, format in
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
            onPaste: { ids, target, format in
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
    @Test func pickingHighlightedItemPreservesHighlightAndRenumbersOnRemoval() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, recentIDs) = try await makeStoreWithItems(count: 4, root: root)
        let settings = try await store.settings()

        var pastedBatches: [[ClipID]] = []
        let controller = QuickSwitcherController(
            store: store,
            initialSettings: settings,
            preview: FakeQuickSwitcherPreview(),
            captureTarget: { TargetToken(pid: 100, bundleID: "local.fixture.app", launchedAt: 1) },
            modifierFlagsProvider: { [.control, .command] },
            onPaste: { ids, _, _ in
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
            onPaste: { ids, _, _ in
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
        let controller = QuickSwitcherController(store: store, preview: FakeQuickSwitcherPreview(),
            captureTarget: { nil }, onPaste: { _, _, _ in .commandSent })
        controller.presentsWindows = false
        defer { controller.stop() }
        controller.invoke()
        try await wait { controller.isPresented }
        #expect(controller.selectedID == fileID)
        #expect(controller.images.enlargedID == nil)
        try await wait { controller.images.thumbnails.count == 2 }
        try await wait { controller.images.enlargedID == fileID }
        #expect((controller.images.panel?.contentView as? NSImageView)?.image === controller.images.thumbnails[fileID])
        #expect(controller.images.panel?.isVisible == false)

        controller.selectNumber(3)
        #expect(controller.selectedID == textIDs[0])
        #expect(controller.images.enlargedID == nil)
        controller.hover(rawID, entered: true)
        controller.hover(rawID, entered: false)
        controller.hover(fileID, entered: true)
        try await wait { controller.images.enlargedID == fileID }
        #expect(controller.selectedID == textIDs[0])

        controller.selectNumber(2)
        #expect(controller.images.enlargedID == nil)
        try await wait { controller.images.enlargedID == rawID }
        controller.togglePreview()
        try await wait { controller.isPreviewVisible }
        #expect(controller.images.enlargedID == nil)
        var settings = try await store.settings()
        settings.hideContents = true
        controller.applySettings(settings)
        #expect(controller.images.thumbnails.isEmpty)
        #expect(controller.images.panel == nil)
        #expect(!controller.isPreviewVisible)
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
