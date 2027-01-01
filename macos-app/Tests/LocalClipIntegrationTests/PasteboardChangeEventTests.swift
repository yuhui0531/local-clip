// 验证事件注册的拥有者、静默退回定时采集，以及停止后能重新注册，by AI.Coding。
import AppKit
import os
import Testing
import LocalClipCore
import LocalClipPasteboardEvents
@testable import LocalClipMac

@Suite(.serialized) @MainActor struct PasteboardChangeEventTests {
    private final class MutableClock: ClipClock, Sendable {
        let time = OSAllocatedUnfairLock<Instant>(initialState: SystemClock().now())
        func now() -> Instant { time.withLock { $0 } }
    }

    #if DEBUG
    @Test func workerHealthDeadlineAndCancellationAreIndependentOfPublication() async throws {
        // 尚未开始监控的队列无法贡献计数样本，独立截止时间仍须生效。
        let reader = NativePasteboardPreReader(boardName: "", clock: SystemClock(), inferFrontmost: false) {}
        defer { reader.invalidate() }
        let deadline = ContinuousClock.now + .milliseconds(60)
        await reader.waitForHealthCheck(until: deadline)
        #expect(ContinuousClock.now >= deadline)
        let wait = Task { await reader.waitForHealthCheck(until: .now + .seconds(10)) }
        await Task.yield()
        wait.cancel()
        let cancelled = ContinuousClock.now
        await wait.value
        #expect(cancelled.duration(to: .now) < .seconds(1))
    }

    @Test func compactCaptureRequiresExactlyOneSmallPlainRepresentation() {
        let small = Representation(SupportedType.string, Data(repeating: 65, count: 4096))
        let large = Representation(SupportedType.string, Data(repeating: 65, count: 4097))
        let html = Representation(SupportedType.html, Data("<b>text</b>".utf8))
        #expect(ClipboardPayload([.init([small])]).isCompactCaptureText)
        #expect(!ClipboardPayload([.init([large])]).isCompactCaptureText)
        #expect(!ClipboardPayload([.init([html])]).isCompactCaptureText)
        #expect(!ClipboardPayload([.init([small, html])]).isCompactCaptureText)
        #expect(!ClipboardPayload([.init([small]), .init([small])]).isCompactCaptureText)
    }

    @Test(arguments: ["html", "text", "addsText", "addsSensitive", "addsExcludedSource", "revoked"])
    func publicationWaitRechecksAllTypesAndReadPermission(_ mode: String) async throws {
        let raw = RawBoard()
        let initialType = mode == "text" ? SupportedType.string : SupportedType.html
        let initialData = Data("original".utf8)
        let companion = Data("companion".utf8)
        let sourceType = "org.nspasteboard.source"
        var policy = SettingsSnapshot()
        policy.excludedBundleIDs = ["local.excluded"]
        raw.items = [[initialType: initialData]]
        let client = MacPasteboardClient(access: raw)
        let permission = PasteboardReadPermission()
        var waited = false
        client.beforePublicationWaitForTesting = {
            guard !waited else { return }
            waited = true
            #expect(raw.reads.isEmpty)
            if mode == "addsText" { raw.items[0][SupportedType.string] = companion }
            if mode == "addsSensitive" { raw.items[0]["org.nspasteboard.ConcealedType"] = Data() }
            if mode == "addsExcludedSource" { raw.items[0][sourceType] = Data("local.excluded".utf8) }
            if mode == "revoked" { permission.revoke() }
        }
        let outcome = await client.captureAsync(after: 0, policy: policy, only: raw.count, permission: permission)
        #expect(waited)
        switch mode {
        case "addsSensitive":
            guard case .skipped(.sensitive, _) = outcome else { Issue.record("发布期间新增的敏感标记未生效"); return }
            #expect(raw.reads.isEmpty)
        case "addsExcludedSource":
            guard case .skipped(.excluded, _) = outcome else { Issue.record("发布期间新增的排除来源未生效"); return }
            #expect(raw.reads == [sourceType])
        case "revoked":
            guard case .noChange = outcome else { Issue.record("已撤销正文读取授权"); return }
            #expect(raw.reads.isEmpty)
        default:
            guard case .snapshot(let snapshot) = outcome else { Issue.record("稳定后未取得已声明的正文"); return }
            let values = try #require(snapshot.payload.items.first?.representations)
            let expected = mode == "addsText" ? [initialType: initialData, SupportedType.string: companion] : [initialType: initialData]
            #expect(Dictionary(uniqueKeysWithValues: values.map { ($0.type, $0.data) }) == expected)
        }
    }

    @Test func publicationStabilityIsBoundedPerGeneration() {
        var tracker = PasteboardPublication()
        let start = ContinuousClock.now
        let html = [SupportedType.html]
        let multi = [SupportedType.html, SupportedType.string]
        #expect(tracker.observe(generation: 4, types: [html], now: start) == .waiting(until: start + .milliseconds(2)))
        #expect(tracker.observe(generation: 4, types: [multi], now: start + .milliseconds(1)) == .waiting(until: start + .milliseconds(3)))
        #expect(tracker.observe(generation: 4, types: [Array(multi.reversed())], now: start + .milliseconds(3)) == .ready)
        #expect(tracker.observe(generation: 4, types: [html], now: start + .milliseconds(10)) == .unstable)
        #expect(tracker.observe(generation: 5, types: [html], now: start + .milliseconds(11)) == .waiting(until: start + .milliseconds(13)))
        #expect(tracker.observe(generation: 5, types: [html], now: start + .milliseconds(13)) == .ready)
    }

    @Test func duplicatePublicationChecksDoNotExtendTheDeadline() {
        var tracker = PasteboardPublication()
        let start = ContinuousClock.now
        let types = [[SupportedType.html, SupportedType.string]]
        let deadline = start + .milliseconds(2)
        #expect(tracker.observe(generation: 1, types: types, now: start) == .waiting(until: deadline))
        #expect(tracker.observe(generation: 1, types: types, now: start + .microseconds(1900)) == .waiting(until: deadline))
        #expect(tracker.observe(generation: 1, types: types, now: deadline) == .ready)
    }

    @Test func sameGenerationEmptyGapRestartsStabilityWithoutExtendingBudget() {
        var tracker = PasteboardPublication()
        let start = ContinuousClock.now
        let types = [[SupportedType.html]]
        #expect(tracker.observe(generation: 1, types: types, now: start) == .waiting(until: start + .milliseconds(2)))
        #expect(tracker.observeUnpublished(generation: 1, now: start + .milliseconds(1)) == .waiting(until: start + .milliseconds(3)))
        #expect(tracker.observe(generation: 1, types: types, now: start + .milliseconds(2)) == .waiting(until: start + .milliseconds(4)))
        #expect(tracker.observe(generation: 1, types: types, now: start + .milliseconds(4)) == .ready)
        #expect(tracker.observeUnpublished(generation: 1, now: start + .milliseconds(9)) == .waiting(until: start + .milliseconds(10)))
        #expect(tracker.observe(generation: 1, types: types, now: start + .milliseconds(10)) == .unstable)
    }

