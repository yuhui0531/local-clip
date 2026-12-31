// A4：明确未提交的磁盘不足有限重试；临时SQLite + 注入存储故障 + fake剪贴板，不填满磁盘、不触碰用户剪贴板，by AI.Coding。
import Foundation
import os
import Testing
import LocalClipCore
@testable import LocalClipMac

/// 只在测试布防后于指定提交点抛错；beforeReplace在事务内、COMMIT之前，afterReplace在COMMIT之后。
final class StoreFault: StorageFaultInjector, @unchecked Sendable {
    private let lock = NSLock()
    private var remaining = 0, point = FaultPoint.beforeReplace, error = StoreError.diskFull, thrown = 0
    func arm(_ count: Int, at point: FaultPoint = .beforeReplace, error: StoreError = .diskFull) {
        lock.withLock { remaining = count; self.point = point; self.error = error; thrown = 0 }
    }
    var failures: Int { lock.withLock { thrown } }
    func check(_ point: FaultPoint) throws {
        try lock.withLock {
            guard point == self.point, remaining > 0 else { return }
            remaining -= 1; thrown += 1; throw error
        }
    }
}

/// 重试屏障：到达计数，打开前挂起。
@MainActor private final class RetryGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var arrivals = 0, passed = 0
    private var isOpen = false
    func wait() async {
        arrivals += 1
        if !isOpen { await withCheckedContinuation { waiters.append($0) } }
        passed += 1
    }
    func open() { isOpen = true; waiters.forEach { $0.resume() }; waiters = [] }
}
// 每个参数样本都会开启独立 SQLite 存储并阻塞提交。串行执行以免彼此占用写盘与主线程时间。
@Suite(.serialized) @MainActor struct CaptureRetryTests {
    private struct Harness { let root: URL, store: HistoryStore, fault: StoreFault, raw: RawBoard, capture: CaptureCoordinator, states: Box }
    private final class Box { var states: [String] = []; var source = SourceAttribution(bundleID: "local.a4.old", name: "OldSource") }
    private func harness(delay: Duration = .milliseconds(20)) async throws -> Harness {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fault = StoreFault(), store = try HistoryStore(location: root, faults: fault), raw = RawBoard(), box = Box()
        let board = MacPasteboardClient(access: raw, observedSource: { _ in box.source })
        let capture = CaptureCoordinator(board: board, store: store)
        capture.retryDelay = delay
        try await capture.start(); capture.stop()
        capture.onState = { box.states.append($0) }
        return .init(root: root, store: store, fault: fault, raw: raw, capture: capture, states: box)
    }
    private func until(_ predicate: () async throws -> Bool, seconds: Int = 5, line: Int = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while try await !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(try await predicate(), "line \(line)")
    }
    private func items(_ store: HistoryStore, _ text: String) async throws -> [ClipSummary] { try await store.search(.init(text)).items }

