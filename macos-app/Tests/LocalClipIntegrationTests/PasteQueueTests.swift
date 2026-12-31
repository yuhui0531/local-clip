// F19连续粘贴队列：真实临时SQLite + fake剪贴板与目标应用，验证顺序、忽略重入、权限回退、跳过已删项与快捷键注册，by AI.Coding。
import AppKit
import Combine
import SwiftUI
import Testing
@testable import LocalClipCore
@testable import LocalClipMac

@MainActor struct PasteQueueTests {
    private final class Recorder { var feedback: [(String, Bool)] = []; var registered = 0; var unregistered = 0 }
    private struct Harness { let root: URL, store: HistoryStore, raw: RawBoard, apps: FakeApplications, model: HistoryViewModel, recorder: Recorder, ids: [ClipID] }
    private func harness(registerOK: Bool = true, access: (any PasteboardAccess)? = nil) async throws -> Harness {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try HistoryStore(location: root), raw = RawBoard(), apps = FakeApplications()
        let board = MacPasteboardClient(access: access ?? raw)
        let capture = CaptureCoordinator(board: board, store: store)
        let model = HistoryViewModel(store: store, capture: capture, paste: PasteCoordinator(board: board, applications: apps, store: store, capture: capture), derived: DerivedContentService(store: store))
        let recorder = Recorder(), now = SystemClock().now()
        model.showPasteFeedback = { recorder.feedback.append(($0, $1)) }
        model.registerQueueShortcut = { _ in recorder.registered += 1; return registerOK }
        model.unregisterQueueShortcut = { recorder.unregistered += 1 }
        var ids: [ClipID] = []
        for (index, text) in ["first", "second", "third"].enumerated() {
            guard case .inserted(let id) = try await store.ingest(.init(payload: .init([.init([.init(SupportedType.string, Data(text.utf8))], plainText: text)])), at: now + Int64(index)) else { throw StoreError.notFound }
            ids.append(id)
        }
        let h = Harness(root: root, store: store, raw: raw, apps: apps, model: model, recorder: recorder, ids: ids)
        model.refresh()
        try await until(h) { !model.historyBusy && model.items.count == ids.count }
        return h
    }
    private func until(_ h: Harness, _ predicate: () -> Bool, line: Int = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(predicate(), "line \(line): position=\(h.model.pasteQueuePosition) active=\(h.model.pasteQueueActive) events=\(h.apps.events) feedback=\(h.recorder.feedback.map(\.0)) message=\(h.model.message)")
    }
    private func clipboard(_ raw: RawBoard) -> String? { raw.items.first?[SupportedType.string].map { String(decoding: $0, as: UTF8.self) } }
    private var clipboardRaceIterations: Int {
        ProcessInfo.processInfo.environment["LOCALCLIP_CLIPBOARD_RACE_MATRIX"] == "1" ? 100 : 1
    }

    /// 只模拟微信窗口和输入计数，不查询真实桌面或发送按键。
    @Test func weChatRequiresSameWindowAndUninterruptedInput() {
        let target = TargetToken(pid: 721, bundleID: "com.tencent.xinWeChat", launchedAt: 100)
        let input: [UInt32] = [18, 3, 0, 1, 2]
        let session = WeChatQueueWindow(target: target, window: .windowServer(45), input: input)
        #expect(WeChatQueueWindow.allowsWindowCheck(for: target, secureInput: false))
        #expect(!WeChatQueueWindow.allowsWindowCheck(for: target, secureInput: true))
        #expect(!WeChatQueueWindow.allowsWindowCheck(for: FakeApplications().remembered, secureInput: false))
        #expect(session.matches(target, window: .windowServer(45), input: input))
        #expect(!session.matches(target, window: .windowServer(46), input: input))
        #expect(!session.matches(target, window: nil, input: input))
        #expect(!session.matches(target, window: .windowServer(45), input: nil))
        var restarted = target; restarted.launchedAt += 1
        #expect(!session.matches(restarted, window: .windowServer(45), input: input))
        for index in input.indices {
            var changed = input; changed[index] += 1
            #expect(!session.matches(target, window: .windowServer(45), input: changed))
        }
        #expect(WeChatQueueWindow.isUnavailable(.noValue))
        #expect(WeChatQueueWindow.isUnavailable(.attributeUnsupported))
        #expect(!WeChatQueueWindow.isUnavailable(.success))
        #expect(!WeChatQueueWindow.isUnavailable(.cannotComplete))
        #expect(!WeChatQueueWindow.isUnavailable(.apiDisabled))
    }

    /// 微信以首次焦点查询为准，超时、非本进程控件或查询期间发生输入都不得改投新焦点，by AI.Coding。
    @Test func weChatFocusCaptureFailsClosed() {
        let initial: [UInt32] = [1, 2, 3, 4, 5]
        #expect(WeChatQueueWindow.focusPolicy(.success, role: "AXTextArea", initial: initial, current: initial) == .element)
        #expect(WeChatQueueWindow.focusPolicy(.noValue, role: nil, initial: initial, current: initial) == .window)
        for role in [nil, "AXWindow", "AXApplication"] {
            #expect(WeChatQueueWindow.focusPolicy(.success, role: role, initial: initial, current: initial) == .stop)
        }
        #expect(WeChatQueueWindow.focusPolicy(.cannotComplete, role: nil, initial: initial, current: initial) == .stop)
        #expect(WeChatQueueWindow.focusPolicy(.success, role: "AXTextArea", initial: initial, current: nil) == .stop)
        for index in initial.indices {
            var changed = initial
            changed[index] += 1
            #expect(WeChatQueueWindow.focusPolicy(.noValue, role: nil, initial: initial, current: changed) == .stop)
            #expect(WeChatQueueWindow.focusPolicy(.success, role: "AXTextArea", initial: initial, current: changed) == .stop)
        }
    }

    /// 未暴露 AX 窗口时，多个窗口、弹层遮挡或其他应用在前均不能投递。
    @Test func weChatNeedsOneUnambiguousFrontWindow() {
        func window(_ id: CGWindowID, owner: pid_t = 42, layer: Int = 0) -> [String: Any] {
            [kCGWindowOwnerPID as String: owner, kCGWindowLayer as String: layer,
             kCGWindowNumber as String: id, kCGWindowAlpha as String: 1.0]
        }
        let chat = window(12), other = window(25, owner: 50)
        #expect(WeChatQueueWindow.singleFrontWindow([chat, other], pid: 42) == 12)
        #expect(WeChatQueueWindow.singleFrontWindow([other, chat], pid: 42) == nil)
        #expect(WeChatQueueWindow.singleFrontWindow([chat, window(13)], pid: 42) == nil)
        #expect(WeChatQueueWindow.singleFrontWindow([window(13, layer: 3), chat], pid: 42) == nil)
        #expect(WeChatQueueWindow.singleFrontWindow([], pid: 42) == nil)
    }

