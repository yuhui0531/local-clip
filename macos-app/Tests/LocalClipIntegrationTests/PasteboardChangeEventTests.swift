// 验证事件注册的拥有者、静默退回定时采集，以及停止后能重新注册，by AI.Coding。
import AppKit
import os
import Testing
import LocalClipCore
import LocalClipPasteboardEvents
@testable import LocalClipMac

@Suite(.serialized) @MainActor struct PasteboardChangeEventTests {
    #if DEBUG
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
        final class Clock: ClipClock, Sendable {
            let time = OSAllocatedUnfairLock<Instant>(initialState: SystemClock().now())
            func now() -> Instant { time.withLock { $0 } }
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root), raw = RawBoard(), clock = Clock()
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