    /// 复现造数据漏条：轮询落在 clearContents 与写入之间时看到空板，写入后计数不变；30 条须全部入库，by AI.Coding。
    @Test func pollBetweenClearAndWriteKeepsCopy() async throws {
        let h = try await harness(); defer { h.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        for index in 1...30 {
            h.raw.count += 1; h.raw.items = []; h.capture.tick()
            h.raw.items = [[SupportedType.string: Data("SEED-\(index)".utf8)]]; h.capture.tick()
            // 每条等入库再写下一条，排除有界队列 .busy 丢弃的干扰。
            try await until { try await items(h.store, "SEED").count == index }
        }
    }
    /// 隔离证明：注入点在COMMIT之前，失败后库内无记录、修订号不变；之后同一快照（原captureID）补存一次，复制次数为1。
    @Test func diskFullBeforeCommitIsRetriedOnce() async throws {
        let h = try await harness(); defer { h.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let revision = try await h.store.search(.init()).revision
        h.fault.arm(1)
        await #expect(throws: StoreError.diskFull) { try await h.store.ingest(.init(payload: .init([.init([.init(SupportedType.string, Data("A4-PROBE".utf8))])])), at: SystemClock().now()) }
        let after = try await h.store.search(.init()).revision
        #expect(try await items(h.store, "A4-PROBE").isEmpty && after == revision)
        h.fault.arm(1)
        h.raw.user("A4-ONCE"); h.capture.tick()
        try await until { try await items(h.store, "A4-ONCE").count == 1 }
        #expect(h.fault.failures == 1 && h.states.states.contains("磁盘空间不足，稍后重试保存") && h.capture.state == "正常")
        #expect(try await items(h.store, "A4-ONCE").first?.copyCount == 1)
    }

    /// 持续失败：首次加3次重试后如实报告未记录，不再继续；随后新复制照常保存，旧快照不会被补存。
    @Test func persistentFailureStopsAfterBound() async throws {
        let h = try await harness(); defer { h.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        h.fault.arm(100)
        h.raw.user("A4-LOST"); h.capture.tick()
        // 退避合计不足0.2秒；完整并行套件中主线程被其他测试占用时放宽等待上限，不改变断言，by AI.Coding。
        try await until({ h.capture.state == "磁盘空间不足，未记录" }, seconds: 15)
        #expect(h.fault.failures == 1 + CaptureCoordinator.maxRetryAttempts)
        try await Task.sleep(for: .milliseconds(300))
        #expect(h.fault.failures == 1 + CaptureCoordinator.maxRetryAttempts)
        h.fault.arm(0)
        h.raw.user("A4-NEXT"); h.capture.tick()
        try await until { try await items(h.store, "A4-NEXT").count == 1 }
        #expect(try await items(h.store, "A4-LOST").isEmpty)
    }

    #if DEBUG
    /// 第一项到达文件读取前暂停或停止，许可撤销后不再进入第二个文件，by AI.Coding。
    @Test(arguments: [false, true])
    func filePreparationStopsOpeningFilesWhenCaptureIsRevoked(_ stops: Bool) async throws {
        let h = try await harness()
        let fm = FileManager.default
        let sourceRoot = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { h.capture.stop(); try? fm.removeItem(at: h.root); try? fm.removeItem(at: sourceRoot) }
        try fm.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        let files = [sourceRoot.appendingPathComponent("first.txt"), sourceRoot.appendingPathComponent("second.txt")]
        for url in files { try Data(url.lastPathComponent.utf8).write(to: url) }
        let readCandidates = OSAllocatedUnfairLock(initialState: [String]())
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        await h.store.setBeforeFileCopyRead { url in
            let first = readCandidates.withLock { paths in paths.append(url.lastPathComponent); return paths.count == 1 }
            if first { _ = release.wait(timeout: .now() + .seconds(10)) }
        }
        h.raw.items = files.map { [SupportedType.fileURL: Data($0.absoluteString.utf8)] }
        h.raw.count += 1
        await h.capture.poll()
        try await until { readCandidates.withLock { $0.count } == 1 }
        if stops { h.capture.stop() } else { h.capture.requestPause() }
        release.signal()
        try await until { !h.capture.preparingFileCopiesForTesting }
        #expect(readCandidates.withLock { $0 } == ["first.txt"])
        #expect(try await h.store.search(.init()).items.isEmpty)
    }

    /// 首次提交失败后原址被替换。只有明确再复制才能把新版保存为历史副本，by AI.Coding。
    @Test(arguments: [false, true])
    func diskRetryKeepsTheCapturedFileVersion(_ copiesReplacement: Bool) async throws {
        let h = try await harness()
        let fm = FileManager.default
        let sourceRoot = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { h.capture.stop(); try? fm.removeItem(at: h.root); try? fm.removeItem(at: sourceRoot) }
        try fm.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
        let source = sourceRoot.appendingPathComponent("cached-file.txt")
        let first = Data("original".utf8), replacement = Data("replacement".utf8)
        try first.write(to: source)
        let gate = RetryGate()
        h.capture.retryBarrier = { await gate.wait() }
        defer { gate.open() }
        h.fault.arm(1)
        h.raw.items = [[SupportedType.fileURL: Data(source.absoluteString.utf8)]]
        h.raw.count += 1
        await h.capture.poll()
        try await until { gate.arrivals == 1 }
        #expect(h.fault.failures == 1)
        #expect(try await h.store.search(.init()).items.isEmpty)

        try replacement.write(to: source, options: .atomic)
        if copiesReplacement {
            h.raw.count += 1
            await h.capture.poll()
            try await until { try await h.store.search(.init()).items.first?.copyCount == 1 }
        }
        try fm.removeItem(at: source)
        gate.open()
        await h.capture.stopAndDrain()

        let rows = try await h.store.search(.init()).items
        try #require(rows.count == 1)
        #expect(rows[0].copyCount == (copiesReplacement ? 2 : 1))
        let access = try await h.store.exportAccess(id: rows[0].id)
        #expect(try access.savedFileData(index: 0) == (copiesReplacement ? replacement : first))
    }

    /// 用可控时钟区分截止时间与恢复就绪，覆盖定时唤醒和系统唤醒两条基线路径，by AI.Coding。
    @Test(arguments: [false, true])
    func timedPauseRebuildsBaselineBeforeRecording(_ wakesFromSleep: Bool) async throws {
        final class Clock: ClipClock, @unchecked Sendable {
            private let lock = NSLock()
            private var time = SystemClock().now()
            func now() -> Instant { lock.withLock { time } }
            func advance(_ milliseconds: Int64) { lock.withLock { time += milliseconds } }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = Clock(), raw = RawBoard()
        let store = try HistoryStore(location: root, clock: clock)
        var settings = try await store.settings()
        settings.pauseUntil = clock.now() + 60_000
        _ = try await store.updateCaptureSettings(settings)
        let capture = CaptureCoordinator(board: MacPasteboardClient(access: raw, clock: clock), store: store, clock: clock)
        let gate = RetryGate()
        capture.timedResumeBarrier = { await gate.wait() }
        defer { capture.stop(); gate.open() }
        try await capture.start()
        try await until { gate.arrivals == 1 }
        raw.user("before-deadline")
        await capture.poll()
        #expect(raw.reads.isEmpty && capture.isTimedPausePending)
        if wakesFromSleep { capture.prepareForSleep() }
        clock.advance(60_001)
        raw.user("before-ready")
        #expect(capture.state == "定时暂停" && capture.isTimedPausePending)
        if wakesFromSleep { capture.resumeAfterWake() }
        gate.open()
        try await until { !capture.isTimedPausePending && capture.state == "正常" }
        #expect(raw.reads.isEmpty)
        raw.user("first-after-ready")
        await capture.poll()
        await capture.stopAndDrain()
        let rows = try await store.search(.init()).items
        #expect(raw.reads == [SupportedType.string])
        #expect(rows.map(\.preview) == ["first-after-ready"] && rows.map(\.copyCount) == [1])
    }

    /// 后台读取新一代时可被提供者阻塞，已固定正文仍应及时释放 FIFO 空位。
    @Test func completedPreReadsDrainWhileWorkerIsBlocked() async throws {
        let h = try await harness()
        defer { h.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let buffered = (0..<PreReadBuffer.limit).map { index -> ClipboardSnapshot in
            let label = "buffered-\(index)"
            h.raw.user(label)
            let representations = [Representation(SupportedType.string, Data(label.utf8)),
                                   Representation(SupportedType.html, Data("<b>\(label)</b>".utf8))]
            return .init(payload: .init([.init(representations)]), count: h.raw.count)
        }
        await h.capture.installSealedPreReadsForTesting(buffered)
        let started = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        h.capture.enqueuePreReaderOperationForTesting {
            started.withLock { $0 = true }
            _ = release.wait(timeout: .now() + .seconds(5))
        }
        try await until { started.withLock { $0 } }
        var committed: [Int] = []
        h.capture.storedSnapshotForTesting = { snapshot, _ in committed.append(snapshot.changeCount) }
        let drain = Task { await h.capture.poll() }
        try await until({ committed.count == buffered.count }, seconds: 1)
        #expect(committed == buffered.map(\.changeCount))
        release.signal()
        await drain.value
        await h.capture.stopAndDrain()
        #expect(try await h.store.search(.init()).items.count == buffered.count)
        #expect(h.raw.reads.isEmpty)
    }

    /// 模拟消费者等写入空间时漏掉下一次通知。预读顺序、唤醒基线和暂停各自独立。
    @Test(arguments: ["fallback", "wake", "pause", "sleepQuit"])
    func bufferedEventsWhileWaitingForQueueSpace(_ transition: String) async throws {
        let h = try await harness(); defer { h.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        var committed: [Int] = []
        h.capture.onCommit = { [weak capture = h.capture] in
            if let count = capture?.committingChangeCount { committed.append(count) }
        }
        let gate = RetryGate()
        h.capture.beforeCaptureCommit = { _ in await gate.wait() }
        defer { gate.open() }
        h.raw.user("queued-1"); h.capture.tick()
        try await until { gate.arrivals == 1 }
        for i in 2...9 { h.raw.user("queued-\(i)"); h.capture.tick() }
        let buffered = (10...11).map { index -> ClipboardSnapshot in
            h.raw.user("queued-\(index)")
            let item = PasteboardItemValue([.init(SupportedType.string, Data("queued-\(index)".utf8))], declaredTypes: [SupportedType.string])
            return .init(payload: .init([item]), count: h.raw.count)
        }
        await h.capture.installSealedPreReadsForTesting(buffered)
        let pending = Task { await h.capture.poll() }
        try await until { h.capture.waitingForQueueSpace }
        if transition == "wake" || transition == "sleepQuit" { h.capture.prepareForSleep() }
        h.raw.user("queued-12")
        if transition == "wake" { h.capture.resumeAfterWake() }
        h.capture.fallBackToPolling()
        #expect(!h.capture.usesChangeEvents && h.capture.eventFallback == .missingHint)
        if transition == "pause" { h.capture.requestPause() }
        gate.open()
        await pending.value
        await h.capture.poll()
        await h.capture.stopAndDrain()
        let rows = try await h.store.search(.init()).items
        let expectedCount = transition == "pause" ? 0 : transition == "fallback" ? 12 : 11
        // 同一毫秒内的数据库展示顺序有 ID 次排序。按真实提交回调核验 FIFO，另核对最终内容集合。
        #expect(committed == (0..<expectedCount).map { $0 + 2 })
        #expect(Set(rows.map(\.preview)) == Set((0..<expectedCount).map { "queued-\($0 + 1)" }))
        #expect(rows.allSatisfy { $0.copyCount == 1 })
        #expect(h.raw.reads.count == (transition == "fallback" ? 10 : 9))
    }

    /// 删除发生在首写提交前。相同内容还在采集队列、等候队列空间的读取或预读 FIFO 里。
    @Test(arguments: ["delete", "clear"], [false, true])
    func deletionBeforeFirstWrite(_ operation: String, preRead: Bool) async throws {
        let h = try await harness(); defer { h.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let payload = ClipboardPayload([.init([.init(SupportedType.string, Data("target".utf8))], declaredTypes: [SupportedType.string])])
        guard case .inserted(let id) = try await h.store.ingest(.init(payload: payload), at: SystemClock().now()) else {
            throw StoreError.ioFailure
        }
        let gate = RetryGate()
        h.capture.beforeCaptureCommit = { attempt in if attempt == 0 { await gate.wait() } }
        defer { gate.open() }
        h.raw.user("target"); h.capture.tick()
        try await until { gate.arrivals == 1 }
        for i in 0..<8 {
            h.raw.user(i == 0 ? "target" : "other-\(i)")
            h.capture.tick()
        }
        if preRead {
            h.raw.user("target")
            await h.capture.installSealedPreReadsForTesting([.init(payload: payload, count: h.raw.count)])
        }
        let blocked = Task {
            if !preRead {
                for i in 8..<32 { h.raw.user("other-\(i)"); await h.capture.poll() }
                h.raw.user("target")
            }
            await h.capture.poll()
        }
        try await until { h.capture.waitingForQueueSpace }
        #expect(h.raw.reads.count == (preRead ? 9 : 34))
        let preview = try await h.store.preview(operation == "clear" ? .clearOrdinary : .delete([id]))
        _ = try await h.capture.applyHistoryChange(preview)
        if preRead { h.capture.fallBackToPolling() }
        gate.open()
        await blocked.value
        await h.capture.poll()
        await h.capture.stopAndDrain()
        let afterDeletion = try await h.store.search(.init()).items
        #expect(!afterDeletion.contains { $0.preview == "target" })
        #expect(afterDeletion.count == (operation == "clear" ? 0 : preRead ? 7 : 31))
        h.raw.user("target")
        await h.capture.poll()
        await h.capture.stopAndDrain()
        #expect(try await items(h.store, "target").map(\.copyCount) == [1])
    }

    @Test(arguments: ["tiny", "larger", "image", "file", "mixed"])
    func compactPollingBufferIsBoundedAndClearedOnPause(_ kind: String) async throws {
        let h = try await harness(); defer { h.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let gate = RetryGate()
        h.capture.beforeCaptureCommit = { _ in await gate.wait() }
        defer { gate.open() }
        h.raw.user("blocked-first"); h.capture.tick()
        try await until { gate.arrivals == 1 }
        let producer = Task {
            for i in 1...33 {
                h.raw.user("item-\(i)")
                if i == 9 {
                    switch kind {
                    case "larger": h.raw.items = [[SupportedType.string: Data(repeating: 65, count: 4097)]]
                    case "image": h.raw.items = [[SupportedType.png: Data([1])]]
                    case "file": h.raw.items = [[SupportedType.fileURL: Data("file:///localclip-test.txt".utf8)]]
                    case "mixed": h.raw.items[0][SupportedType.html] = Data("<p>item</p>".utf8)
                    default: break
                    }
                }
                await h.capture.poll()
            }
        }
        try await until { h.capture.waitingForQueueSpace }
        #expect(h.raw.count == (kind == "tiny" ? 35 : 11))
        h.capture.requestPause()
        gate.open()
        await producer.value
        await h.capture.stopAndDrain()
        #expect(try await h.store.search(.init()).items.isEmpty)
    }

    @Test func wakePreservesAcceptedQueueAndRetryButNeverBackfills() async throws {
        let h = try await harness(); defer { h.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let gate = RetryGate(); h.capture.retryBarrier = { await gate.wait() }
        defer { gate.open() }
        h.fault.arm(1)
        h.raw.user("before-retry"); h.capture.tick()
        try await until { gate.arrivals == 1 }
        h.raw.user("before-queue"); h.capture.tick()
        h.capture.prepareForSleep()
        h.raw.user("unknown-during-sleep"); h.capture.tick()
        h.capture.resumeAfterWake()
        await h.capture.poll()
        #expect(h.raw.reads.count == 2)
        h.raw.user("after-wake")
        await h.capture.poll()
        gate.open()
        await h.capture.stopAndDrain()
        let rows = try await h.store.search(.init()).items
        #expect(Set(rows.map(\.preview)) == ["before-retry", "before-queue", "after-wake"])
        #expect(rows.allSatisfy { $0.copyCount == 1 })
    }

    @Test func wakePreservesUncommittedPause() async throws {
        let h = try await harness(); defer { h.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        h.capture.requestPause()
        h.capture.prepareForSleep()
        h.raw.user("private-sleep")
        h.capture.resumeAfterWake()
        await h.capture.refreshCapacity()
        h.raw.user("private-after-wake")
        await h.capture.poll()
        #expect(h.capture.state == "正在暂停")
        #expect(h.raw.reads.isEmpty)
        #expect(try await h.store.search(.init()).items.isEmpty)
    }

    /// 退避已结束、持久策略已读取，提交前发生清空、定向删除、无关删除或删除失败。
    @Test(arguments: ["clear", "delete", "unrelated", "stale"])
    func deletionWhileRetryIsPreparingToCommit(_ operation: String) async throws {
        let h = try await harness(); defer { h.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let gate = RetryGate()
        h.capture.retryBarrier = {}
        h.capture.beforeCaptureCommit = { attempt in if attempt > 0 { await gate.wait() } }
        defer { gate.open() }
        let original = operation == "unrelated" ? "unrelated" : "pending"
        let payload = ClipboardPayload([.init([.init(SupportedType.string, Data(original.utf8))])])
        guard case .inserted(let id) = try await h.store.ingest(.init(payload: payload), at: SystemClock().now()) else {
            throw StoreError.ioFailure
        }
        h.fault.arm(1)
        h.raw.user("pending"); h.capture.tick()
        try await until { gate.arrivals == 1 }
        let preview = try await h.store.preview(operation == "clear" ? .clearOrdinary : .delete([id]))
        if operation == "stale" {
            _ = try await h.capture.applyHistoryChange(h.store.preview(.favorite(id, true)))
            await #expect(throws: StoreError.stalePreview) { try await h.capture.applyHistoryChange(preview) }
        } else {
            _ = try await h.capture.applyHistoryChange(preview)
        }
        gate.open()
        try await until { gate.passed == 1 }
        h.raw.user("new-copy")
        await h.capture.poll()
        await h.capture.stopAndDrain()
        let rows = try await h.store.search(.init()).items
        #expect(rows.filter { $0.preview == "new-copy" }.count == 1)
        let pendingCount = rows.first { $0.preview == "pending" }?.copyCount ?? 0
        #expect(pendingCount == (operation == "stale" ? 2 : operation == "unrelated" ? 1 : 0))
        #expect(!rows.contains { $0.preview == "unrelated" })
    }

    /// 等待重试期间暂停：快照作废不再落库；添加排除来源：重试前用最新策略复核后拒绝。
    /// 重试由屏障放行，不依赖退避计时与测试步骤之间的时间窗口。
    @Test func pauseOrExclusionCancelsPendingRetry() async throws {
        let h = try await harness(); defer { h.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        var gate = RetryGate(); h.capture.retryBarrier = { [g = gate] in await g.wait() }
        h.fault.arm(1)
        h.raw.user("A4-PAUSED"); h.capture.tick()
        // 等重试任务真正停在屏障上再暂停；负载下任务启动晚于状态文字，先暂停会让它根本到不了屏障。
        try await until { h.capture.state == "磁盘空间不足，稍后重试保存" && gate.arrivals == 1 }
        h.capture.requestPause()
        gate.open()
        try await until { gate.passed == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await items(h.store, "A4-PAUSED").isEmpty && h.fault.failures == 1)

        var settings = try await h.store.settings(); settings.captureEnabled = true
        settings = try await h.store.updateCaptureSettings(settings); h.capture.updatePolicy(settings)
        gate = RetryGate(); h.capture.retryBarrier = { [g = gate] in await g.wait() }
        h.fault.arm(1)
        h.raw.user("A4-EXCLUDED"); h.capture.tick()
        try await until { h.capture.state == "磁盘空间不足，稍后重试保存" }
        settings.excludedBundleIDs.insert("local.a4.old")
        settings = try await h.store.updateCaptureSettings(settings); h.capture.updatePolicy(settings)
        gate.open()
        try await until { h.capture.lastIgnored?.0 == .excluded }
        #expect(try await items(h.store, "A4-EXCLUDED").isEmpty && h.fault.failures == 1)
    }

    /// 重试等待期间用户再次复制相同内容：新复制正常记录；旧快照补存只计一次，不回退时间、来源与分类次序。
    @Test func sameContentCopiedDuringRetryKeepsNewestFacts() async throws {
        let h = try await harness(); defer { h.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let gate = RetryGate(); h.capture.retryBarrier = { await gate.wait() }
        let other = try await h.store.ingest(.init(payload: .init([.init([.init(SupportedType.string, Data("A4-OTHER".utf8))])])), at: SystemClock().now())
        guard case .inserted(let otherID) = other else { throw StoreError.notFound }
        h.fault.arm(1)
        h.raw.user("A4-SAME"); h.capture.tick()
        try await until { h.capture.state == "磁盘空间不足，稍后重试保存" }
        h.states.source = SourceAttribution(bundleID: "local.a4.new", name: "NewSource")
        try await Task.sleep(for: .milliseconds(5))
        h.raw.user("A4-SAME"); h.capture.tick()
        try await until { try await items(h.store, "A4-SAME").count == 1 }
        let fresh = try #require(try await items(h.store, "A4-SAME").first)
        #expect(fresh.copyCount == 1 && gate.arrivals == 1 && gate.passed == 0)
        // 分类内先放入该条，再放入另一条：另一条在前。
        let category = try await h.store.createCategory(name: "A4", colorHex: "34C759")
        for id in [fresh.id, otherID] { _ = try await h.store.apply(try await h.store.preview(.category([id], category.id, true)).token) }
        #expect(try await h.store.search(.init(categoryIDs: [category.id])).items.map(\.id) == [otherID, fresh.id])
        gate.open()
        try await until { try await items(h.store, "A4-SAME").first?.copyCount == 2 }
        let merged = try #require(try await items(h.store, "A4-SAME").first)
        #expect(merged.lastCopiedAt == fresh.lastCopiedAt && merged.firstCopiedAt == fresh.firstCopiedAt)
        #expect(try await h.store.detail(id: merged.id, at: SystemClock().now()).summary.source.name == "NewSource")
        #expect(try await h.store.search(.init(categoryIDs: [category.id])).items.map(\.id) == [otherID, fresh.id])
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await items(h.store, "A4-SAME").first?.copyCount == 2 && h.fault.failures == 1)
    }
    /// 补存先于第二次复制落库的顺序：第二次复制时复制次数已是2，与全量套件中原第107行失败所见一致；
    /// 旧日志只说明时间窗口不可靠，不能确定当时的唯一顺序。此顺序下最终事实仍正确：只计两次、时间与来源取最新复制。
    @Test func retryBeforeSecondCopyStillKeepsNewestFacts() async throws {
        let h = try await harness(); defer { h.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let gate = RetryGate(); h.capture.retryBarrier = { await gate.wait() }
        h.fault.arm(1)
        h.raw.user("A4-ORDER"); h.capture.tick()
        try await until { h.capture.state == "磁盘空间不足，稍后重试保存" }
        gate.open()
        try await until { try await items(h.store, "A4-ORDER").count == 1 }
        let retried = try #require(try await items(h.store, "A4-ORDER").first)
        h.states.source = SourceAttribution(bundleID: "local.a4.new", name: "NewSource")
        try await Task.sleep(for: .milliseconds(5))
        h.raw.user("A4-ORDER"); h.capture.tick()
        try await until { try await items(h.store, "A4-ORDER").first?.copyCount == 2 }
        let merged = try #require(try await items(h.store, "A4-ORDER").first)
        #expect(retried.copyCount == 1 && merged.lastCopiedAt > retried.lastCopiedAt && merged.firstCopiedAt == retried.firstCopiedAt)
        #expect(try await h.store.detail(id: merged.id, at: SystemClock().now()).summary.source.name == "NewSource" && h.fault.failures == 1)
    }
    #endif

    /// COMMIT之后才失败：存储进入不可用态，采集如实报告结果未确认，不自动重放；重开后只有一条且只计一次。
    @Test func postCommitFailureIsNotReplayed() async throws {
        let h = try await harness(); defer { h.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        h.fault.arm(1, at: .afterReplace, error: .ioFailure)
        h.raw.user("A4-COMMITTED"); h.capture.tick()
        try await until { h.capture.state == "存储需恢复，本条结果尚未确认" }
        try await Task.sleep(for: .milliseconds(200))
        // 若被重放，会再次进入保存并给出“未记录”；只出现一次“未确认”说明没有重放。
        #expect(h.fault.failures == 1 && h.states.states.filter { $0.hasPrefix("存储需恢复") } == ["存储需恢复，本条结果尚未确认"])
        h.raw.user("A4-AFTER"); h.capture.tick()
        try await until { h.capture.state == "存储需恢复，未记录" }
        let reopened = try HistoryStore(location: h.root)
        let saved = try await reopened.search(.init("A4-COMMITTED")).items
        #expect(saved.count == 1 && saved.first?.copyCount == 1)
    }

    #if DEBUG
    /// 等待补存期间用户删除历史：丢弃待补存快照，不把刚删除的内容写回；状态不残留“稍后重试”。
    @Test func deleteDuringRetryDiscardsSnapshot() async throws {
        let h = try await harness(); defer { h.capture.stop(); try? FileManager.default.removeItem(at: h.root) }
        let gate = RetryGate(); h.capture.retryBarrier = { await gate.wait() }
        h.fault.arm(1)
        h.raw.user("A4-DELETED"); h.capture.tick()
        try await until { h.capture.state == CaptureCoordinator.retryingState }
        h.capture.updatePolicy(try await h.store.settings())
        #expect(h.capture.state == CaptureCoordinator.retryingState)
        h.capture.discardPendingRetries()
        #expect(h.capture.state == "正常")
        gate.open()
        try await until { gate.passed == 1 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await items(h.store, "A4-DELETED").isEmpty && h.fault.failures == 1)
    }
    #endif
}