    @Test(arguments: ["stop", "pause", "exclude"])
    func pendingNativePublicationRespectsRevocation(_ mode: String) async throws {
        let board = NSPasteboard(name: .init("local.localclip.publication-revocation." + UUID().uuidString))
        defer { board.releaseGlobally() }
        let epoch = UUID()
        let reader = NativePasteboardPreReader(boardName: board.name.rawValue, clock: SystemClock(), inferFrontmost: false) {}
        defer { reader.invalidate() }
        let baseline = board.changeCount
        reader.sync(active: true, epoch: epoch, policy: .init(), allowPreRead: true,
                    baseline: baseline, ownReceiptCount: nil)
        let trace = OSAllocatedUnfairLock(initialState: Set<CaptureTrace>())
        reader.traceForTesting.withLock { callback in
            callback = { [weak reader] _, phase in
                let first = trace.withLock { $0.insert(phase).inserted }
                guard first, phase == .publicationSettling, let reader else { return }
                if mode == "stop" {
                    reader.invalidate()
                } else {
                    var policy = SettingsSnapshot()
                    policy.captureEnabled = mode != "pause"
                    if mode == "exclude" { policy.excludedBundleIDs = ["local.excluded"] }
                    reader.sync(active: true, epoch: epoch, policy: policy, allowPreRead: policy.captureEnabled,
                                baseline: baseline, ownReceiptCount: nil)
                }
            }
        }
        let item = NSPasteboardItem()
        try #require(item.setString("pending", forType: .string))
        try #require(item.setString("local.excluded", forType: .init("org.nspasteboard.source")))
        board.clearContents()
        try #require(board.writeObjects([item]))
        _ = await reader.reconcile(readLatest: true, seal: false)
        if mode == "exclude" {
            let deadline = ContinuousClock.now + .seconds(1)
            while !reader.hasEntries, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        }
        let stages = trace.withLock { $0 }
        #expect(stages.contains(.publicationSettling))
        #expect(!stages.contains(.bodyStarted))
        if mode == "exclude" {
            let entry = try #require(reader.firstEntry(matching: epoch))
            guard case .skipped(.excluded) = entry.body else { Issue.record("等待发布期间未应用新的来源排除规则"); return }
        } else {
            #expect(!reader.hasEntries)
        }
    }

    /// 正文稍后仍可能用同一计数发布。单次专用任务取消后，保底读必须能重新接手。
    @Test func sameGenerationPublicationSurvivesCancelledEmptyRetry() async throws {
        let board = NSPasteboard(name: .init("local.localclip.empty-retry." + UUID().uuidString))
        defer { board.releaseGlobally() }
        let epoch = UUID()
        let reader = NativePasteboardPreReader(boardName: board.name.rawValue, clock: SystemClock(), inferFrontmost: false) {}
        defer { reader.invalidate() }
        reader.sync(active: true, epoch: epoch, policy: .init(), allowPreRead: true,
                    baseline: board.changeCount, ownReceiptCount: nil)
        board.clearContents()
        let generation = board.changeCount
        _ = await reader.reconcile(readLatest: true, seal: false)
        try #require(await reader.cancelPendingEmptyRetryForTesting(generation: generation))
        let published = NSPasteboardItem()
        try #require(published.setString("same-generation", forType: .string))
        try #require(board.writeObjects([published]))
        try #require(board.changeCount == generation)
        let deadline = ContinuousClock.now + .milliseconds(250)
        while !reader.hasEntries, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let entry = try #require(reader.firstEntry(matching: epoch))
        #expect(entry.changeCount == generation)
        guard case .payload(let payload) = entry.body else { Issue.record("同代发布未完成"); return }
        #expect(payload.items.first?.representations.first?.data == Data("same-generation".utf8))
    }