    /// 同一按键跨焦点捕获、调度和跳过已删除项都必须沿用按下时的剪贴板代次，by AI.Coding。
    @Test(arguments: ["target", "focus", "scheduled", "skipping"])
    func newCopyAfterQueueShortcutWins(_ stage: String) async throws {
        let h = try await harness(); defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        h.model.startPasteQueue(h.ids)
        let session = FakeApplications()
        h.apps.sessionForPaste = { [raw = h.raw] _ in
            if stage == "focus" { raw.user("newer") }
            return session
        }
        // 跳过第一项的时刻立即模拟外部复制，避免靠延迟猜测时序。
        if stage == "skipping" { _ = try await h.store.apply(h.store.preview(.delete([h.ids[0]])).token) }
        let watch = h.model.$pasteQueuePosition.dropFirst().sink { [raw = h.raw] position in
            if stage == "skipping", position == 1 { raw.user("newer") }
        }
        defer { watch.cancel() }
        h.model.pasteQueueNext {
            if stage == "target" { h.raw.user("newer") }
            return session.remembered
        }
        if stage == "scheduled" { h.raw.user("newer") }
        try await until(h) { !h.model.pasteQueueBusy }
        #expect(clipboard(h.raw) == "newer" && session.events == 0 && h.apps.events == 0)
        #expect(h.model.pasteQueuePosition == (stage == "skipping" ? 1 : 0))
        #expect(h.recorder.feedback.last?.0.contains("剪贴板已变化") == true)
        #expect(h.model.pasteQueueRetryAfterChange)
        #expect(h.model.pasteQueueStatus?.contains("重试当前项") == true)
    }

    #if DEBUG
    /// 长处理提示与普通换板重试共享同一队列项，连按不排入额外输出。
    @Test func slowQueueRaceOffersRetryForTheSameItem() async throws {
        let h = try await harness()
        defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        h.model.showsQueuePanel = true
        var release: CheckedContinuation<Void, Never>?
        h.model.paste.outputPreparedForTesting = { await withCheckedContinuation { release = $0 } }
        h.model.startPasteQueue(h.ids)
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { release != nil && h.model.pasteQueueProcessingItem == 1 }
        h.model.pasteQueueNext(target: h.apps.remembered)
        #expect(h.model.pasteQueueStatus == "正在处理第 1 项")
        h.raw.user("external")
        let first = release; release = nil; first?.resume()
        try await until(h) { !h.model.pasteQueueBusy }
        #expect(h.model.pasteQueueProcessingItem == nil && h.model.pasteQueueRetryAfterChange)
        #expect(h.model.pasteQueueWarning?.contains("本项未完成") == true)
        #expect(h.model.pasteQueuePosition == 0 && h.apps.events == 0 && clipboard(h.raw) == "external")
        h.model.paste.outputPreparedForTesting = nil
        h.model.pasteQueueNext(target: h.apps.remembered, retry: true)
        h.model.pasteQueueNext(target: h.apps.remembered, retry: true)
        try await until(h) { !h.model.pasteQueueBusy }
        #expect(!h.model.pasteQueueRetryAfterChange)
        #expect(h.model.pasteQueuePosition == 1 && h.apps.events == 1 && clipboard(h.raw) == "first")
    }

