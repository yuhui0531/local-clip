// 异步读取的暂停世代及真实私有剪贴板回归，by AI.Coding。
import AppKit
import Testing
import LocalClipCore
@testable import LocalClipMac

@MainActor private final class SuspendedPasteboardAccess: PasteboardAccess {
    var count = 1
    var value = "old"
    var holdReads = true
    var attempted: [Int] = []
    var source: String?
    var continuation: CheckedContinuation<PasteboardBody, Never>?
    var body: PasteboardBody?
    var types: [[String]]? { [[SupportedType.string] + (source == nil ? [] : ["org.nspasteboard.source"])] }
    func data(item: Int, type: String) -> Data? {
        Data((type == "org.nspasteboard.source" ? source ?? "" : value).utf8)
    }
    func write(_ payload: ClipboardPayload, fingerprint: String) -> Bool { false }
    func readBody(types: [[String]], expectedCount: Int) async -> PasteboardBody {
        attempted.append(expectedCount)
        body = PasteboardBody.readApproved(types: types, expectedCount: expectedCount, currentCount: { count }, currentTypes: { self.types }, data: data)
        if !holdReads { return body! }
        return await withCheckedContinuation { continuation = $0 }
    }
    func finish() { continuation?.resume(returning: body!); continuation = nil; body = nil }
}

@MainActor private final class LateChangingPasteboardAccess: PasteboardAccess {
    var count = 1
    let marker: String
    var changed = false
    var bodyReads = 0
    init(marker: String) { self.marker = marker }
    var types: [[String]]? { [[SupportedType.string] + (changed ? [marker] : [])] }
    func data(item: Int, type: String) -> Data? { bodyReads += 1; return Data("synthetic-sensitive".utf8) }
    func write(_ payload: ClipboardPayload, fingerprint: String) -> Bool { false }
    func readBody(types: [[String]], expectedCount: Int) async -> PasteboardBody {
        // 模拟主线程批准以后、工人重开以前的新一次敏感复制。
        changed = true; count += 1
        return PasteboardBody.readApproved(types: types, expectedCount: expectedCount, currentCount: { count }, currentTypes: { self.types }, data: data)
    }
}

private final class CountingBodyProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var reads: Int { lock.lock(); defer { lock.unlock() }; return count }
    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        lock.lock(); count += 1; lock.unlock()
        item.setData(Data("synthetic-sensitive".utf8), forType: type)
    }
}