    @Test func sameGenerationItemWithoutTypesDoesNotAdvanceBaseline() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = RawBoard()
        let store = try HistoryStore(location: root)
        let capture = CaptureCoordinator(board: MacPasteboardClient(access: raw), store: store, preferChangeEvents: false)
        defer { capture.stop() }
        try await capture.start()
        raw.count += 1
        raw.items = [[:]]
        await capture.poll()
        #expect(raw.reads.isEmpty)
        raw.items = [[SupportedType.string: Data("type-published-later".utf8)]]
        await capture.poll()
        await capture.stopAndDrain()
        #expect(try await store.search(.init()).items.map(\.preview) == ["type-published-later"])
    }

    /// 使用独立命名板和后台提供者替身，验证同代来源从暂不可读到稳定，by AI.Coding。
    @Test(arguments: ["excluded", "allowed", "unavailable", "undeclared", "invalid", "sensitive", "unrestricted"])
    func workerRetriesSourceBeforeReadingBody(_ mode: String) async throws {
        let board = NSPasteboard(name: .init("local.localclip.source." + UUID().uuidString))
        defer { board.releaseGlobally() }
        let epoch = UUID()
        let reader = NativePasteboardPreReader(boardName: board.name.rawValue, clock: SystemClock(), inferFrontmost: false) {}
        defer { reader.invalidate() }
        var policy = SettingsSnapshot()
        if mode != "unrestricted" { policy.excludedBundleIDs = ["local.excluded"] }
        reader.sync(active: true, epoch: epoch, policy: policy, allowPreRead: true,
                    baseline: board.changeCount, ownReceiptCount: nil)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let bodyReads = OSAllocatedUnfairLock(initialState: 0)
        reader.readSourceForTesting.withLock { hook in
            hook = {
                let attempt = attempts.withLock { $0 += 1; return $0 }
                if mode == "invalid" { return Data([0xFF]) }
                if attempt == 1 || mode == "unavailable" || mode == "unrestricted" { return nil }
                return Data((mode == "excluded" ? "local.excluded" : "local.allowed").utf8)
            }
        }
        reader.beforeReadingBody.withLock { hook in
            hook = { bodyReads.withLock { $0 += 1 }; return true }
        }
        let item = NSPasteboardItem()
        try #require(item.setString("copy", forType: .string))
        if mode != "undeclared" { try #require(item.setString("local.placeholder", forType: .init("org.nspasteboard.source"))) }
        if mode == "sensitive" { try #require(item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))) }
        board.clearContents()
        try #require(board.writeObjects([item]))
        _ = await reader.reconcile(readLatest: true, seal: false)
        let deadline = ContinuousClock.now + .seconds(2)
        while !reader.hasEntries && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let entry = try #require(reader.firstEntry(matching: epoch))
        let expectedAttempts = ["excluded": 2, "allowed": 2, "unavailable": 5, "invalid": 1, "unrestricted": 1]
        #expect(attempts.withLock { $0 } == expectedAttempts[mode, default: 0])
        switch entry.body {
        case .skipped(let reason):
            let reasons: [String: SkipReason] = ["excluded": .excluded, "unavailable": .accessUnavailable, "sensitive": .sensitive]
            #expect(reasons[mode] == reason)
            #expect(bodyReads.withLock { $0 } == 0)
        case .payload(let payload):
            #expect(["allowed", "undeclared", "invalid", "unrestricted"].contains(mode))
            #expect(payload.items.first?.representations.first?.data == Data("copy".utf8))
            #expect(bodyReads.withLock { $0 } == 1)
            #expect(entry.declaredSource?.bundleID == (mode == "allowed" ? "local.allowed" : nil))
        }
        reader.consume(entry)
        _ = await reader.reconcile(readLatest: true, seal: false)
        #expect(!reader.hasEntries)
    }

    /// 反复收到相同提示，提供者在第五次尝试才成功。高频对账不能提前耗尽退避次数。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_EVENT_TESTS"] == "1"))
    func workerBackoffSurvivesRepeatedHints() async throws {
        let board = NSPasteboard(name: .init("local.localclip.late." + UUID().uuidString))
        defer { board.releaseGlobally() }
        let epoch = UUID()
        let reader = NativePasteboardPreReader(boardName: board.name.rawValue, clock: SystemClock(), inferFrontmost: false) {}
        defer { reader.invalidate() }
        reader.sync(active: true, epoch: epoch, policy: .init(), allowPreRead: true,
                    baseline: board.changeCount, ownReceiptCount: nil)
        let attempts = OSAllocatedUnfairLock(initialState: [ContinuousClock.Instant]())
        reader.beforeReadingBody.withLock { hook in
            hook = { attempts.withLock { times in times.append(.now); return times.count >= 5 } }
        }
        board.clearContents()
        try #require(board.setString("delayed", forType: .string))
        for _ in 0..<12 {
            reader.queue.async { reader.handleEventOnWorkerQueue() }
            _ = await reader.reconcile(readLatest: true, seal: false)
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while !reader.hasEntries && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let entry = try #require(reader.firstEntry(matching: epoch))
        let times = attempts.withLock { $0 }
        try #require(times.count == 5)
        #expect(times[0].duration(to: times[4]) >= .milliseconds(55))
        guard case .payload(let payload) = entry.body else { Issue.record("提供者恢复后仍未采集"); return }
        #expect(payload.items.first?.representations.first?.data == Data("delayed".utf8))
        reader.consume(entry)
        #expect(!reader.hasEntries)
    }
    #endif

    /// 只声明类型，正文稍后可读。即使内容和计数没有再变，仍需补齐同一次复制。
    @MainActor private final class DelayedAccess: PasteboardAccess {
        var count = 1
        var reads = 0
        var failureCount = 1
        var markSensitive = false
        var types: [[String]]? {
            [[SupportedType.string] + (markSensitive && reads > 0 ? ["org.nspasteboard.ConcealedType"] : [])]
        }
        func data(item: Int, type: String) -> Data? {
            reads += 1
            return reads > failureCount ? Data("delayed-copy".utf8) : nil
        }
        func write(_ payload: ClipboardPayload, fingerprint: String) -> Bool { false }
    }

    /// 来源声明存在，但值暂不可读取。正文次数单独记账，避免以落库结果代替权限边界，by AI.Coding。
    @MainActor private final class DelayedSourceAccess: PasteboardAccess {
        let mode: String
        var count = 1
        var sourceReads = 0
        var bodyReads = 0
        init(mode: String) { self.mode = mode }
        var types: [[String]]? {
            [[SupportedType.string] + (mode == "undeclared" ? [] : ["org.nspasteboard.source"])
                + (mode == "sensitive" ? ["org.nspasteboard.ConcealedType"] : [])]
        }
        func data(item: Int, type: String) -> Data? {
            guard type == "org.nspasteboard.source" else { bodyReads += 1; return Data("copy".utf8) }
            sourceReads += 1
            if mode == "invalid" { return Data([0xFF]) }
            guard sourceReads > 1, !["unavailable", "unrestricted"].contains(mode) else { return nil }
            return Data((mode == "excluded" ? "local.excluded" : "local.allowed").utf8)
        }
        func write(_ payload: ClipboardPayload, fingerprint: String) -> Bool { false }
    }

    @Test(arguments: ["excluded", "allowed", "unavailable", "undeclared", "invalid", "sensitive", "unrestricted"], [true, false])
    func pollingRetriesSourceBeforeReadingBody(_ mode: String, synchronous: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root), access = DelayedSourceAccess(mode: mode)
        let capture = CaptureCoordinator(board: MacPasteboardClient(access: access), store: store)
        defer { capture.stop() }
        var policy = SettingsSnapshot()
        if mode != "unrestricted" { policy.excludedBundleIDs = ["local.excluded"] }
        capture.updatePolicy(try await store.updateCaptureSettings(policy))
        access.count += 1
        for _ in 0..<8 {
            if synchronous { capture.tick() } else { await capture.poll() }
        }
        await capture.stopAndDrain()
        let rows = try await store.search(.init()).items
        let expectedAttempts = ["excluded": 2, "allowed": 2, "unavailable": 5, "invalid": 1, "unrestricted": 1]
        #expect(access.sourceReads == expectedAttempts[mode, default: 0])
        let skipped: [String: SkipReason] = ["excluded": .excluded, "unavailable": .accessUnavailable, "sensitive": .sensitive]
        if let reason = skipped[mode] {
            #expect(rows.isEmpty && access.bodyReads == 0)
            #expect(capture.lastIgnored?.0 == reason)
        } else {
            #expect(rows.map(\.preview) == ["copy"] && rows.map(\.copyCount) == [1])
            #expect(access.bodyReads == 1)
        }
    }

    /// 同一代必须重走隐私检查，且持久不可读的提供者不能让采集器无限重试。
    @Test(arguments: ["late", "private", "failed"], [true, false])
    func providerInitiallyUnavailable(_ mode: String, synchronous: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root), access = DelayedAccess()
        access.markSensitive = mode == "private"
        access.failureCount = mode == "failed" ? 100 : 1
        let capture = CaptureCoordinator(board: MacPasteboardClient(access: access), store: store)
        defer { capture.stop() }
        access.count += 1
        for _ in 0..<8 {
            if synchronous { capture.tick() } else { await capture.poll() }
        }
        await capture.stopAndDrain()
        let rows = try await store.search(.init()).items
        switch mode {
        case "late":
            #expect(rows.map(\.preview) == ["delayed-copy"])
            #expect(rows.map(\.copyCount) == [1])
            #expect(access.reads == 2)
        case "private":
            #expect(access.reads == 1 && rows.isEmpty)
            #expect(capture.lastIgnored?.0 == .sensitive)
        default:
            #expect((2...5).contains(access.reads) && rows.isEmpty)
            #expect(capture.lastIgnored?.0 == .accessUnavailable)
        }
    }

    /// 没有注册任何系统通知，主线程不触发采集。验证空闲后两次静默写入和活动中的通知空洞。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_EVENT_TESTS"] == "1"))
    func notificationGapDoesNotLoseStableCopies() async throws {
        let board = NSPasteboard(name: .init("local.localclip.gap." + UUID().uuidString))
        defer { board.releaseGlobally() }
        let epoch = UUID()
        let reader = NativePasteboardPreReader(boardName: board.name.rawValue, clock: SystemClock(), inferFrontmost: false) {}
        defer { reader.invalidate() }
        reader.sync(active: true, epoch: epoch, policy: .init(), allowPreRead: true,
                    baseline: board.changeCount, ownReceiptCount: nil)
        try await Task.sleep(for: .milliseconds(550))
        var expected: [Int] = []
        for (i, duration) in [40, 40, 140, 100, 40, 40].enumerated() {
            board.clearContents()
            try #require(board.setString("silent-\(i)", forType: .string))
            expected.append(board.changeCount)
            try await Task.sleep(for: .milliseconds(duration))
        }
        #expect(reader.lastObservedEventCount == nil)
        #expect(reader.pendingGenerations == Set(expected))
        for (i, count) in expected.enumerated() {
            let entry = try #require(reader.firstEntry(matching: epoch))
            #expect(entry.changeCount == count)
            guard case .payload(let body) = entry.body else { Issue.record("静默写入被错误跳过"); return }
            #expect(body.items.first?.representations.first?.data == Data("silent-\(i)".utf8))
            reader.consume(entry)
        }
        #expect(!reader.hasEntries)
        reader.sync(active: true, epoch: epoch, policy: .init(), allowPreRead: false,
                    baseline: board.changeCount, ownReceiptCount: nil)
        board.clearContents()
        try #require(board.setString("paused", forType: .string))
        try await Task.sleep(for: .milliseconds(160))
        #expect(!reader.hasEntries)
    }

    /// 整个 FIFO 都被大于紧凑文本上限的条目占满。释放一项后后台必须抢在下次覆盖前补上被阻塞的那一代。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_EVENT_TESTS"] == "1"))
    func firstFreeSlotResumesBlockedReader() async throws {
        let board = NSPasteboard(name: .init("local.localclip.slot." + UUID().uuidString))
        defer { board.releaseGlobally() }
        let epoch = UUID()
        let reader = NativePasteboardPreReader(boardName: board.name.rawValue, clock: SystemClock(), inferFrontmost: false) {}
        defer { reader.invalidate() }
        reader.sync(active: true, epoch: epoch, policy: .init(), allowPreRead: true,
                    baseline: board.changeCount, ownReceiptCount: nil)
        var counts: [Int] = []
        for i in 0...PreReadBuffer.limit {
            board.clearContents()
            try #require(board.setString(String(repeating: "x", count: 5000) + String(i), forType: .string))
            counts.append(board.changeCount)
            let status = await reader.reconcile(readLatest: true, seal: false)
            #expect(status.needsSpace == (i == PreReadBuffer.limit))
        }
        let first = try #require(reader.firstEntry(matching: epoch))
        reader.consume(first)
        // 下一个队列屏障只等待已排队的补读，不再主动读取最新代。
        _ = await reader.reconcile(readLatest: false, seal: false)
        #expect(reader.pendingGenerations == Set(counts.dropFirst()))
    }

    /// 超大的来源不进入原字节队列。无效声明仍按未知来源处理，不能改用前台应用。
    @Test func sourceDeclarationIsBoundedBeforeReadingBody() async throws {
        let raw = RawBoard()
        let marker = "org.nspasteboard.source"
        let client = MacPasteboardClient(access: raw, observedSource: { _ in
            .init(bundleID: "local.foreground", name: "foreground", basis: "frontmost")
        })
        raw.items = [[SupportedType.string: Data("a".utf8), marker: Data(repeating: 65, count: 3 * 1024 * 1024)]]
        guard case .skipped(.tooLarge, _) = await client.captureAsync(after: 0, policy: .init()) else {
            Issue.record("超大来源声明未被过滤")
            return
        }
        #expect(raw.reads == [marker])
        raw.items[0][marker] = Data([255])
        guard case .snapshot(let result) = client.capture(after: 0, policy: .init()) else {
            Issue.record("非法来源未保留普通正文")
            return
        }
        #expect(result.source == .unknown)
        #expect(PasteboardBody.sourceDeclaration(Data(repeating: 65, count: 4096)) != nil)
        #expect(PasteboardBody.sourceDeclaration(Data(repeating: 65, count: 4097)) == nil)
    }

    /// 私有剪贴板上核对后台与主通路的来源规则。超限条目只保留跳过原因，不保留原始声明。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_EVENT_TESTS"] == "1"))
    func workerDropsOversizeSourceAndKeepsUnknownDistinctFromAbsent() async throws {
        let board = NSPasteboard(name: .init("local.localclip.source." + UUID().uuidString))
        defer { board.releaseGlobally() }
        let epoch = UUID()
        let reader = NativePasteboardPreReader(boardName: board.name.rawValue, clock: SystemClock(), inferFrontmost: false) {}
        defer { reader.invalidate() }
        reader.sync(active: true, epoch: epoch, policy: .init(), allowPreRead: true,
                    baseline: board.changeCount, ownReceiptCount: nil)
        let client = MacPasteboardClient(access: NativePasteboardAccess(board), observedSource: { _ in
            .init(bundleID: "local.foreground", name: "foreground", basis: "frontmost")
        })
        for bytes in [Data(repeating: 65, count: 4097), Data([255])] {
            let item = NSPasteboardItem()
            item.setString("body", forType: .string)
            item.setData(bytes, forType: .init("org.nspasteboard.source"))
            board.clearContents()
            try #require(board.writeObjects([item]))
            _ = await reader.reconcile(readLatest: true, seal: false)
            let entry = try #require(reader.firstEntry(matching: epoch))
            if bytes.count > 4096 {
                guard case .skipped(.tooLarge) = entry.body else { Issue.record("后台保留了超长来源"); return }
                #expect(entry.declaredSource == nil && entry.types.isEmpty)
            } else {
                guard case .snapshot(let value) = client.materialize(entry, policy: .init()) else {
                    Issue.record("未保留有效正文")
                    return
                }
                #expect(value.source == .unknown)
            }
            reader.consume(entry)
        }
    }

    /// 模拟主线程消费者被写入阻塞。退出屏障后持续的系统提示不能再填入新项，最终仍可对账一次。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_EVENT_TESTS"] == "1"))
    func terminationStopsFurtherHintsBeforeDraining() async throws {
        let board = NSPasteboard(name: .init("local.localclip.finish." + UUID().uuidString))
        defer { board.releaseGlobally() }
        let epoch = UUID()
        let reader = NativePasteboardPreReader(boardName: board.name.rawValue, clock: SystemClock(), inferFrontmost: false) {}
        defer { reader.invalidate() }
        reader.sync(active: true, epoch: epoch, policy: .init(), allowPreRead: true,
                    baseline: board.changeCount, ownReceiptCount: nil)
        board.clearContents()
        try #require(board.setString("before", forType: .string))
        let first = board.changeCount
        reader.queue.async { reader.handleEventOnWorkerQueue() }
        reader.beginTermination()
        _ = await reader.reconcile(readLatest: false, seal: false)
        #expect(reader.lastObservedEventCount == first)
        for i in 0..<12 {
            board.clearContents()
            try #require(board.setString("after-\(i)", forType: .string))
            reader.queue.async { reader.handleEventOnWorkerQueue() }
            reader.resumeAfterPolicyChange()
            _ = await reader.reconcile(readLatest: false, seal: false)
            #expect(reader.pendingGenerations == [first])
        }
        let last = board.changeCount
        _ = await reader.reconcile(readLatest: true, seal: true)
        #expect(reader.pendingGenerations == [first, last])
        board.clearContents()
        try #require(board.setString("closed", forType: .string))
        _ = await reader.reconcile(readLatest: true, seal: true)
        #expect(reader.pendingGenerations == [first, last])
    }

    /// 外部复制已发生，但通知排队或来源还没读完。清空与定向删除不能让这一代稍后回写。
    @Test(arguments: ["clear", "delete", "unrelated", "stale"], [false, true])
    func removalBeforeReading(_ operation: String, synchronous: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root), raw = RawBoard()
        let capture = CaptureCoordinator(board: MacPasteboardClient(access: raw), store: store)
        defer { capture.stop() }
        let old = operation == "unrelated" ? "another" : "original"
        let payload = ClipboardPayload([.init([.init(SupportedType.string, Data(old.utf8))])])
        guard case .inserted(let id) = try await store.ingest(.init(payload: payload), at: SystemClock().now()) else {
            throw StoreError.ioFailure
        }
        let preview = try await store.preview(operation == "clear" ? .clearOrdinary : .delete([id]))
        raw.user("original")
        if operation == "stale" {
            _ = try await capture.applyHistoryChange(store.preview(.favorite(id, true)))
            await #expect(throws: StoreError.stalePreview) { try await capture.applyHistoryChange(preview) }
        } else {
            _ = try await capture.applyHistoryChange(preview)
        }
        #expect(raw.reads.isEmpty)
        if synchronous { capture.tick() } else { await capture.poll() }
        await capture.stopAndDrain()
        let count = operation == "stale" ? 2 : operation == "unrelated" ? 1 : 0
        let first = try await store.search(.init("original")).items.first?.copyCount ?? 0
        #expect(first == count)
        raw.user("original")
        await capture.poll()
        await capture.stopAndDrain()
        #expect(try await store.search(.init("original")).items.first?.copyCount == count + 1)
    }

    /// 同一世代在第一种表示返回时追加隐私标记，第二种表示不得开始读取。
    @Test func delayedProviderAddsSensitiveMarker() {
        let raw = RawBoard()
        raw.items = [[SupportedType.string: Data("hidden".utf8), SupportedType.html: Data("html".utf8)]]
        raw.onRead = { _, _ in raw.items[0]["org.nspasteboard.ConcealedType"] = Data() }
        defer { raw.onRead = nil }
        let client = MacPasteboardClient(access: raw)
        guard case .skipped(.sensitive, _) = client.capture(after: 0, policy: .init()) else {
            Issue.record("未拦截延迟声明的隐私标记")
            return
        }
        #expect(raw.reads.count == 1)
    }

    /// 计数不变而项目列表被替换时，不能把新列表的第二种表示拼进已开始读取的正文。
    @Test(arguments: [false, true])
    func representationsStayBoundToTheApprovedItems(_ addsSensitiveMarker: Bool) {
        let types = [SupportedType.html, SupportedType.string].sorted()
        let first = Dictionary(uniqueKeysWithValues: types.map { ($0, Data("old-\($0)".utf8)) })
        var replacement = Dictionary(uniqueKeysWithValues: types.map { ($0, Data("new-\($0)".utf8)) })
        if addsSensitiveMarker { replacement["org.nspasteboard.ConcealedType"] = Data() }
        var current = [first]
        var readTypes: [String] = []
        let outcome = PasteboardBody.readPinnedApproved(types: [types], expectedCount: 10, approvedItems: [first],
                                                        currentCount: { 10 }, currentItems: { current },
                                                        itemTypes: { Array($0.keys) }) { item, type in
            readTypes.append(type)
            current = [replacement]
            return item[type]
        }
        if addsSensitiveMarker {
            guard case .failure(.sensitive) = outcome else { Issue.record("更新后的敏感标记未拦截正文"); return }
            #expect(readTypes == [types[0]])
        } else {
            guard case .payload(let payload) = outcome else { Issue.record("最初获准项目的正文未完整读取"); return }
            #expect(payload.items.first?.representations.map(\.data) == types.compactMap { first[$0] })
            #expect(readTypes == types)
        }
    }

    #if DEBUG
    /// 排除前台来源时，连声明来源和正文提供者都不能调用。
    @Test func excludedForegroundPreflightDoesNotRequestSourceOrBody() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = SettingsSnapshot()
        settings.pauseWhenExcludedFrontmost = true
        settings.excludedBundleIDs = ["local.excluded"]
        let store = try HistoryStore(location: root, initialSettings: settings)
        let access = DelayedSourceAccess(mode: "allowed")
        let client = MacPasteboardClient(access: access)
        client.frontmostBundleIDForTesting = { "local.excluded" }
        let capture = CaptureCoordinator(board: client, store: store)
        defer { capture.stop() }
        try await capture.start()
        for _ in 0..<30 {
            access.count += 1
            await capture.poll()
            #expect(capture.lastIgnored?.0 == .excluded)
        }
        #expect(access.sourceReads == 0)
        #expect(access.bodyReads == 0)
        #expect(try await store.search(.init()).items.isEmpty)

        client.frontmostBundleIDForTesting = { "local.allowed" }
        access.sourceReads = 1 // 提供者已就绪。
        access.count += 1
        await capture.poll()
        await capture.stopAndDrain()
        #expect(access.sourceReads == 2)
        #expect(access.bodyReads == 1)
        #expect(try await store.search(.init()).items.map(\.copyCount) == [1])
    }

    /// 跨过对账宽限期后才到的新提示不能被当成旧缺失代次。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_EVENT_TESTS"] == "1"))
    func fallbackRetainsTheGenerationOriginallyMissingItsHint() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = MutableClock(), raw = RawBoard()
        let store = try HistoryStore(location: root, clock: clock)
        let capture = CaptureCoordinator(board: MacPasteboardClient(access: raw, clock: clock),
                                         store: store, clock: clock, preferChangeEvents: true)
        defer { capture.stop() }
        var committed: [Int] = []
        capture.storedSnapshotForTesting = { snapshot, _ in committed.append(snapshot.changeCount) }
        try await capture.start()
        try #require(capture.usesChangeEvents)
        LCStopPasteboardEvents(capture)
        raw.user("missing")
        let missing = raw.count
        await capture.poll()
        clock.time.withLock { $0 += 1_000 }
        raw.user("new-hint")
        let next = raw.count
        capture.fallBackToPolling(missing: missing)
        capture.pasteboardDidChange(genuineHint: false)
        #expect(capture.eventFallback == .missingHint)
        capture.pasteboardDidChange()
        #expect(capture.usesChangeEvents)
        await capture.poll()
        await capture.stopAndDrain()
        let rows = try await store.search(.init()).items
        #expect(committed == [missing, next])
        #expect(rows.map(\.preview) == ["new-hint", "missing"])
    }
    #endif

    /// 每个用例在独立临时目录编译写入工具，所有批次只向指定私有板写入。
    private func buildWriter(in root: URL) throws -> URL {
        let source = try #require(Bundle.module.resourceURL?.appendingPathComponent("PasteboardSoakWriter.m"))
        let executable = root.appendingPathComponent("event-writer")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        compiler.arguments = ["-fobjc-arc", "-framework", "AppKit", source.path, "-o", executable.path]
        try compiler.run()
        compiler.waitUntilExit()
        try #require(compiler.terminationStatus == 0)
        return executable
    }

    /// 不调用采集器的提示或读取入口，核验真实跨进程通知。
    private func writeBurst(_ executable: URL, to board: NSPasteboard, start: Int,
                            count: Int = 10, fixtures: URL? = nil) async throws {
        let writer = Process()
        let receipts = executable.deletingLastPathComponent().appendingPathComponent("receipts-\(start)")
        writer.executableURL = executable
        var arguments = [board.name.rawValue, String(count), receipts.path, fixtures == nil ? "60000" : "100000", String(start)]
        if let fixtures { arguments.append(fixtures.path) }
        writer.arguments = arguments
        try writer.run()
        defer { if writer.isRunning { writer.terminate() } }
        let deadline = ContinuousClock.now + .seconds(8)
        while writer.isRunning && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!writer.isRunning)
        try #require(writer.terminationStatus == 0)
        let lines = try String(contentsOf: receipts, encoding: .utf8).split(whereSeparator: \.isNewline)
        try #require(lines.count == count)
        let generations = lines.compactMap { Int($0.split(separator: " ").last ?? "") }
        try #require(Set(generations).count == count && generations.last == board.changeCount)
    }

    /// 文本、富文本、截图、文件与主动重复复制交替出现。对照完整原始表示和次数，在退出前验库。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_EVENT_TESTS"] == "1"))
    func normalMixedCopiesSurviveConcurrentSearch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try buildWriter(in: root)
        let board = NSPasteboard(name: .init("local.localclip.mixed." + UUID().uuidString))
        defer { board.releaseGlobally() }
        board.clearContents()
        let store = try HistoryStore(location: root.appendingPathComponent("history"), extractor: ContentDecoder.extract)
        var fixtures: [[String: Data]] = []
        for i in 0..<5 {
            let file = root.appendingPathComponent("file-\(i).txt")
            let text = Data("重复复制-\(i)".utf8)
            try text.write(to: file)
            fixtures.append([SupportedType.string: text])
            fixtures.append([SupportedType.png: try ImageFixtures.image(width: 1280 + i, height: 720)])
            fixtures.append([SupportedType.string: Data("富文本-\(i)".utf8), SupportedType.html: Data("<b>富文本-\(i)</b>".utf8)])
            fixtures.append([SupportedType.fileURL: Data(file.absoluteString.utf8)])
            fixtures.append([SupportedType.string: text])
        }
        let expected = fixtures.map { values in
            ClipboardPayload([.init(values.map { Representation($0.key, $0.value) })]).fingerprint
        }
        let fixtureFile = root.appendingPathComponent("mixed.plist")
        try PropertyListEncoder().encode(fixtures).write(to: fixtureFile)
        let client = MacPasteboardClient(access: NativePasteboardAccess(board), inferFrontmostForEvents: true)
        let capture = CaptureCoordinator(board: client, store: store)
        defer { capture.stop() }
        try await capture.start()
        try #require(capture.usesChangeEvents)
        let searches = Task {
            var count = 0
            while !Task.isCancelled {
                do {
                    _ = try await store.search(.init("复制"))
                    count += 1
                    try await Task.sleep(for: .milliseconds(20))
                } catch is CancellationError where Task.isCancelled {
                    break
                }
            }
            return count
        }
        defer { searches.cancel() }
        try await writeBurst(executable, to: board, start: 0, count: fixtures.count, fixtures: fixtureFile)
        searches.cancel()
        #expect(try await searches.value > 0)
        let deadline = ContinuousClock.now + .seconds(3)
        var rows = try await store.search(.init()).items
        while rows.reduce(0, { $0 + $1.copyCount }) < expected.count && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            rows = try await store.search(.init()).items
        }
        var actual: [String: Int] = [:]
        for row in rows {
            let payload = try await store.loadPayload(id: row.id, at: SystemClock().now())
            actual[payload.fingerprint, default: 0] += row.copyCount
        }
        #expect(actual == Dictionary(grouping: expected, by: { $0 }).mapValues(\.count))
        #expect(rows.count == Set(expected).count)
        #expect(capture.observedEventCount == board.changeCount)
        await capture.stopAndDrain()
        let final = try await store.search(.init()).items
        #expect(final.map(\.copyCount) == rows.map(\.copyCount))
        #expect(final.map(\.id) == rows.map(\.id))
    }

    #if DEBUG
    /// 第一次入库被阻塞，后续队列也已满。请求退出后外部继续写，已有十条及最终核对的一条应各保存一次。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_EVENT_TESTS"] == "1"))
    func quitWithBacklogAndOngoingExternalWrites() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try buildWriter(in: root)
        let board = NSPasteboard(name: .init("local.localclip.quit." + UUID().uuidString))
        defer { board.releaseGlobally() }
        board.clearContents()
        let store = try HistoryStore(location: root.appendingPathComponent("history"))
        let capture = CaptureCoordinator(board: MacPasteboardClient(access: NativePasteboardAccess(board)), store: store)
        defer { capture.stop() }
        var gate: CheckedContinuation<Void, Never>?
        capture.beforeCaptureCommit = { _ in await withCheckedContinuation { gate = $0 } }
        defer { capture.beforeCaptureCommit = nil; gate?.resume() }
        try await capture.start()
        try #require(capture.usesChangeEvents)
        try await writeBurst(executable, to: board, start: 0)
        let deadline = ContinuousClock.now + .seconds(3)
        while !capture.waitingForQueueSpace && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(capture.waitingForQueueSpace && gate != nil)
        let observed = capture.observedEventCount
        try #require(observed == board.changeCount)
        var started = false
        let quit = Task { @MainActor in
            started = true
            await capture.stopAndDrain()
        }
        while !started { await Task.yield() }
        try await writeBurst(executable, to: board, start: 10)
        #expect(board.changeCount != observed)
        #expect(capture.observedEventCount == observed)
        capture.beforeCaptureCommit = nil
        gate?.resume()
        gate = nil
        await quit.value
        let rows = try await store.search(.init()).items
        let expected = (Array(0..<10) + [19]).map { String(format: "LOCALCLIP-SOAK-%05d", $0) }
        #expect(rows.map(\.preview) == Array(expected.reversed()))
        #expect(rows.allSatisfy { $0.copyCount == 1 })
    }
    #endif

    /// 外部进程写入私有板，测试端不主动提示或轮询采集器，避免把保底检查当成事件。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_EVENT_TESTS"] == "1"))
    func externalWriterWakesNativeReader() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try buildWriter(in: root)
        let board = NSPasteboard(name: .init("local.localclip.events." + UUID().uuidString))
        defer { board.releaseGlobally() }
        board.clearContents()
        let store = try HistoryStore(location: root.appendingPathComponent("history"))
        let client = MacPasteboardClient(access: NativePasteboardAccess(board))
        let capture = CaptureCoordinator(board: client, store: store)
        defer { capture.stop() }
        try await capture.start()
        try #require(capture.usesChangeEvents)
        let second = CaptureCoordinator(board: client, store: store)
        try await second.start()
        #expect(!second.usesChangeEvents && second.eventFallback == .registrationFailed)
        second.stop()
        #expect(capture.usesChangeEvents)
        // 通知中断时保留被动订阅。下一次真实外部变化须能恢复主动监听。
        capture.fallBackToPolling()
        #expect(!capture.usesChangeEvents)
        try await writeBurst(executable, to: board, start: 0)
        let deadline = ContinuousClock.now + .seconds(8)
        // 检查停机排空前的入库结果及最后一代系统回调。只有轮询的实现无法通过。
        while try await store.search(.init()).items.count < 10 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let rows = try await store.search(.init()).items
        #expect(capture.usesChangeEvents)
        #expect(capture.observedEventCount == board.changeCount)
        #expect(rows.map(\.preview) == (0..<10).reversed().map { String(format: "LOCALCLIP-SOAK-%05d", $0) })
        #expect(rows.allSatisfy { $0.copyCount == 1 })
        await capture.stopAndDrain()
        let optedOut = CaptureCoordinator(board: client, store: store, preferChangeEvents: false)
        defer { optedOut.stop() }
        try await optedOut.start()
        #expect(!optedOut.usesChangeEvents && optedOut.eventFallback == nil)
    }

    /// 只有小型单表示文本可扩容；限额命中后不能对同一大图重复读取。
    @Test func workerBufferBoundsRapidTextAndMixedItems() {
        let epoch = UUID()
        func entry(_ i: Int, type: String = SupportedType.string) -> PreReadEntry {
            let value = Representation(type, Data(repeating: 65, count: 4096))
            return .init(epoch: epoch, changeCount: i, capturedAt: 0, types: [[type]],
                         body: .payload(.init([.init([value])])))
        }
        var buffer = PreReadBuffer()
        for i in 1...8 { let accepted = buffer.append(entry(i)); #expect(accepted) }
        let imageAccepted = buffer.append(entry(9, type: SupportedType.png))
        #expect(!imageAccepted)
        #expect(!buffer.canRead(9))
        for i in 10...33 {
            #expect(buffer.canRead(i))
            let accepted = buffer.append(entry(i))
            #expect(accepted)
        }
        #expect(buffer.bytes == 128 * 1024)
        #expect(!buffer.canRead(34))
        let overflow = buffer.append(entry(34))
        #expect(!overflow)
        buffer.consume(entry(1))
        #expect(buffer.canRead(34))
        #expect(buffer.entries.first?.changeCount == 2)
    }

    /// 暂停恰好到期，但采集器还没有运行下一轮检查。保存无关设置不能带回私密内容。
    @Test func preferencesAtPauseExpiryDoNotBackfill() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root), raw = RawBoard(), clock = MutableClock()
        let capture = CaptureCoordinator(board: MacPasteboardClient(access: raw, clock: clock), store: store, clock: clock)
        defer { capture.stop() }
        var settings = capture.policy
        settings.pauseUntil = clock.now() + 100
        capture.updatePolicy(settings)
        raw.user("private")
        clock.time.withLock { $0 += 101 }
        settings.pauseWhenExcludedFrontmost.toggle()
        capture.updatePolicy(settings)
        await capture.poll()
        #expect(raw.reads.isEmpty)
        raw.user("after")
        await capture.poll()
        await capture.stopAndDrain()
        #expect(try await store.search(.init()).items.map(\.preview) == ["after"])
    }

    #if DEBUG
    /// 只阻塞私有板的后台正文 IPC，验证删除、清空和普通偏好变化的交接。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_EVENT_TESTS"] == "1"),
          arguments: ["delete", "clear", "unrelated", "pause", "exclude", "deleteFallback", "clearForeground"])
    func workerReadDuringPolicyChange(_ operation: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let board = NSPasteboard(name: .init("local.localclip.policy." + UUID().uuidString))
        defer { board.releaseGlobally() }
        board.clearContents()
        let capture = CaptureCoordinator(board: MacPasteboardClient(access: NativePasteboardAccess(board)), store: store)
        defer { capture.stop() }
        try await capture.start()
        try #require(capture.usesChangeEvents)
        let deleting = ["delete", "clear", "unrelated", "deleteFallback", "clearForeground"].contains(operation)
        let original = operation == "unrelated" ? "other" : "old"
        var preview: ChangePreview?
        if deleting {
            let payload = ClipboardPayload([.init([.init(SupportedType.string, Data(original.utf8))])])
            guard case .inserted(let id) = try await store.ingest(.init(payload: payload), at: SystemClock().now()) else {
                throw StoreError.ioFailure
            }
            preview = try await store.preview(operation.hasPrefix("clear") ? .clearOrdinary : .delete([id]))
        }
        let entered = OSAllocatedUnfairLock(initialState: false)
        let gate = DispatchSemaphore(value: 0)
        capture.beforeWorkerReadForTesting {
            entered.withLock { $0 = true }
            _ = gate.wait(timeout: .now() + 8)
            return true
        }
        defer { gate.signal() }
        let item = NSPasteboardItem()
        item.setString("old", forType: .string)
        if operation == "exclude" { item.setString("local.private", forType: .init("org.nspasteboard.source")) }
        board.clearContents()
        try #require(board.writeObjects([item]))
        let read = Task { await capture.poll() }
        let deadline = ContinuousClock.now + .seconds(4)
        while !entered.withLock({ $0 }) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let reached = entered.withLock { $0 }
        try #require(reached)
        if let preview { _ = try await capture.applyHistoryChange(preview) }
        if operation == "pause" { capture.requestPause() }
        if operation == "deleteFallback" { capture.fallBackToPolling() }
        if operation == "exclude" || operation == "clearForeground" {
            var policy = capture.policy
            policy.excludedBundleIDs.insert("local.private")
            policy.pauseWhenExcludedFrontmost = operation == "clearForeground"
            capture.updatePolicy(policy)
        }
        capture.beforeWorkerReadForTesting(nil)
        gate.signal()
        await read.value
        await capture.stopAndDrain()
        let rows = try await store.search(.init()).items
        #expect(rows.map(\.preview) == (operation == "unrelated" ? ["old"] : []))
        // 同一内容被再次主动复制，不能被上次删除留下的凭据误伤。
        if operation == "pause" { capture.updatePolicy(capture.policy) }
        try await capture.start()
        board.clearContents()
        try #require(board.setString("old", forType: .string))
        await capture.stopAndDrain()
        #expect(try await store.search(.init()).items.first?.copyCount == (operation == "unrelated" ? 2 : 1))
    }
    #endif
    @Test func rapidSamplingIsBoundedAndRequiresConsecutiveChanges() {
        let start = ContinuousClock.now
        var cadence = PasteboardPollingCadence()
        #expect(cadence.interval(at: start) == .milliseconds(24))
        cadence.observedChange(at: start)
        #expect(cadence.interval(at: start + .milliseconds(2)) == .milliseconds(10))
        cadence.observedChange(at: start + .milliseconds(50))
        #expect(cadence.interval(at: start + .milliseconds(50)) == .milliseconds(10))
        cadence.observedChange(at: start + .milliseconds(61))
        #expect(cadence.interval(at: start + .milliseconds(62)) == .milliseconds(5))
        #expect(cadence.interval(at: start + .milliseconds(161)) == .milliseconds(10))
        #expect(cadence.interval(at: start + .milliseconds(1061)) == .milliseconds(24))
    }

    @Test func largePreReadDefersSameGenerationUntilItFits() {
        let data = Data(repeating: 0, count: Int(33 * MiB))
        let epoch = UUID()
        func entry(_ count: Int) -> PreReadEntry {
            .init(epoch: epoch, changeCount: count, capturedAt: 0, types: [[SupportedType.png]],
                  body: .payload(.init([.init([.init(SupportedType.png, data)])])))
        }
        var buffer = PreReadBuffer()
        let first = entry(1), second = entry(2)
        let acceptedFirst = buffer.append(first)
        #expect(acceptedFirst)
        #expect(buffer.canRead(2))
        let acceptedWhileFull = buffer.append(second)
        #expect(!acceptedWhileFull)
        for _ in 0..<10 { #expect(!buffer.canRead(2)) }
        #expect(buffer.canRead(3))
        #expect(buffer.entries.map(\.changeCount) == [1])
        #expect(buffer.bytes == 33 * MiB)
        buffer.consume(first)
        #expect(buffer.canRead(2))
        let acceptedAfterDrain = buffer.append(second)
        #expect(acceptedAfterDrain)
        #expect(buffer.entries.map(\.changeCount) == [2])
        #expect(buffer.bytes == 33 * MiB)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_EVENT_TESTS"] == "1"))
    func selfWriteAndEmptyBoardDoNotDisableEventsOrKeepRetrying() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let raw = RawBoard()
        let client = MacPasteboardClient(access: raw)
        let capture = CaptureCoordinator(board: client, store: store, preferChangeEvents: true)
        defer { capture.stop() }
        try await capture.start()
        try #require(capture.usesChangeEvents)
        let payload = ClipboardPayload([.init([.init(SupportedType.string, Data("self-event".utf8))])])
        capture.recordOwnWrite(client.write(payload, fingerprint: payload.fingerprint))
        try await Task.sleep(for: .milliseconds(600))
        #expect(capture.usesChangeEvents)
        #expect(try await store.search(.init("self-event")).items.isEmpty)
        raw.count += 1
        raw.items = []
        capture.pasteboardDidChange()
        try await Task.sleep(for: .milliseconds(1250))
        var reads = 0
        raw.onTypes = { reads += 1 }
        try await Task.sleep(for: .milliseconds(600))
        #expect(reads <= 2)
        raw.onTypes = nil
        #expect(capture.usesChangeEvents)
        await capture.stopAndDrain()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_EVENT_TESTS"] == "1"))
    func discardedCoordinatorReleasesRegistration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let client = MacPasteboardClient(access: RawBoard())
        var first: CaptureCoordinator? = CaptureCoordinator(board: client, store: store, preferChangeEvents: true)
        try await first?.start()
        try #require(first?.usesChangeEvents == true)
        weak var previous = first
        first = nil
        #expect(previous == nil)
        let second = CaptureCoordinator(board: client, store: store, preferChangeEvents: true)
        defer { second.stop() }
        try await second.start()
        #expect(second.usesChangeEvents)
        await second.stopAndDrain()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_EVENT_TESTS"] == "1"))
    func delayedPublicationAndQueuedHintKeepEventsEnabled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let raw = RawBoard()
        let capture = CaptureCoordinator(board: MacPasteboardClient(access: raw), store: store, preferChangeEvents: true)
        defer { capture.stop() }
        try await capture.start()
        try #require(capture.usesChangeEvents)
        raw.count += 1
        capture.pasteboardDidChange()
        try await Task.sleep(for: .milliseconds(85))
        raw.items = [[SupportedType.string: Data("delayed-body".utf8)]]
        let deadline = ContinuousClock.now + .milliseconds(350)
        while try await store.search(.init("delayed-body")).items.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try await store.search(.init("delayed-body")).items.count == 1)
        // 对账恰好先看到新计数，系统提示已在主队列排队；仍应使用事件。
        raw.count += 1
        raw.items = [[SupportedType.string: Data("queued-hint".utf8)]]
        raw.onTypes = {
            raw.onTypes = nil
            Task { @MainActor in capture.pasteboardDidChange() }
        }
        let checkBy = ContinuousClock.now + .seconds(2)
        while try await store.search(.init("queued-hint")).items.isEmpty && ContinuousClock.now < checkBy {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await store.search(.init("queued-hint")).items.count == 1)
        #expect(capture.usesChangeEvents)
        await capture.stopAndDrain()
    }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_EVENT_TESTS"] == "1"))
    func silentSourceFallsBackAndCanRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let raw = RawBoard()
        let capture = CaptureCoordinator(board: MacPasteboardClient(access: raw), store: store, preferChangeEvents: true)
        defer { capture.stop() }
        try await capture.start()
        try #require(capture.usesChangeEvents)
        // 桥接也会收到其他剪贴板的缓存提示。显式断开本测试的订阅，确保假板确实处于无通知状态。
        LCStopPasteboardEvents(capture)
        raw.count += 1
        raw.items = [[SupportedType.string: Data("silent-writer".utf8)]]
        let deadline = ContinuousClock.now + .seconds(3)
        while capture.usesChangeEvents && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!capture.usesChangeEvents)
        #expect(capture.eventFallback == .missingHint)
        raw.user("silent-next")
        let nextDeadline = ContinuousClock.now + .seconds(2)
        while try await store.search(.init()).items.count < 2 && ContinuousClock.now < nextDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await store.search(.init()).items.map(\.preview) == ["silent-next", "silent-writer"])
        #expect(!capture.usesChangeEvents)
        raw.user("notifications-restored")
        capture.pasteboardDidChange(genuineHint: false)
        #expect(!capture.usesChangeEvents)
        capture.pasteboardDidChange()
        #expect(capture.usesChangeEvents && capture.eventFallback == nil)
        await capture.stopAndDrain()
        #expect(try await store.search(.init("notifications-restored")).items.map(\.copyCount) == [1])
        try await capture.start()
        #expect(capture.usesChangeEvents)
        await capture.stopAndDrain()
        #expect(!capture.usesChangeEvents)
    }
}