    /// 智能转换后误写防护保留换板重试，原文件恢复写入失败沿用普通错误，by AI.Coding。
    @Test(arguments: [true, false])
    func queueDistinguishesExternalCopyFromFileRestoreFailure(_ externalCopy: Bool) async throws {
        let h = try await harness()
        defer { h.model.stopPasteQueue(); h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let file = h.root.appendingPathComponent("sample.swift"), code = "let answer = 42\n"
        try Data(code.utf8).write(to: file)
        let payload = ClipboardPayload([.init([.init(SupportedType.fileURL, Data(file.absoluteString.utf8))])])
        guard case .inserted(let id) = try await h.store.ingest(.init(payload: payload), at: SystemClock().now()) else { throw StoreError.notFound }
        try await h.model.start()
        h.model.capture.stop()
        h.model.updateSettings {
            $0.smartCodeFilePaste = true
            $0.smartPasteEditorBundleIDs = [h.apps.remembered.bundleID]
        }
        try await until(h) { h.model.contains(id) && h.model.settings.smartCodeFilePaste }
        h.apps.targetKind = .text
        var convertedAtSend = false
        h.apps.beforeSend = { [weak apps = h.apps, raw = h.raw] in
            convertedAtSend = raw.items.first?[SupportedType.string] == Data(code.utf8)
            if externalCopy { raw.user("newer") }
            else { raw.writeOK = false; apps?.permitted = false }
        }
        h.model.startPasteQueue([id, h.ids[0]])
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { !h.model.pasteQueueBusy }
        #expect(convertedAtSend && h.model.pasteQueuePosition == 0 && h.apps.events == 0)
        #expect(h.model.pasteQueueRetryAfterChange == externalCopy)
        if externalCopy {
            #expect(clipboard(h.raw) == "newer")
            #expect(h.recorder.feedback.last?.0.contains("确认目标后重试当前项") == true)
            h.apps.beforeSend = nil
            h.model.pasteQueueNext(target: h.apps.remembered, retry: true)
            try await until(h) { !h.model.pasteQueueBusy }
            #expect(h.model.pasteQueuePosition == 1 && h.apps.events == 1 && clipboard(h.raw) == code)
        } else {
            #expect(h.recorder.feedback.last?.0 == "剪贴板已变化或复制失败，请重新选择（0/2）")
        }
    }

    /// 竞争精确插在原生对象已构造完成、适配器即将清板的时刻，by AI.Coding。
    @Test func newCopyDuringNativeObjectConstructionIsPreserved() async throws {
        let native = NSPasteboard(name: .init("local.localclip.queue." + UUID().uuidString))
        defer { native.releaseGlobally() }
        let access = NativePasteboardAccess(native)
        let h = try await harness(access: access)
        defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        for attempt in 1...clipboardRaceIterations {
            h.model.startPasteQueue(h.ids)
            var countAfterCopy = native.changeCount
            access.beforeClearingForTesting = {
                native.clearContents()
                #expect(native.setString("newer-\(attempt)", forType: .string))
                countAfterCopy = native.changeCount
            }
            h.model.pasteQueueNext(target: h.apps.remembered)
            try await until(h) { !h.model.pasteQueueBusy }
            #expect(native.string(forType: .string) == "newer-\(attempt)" && native.changeCount == countAfterCopy)
            #expect(h.apps.events == 0 && h.model.pasteQueuePosition == 0)
            #expect(h.recorder.feedback.last?.0.contains("剪贴板已变化") == true)
        }
    }
    #endif

    /// 模拟发送前的标记请求返回旧代字节时剪贴板已经换代，by AI.Coding。
    @Test func newCopyDuringReceiptReadPreventsSending() async throws {
        let h = try await harness()
        defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        for attempt in 1...clipboardRaceIterations {
            h.model.startPasteQueue(h.ids)
            h.apps.beforeSend = { [raw = h.raw] in
                raw.afterRead = { [weak raw] type in
                    guard type == NativePasteboardAccess.ownType, let raw else { return }
                    raw.afterRead = nil
                    raw.user("newer-\(attempt)")
                }
            }
            h.model.pasteQueueNext(target: h.apps.remembered)
            try await until(h) { !h.model.pasteQueueBusy }
            #expect(clipboard(h.raw) == "newer-\(attempt)")
            #expect(h.apps.events == 0 && h.model.pasteQueuePosition == 0)
        }
    }

    /// 两项队列首项为图片，无法确定窗口时只复制，重新按键不覆盖，过期后不再指示手动粘贴。
    @Test func uncertainImageQueueWaitsForExplicitRetry() async throws {
        let h = try await harness(); defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        let bytes = try ImageFixtures.image(width: 32, height: 32, type: SupportedType.png)
        let image = ClipboardPayload([.init([.init(SupportedType.png, bytes)])])
        guard case .inserted(let id) = try await h.store.ingest(.init(payload: image), at: SystemClock().now()) else { throw StoreError.notFound }
        h.model.refresh()
        try await until(h) { !h.model.historyBusy && h.model.contains(id) }
        h.model.showsQueuePanel = true
        h.model.startPasteQueue([id, h.ids[0]])
        #expect(h.model.pasteQueueFileSourceHint == nil)
        let blocked = FakeApplications(), retry = FakeApplications()
        blocked.terminalFocusFailure = "无法确认输入位置，请在目标处按 ⌘V"
        var attempts = 0
        h.apps.sessionForPaste = { _ in attempts += 1; return attempts == 1 ? blocked : retry }
        h.model.pasteQueueNext(target: blocked.remembered)
        try await until(h) { !h.model.pasteQueueBusy }
        #expect(blocked.activations == 0 && blocked.restoreCount == 0 && blocked.events == 0)
        #expect(h.model.pasteQueueAwaiting && h.model.pasteQueuePosition == 0)
        #expect(h.raw.items.first?[SupportedType.png] == bytes)
        #expect(h.model.pasteQueueWarning?.contains("⌘V") == true)
        h.raw.user("new")
        h.model.pasteQueueNext(target: blocked.remembered)
        #expect(attempts == 1 && clipboard(h.raw) == "new")
        #expect(h.model.pasteQueueWarning?.contains("⌘V") == false)
        #expect(h.model.pasteQueueStatus?.contains("剪贴板已变化") == true && h.model.pasteQueueAwaiting)
        h.model.pasteQueueNext(target: retry.remembered, retry: true)
        try await until(h) { !h.model.pasteQueueBusy }
        #expect(attempts == 2 && retry.events == 1 && h.model.pasteQueuePosition == 1)
        #expect(h.raw.items.first?[SupportedType.png] == bytes && !h.model.pasteQueueAwaiting)
    }

    @Test func editedQueuePausesUntilTheDisplayedVersionIsAccepted() async throws {
        let h = try await harness(); defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        h.model.showsQueuePanel = true
        h.model.startPasteQueue(h.ids)
        let id = h.ids[0]
        #expect(h.model.pasteQueueNextSummary == "first")
        let first = try await h.store.loadPayload(id: id, at: SystemClock().now())
        try await h.store.updateText(id: id, text: "edited", expectedFingerprint: first.fingerprint)
        h.model.refresh()
        try await until(h) { !h.model.historyBusy && h.model.items.contains { $0.preview == "edited" } }
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { !h.model.pasteQueueBusy && h.model.pasteQueueModified }
        #expect(h.model.pasteQueueNextSummary == "edited" && h.model.pasteQueueWarning?.contains("下一项已修改") == true)
        h.model.pasteQueueNext(target: h.apps.remembered)
        #expect(h.raw.items.isEmpty && h.apps.events == 0 && h.model.pasteQueuePosition == 0)
        h.model.acceptModifiedQueueItem()
        #expect(!h.model.pasteQueueModified && h.raw.items.isEmpty)
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { !h.model.pasteQueueBusy }
        #expect(clipboard(h.raw) == "edited" && h.apps.events == 1 && h.model.pasteQueuePosition == 1)
    }

    @Test func queuePreviewTracksEditsAndDeletionOutsideTheVisibleList() async throws {
        let h = try await harness()
        defer { h.model.stopPasteQueue(); h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        try await h.model.start(); h.model.capture.stop()
        try await until(h) { h.model.canActOnResults }
        h.model.showsQueuePanel = true
        h.model.startPasteQueue(h.ids)
        h.model.query = "third"; h.model.searchChanged(debounce: false)
        try await until(h) { !h.model.historyBusy && h.model.items.count == 1 }
        let first = try await h.store.loadPayload(id: h.ids[0], at: SystemClock().now())
        try await h.store.updateText(id: h.ids[0], text: "new-first", expectedFingerprint: first.fingerprint)
        try await until(h) { h.model.pasteQueueModified && h.model.pasteQueueNextSummary == "new-first" }
        h.model.skipModifiedQueueItem()
        try await until(h) { h.model.pasteQueueNextSummary == "second" }
        _ = try await h.store.apply(h.store.preview(.delete([h.ids[1]])).token)
        try await until(h) { h.model.pasteQueueNextSummary == "—" }
        #expect(h.model.pasteQueuePosition == 1 && h.apps.events == 0 && h.raw.items.isEmpty)
    }

    #if DEBUG
    /// 同路径、同毫秒再复制时，只有副本摘要能区分版本。第二个文件变化也必须使整项暂停。
    @Test(arguments: ["before", "during", "second", "lost", "unchanged"])
    func queuedFileChecksEachCachedVersion(_ mode: String) async throws {
        let h = try await harness(), store = h.store
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            h.model.stopPasteQueue()
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: h.root)
        }
        let file = folder.appendingPathComponent("note.txt"), stable = folder.appendingPathComponent("stable.txt")
        try Data("v1".utf8).write(to: file)
        try Data("stable".utf8).write(to: stable)
        let urls = mode == "second" ? [stable, file] : [file]
        let payload = ClipboardPayload(urls.map { .init([.init(SupportedType.fileURL, Data($0.absoluteString.utf8))]) })
        let now = SystemClock().now()
        guard case .inserted(let id) = try await store.ingest(.init(payload: payload), at: now) else { throw StoreError.notFound }
        h.model.refresh()
        try await until(h) { !h.model.historyBusy && h.model.contains(id) }
        let initial = try #require(h.model.items.first { $0.id == id })
        try #require(initial.fileCopyVersions?.count == urls.count)
        #expect(h.model.pasteQueueFileSourceHint == nil)
        h.model.showsQueuePanel = true
        h.model.startPasteQueue([id, h.ids[0]])
        try await until(h) { h.model.pasteQueueFileSourceHint == "有历史副本的文件使用已确认版本，其余使用当前原件。" }
        let next = Data((mode == "unchanged" ? "v1" : "v2").utf8)
        @MainActor func recopy() async throws {
            if mode == "lost" { try FileManager.default.removeItem(at: file) }
            else { try next.write(to: file, options: .atomic) }
            let result = try await store.ingest(.init(payload: payload), at: now)
            try #require(result == .deduplicated(id))
            if mode != "lost" { try FileManager.default.removeItem(at: file) }
        }
        if mode == "during" { h.model.paste.outputPreparedForTesting = { try await recopy() } }
        else { try await recopy() }
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { !h.model.pasteQueueBusy }
        h.model.paste.outputPreparedForTesting = nil
        let current = try await store.metadata(id: id, at: now).summary
        #expect(current.contentFingerprint == initial.contentFingerprint)
        if mode != "unchanged" {
            #expect(current.outputFingerprint != initial.outputFingerprint)
            #expect(h.model.pasteQueueModified && h.model.pasteQueueWarning?.contains("下一项已修改") == true)
            #expect(h.model.pasteQueuePosition == 0 && h.raw.items.isEmpty && h.apps.events == 0)
            if mode == "lost" { return }
            h.model.acceptModifiedQueueItem()
            #expect(!h.model.pasteQueueModified && h.raw.items.isEmpty)
            h.model.pasteQueueNext(target: h.apps.remembered)
            try await until(h) { !h.model.pasteQueueBusy }
        }
        #expect(h.model.pasteQueuePosition == 1 && h.apps.events == 1)
        #expect(h.model.pasteQueueFileSourceHint == nil)
        let data = try #require(h.raw.items.last?[SupportedType.fileURL])
        let restored = try #require(URL(string: String(decoding: data, as: UTF8.self)))
        #expect(try Data(contentsOf: restored) == next)
    }