@MainActor struct ReviewAsyncPasteboardTests {
    @Test(arguments: ["delete", "clear", "unrelated"])
    func deletionWhileApprovedBodyIsReturning(_ operation: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root), access = SuspendedPasteboardAccess()
        let capture = CaptureCoordinator(board: MacPasteboardClient(access: access), store: store)
        let original = operation == "unrelated" ? "other" : access.value
        let payload = ClipboardPayload([.init([.init(SupportedType.string, Data(original.utf8))])])
        guard case .inserted(let id) = try await store.ingest(.init(payload: payload), at: SystemClock().now()) else {
            throw StoreError.ioFailure
        }
        access.count = 2
        let read = Task { await capture.poll() }
        let deadline = ContinuousClock.now + .seconds(5)
        while access.continuation == nil, ContinuousClock.now < deadline { await Task.yield() }
        try #require(access.continuation != nil)
        let preview = try await store.preview(operation == "clear" ? .clearOrdinary : .delete([id]))
        _ = try await capture.applyHistoryChange(preview)
        access.holdReads = false
        access.finish()
        await read.value
        await capture.poll()
        await capture.stopAndDrain()
        let rows = try await store.search(.init()).items
        #expect(rows.map(\.preview) == (operation == "unrelated" ? ["old"] : []))
        #expect(access.attempted == [2])
        access.count = 3
        await capture.poll()
        await capture.stopAndDrain()
        #expect(try await store.search(.init()).items.first?.copyCount == (operation == "unrelated" ? 2 : 1))
    }

    @Test(arguments: ["pause", "exclude", "wake"])
    func pauseDuringRead(_ transition: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root), access = SuspendedPasteboardAccess()
        let capture = CaptureCoordinator(board: MacPasteboardClient(access: access), store: store)
        access.count = 2
        let read = Task { await capture.poll() }
        let deadline = ContinuousClock.now + .seconds(5)
        while access.continuation == nil, ContinuousClock.now < deadline { await Task.yield() }
        try #require(access.continuation != nil)
        switch transition {
        case "exclude":
            var settings = capture.policy
            settings.excludedBundleIDs = ["local.private"]
            capture.updatePolicy(try await store.updateCaptureSettings(settings))
            access.source = "local.private"
        case "wake": capture.prepareForSleep()
        default: capture.requestPause()
        }
        access.count = 3
        access.value = "blocked"
        if transition == "wake" { capture.resumeAfterWake() }
        access.holdReads = false
        access.body = .failure(.changedDuringRead)
        access.finish()
        await read.value
        await capture.poll()
        #expect(access.attempted == [2])
        if transition == "exclude" { #expect(capture.lastIgnored?.0 == .excluded) }
        if transition == "pause" { capture.updatePolicy(capture.policy) }
        access.source = nil
        access.count = 4
        access.value = "allowed"
        await capture.poll()
        await capture.stopAndDrain()
        #expect(access.attempted == [2, 4])
        #expect(try await store.search(.init()).items.map(\.preview) == ["allowed"])
    }

    @Test(arguments: SupportedType.markers.sorted())
    func lateSensitiveChangeNeverReadsBody(marker: String) async {
        let access = LateChangingPasteboardAccess(marker: marker)
        let client = MacPasteboardClient(access: access)
        if case .skipped(.sensitive, 2) = await client.captureAsync(after: 0, policy: .init()) {} else { Issue.record("新敏感世代未过滤") }
        #expect(access.bodyReads == 0)
    }
    /// 当前声明即使计数未变也必须重新核对；读第一表示时变化不能再读第二表示。
    @Test func workerChecksDeclarationsAndEveryRepresentation() {
        var count = 1, reads = 0
        for marker in SupportedType.markers {
            let body = PasteboardBody.readApproved(types: [[SupportedType.string]], expectedCount: 1, currentCount: { count }, currentTypes: { [[SupportedType.string, marker]] }) { _, _ in reads += 1; return Data() }
            if case .failure(.sensitive) = body {} else { Issue.record("工人未复查敏感标记") }
        }
        let mismatched = PasteboardBody.readApproved(types: [[SupportedType.string]], expectedCount: 1, currentCount: { count }, currentTypes: { [[SupportedType.html]] }) { _, _ in reads += 1; return Data() }
        if case .failure(.changedDuringRead) = mismatched {} else { Issue.record("当前类型不匹配仍读取") }
        #expect(reads == 0)
        let types = [[SupportedType.html, SupportedType.string]]
        let changed = PasteboardBody.readApproved(types: types, expectedCount: 1, currentCount: { count }, currentTypes: { types }) { _, _ in
            reads += 1; count += 1; return Data("first-generation".utf8)
        }
        if case .failure(.changedDuringRead) = changed {} else { Issue.record("世代变化仍发布") }
        #expect(reads == 1)
    }
    /// 原生命名板在预检后换代，延迟数据provider不能被后台读取触发。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_NAMED_TEST"] == "1"))
    func nativeWorkerRejectsChangedBoardBeforeProviderRead() async {
        let native = NSPasteboard(name: .init("local.localclip.review-late." + UUID().uuidString))
        defer { native.releaseGlobally() }
        let old = NSPasteboardItem(); old.setString("approved-old", forType: .init(SupportedType.string))
        native.clearContents(); #expect(native.writeObjects([old]))
        let access = NativePasteboardAccess(native), count = native.changeCount
        let types = native.pasteboardItems!.map { $0.types.map(\.rawValue) }
        let provider = CountingBodyProvider(), sensitive = NSPasteboardItem()
        #expect(sensitive.setDataProvider(provider, forTypes: [.init(SupportedType.string)]))
        sensitive.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        native.clearContents(); #expect(native.writeObjects([sensitive]))
        let body = await access.readBody(types: types, expectedCount: count)
        if case .failure(.changedDuringRead) = body {} else { Issue.record("原生工人读取了新世代") }
        #expect(provider.reads == 0)
        if case .skipped(.sensitive, _) = await MacPasteboardClient(access: access).captureAsync(after: count, policy: .init()) {} else { Issue.record("重试未过滤敏感标记") }
        #expect(provider.reads == 0)
    }
    /// 后台抢读结果回到主线程物化时，被后续复制覆盖的旧代不得误标当前窗口来源，声明来源与新策略复核均生效。
    @Test func preReadMaterializeGuardsSourceAndRevalidatesPolicy() {
        let raw = RawBoard()
        raw.count = 2
        var observedCalls: [Int] = []
        let client = MacPasteboardClient(access: raw, observedSource: { count in
            observedCalls.append(count)
            return .init(bundleID: "com.example.other-window", name: "Other Window", basis: "frontmost")
        })
        let payload = ClipboardPayload([.init([.init(SupportedType.string, Data("stale-copy".utf8))], declaredTypes: [SupportedType.string])])
        let superseded = PreReadEntry(
            epoch: UUID(),
            changeCount: 1,
            capturedAt: 1_000,
            types: [[SupportedType.string]],
            body: .payload(payload)
        )
        if case .snapshot(let snapshot) = client.materialize(superseded, policy: .init()) {
            #expect(snapshot.source == .unknown)
            #expect(snapshot.changeCount == 1)
            #expect(snapshot.capturedAt == 1_000)
        } else {
            Issue.record("被覆盖的旧代应保留内容且来源未知")
        }
        #expect(observedCalls.isEmpty)

        let declaredStale = PreReadEntry(
            epoch: UUID(),
            changeCount: 1,
            capturedAt: 1_001,
            types: [[SupportedType.string, "org.nspasteboard.source"]],
            declaredSource: .declared(["local.test.origin"]),
            body: .payload(payload)
        )
        if case .snapshot(let snapshot) = client.materialize(declaredStale, policy: .init()) {
            #expect(snapshot.source.bundleID == "local.test.origin")
            #expect(snapshot.source.basis == "declared")
        } else {
            Issue.record("已声明来源的旧代应保留声明来源")
        }
        #expect(observedCalls.isEmpty)

        let current = PreReadEntry(
            epoch: UUID(),
            changeCount: 2,
            capturedAt: 1_002,
            types: [[SupportedType.string]],
            body: .payload(payload)
        )
        if case .snapshot(let snapshot) = client.materialize(current, policy: .init()) {
            #expect(snapshot.source.bundleID == "com.example.other-window")
        } else {
            Issue.record("当前世代无声明时应使用前台推断")
        }
        #expect(observedCalls == [2])

        var excludedPolicy = SettingsSnapshot()
        excludedPolicy.excludedBundleIDs.insert("local.test.origin")
        if case .skipped(.excluded, 1) = client.materialize(declaredStale, policy: excludedPolicy) {} else {
            Issue.record("主线程消费前未按更新后的排除列表复核")
        }

        var pausedPolicy = SettingsSnapshot()
        pausedPolicy.captureEnabled = false
        if case .skipped(.paused, 2) = client.materialize(current, policy: pausedPolicy) {} else {
            Issue.record("主线程消费前未按暂停策略复核")
        }
    }
    @Test(arguments: [false, true])
    func completedBodySurvivesNextWrite(isSelfWrite: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let access = SuspendedPasteboardAccess()
        let capture = CaptureCoordinator(board: MacPasteboardClient(access: access), store: store)
        try await capture.start()
        capture.stop()
        access.count += 1
        let first = Task { await capture.poll() }
        while access.continuation == nil { await Task.yield() }
        access.count += 1
        access.value = "second"
        if isSelfWrite {
            capture.recordOwnWrite(.init(count: access.count, fingerprint: access.value, successful: true))
        }
        access.finish()
        access.holdReads = false
        await first.value
        if isSelfWrite {
            // tick 同步检查指纹与世代，不让缺失的收据导致测试挂起。
            capture.tick()
        } else {
            await capture.poll()
        }
        await capture.stopAndDrain()
        let rows = try await store.search(.init()).items.map(\.preview)
        #expect(rows.count == (isSelfWrite ? 1 : 2))
        #expect(rows.contains("old"))
        #expect(rows.contains("second") == !isSelfWrite)
    }
    /// 等待正文期间主线程仍可暂停；恢复也不能提交暂停前的读取结果。
    @Test func pauseInvalidatesSuspendedReadAndResumeAcceptsNewCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root), access = SuspendedPasteboardAccess()
        let board = MacPasteboardClient(access: access), capture = CaptureCoordinator(board: board, store: store)
        try await capture.start(); capture.stop()
        access.count += 1
        let read = Task { await capture.poll() }
        while access.continuation == nil { await Task.yield() }
        capture.requestPause(); capture.updatePolicy(capture.policy)
        access.finish(); await read.value
        #expect(try await store.search(.init()).items.isEmpty)
        access.count += 1; access.value = "new-after-resume"
        let next = Task { await capture.poll() }
        while access.continuation == nil { await Task.yield() }
        access.finish(); await next.value
        let deadline = ContinuousClock.now + .seconds(15)
        while try await store.search(.init()).items.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try await store.search(.init()).items.map(\.preview) == ["new-after-resume"])
        capture.stop()
    }
    /// 原生后台IPC读回全部项目/表示，只操作独立命名板，不触碰通用剪贴板。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_NAMED_TEST"] == "1"))
    func nativeBackgroundReadPreservesAllRepresentations() async throws {
        let native = NSPasteboard(name: .init("local.localclip.review-async." + UUID().uuidString))
        defer { native.releaseGlobally() }
        let first = NSPasteboardItem(), second = NSPasteboardItem()
        first.setData(Data("中文\ntext".utf8), forType: .init(SupportedType.string))
        first.setData(Data("<b>中文</b>".utf8), forType: .init(SupportedType.html))
        second.setData(Data([1,2,3]), forType: .init(SupportedType.png))
        second.setData(Data([4,5,6]), forType: .init(SupportedType.tiff))
        native.clearContents(); #expect(native.writeObjects([first, second]))
        let board = MacPasteboardClient(access: NativePasteboardAccess(native))
        guard case .snapshot(let snapshot) = await board.captureAsync(after: -1, policy: .init()) else { Issue.record("native read unavailable"); return }
        #expect(snapshot.payload.items.count == 2)
        #expect(snapshot.payload.items[0].representations.first { $0.type == SupportedType.html }?.data == Data("<b>中文</b>".utf8))
        #expect(snapshot.payload.items[1].representations.first { $0.type == SupportedType.png }?.data == Data([1,2,3]))
        #expect(snapshot.payload.items[1].representations.first { $0.type == SupportedType.tiff }?.data == Data([4,5,6]))
    }
    /// 另一进程在私有命名板写入一万次时由生产 captureAsync 读取并核对守恒，by AI.Coding。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_NAMED_TEST"] == "1"
                   && ProcessInfo.processInfo.environment["LOCALCLIP_PASTEBOARD_SOAK"] == "1"))
    func nativeCaptureSurvivesCrossProcessTenThousandWrites() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let boardName = "local.localclip.review-soak." + UUID().uuidString
        let native = NSPasteboard(name: .init(boardName))
        defer { native.releaseGlobally() }
        native.clearContents()
        let client = MacPasteboardClient(access: NativePasteboardAccess(native))
        let store = try HistoryStore(location: root.appendingPathComponent("store"))
        let policy = try await store.settings()
        let source = try #require(Bundle.module.resourceURL?.appendingPathComponent("PasteboardSoakWriter.m"))
        print("R11 writer fixture SHA256=\(ContentFingerprint.hash(try Data(contentsOf: source)))")
        let executable = root.appendingPathComponent("pasteboard-soak-writer")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        compiler.arguments = ["-fmodules", "-fobjc-arc", "-fmodules-cache-path=\(root.appendingPathComponent("clang-cache").path)",
                              "-framework", "AppKit", source.path, "-o", executable.path]
        try compiler.run(); compiler.waitUntilExit()
        #expect(compiler.terminationStatus == 0)

        let writer = Process(), output = Pipe(), errors = Pipe()
        writer.executableURL = executable
        let receiptLog = root.appendingPathComponent("writer-receipts.txt")
        writer.arguments = [boardName, "10000", receiptLog.path]
        writer.standardOutput = output; writer.standardError = errors
        try writer.run()
        var baseline = native.changeCount
        var savedInputs = Set<Int>(), savedClipIDs = Set<ClipID>(), captureSkipEvents = 0
        var skippedCounts = Set<Int>()
        func accept(_ snapshot: ClipboardSnapshot) async throws {
            guard let representation = snapshot.payload.items.first?.representations.first(where: { $0.type == SupportedType.string }),
                  let value = String(data: representation.data, encoding: .utf8), value.hasPrefix("LOCALCLIP-SOAK-"),
                  let input = Int(value.dropFirst("LOCALCLIP-SOAK-".count)), (0..<10_000).contains(input) else {
                Issue.record("named-board capture returned malformed content"); return
            }
            guard savedInputs.insert(input).inserted else { Issue.record("a soak input was captured twice"); return }
            switch try await store.ingest(ContentDecoder.decode(snapshot), at: snapshot.capturedAt) {
            case .inserted(let id): savedClipIDs.insert(id)
            case .deduplicated: Issue.record("distinct soak input was deduplicated")
            case .skipped: Issue.record("valid soak entry was rejected by storage")
            }
        }
        let deadline = ContinuousClock.now + .seconds(60)
        while writer.isRunning && ContinuousClock.now < deadline {
            switch await client.captureAsync(after: baseline, policy: policy) {
            case .noChange:
                try await Task.sleep(for: .milliseconds(1))
            case .skipped(_, let count):
                baseline = count; captureSkipEvents += 1; skippedCounts.insert(count)
            case .snapshot(let snapshot):
                baseline = snapshot.changeCount
                try await accept(snapshot)
            }
        }
        if writer.isRunning { writer.terminate(); Issue.record("writer exceeded the 60-second soak limit") }
        writer.waitUntilExit()
        let writerOutput = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let writerError = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if writer.terminationStatus != 0 { Issue.record("writer failed: \(writerError)") }
        #expect(writer.terminationStatus == 0)
        #expect(writerOutput == "10000")
        guard writer.terminationStatus == 0, writerOutput == "10000" else { return }
        switch await client.captureAsync(after: baseline, policy: policy) {
        case .snapshot(let snapshot): try await accept(snapshot)
        case .skipped(_, let count): captureSkipEvents += 1; skippedCounts.insert(count)
        case .noChange: break
        }
        let writerInputs = Set(0..<10_000)
        let neverCapturedInputs = writerInputs.subtracting(savedInputs)
        let receipts = try String(contentsOf: receiptLog, encoding: .utf8).split(separator: "\n").compactMap { line -> (Int, Int)? in
            let fields = line.split(separator: " ").compactMap { Int($0) }
            return fields.count == 2 ? (fields[0], fields[1]) : nil
        }
        #expect(receipts.count == 10_000)
        #expect(Set(receipts.map(\.0)) == writerInputs)
        #expect(Set(receipts.map(\.1)).count == 10_000)
        // 输入按最终捕获结果收据分成互斥集合；重试中可能检查过其余输入，by AI.Coding。
        let explicitlySkippedInputs = Set(receipts.filter { skippedCounts.contains($0.1) }.map(\.0)).subtracting(savedInputs)
        let unobservedInputs = neverCapturedInputs.subtracting(explicitlySkippedInputs)
        print("R11 named-pasteboard soak: writes=10000 uniqueInputsCaptured=\(savedInputs.count) explicitlySkippedInputs=\(explicitlySkippedInputs.count) unobservedInputs=\(unobservedInputs.count) captureSkipEvents=\(captureSkipEvents) writesNeverCaptured=\(neverCapturedInputs.count)")
        #expect(savedInputs.isSubset(of: writerInputs))
        #expect(savedInputs.count + neverCapturedInputs.count == writerInputs.count)
        #expect(savedInputs.count + explicitlySkippedInputs.count + unobservedInputs.count == writerInputs.count)
        #expect(savedClipIDs.count == savedInputs.count)
        #expect(try await store.search(.init("LOCALCLIP-SOAK-")).items.count == min(savedInputs.count, 50))
    }
}