    /// 假接收端分别消费两种 URL。覆盖有无副本、是否重采、原件可读性的八种组合。
    @Test(arguments: Array(0..<8), [true, false])
    func queueDeliversTheConfirmedFileVersion(_ flags: Int, sameFile: Bool) async throws {
        let h = try await harness()
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            h.model.stopPasteQueue()
            try? fm.removeItem(at: folder)
            try? fm.removeItem(at: h.root)
        }
        let hasCopy = flags & 1 != 0, recopy = flags & 2 != 0, readable = flags & 4 != 0
        let source = (hasCopy ? folder : h.root).appendingPathComponent("原件.txt")
        let original = Data([1, 2, 3]), replacement = Data([4, 5, 6])
        try original.write(to: source)
        var alias = try #require(URLComponents(url: source, resolvingAgainstBaseURL: false))
        alias.host = "localhost"
        let url = try #require(alias.url)
        let urlBytes = Data((sameFile ? url.absoluteString : "https://example.com/page").utf8)
        let sourceBytes = Data(source.absoluteString.utf8)
        let payload = ClipboardPayload([.init([.init(SupportedType.fileURL, sourceBytes), .init(SupportedType.url, urlBytes)])])
        let at = SystemClock().now()
        guard case .inserted(let id) = try await h.store.ingest(.init(payload: payload), at: at) else { throw StoreError.notFound }
        let initial = try await h.store.metadata(id: id, at: at).summary
        #expect((initial.fileCopyVersions?[0] == ContentFingerprint.hash(original)) == hasCopy)
        h.model.refresh()
        try await until(h) { !h.model.historyBusy && h.model.contains(id) }
        h.model.showsQueuePanel = true
        h.model.startPasteQueue([id, h.ids[0]])
        try replacement.write(to: source, options: .atomic)
        if recopy {
            #expect(try await h.store.ingest(.init(payload: payload), at: at) == .deduplicated(id))
        }
        if readable {
            let ordinary = try await h.store.loadPayload(id: id, at: at)
            let access = try await h.store.exportAccess(id: id)
            #expect(ordinary.fileURLs == [source])
            #expect(try access.itemData(index: 0, type: SupportedType.fileURL) == sourceBytes)
            #expect(try access.itemData(index: 0, type: SupportedType.url) == urlBytes)
        } else {
            try fm.removeItem(at: source)
        }
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { !h.model.pasteQueueBusy }
        if hasCopy && recopy {
            #expect(h.model.pasteQueuePosition == 0 && h.apps.events == 0 && h.raw.items.isEmpty)
            #expect(h.model.pasteQueueModified)
            h.model.acceptModifiedQueueItem()
            h.model.pasteQueueNext(target: h.apps.remembered)
            try await until(h) { !h.model.pasteQueueBusy }
        }
        if !hasCopy && !readable {
            #expect(h.model.pasteQueuePosition == 0 && h.apps.events == 0 && h.raw.items.isEmpty)
            #expect(h.model.pasteQueueWarning?.contains("原文件不可读") == true)
            return
        }
        #expect(h.model.pasteQueuePosition == 1 && h.apps.events == 1)
        try #require(h.raw.items.count == 1)
        let fileData = try #require(h.raw.items[0][SupportedType.fileURL])
        let delivered = try #require(URL(string: String(decoding: fileData, as: UTF8.self)))
        let expected = hasCopy && !recopy ? original : replacement
        #expect((delivered != source) == hasCopy)
        #expect(try Data(contentsOf: delivered) == expected)
        #expect(h.raw.items[0][SupportedType.url] == (hasCopy && sameFile ? fileData : urlBytes))
    }

    @Test func editAfterCompositionCannotWriteOrAdvance() async throws {
        let h = try await harness(); defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        h.model.startPasteQueue(h.ids)
        let id = h.ids[0], store = h.store
        let first = try await store.loadPayload(id: id, at: SystemClock().now())
        h.model.paste.outputPreparedForTesting = {
            try await store.updateText(id: id, text: "edited-during-output", expectedFingerprint: first.fingerprint)
        }
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { !h.model.pasteQueueBusy }
        #expect(h.model.pasteQueueModified && h.model.pasteQueuePosition == 0)
        #expect(h.apps.events == 0 && h.raw.items.isEmpty)
        h.model.skipModifiedQueueItem()
        #expect(h.model.pasteQueuePosition == 1 && h.apps.events == 0 && h.raw.items.isEmpty)
    }

    @Test(arguments: ["missing", "clipboardChanged"])
    func failedFileDeliveryRemovesOnlyItsUnpublishedCopies(_ failure: String) async throws {
        let h = try await harness()
        let fm = FileManager.default
        let sources = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: sources, withIntermediateDirectories: false)
        defer {
            h.model.stopPasteQueue()
            try? fm.removeItem(at: sources)
            try? fm.removeItem(at: h.root)
        }
        let keep = sources.appendingPathComponent("previous.txt")
        let pending = sources.appendingPathComponent("pending.txt")
        let live = h.root.appendingPathComponent("current-reference.txt")
        try Data("previous".utf8).write(to: keep)
        try Data("pending".utf8).write(to: pending)
        try Data("reference".utf8).write(to: live)
        let payload = ClipboardPayload([keep, pending, live].map {
            PasteboardItemValue([.init(SupportedType.fileURL, Data($0.absoluteString.utf8))])
        })
        let now = SystemClock().now()
        guard case .inserted(let id) = try await h.store.ingest(.init(payload: payload), at: now) else {
            throw StoreError.notFound
        }
        let access = try await h.store.exportAccess(id: id)
        let committed = try #require(try access.savedFileURL(index: 0))
        try #require(try await h.store.metadata(id: id, at: now).summary.fileCopyVersions?.count == 2)
        h.model.refresh()
        try await until(h) { !h.model.historyBusy && h.model.contains(id) }
        h.model.showsQueuePanel = true
        h.model.startPasteQueue([id, h.ids[0]])
        if failure == "missing" {
            try fm.removeItem(at: live)
        } else {
            h.model.paste.outputPreparedForTesting = { h.raw.user("outside") }
        }
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { !h.model.pasteQueueBusy }
        #expect(h.model.pasteQueuePosition == 0 && h.apps.events == 0)
        if failure == "missing" {
            #expect(h.model.pasteQueueWarning?.contains("原文件不可读") == true)
        } else {
            #expect(h.model.pasteQueueRetryAfterChange && clipboard(h.raw) == "outside")
        }
        let output = h.root.appendingPathComponent("DragFiles")
        func remainingFiles() -> [String] {
            guard let tree = fm.enumerator(at: output, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
            return tree.compactMap { entry in
                guard let url = entry as? URL, (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
                return url.lastPathComponent
            }.sorted()
        }
        try await until(h) { remainingFiles() == [committed.lastPathComponent] }
        #expect(try Data(contentsOf: committed) == Data("previous".utf8))
    }

    /// 按键到异步任务启动之间及输出期间，都不能被新会话替换目标。
    @Test func repeatedShortcutCannotReplaceTheInFlightFocusSession() async throws {
        let h = try await harness(); defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        let session = FakeApplications(), replacement = FakeApplications()
        h.apps.sessionForPaste = { _ in session }
        h.model.startPasteQueue(h.ids)
        h.model.paste.outputPreparedForTesting = { [weak model = h.model, apps = h.apps] in
            apps.sessionForPaste = { _ in replacement }
            model?.pasteQueueNext(target: replacement.remembered)
        }
        h.model.pasteQueueNext(target: session.remembered)
        // 模拟刚按下快捷键就出现另一次焦点记录，尚未让出主线程。
        h.apps.sessionForPaste = { _ in replacement }
        try await until(h) { !h.model.pasteQueueBusy }
        #expect(session.events == 1 && replacement.events == 0 && h.apps.events == 0)
        #expect(h.model.pasteQueuePosition == 1 && clipboard(h.raw) == "first")
    }
    #endif

    /// 任务尚未执行时替换队列，旧请求不能推进新队列，by AI.Coding。
    @Test func replacedQueueRejectsOldGeneration() async throws {
        let h = try await harness(); defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        h.model.startPasteQueue(h.ids)
        h.model.pasteQueueNext(target: h.apps.remembered)
        h.model.stopPasteQueue()
        h.model.startPasteQueue(Array(h.ids.reversed()))
        try await Task.sleep(for: .milliseconds(100))
        #expect(h.apps.events == 0 && h.model.pasteQueuePosition == 0 && clipboard(h.raw) == nil)
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.apps.events == 1 }
        #expect(clipboard(h.raw) == "third")
    }

    #if DEBUG
    /// 真正关闭历史后队列仍可使用原快捷键继续，by AI.Coding。
    @Test func queueContinuesAfterHistorySessionCloses() async throws {
        _ = NSApplication.shared
        let h = try await harness(); defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        try await h.model.start(); h.model.capture.stop(); h.model.panelVisibilityChanged(false)
        let app = AppDelegate(); app.configureSurfacesForTesting(h.model)
        app.switchSurfaceForTesting(.cards)
        try await until(h) { h.model.panelVisible }
        h.model.query = "i"; h.model.searchChanged(debounce: false)
        try await until(h) { !h.model.historyBusy && h.model.items.count == 2 }
        h.model.startPasteQueue([h.ids[0], h.ids[2]])
        #expect(!h.model.panelVisible && h.model.query.isEmpty)
        #expect(h.model.pasteQueueActive && h.recorder.unregistered == 0)
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.apps.events == 1 }
        #expect(clipboard(h.raw) == "first" && h.model.pasteQueuePosition == 1 && h.model.pasteQueueActive)
        #expect(app.surfaceWindowsForTesting.0 != nil)
    }
    #endif
    /// 按选择顺序逐项粘贴，处理中再按忽略；用完自动结束并注销快捷键，by AI.Coding。
    @Test func pastesInOrderAndEnds() async throws {
        let h = try await harness(); defer { try? FileManager.default.removeItem(at: h.root) }
        h.model.refresh()
        try await until(h) { !h.model.historyBusy }
        h.model.select(h.ids[1])
        h.model.choose(h.ids[0], modifiers: .command)
        h.model.choose(h.ids[2], modifiers: .command)
        #expect(h.model.orderedSelection == Array(h.ids.reversed()))
        h.model.startPasteQueue(h.model.pickedSelection)
        #expect(h.model.pasteQueueActive && h.recorder.registered == 1 && h.model.pasteQueueStatus?.hasPrefix("粘贴队列 0/3") == true)
        for (step, text) in ["second", "first", "third"].enumerated() {
            h.model.pasteQueueNext(target: h.apps.remembered)
            h.model.pasteQueueNext(target: h.apps.remembered)   // 处理中重入被忽略
            // 最后一项完成后队列结束、位置清零，所以只看事件数与反馈数。
            try await until(h) { h.apps.events == step + 1 && h.recorder.feedback.count == step + 2 }
            #expect(clipboard(h.raw) == text)
        }
        try await until(h) { !h.model.pasteQueueActive && h.recorder.unregistered == 1 }
        #expect(h.recorder.feedback.last?.0 == "已发送粘贴指令 3/3")
        #expect(try await h.store.search(.init()).items.count == 3)
    }

    /// 无目标时不推进；快捷键连续触发时依次发送粘贴，失效项跳过，by AI.Coding。
    @Test func missingTargetAndDeletedItems() async throws {
        let h = try await harness(); defer { try? FileManager.default.removeItem(at: h.root) }
        h.model.startPasteQueue(h.ids)
        h.model.pasteQueueNext(target: nil)
        #expect(h.model.pasteQueuePosition == 0 && clipboard(h.raw) == nil)
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.apps.events == 1 && !h.model.pasteQueueBusy }
        #expect(h.model.pasteQueuePosition == 1 && !h.model.pasteQueueAwaiting && clipboard(h.raw) == "first")
        _ = try await h.store.apply(h.store.preview(.delete([h.ids[1]])).token)
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { !h.model.pasteQueueActive && h.recorder.feedback.last?.0 == "已发送粘贴指令 3/3（第 2 项已不存在，已跳过）" }
        #expect(clipboard(h.raw) == "third")
    }

    /// 队列浮窗：中途跳过的说明留在浮窗；普通成功只更新进度；全部失效与最后一步的失败、回退仍有提示，by AI.Coding。
    @Test func queuePanelKeepsSkipNotes() async throws {
        let h = try await harness(); defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        h.model.showsQueuePanel = true
        // 中途跳过：A失效、B成功、C待粘贴。
        h.model.startPasteQueue(h.ids)
        _ = try await h.store.apply(h.store.preview(.delete([h.ids[0]])).token)
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.apps.events == 1 && h.model.pasteQueueWarning != nil }
        #expect(clipboard(h.raw) == "second" && h.model.pasteQueuePosition == 2 && h.model.pasteQueueActive)
        #expect(h.model.pasteQueueWarning == "第 1 项已不存在，已跳过" && h.recorder.feedback.isEmpty)
        // 普通成功只更新进度；最后一步结束后由提示收尾。
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { !h.recorder.feedback.isEmpty }
        #expect(h.recorder.feedback.map(\.0) == ["已发送粘贴指令 3/3"] && !h.model.pasteQueueActive)
    }
    @Test func queuePanelReportsExhaustionAndLastStep() async throws {
        let h = try await harness(); defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        h.model.showsQueuePanel = true
        h.model.startPasteQueue(h.ids)
        // 位置在记录使用前就已前进；以浮窗刷新作为本步完成的信号。
        var changes = 0; h.model.pasteQueueChanged = { changes += 1 }
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { changes > 0 }
        #expect(h.model.pasteQueueWarning == nil && h.recorder.feedback.isEmpty)
        // 剩余全部失效：队列结束并提示跳过的项。
        _ = try await h.store.apply(h.store.preview(.delete([h.ids[1], h.ids[2]])).token)
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { !h.recorder.feedback.isEmpty }
        #expect(!h.model.pasteQueueActive && h.recorder.feedback.last?.0 == "第 2、3 项已不存在，已跳过" && h.recorder.feedback.last?.1 == true)
        // 最后一步失败：不前进，浮窗写出原因；随后回退复制结束队列并提示。
        let more = try await harness(); defer { more.model.stopPasteQueue(); try? FileManager.default.removeItem(at: more.root) }
        more.model.showsQueuePanel = true
        more.model.startPasteQueue(Array(more.ids.prefix(2)))
        var steps = 0; more.model.pasteQueueChanged = { steps += 1 }
        more.model.pasteQueueNext(target: more.apps.remembered)
        try await until(more) { steps > 0 }
        #expect(more.model.pasteQueuePosition == 1)
        more.raw.writeOK = false
        more.model.pasteQueueNext(target: more.apps.remembered)
        try await until(more) { more.model.pasteQueueWarning?.contains("（1/2）") == true }
        #expect(more.model.pasteQueuePosition == 1 && more.recorder.feedback.isEmpty)
        more.raw.writeOK = true
        // 最后一项权限回退：队列等待用户确认，避免误跳过。
        more.apps.permitted = false
        more.model.pasteQueueNext(target: more.apps.remembered)
        try await until(more) { more.model.pasteQueueAwaiting && !more.model.pasteQueueBusy }
        #expect(more.model.pasteQueueActive && more.model.pasteQueuePosition == 1 && clipboard(more.raw) == "second")
        more.model.confirmPasteQueueManualPaste()
        #expect(!more.model.pasteQueueActive && more.recorder.feedback.last?.0 == "已确认手动粘贴 2/2")
    }

    /// 快捷键冲突时不启动；少于两项不启动；手动结束注销快捷键，by AI.Coding。
    @Test func registrationAndManualStop() async throws {
        let failing = try await harness(registerOK: false); defer { try? FileManager.default.removeItem(at: failing.root) }
        failing.model.startPasteQueue(failing.ids)
        #expect(!failing.model.pasteQueueActive && failing.model.message.contains("注册冲突"))
        let h = try await harness(); defer { try? FileManager.default.removeItem(at: h.root) }
        h.model.startPasteQueue([h.ids[0]])
        #expect(!h.model.pasteQueueActive && h.recorder.registered == 0)
        h.model.startPasteQueue(h.ids); h.model.stopPasteQueue()
        #expect(!h.model.pasteQueueActive && h.recorder.unregistered == 1 && h.model.pasteQueueStatus == nil)
    }

    /// LC-008：写入失败保留当前位置，重试不会跳过该项。
    @Test func failedWriteKeepsQueuePosition() async throws {
        let h = try await harness(); defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        h.model.startPasteQueue(h.ids); h.raw.writeOK = false
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.recorder.feedback.count == 2 }
        #expect(h.model.pasteQueuePosition == 0 && h.apps.events == 0)
        h.raw.writeOK = true
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.apps.events == 1 }
        #expect(clipboard(h.raw) == "first")
    }

    /// LC-009：活动队列快捷键替换成功才持久化；冲突时保持旧配置和提示。
    @Test func activeQueueShortcutCommitAndConflict() async throws {
        let h = try await harness(); defer { h.model.stopPasteQueue(); h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        try await h.model.start(); h.model.capture.stop()
        h.model.startPasteQueue(h.ids)
        let previous = h.model.settings.queueShortcut
        var proposed = previous; proposed.keyCode = previous.keyCode == 8 ? 9 : 8
        h.model.updateSettings { $0.queueShortcut = proposed }
        try await until(h) { h.model.settings.queueShortcut == proposed }
        #expect(h.model.pasteQueueStatus?.contains(HotKeyService.label(proposed)) == true)
        h.model.registerQueueShortcut = { _ in false }
        h.model.updateSettings { $0.queueShortcut = previous }
        try await until(h) { h.model.message.contains("队列快捷键注册冲突") }
        #expect(h.model.settings.queueShortcut == proposed)
        #expect(try await h.store.settings().queueShortcut == proposed)
    }

    private func copyCount(_ h: Harness, _ id: ClipID) async throws -> Int { try await h.store.search(.init()).items.first { $0.id == id }?.copyCount ?? -1 }

    /// A3：权限/目标回退（.fallback）同样停在当前项；重试成功只发送一次粘贴并只推进一次，复制次数只记一次，by AI.Coding。
    @Test func fallbackAwaitsAndRetrySendsOnce() async throws {
        let h = try await harness(); defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        let before = try await copyCount(h, h.ids[0])
        h.model.startPasteQueue(h.ids)
        h.apps.permitted = false
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.model.pasteQueueAwaiting && h.recorder.feedback.count == 2 }
        #expect(h.model.pasteQueuePosition == 0 && h.apps.events == 0 && clipboard(h.raw) == "first")
        #expect(h.recorder.feedback.last?.0 == "当前项已复制，请授予当前LocalClip辅助功能权限后点“重试当前项”（0/3）")
        h.raw.user("user-manual")
        h.model.pasteQueueNext(target: h.apps.remembered)
        #expect(h.model.pasteQueuePosition == 0 && h.apps.events == 0 && clipboard(h.raw) == "user-manual")
        #expect(h.recorder.feedback.last?.0.contains("剪贴板已变化") == true)
        h.apps.permitted = true
        h.model.pasteQueueNext(target: h.apps.remembered, retry: true)
        h.model.pasteQueueNext(target: h.apps.remembered, retry: true)   // 处理中重入被忽略
        try await until(h) { h.apps.events == 1 && !h.model.pasteQueueAwaiting }
        try await Task.sleep(for: .milliseconds(50))
        #expect(h.apps.events == 1 && h.model.pasteQueuePosition == 1 && clipboard(h.raw) == "first")
        #expect(h.recorder.feedback.last?.0 == "已发送粘贴指令 1/3")
        #expect(try await copyCount(h, h.ids[0]) == before + 1)
        // 处理完毕后不再等待确认，下一次快捷键照常粘贴第二项。
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.apps.events == 2 }
        #expect(clipboard(h.raw) == "second" && h.model.pasteQueuePosition == 2)
    }

    /// 权限和普通回退即使有相同的外部提示，也按实际原因引导用户，by AI.Coding。
    @Test(arguments: [true, false])
    func queueUsesFallbackKindInsteadOfItsMessage(_ permissionDenied: Bool) async throws {
        let h = try await harness()
        defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        let legacyMessage = "请授予当前LocalClip辅助功能权限，之后在目标应用重新打开历史"
        h.apps.permitted = !permissionDenied
        if !permissionDenied { h.apps.terminalFocusFailure = legacyMessage }
        h.model.startPasteQueue(h.ids)
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.model.pasteQueueAwaiting && !h.model.pasteQueueBusy }
        let expected = permissionDenied ? "请授予当前LocalClip辅助功能权限后点“重试当前项”" : legacyMessage
        #expect(h.recorder.feedback.last?.0 == "当前项已复制，\(expected)（0/3）")
        #expect(h.model.pasteQueuePosition == 0 && h.apps.events == 0 && clipboard(h.raw) == "first")
    }

    #if DEBUG
    /// 纯文本已生成后遇到的错误仍使用既有文案，但不会提示改用原格式，by AI.Coding。
    @Test func laterPayloadFailureDoesNotOfferOriginalFormat() async throws {
        let h = try await harness()
        defer { h.model.stopPasteQueue(); h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        try await h.model.start()
        h.model.capture.stop()
        h.model.updateSettings { $0.defaultFormat = .plainText }
        try await until(h) { h.model.settings.defaultFormat == .plainText }
        h.model.paste.outputPreparedForTesting = { throw StoreError.corruptPayload }
        h.model.startPasteQueue(h.ids)
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { !h.model.pasteQueueBusy }
        #expect(h.recorder.feedback.last?.0 == "所选内容包含无文本项目，不能纯文本输出；请使用原格式（0/3）")
        #expect(!h.model.pasteQueueNeedsOriginal && !h.model.pasteQueueAwaiting)
        #expect(h.model.pasteQueuePosition == 0 && h.apps.events == 0 && h.raw.items.isEmpty)
    }
    #endif

    /// 等待期间即使未再次按快捷键，也不能继续引导用户粘贴新复制的内容，by AI.Coding。
    @Test func staleManualPasteWarningUpdatesWithoutKey() async throws {
        let h = try await harness(); defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        h.model.showsQueuePanel = true
        h.apps.terminalFocusFailure = "无法确认输入位置，请在目标处按 ⌘V"
        h.model.startPasteQueue(h.ids)
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.model.pasteQueueAwaiting && !h.model.pasteQueueBusy }
        h.raw.user("other")
        try await until(h) { h.model.pasteQueueWarning?.contains("剪贴板已变化") == true }
        // 用户可能在复制新内容前已经粘贴完毕，仍可确认且只推进一次。
        h.model.confirmPasteQueueManualPaste()
        h.model.confirmPasteQueueManualPaste()
        #expect(clipboard(h.raw) == "other" && h.model.pasteQueuePosition == 1 && h.apps.events == 0)
    }

    /// 无文本表示的单项只在明确操作后恢复原格式或跳过，不改变后续项的默认格式，by AI.Coding。
    @Test(arguments: ["original", "skip", "manual", "imageHTML", "imageBlank", "imageZero", "quotedImageHTML"])
    func plainTextQueueResolvesOneImage(_ action: String) async throws {
        let h = try await harness()
        defer { h.model.stopPasteQueue(); h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        try await h.model.start(); h.model.capture.stop()
        h.model.updateSettings { $0.defaultFormat = .plainText }
        try await until(h) { h.model.settings.defaultFormat == .plainText }
        let png = try ImageFixtures.image(width: 32, height: 32, type: SupportedType.png)
        let type = action == "imageHTML" || action == "quotedImageHTML" ? SupportedType.html : SupportedType.png
        let alt = action == "quotedImageHTML" ? "alt='A > B' " : ""
        let bytes = type == SupportedType.html ? Data("<p><img \(alt)src=\"data:image/png;base64,\(png.base64EncodedString())\"></p>".utf8) : png
        var representations = [Representation(type, bytes)]
        if action == "imageBlank" { representations.append(.init(SupportedType.string, Data("\n".utf8))) }
        if action == "imageZero" { representations.insert(.init(SupportedType.string, Data("\u{200B}".utf8)), at: 0) }
        let payload = ClipboardPayload([.init(representations)])
        guard case .inserted(let id) = try await h.store.ingest(.init(payload: payload, revision: h.model.settings.revision), at: SystemClock().now()) else { throw StoreError.notFound }
        // 后一项同时提供文本和 HTML，能通过写出的实际类型判断原格式选择有没有泄漏。
        let rich = ClipboardPayload([.init([.init(SupportedType.string, Data("formatted".utf8)),
                                           .init(SupportedType.html, Data("<b>formatted</b>".utf8))], plainText: "formatted")])
        guard case .inserted(let textID) = try await h.store.ingest(.init(payload: rich, revision: h.model.settings.revision), at: SystemClock().now()) else { throw StoreError.notFound }
        h.model.refresh()
        try await until(h) { !h.model.historyBusy && h.model.canActOnResults && h.model.contains(id) && h.model.contains(textID) }
        h.model.showsQueuePanel = true
        h.model.startPasteQueue([id, textID, h.ids[1]])
        for _ in 0..<2 {
            h.model.pasteQueueNext(target: h.apps.remembered)
            try await until(h) { !h.model.pasteQueueBusy }
            try #require(h.model.pasteQueueNeedsOriginal && h.model.pasteQueuePosition == 0 && h.raw.items.isEmpty && h.apps.events == 0)
        }
        if action == "skip" {
            h.model.skipUnconvertibleQueueItem()
            h.model.skipUnconvertibleQueueItem()
            #expect(h.raw.items.isEmpty && h.apps.events == 0)
        } else {
            h.apps.permitted = action != "manual"
            h.model.pasteQueueNext(target: h.apps.remembered, retry: true)
            try await until(h) { !h.model.pasteQueueBusy }
            if action == "manual" {
                #expect(h.model.pasteQueueAwaiting && !h.model.pasteQueueNeedsOriginal)
                h.apps.permitted = true
                h.model.pasteQueueNext(target: h.apps.remembered, retry: true)
                try await until(h) { !h.model.pasteQueueBusy }
            }
            #expect(h.raw.items.first?[type] == bytes && h.apps.events == 1)
        }
        #expect(h.model.pasteQueuePosition == 1 && !h.model.pasteQueueNeedsOriginal)
        // 旧按钮的重复点击也不能误触下一行。
        h.model.pasteQueueNext(target: h.apps.remembered, retry: true)
        #expect(!h.model.pasteQueueBusy && h.model.pasteQueuePosition == 1)
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { !h.model.pasteQueueBusy }
        #expect(clipboard(h.raw) == "formatted" && h.raw.items.first?[SupportedType.html] == nil && h.model.pasteQueuePosition == 2)
        #expect(h.model.settings.defaultFormat == .plainText && h.apps.events == (action == "skip" ? 1 : 2))
    }

    /// 用户选择仅复制时，队列提示与实际动作一致且仍按原语义推进，by AI.Coding。
    @Test func copyOnlySettingKeepsAdvancing() async throws {
        let h = try await harness(); defer { h.model.stopPasteQueue(); h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        try await h.model.start(); h.model.capture.stop()
        h.model.updateSettings { $0.defaultAction = .copy }
        try await until(h) { h.model.settings.defaultAction == .copy }
        h.model.startPasteQueue(h.ids)
        #expect(h.model.pasteQueueActionLabel == "复制下一项")
        #expect(h.model.pasteQueueStatus?.hasSuffix("复制下一项") == true)
        #expect(h.recorder.feedback.last?.0.hasSuffix("复制下一项") == true)
        // LocalClip 自身在前台时没有外部输入目标，仅复制仍应能使用。
        h.model.pasteQueueNext(target: nil)
        try await until(h) { !h.model.pasteQueueBusy }
        #expect(h.model.pasteQueuePosition == 1 && !h.model.pasteQueueAwaiting && h.apps.events == 0 && clipboard(h.raw) == "first")
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { !h.model.pasteQueueBusy }
        #expect(h.model.pasteQueuePosition == 2 && h.apps.events == 0 && clipboard(h.raw) == "second")
    }

    /// A3：等待确认的当前项已删除时，重试只跳过并说明，不顺带粘贴下一项；新建队列与结束都清除等待状态，by AI.Coding。
    @Test func retryDeletedAwaitingItemOnlySkips() async throws {
        let h = try await harness(); defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        h.model.startPasteQueue(h.ids)
        h.apps.permitted = false
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.model.pasteQueueAwaiting }
        _ = try await h.store.apply(h.store.preview(.delete([h.ids[0]])).token)
        h.model.pasteQueueNext(target: h.apps.remembered, retry: true)
        try await until(h) { h.model.pasteQueuePosition == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!h.model.pasteQueueAwaiting && h.apps.events == 0 && clipboard(h.raw) == "first")
        #expect(h.recorder.feedback.last?.0 == "第 1 项已不存在，已跳过")
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.model.pasteQueueAwaiting }
        h.model.startPasteQueue(h.ids)
        #expect(!h.model.pasteQueueAwaiting && h.model.pasteQueuePosition == 0)
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.model.pasteQueueAwaiting }
        h.model.stopPasteQueue()
        #expect(!h.model.pasteQueueAwaiting && !h.model.pasteQueueActive)
        h.model.confirmPasteQueueManualPaste()
        #expect(h.model.pasteQueuePosition == 0 && !h.model.pasteQueueActive)
    }

    /// A3：目标失效或已变化产生的回退同样停在当前项；重试写入失败清除等待、留在当前项，快捷键可直接再试，by AI.Coding。
    @Test func targetFallbackAndFailedRetry() async throws {
        let h = try await harness(); defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        h.model.startPasteQueue(h.ids)
        h.apps.alive = false
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.model.pasteQueueAwaiting }
        #expect(h.model.pasteQueuePosition == 0 && h.apps.events == 0 && clipboard(h.raw) == "first" && h.recorder.feedback.last?.0 == "当前项已复制，请选择目标应用后粘贴（0/3）")
        h.apps.alive = true; h.raw.writeOK = false
        h.model.pasteQueueNext(target: h.apps.remembered, retry: true)
        try await until(h) { !h.model.pasteQueueAwaiting && h.recorder.feedback.last?.0 == "复制失败，请重试（0/3）" }
        #expect(h.model.pasteQueuePosition == 0 && h.apps.events == 0)
        h.raw.writeOK = true
        h.apps.current = TargetToken(pid: 999, bundleID: "local.other", launchedAt: 1)
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.model.pasteQueueAwaiting }
        #expect(h.model.pasteQueuePosition == 0 && h.apps.events == 0 && h.recorder.feedback.last?.0.hasPrefix("当前项已复制，目标已变化") == true)
        h.apps.current = nil
        h.model.pasteQueueNext(target: h.apps.remembered)
        #expect(h.model.pasteQueuePosition == 0 && h.apps.events == 0)
        h.model.pasteQueueNext(target: h.apps.remembered, retry: true)
        try await until(h) { h.apps.events == 1 }
        #expect(h.model.pasteQueuePosition == 1 && !h.model.pasteQueueAwaiting)
    }

    /// A3：重试在途时确认被忽略且按钮禁用；重试在途换新队列，旧结果不推进新队列也不进入等待，by AI.Coding。
    @Test func retryInFlightIgnoresConfirmAndNewQueue() async throws {
        let h = try await harness(); defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        h.model.startPasteQueue(h.ids)
        h.apps.permitted = false
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.model.pasteQueueAwaiting && !h.model.pasteQueueBusy }
        h.model.pasteQueueNext(target: h.apps.remembered, retry: true)
        #expect(h.model.pasteQueueBusy)
        h.model.confirmPasteQueueManualPaste()
        #expect(h.model.pasteQueuePosition == 0 && h.model.pasteQueueAwaiting)
        h.model.startPasteQueue(Array(h.ids.reversed()))
        try await Task.sleep(for: .milliseconds(150))
        #expect(h.model.pasteQueuePosition == 0 && !h.model.pasteQueueAwaiting && !h.model.pasteQueueBusy && h.apps.events == 0)
        h.apps.permitted = true
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.apps.events == 1 }
        #expect(clipboard(h.raw) == "third")
    }

    /// 已遇到纯文本不兼容项，切换设置后按钮、提示及下一次实际输出必须一致。
    @Test func formatChangeUpdatesPausedQueueWithoutWriting() async throws {
        let h = try await harness()
        defer { h.model.stopPasteQueue(); h.model.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        try await h.model.start(); h.model.capture.stop()
        h.model.updateSettings { $0.defaultFormat = .plainText }
        try await until(h) { h.model.settings.defaultFormat == .plainText }
        let png = try ImageFixtures.image(width: 8, height: 8, type: SupportedType.png)
        let snapshot = ClipboardSnapshot(payload: .init([.init([.init(SupportedType.png, png)])]), revision: h.model.settings.revision)
        guard case .inserted(let id) = try await h.store.ingest(snapshot, at: SystemClock().now()) else { throw StoreError.notFound }
        try await until(h) { h.model.contains(id) && !h.model.historyBusy }
        h.model.showsQueuePanel = true
        h.model.startPasteQueue([id, h.ids[0]])
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { !h.model.pasteQueueBusy && h.model.pasteQueueNeedsOriginal }
        let warning = try #require(h.model.pasteQueueWarning)
        for format in [OutputFormat.original, .plainText, .original] {
            h.model.updateSettings { $0.defaultFormat = format }
            try await until(h) { h.model.settings.defaultFormat == format }
            #expect(h.model.pasteQueueNeedsOriginal == (format == .plainText))
            #expect(h.model.pasteQueueWarning == (format == .plainText ? warning : nil))
            #expect(h.model.pasteQueuePosition == 0 && h.raw.items.isEmpty && h.apps.events == 0)
        }
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { !h.model.pasteQueueBusy }
        #expect(h.raw.items.first?[SupportedType.png] == png && h.apps.events == 1 && h.model.pasteQueuePosition == 1)
    }

    /// A3：等待确认时浮窗显示两个按钮，宽度不超出浮窗，高度大于普通状态，by AI.Coding。
    @Test func awaitingPanelLayoutFits() async throws {
        _ = NSApplication.shared
        let h = try await harness(); defer { h.model.stopPasteQueue(); try? FileManager.default.removeItem(at: h.root) }
        h.model.showsQueuePanel = true
        h.model.startPasteQueue(h.ids)
        let normal = NSHostingView(rootView: PasteQueueView(model: h.model)).fittingSize
        h.apps.permitted = false
        h.model.pasteQueueNext(target: h.apps.remembered)
        try await until(h) { h.model.pasteQueueAwaiting && h.model.pasteQueueWarning != nil }
        let awaiting = NSHostingView(rootView: PasteQueueView(model: h.model)).fittingSize
        #expect(awaiting.width <= 262 && awaiting.height > normal.height)
    }
}
