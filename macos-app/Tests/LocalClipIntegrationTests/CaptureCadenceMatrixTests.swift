import AppKit
import Darwin
import Foundation
import LocalClipCore
import LocalClipPasteboardEvents
import os
import Testing
@testable import LocalClipMac

/// 私有命名板接收外部进程定时写入。实际写入间隔由子进程回执独立计量。
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_CAPTURE_MATRIX"] == "1"))
@MainActor struct CaptureCadenceMatrixTests {
    enum Mode: String, CaseIterable, Sendable {
        case normal, silent, registrationFailed, frontmost
    }

    private struct Fixture {
        let values: [String: Data]
        let kind: ClipKind
        var fingerprint: String {
            ClipboardPayload([.init(values.map { Representation($0.key, $0.value) })]).fingerprint
        }
    }

    private struct Receipt {
        let index: Int
        let nanoseconds: UInt64
        let generation: Int
    }

    #if DEBUG
    private struct StoredCapture {
        let generation: Int
        let id: ClipID
        let payload: ClipboardPayload
    }
    #endif

    private struct Resources {
        let cpuNanoseconds: UInt64
        let interruptWakeups: UInt64
        let packageIdleWakeups: UInt64

        static let zero = Self(cpuNanoseconds: 0, interruptWakeups: 0, packageIdleWakeups: 0)
        private static let timebase: mach_timebase_info_data_t? = {
            var info = mach_timebase_info_data_t()
            return mach_timebase_info(&info) == KERN_SUCCESS && info.denom != 0 ? info : nil
        }()

        mutating func addInterval(from before: Self, to after: Self) {
            self = .init(cpuNanoseconds: cpuNanoseconds + (after.cpuNanoseconds - before.cpuNanoseconds),
                         interruptWakeups: interruptWakeups + (after.interruptWakeups - before.interruptWakeups),
                         packageIdleWakeups: packageIdleWakeups + (after.packageIdleWakeups - before.packageIdleWakeups))
        }

        static func sample() -> Self? {
            guard let usage = procUsage(), let timebase else { return nil }
            let cpuTicks = usage.ri_user_time + usage.ri_system_time
            return .init(cpuNanoseconds: nanoseconds(cpuTicks, timebase),
                         interruptWakeups: usage.ri_interrupt_wkups, packageIdleWakeups: usage.ri_pkg_idle_wkups)
        }

        private static func procUsage() -> rusage_info_v0? {
            var usage = rusage_info_v0()
            let status = withUnsafeMutablePointer(to: &usage) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V0, $0)
                }
            }
            guard status == 0 else { return nil }
            return usage
        }

        private static func nanoseconds(_ ticks: UInt64, _ timebase: mach_timebase_info_data_t) -> UInt64 {
            // 先分解商和余数，再换算纳秒，避免随进程累计时间增长放大中间乘积。
            let denominator = UInt64(timebase.denom)
            let numerator = UInt64(timebase.numer)
            return (ticks / denominator) * numerator + (ticks % denominator) * numerator / denominator
        }

        func delta(since previous: Self?, duration: Duration) -> String {
            guard let previous else { return "resources=unavailable" }
            let seconds = Self.milliseconds(duration) / 1_000
            return "cpu_percent=\(Double(cpuNanoseconds - previous.cpuNanoseconds) / 1e7 / seconds) "
                + "interrupt_wakeups_per_second=\(Double(interruptWakeups - previous.interruptWakeups) / seconds) "
                + "package_idle_wakeups_per_second=\(Double(packageIdleWakeups - previous.packageIdleWakeups) / seconds)"
        }

        static func milliseconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
        }

        static func cpuUnitCheck() -> String {
            var usage = rusage()
            guard getrusage(RUSAGE_SELF, &usage) == 0, let native = procUsage(), let timebase else {
                return "resources=unavailable"
            }
            let seconds = usage.ru_utime.tv_sec + usage.ru_stime.tv_sec
            let microseconds = usage.ru_utime.tv_usec + usage.ru_stime.tv_usec
            let getrusageNanoseconds = Int64(seconds) * 1_000_000_000 + Int64(microseconds) * 1_000
            let cpuTicks = native.ri_user_time + native.ri_system_time
            return "proc_rusage_cpu_ticks=\(cpuTicks) mach_timebase=\(timebase.numer)/\(timebase.denom) "
                + "proc_rusage_cpu_ns=\(nanoseconds(cpuTicks, timebase)) getrusage_cpu_ns=\(getrusageNanoseconds)"
        }
    }

    #if DEBUG
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_CAPTURE_BOUNDARY"] == "1"), .timeLimit(.minutes(2)))
    func silentTransitionAtIdleSample() async throws {
        let env = ProcessInfo.processInfo.environment
        let expectBaseline = env["LOCALCLIP_CAPTURE_BOUNDARY_EXPECT"] == "baseline"
        let interval = env["LOCALCLIP_CAPTURE_BOUNDARY_INTERVAL"].flatMap(Int.init) ?? 50
        let rounds = env["LOCALCLIP_CAPTURE_BOUNDARY_ROUNDS"].flatMap(Int.init) ?? 20
        try #require(interval == 30 || interval == 50)
        try #require(rounds >= 20)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("localclip-silent-boundary-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let board = NSPasteboard(name: .init("local.localclip.silent-boundary." + UUID().uuidString))
        defer { board.releaseGlobally() }
        let writer = try buildWriter(in: root)
        var firstMissing = 0
        var secondMissing = 0
        var idleDuration = Duration.zero
        var idleUsage = Resources.zero
        var idleResourceSamples = 0
        var startOffsets: [Double] = []
        var writeIntervals: [Double] = []
        for round in 0..<rounds {
            board.clearContents()
            let epoch = UUID()
            let reader = NativePasteboardPreReader(boardName: board.name.rawValue, clock: SystemClock(), inferFrontmost: false) {}
            defer { reader.invalidate() }
            reader.sync(active: true, epoch: epoch, policy: .init(), allowPreRead: true,
                        baseline: board.changeCount, ownReceiptCount: nil)
            let owner = NSObject()
            let token = LCStartPasteboardEventsOnQueue(owner, reader.queue) { @Sendable [weak reader] in
                reader?.handleEventOnWorkerQueue()
            }
            try #require(token != 0)
            defer { LCStopPasteboardEvents(owner) }
            let warm = try await write(writing: 2, every: 100, to: board, using: writer, in: root)
            let warmDeadline = ContinuousClock.now + .seconds(2)
            while (!reader.verifiedDeliveryForTesting || reader.lastObservedEventCount != warm.last?.generation),
                  ContinuousClock.now < warmDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(reader.verifiedDeliveryForTesting && reader.lastObservedEventCount == warm.last?.generation)
            LCStopPasteboardEvents(owner)
            while let entry = reader.firstEntry(matching: epoch) { reader.consume(entry) }
            try await Task.sleep(for: .milliseconds(250))
            let idleStart = ContinuousClock.now
            let before = Resources.sample()
            try await Task.sleep(for: .milliseconds(500))
            if let before, let after = Resources.sample() {
                idleUsage.addInterval(from: before, to: after)
                idleDuration += idleStart.duration(to: .now)
                idleResourceSamples += 1
            }

            let samples = AsyncStream<ContinuousClock.Instant>.makeStream(bufferingPolicy: .bufferingNewest(1))
            reader.afterRecoverySampleForTesting.withLock { sample in
                sample = { instant in _ = samples.continuation.yield(instant) }
            }
            var iterator = samples.stream.makeAsyncIterator()
            let sampledAt = try #require(await iterator.next())
            reader.afterRecoverySampleForTesting.withLock { $0 = nil }
            samples.continuation.finish()
            let stages = OSAllocatedUnfairLock(initialState: [Int: [CaptureTrace: ContinuousClock.Instant]]())
            reader.traceForTesting.withLock { trace in
                trace = { generation, stage in
                    stages.withLock { times in
                        if times[generation]?[stage] == nil { times[generation, default: [:]][stage] = .now }
                    }
                }
            }

            // 两次写入只依赖同一个已完成的空闲计数检查。写入后从不等采集回执。
            let first = "boundary-\(round)-first"
            let second = "boundary-\(round)-second"
            try write(first, to: board)
            let firstDone = ContinuousClock.now
            let firstGeneration = board.changeCount
            try await ContinuousClock().sleep(until: firstDone + .milliseconds(interval), tolerance: .zero)
            let secondStarted = ContinuousClock.now
            try write(second, to: board)
            let secondDone = ContinuousClock.now
            let secondGeneration = board.changeCount
            startOffsets.append(Resources.milliseconds(sampledAt.duration(to: firstDone)))
            writeIntervals.append(Resources.milliseconds(firstDone.duration(to: secondDone)))

            try await Task.sleep(for: .milliseconds(140))
            // 仅在两次写入都结束后取样。按第二次写入开始计，不能把写入自身的耗时算进余量。
            if let read = stages.withLock({ $0[firstGeneration]?[.bodyRead] }) {
                let latency = Resources.milliseconds(firstDone.duration(to: read))
                let margin = Resources.milliseconds(read.duration(to: secondStarted))
                print("CAPTURE_SILENT_TIMING round=\(round) first_read_ms=\(latency) margin_ms=\(margin)")
            }
            var bodies: [Int: Data] = [:]
            while let entry = reader.firstEntry(matching: epoch) {
                if case .payload(let payload) = entry.body {
                    bodies[entry.changeCount] = payload.items.first?.representations.first?.data
                }
                reader.consume(entry)
            }
            if bodies[firstGeneration] == nil {
                firstMissing += 1
                let trace = stages.withLock { $0[firstGeneration] ?? [:] }
                let offsets = trace.mapValues { Resources.milliseconds(firstDone.duration(to: $0)) }
                print("CAPTURE_SILENT_MISS round=\(round) interval_ms=\(writeIntervals.last ?? 0) stages_ms=\(offsets)")
            }
            else { #expect(bodies[firstGeneration] == Data(first.utf8)) }
            if bodies[secondGeneration] == nil { secondMissing += 1 }
            else { #expect(bodies[secondGeneration] == Data(second.utf8)) }
        }
        let usage = idleResourceSamples == 0 ? "resources=unavailable" : idleUsage.delta(since: .zero, duration: idleDuration)
        print("CAPTURE_SILENT_BOUNDARY variant=\(expectBaseline ? "baseline" : "fixed") rounds=\(rounds) interval_ms=\(interval) first_missing=\(firstMissing) second_missing=\(secondMissing) start_offset_max_ms=\(startOffsets.max() ?? 0) actual_interval_min_ms=\(writeIntervals.min() ?? 0) actual_interval_max_ms=\(writeIntervals.max() ?? 0) idle_samples=\(idleResourceSamples) idle_ms=\(Resources.milliseconds(idleDuration)) \(usage)")
        print("CAPTURE_CPU_UNIT_CHECK " + Resources.cpuUnitCheck())
        #expect(secondMissing == 0)
        if expectBaseline { #expect(firstMissing > 0) }
        else { #expect(firstMissing == 0) }
    }

    private func write(_ text: String, to board: NSPasteboard) throws {
        let item = NSPasteboardItem()
        try #require(item.setString(text, forType: .string))
        board.clearContents()
        try #require(board.writeObjects([item]))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_CAPTURE_FRONTMOST_SILENT"] == "1"), .timeLimit(.minutes(2)))
    func frontmostPreflightWithSilentEvents() async throws {
        let env = ProcessInfo.processInfo.environment
        let expectBaseline = env["LOCALCLIP_CAPTURE_FRONTMOST_EXPECT"] == "baseline"
        let interval = env["LOCALCLIP_CAPTURE_FRONTMOST_INTERVAL"].flatMap(Int.init) ?? 50
        try #require(interval == 30 || interval == 50)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("localclip-frontmost-silent-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let board = NSPasteboard(name: .init("local.localclip.frontmost-silent." + UUID().uuidString))
        defer { board.releaseGlobally() }
        let writer = try buildWriter(in: root)
        var settings = SettingsSnapshot()
        settings.pauseWhenExcludedFrontmost = true
        settings.excludedBundleIDs = ["localclip.test.excluded"]
        let store = try HistoryStore(location: root.appendingPathComponent("history"), initialSettings: settings)
        let client = MacPasteboardClient(access: NativePasteboardAccess(board))
        client.frontmostBundleIDForTesting = { "localclip.test.allowed" }
        let rounds = 20
        var firstMissing = 0
        var secondMissing = 0
        var offsets: [Double] = []
        var intervals: [Double] = []
        var firstPreflightDelays: [Double] = []
        var firstReadDelays: [Double] = []
        var observedWithoutRead = 0
        for round in 0..<rounds {
            board.clearContents()
            let capture = CaptureCoordinator(board: client, store: store)
            defer { capture.stop() }
            let times = OSAllocatedUnfairLock(initialState: [Int: [CaptureTrace: ContinuousClock.Instant]]())
            capture.traceForTesting = { generation, stage in
                times.withLock {
                    if $0[generation]?[stage] == nil { $0[generation, default: [:]][stage] = .now }
                }
            }
            try await capture.start()
            try #require(capture.usesChangeEvents && capture.policy.pauseWhenExcludedFrontmost)
            let warm = try await write(writing: 2, every: 100, to: board, using: writer, in: root)
            let warmDeadline = ContinuousClock.now + .seconds(2)
            while capture.observedEventCount != warm.last?.generation, ContinuousClock.now < warmDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(capture.observedEventCount == warm.last?.generation)
            try await Task.sleep(for: .milliseconds(200))
            try #require(capture.usesChangeEvents)
            LCStopPasteboardEvents(capture)
            let samples = AsyncStream<ContinuousClock.Instant>.makeStream(bufferingPolicy: .bufferingNewest(1))
            capture.afterPeriodicPollForTesting = { instant in _ = samples.continuation.yield(instant) }
            var iterator = samples.stream.makeAsyncIterator()
            let sample = try #require(await iterator.next())
            capture.afterPeriodicPollForTesting = nil
            samples.continuation.finish()
            let first = "frontmost-boundary-\(round)-first"
            let second = "frontmost-boundary-\(round)-second"
            try write(first, to: board)
            let firstDone = ContinuousClock.now
            let firstGeneration = board.changeCount
            try await ContinuousClock().sleep(until: firstDone + .milliseconds(interval), tolerance: .zero)
            try write(second, to: board)
            offsets.append(Resources.milliseconds(sample.duration(to: firstDone)))
            intervals.append(Resources.milliseconds(firstDone.duration(to: .now)))
            try await Task.sleep(for: .milliseconds(140))
            #expect(capture.eventFallback == .missingHint)
            await capture.stopAndDrain()
            let firstTimes = times.withLock { $0[firstGeneration, default: [:]] }
            if let observed = firstTimes[.observed] {
                firstPreflightDelays.append(Resources.milliseconds(firstDone.duration(to: observed)))
                if let body = firstTimes[.bodyRead] { firstReadDelays.append(Resources.milliseconds(observed.duration(to: body))) }
                else { observedWithoutRead += 1 }
            }
            let rows = try await store.search(.init("frontmost-boundary-\(round)-")).items
            if !rows.contains(where: { $0.preview == first }) { firstMissing += 1 }
            if !rows.contains(where: { $0.preview == second }) { secondMissing += 1 }
        }
        print("CAPTURE_FRONTMOST_SILENT variant=\(expectBaseline ? "baseline" : "fixed") interval_ms=\(interval) rounds=\(rounds) first_missing=\(firstMissing) second_missing=\(secondMissing) "
              + "start_offset_max_ms=\(offsets.max() ?? 0) actual_interval_min_ms=\(intervals.min() ?? 0) actual_interval_max_ms=\(intervals.max() ?? 0)")
        print("CAPTURE_FRONTMOST_PREFLIGHT started=\(firstPreflightDelays.count) observed_without_read=\(observedWithoutRead) "
              + "preflight_delay_max_ms=\(firstPreflightDelays.max() ?? 0) async_read_max_ms=\(firstReadDelays.max() ?? 0)")
        if expectBaseline { #expect(firstMissing > 0) }
        else { #expect(firstMissing == 0) }
        #expect(secondMissing == 0)
    }
    #endif

    @Test(arguments: Mode.allCases, [50, 100, 200, 30, 15, 8])
    func pacedExternalWrites(mode: Mode, interval: Int) async throws {
        let env = ProcessInfo.processInfo.environment
        let modes = env["LOCALCLIP_CAPTURE_MODES"]?.split(separator: ",").map(String.init) ?? Mode.allCases.map(\.rawValue)
        let intervals = env["LOCALCLIP_CAPTURE_INTERVALS"]?.split(separator: ",").compactMap { Int($0) } ?? [50, 100, 200]
        guard modes.contains(mode.rawValue), intervals.contains(interval) else { return }
        let count = env["LOCALCLIP_CAPTURE_COUNT"].flatMap(Int.init) ?? (interval >= 50 ? 1_000 : 280)
        try #require((2...10_000).contains(count))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("localclip-cadence-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let board = NSPasteboard(name: .init("local.localclip.cadence." + UUID().uuidString))
        defer { board.releaseGlobally() }
        board.clearContents()
        let writer = try buildWriter(in: root)
        let fixtures = try makeFixtures(count: count, in: root)
        let fixtureURL = root.appendingPathComponent("fixtures.plist")
        try PropertyListEncoder().encode(fixtures.map(\.values)).write(to: fixtureURL)
        let expected = fixtures.map(\.fingerprint)
        let byFingerprint = Dictionary(grouping: fixtures.indices, by: { expected[$0] })

        var settings = SettingsSnapshot()
        if mode == .frontmost {
            settings.pauseWhenExcludedFrontmost = true
            settings.excludedBundleIDs = ["localclip.test.nonexistent-foreground"]
        }
        let store = try HistoryStore(location: root.appendingPathComponent("history"), initialSettings: settings, extractor: ContentDecoder.extract)
        let blocker = NSObject()
        if mode == .registrationFailed { _ = LCStartPasteboardEvents(blocker) {} }
        defer { if mode == .registrationFailed { LCStopPasteboardEvents(blocker) } }
        let client = MacPasteboardClient(access: NativePasteboardAccess(board), inferFrontmostForEvents: true)
        let capture = CaptureCoordinator(board: client, store: store)
        defer { capture.stop() }
        try await capture.start()
        try #require(capture.usesChangeEvents == (mode != .registrationFailed))
        if mode == .registrationFailed { #expect(capture.eventFallback == .registrationFailed) }
        if mode == .frontmost { #expect(capture.policy.pauseWhenExcludedFrontmost && !capture.policy.excludedBundleIDs.isEmpty) }
        print("CAPTURE_MATRIX_START mode=\(mode.rawValue) interval_ms=\(interval) requested=\(count)")

        if mode == .silent {
            // 只有静默失效组先确认系统提示可达。该组从已确认但完全空闲的状态切断提示。
            let warm = try await write(writing: 2, every: 100, to: board, using: writer, in: root)
            let warmDeadline = ContinuousClock.now + .seconds(2)
            while capture.observedEventCount != warm.last?.generation, ContinuousClock.now < warmDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(capture.observedEventCount == warm.last?.generation)
            try await Task.sleep(for: .milliseconds(250))
            LCStopPasteboardEvents(capture)
            try #require(capture.usesChangeEvents)
        }
        let idleStart = ContinuousClock.now
        let idle = Resources.sample()
        try await Task.sleep(for: .seconds(2))
        print("CAPTURE_MATRIX_IDLE mode=\(mode.rawValue) interval_ms=\(interval) "
              + (Resources.sample()?.delta(since: idle, duration: idleStart.duration(to: .now)) ?? "resources=unavailable"))
        // 计量空闲之后重建监听，让普通、注册失败和前台预检从冷监听开始接收写入。
        if mode != .silent {
            capture.stop()
            try await capture.start()
        }

        var generations: [Int] = []
        #if DEBUG
        let stages = OSAllocatedUnfairLock(initialState: [Int: [CaptureTrace: ContinuousClock.Instant]]())
        var acceptedByGeneration: [Int: ClipboardPayload] = [:]
        var storedCaptures: [StoredCapture] = []
        capture.acceptedSnapshotForTesting = { acceptedByGeneration[$0.changeCount] = $0.payload }
        capture.storedSnapshotForTesting = { snapshot, result in
            switch result {
            case .inserted(let id), .deduplicated(let id):
                storedCaptures.append(.init(generation: snapshot.changeCount, id: id, payload: snapshot.payload))
            case .skipped: break
            }
        }
        capture.traceForTesting = { generation, stage in
            stages.withLock {
                if $0[generation]?[stage] == nil { $0[generation, default: [:]][stage] = .now }
            }
        }
        capture.beforeCaptureCommit = { [weak capture] _ in
            if let generation = capture?.committingChangeCount { generations.append(generation) }
        }
        #endif
        let search = Task {
            var searches = 0
            while !Task.isCancelled {
                do {
                    _ = try await store.search(.init("节奏", pageSize: 10))
                    searches += 1
                    try await Task.sleep(for: .milliseconds(20))
                } catch is CancellationError where Task.isCancelled { break }
            }
            return searches
        }
        defer { search.cancel() }
        let activeStart = ContinuousClock.now
        let active = Resources.sample()
        let receipts = try await write(writing: count, every: interval, to: board, using: writer, in: root, fixtures: fixtureURL)
        let usage = Resources.sample()?.delta(since: active, duration: activeStart.duration(to: .now)) ?? "resources=unavailable"
        search.cancel()
        let searches = try await search.value
        if mode == .silent { #expect(capture.eventFallback == .missingHint || count * interval < 500) }
        await capture.stopAndDrain()

        let rows = try await loadRows(in: store)
        var actual: [String: Int] = [:]
        var actualOrder: [String] = []
        var wrongKinds = 0
        var wrongBytes = 0
        #if DEBUG
        var loadedByID: [ClipID: ClipboardPayload] = [:]
        var originalByID: [ClipID: ClipboardPayload] = [:]
        #endif
        for row in rows where !row.preview.hasPrefix("LOCALCLIP-SOAK-") {
            let payload = try await store.loadPayload(id: row.id, at: SystemClock().now())
            #if DEBUG
            loadedByID[row.id] = payload
            originalByID[row.id] = try await store.detail(id: row.id, at: SystemClock().now()).payload
            #endif
            let fingerprint = payload.fingerprint
            actual[fingerprint, default: 0] += row.copyCount
            actualOrder.append(fingerprint)
            if let index = byFingerprint[fingerprint]?.last {
                if row.kind != fixtures[index].kind { wrongKinds += 1 }
                let representations = try #require(payload.items.first?.representations)
                let bytes = Dictionary(representations.map { ($0.type, $0.data) }, uniquingKeysWith: { first, _ in first })
                if payload.items.count != 1 || bytes != fixtures[index].values { wrongBytes += 1 }
            } else { wrongBytes += 1 }
        }
        let expectedOrder = byFingerprint.keys.sorted {
            (byFingerprint[$0]?.last ?? 0) > (byFingerprint[$1]?.last ?? 0)
        }
        let expectedCounts = byFingerprint.mapValues(\.count)
        let missing = expectedCounts.reduce(0) { $0 + max(0, $1.value - actual[$1.key, default: 0]) }
        let extra = actual.reduce(0) { $0 + max(0, $1.value - expectedCounts[$1.key, default: 0]) }
        let externalGenerations = receipts.map(\.generation)
        let externalGenerationSet = Set(externalGenerations)
        let missingBeforeCommit = externalGenerationSet.subtracting(generations)
        let sameHistoryOrder = actualOrder == expectedOrder.filter { actual[$0] != nil }
        let sameCommitOrder = generations.filter { externalGenerationSet.contains($0) }
            == externalGenerations.filter { !missingBeforeCommit.contains($0) }
        let intervalsMs = zip(receipts, receipts.dropFirst()).map { earlier, later in
            Double(later.nanoseconds - earlier.nanoseconds) / 1e6
        }.sorted()
        let median = intervalsMs[intervalsMs.count / 2]
        let p95 = intervalsMs[Int((Double(intervalsMs.count) * 0.95).rounded(.up)) - 1]
        let shortestInterval = intervalsMs.first ?? 0
        #expect(shortestInterval >= Double(interval) - 0.1)
        print("CAPTURE_MATRIX_RESULT mode=\(mode.rawValue) interval_ms=\(interval) requested=\(count) saved=\(actual.values.reduce(0, +)) missing=\(missing) extra=\(extra) wrong_kind=\(wrongKinds) wrong_bytes=\(wrongBytes) history_order_ok=\(sameHistoryOrder) commit_order_ok=\(sameCommitOrder) commit_seen=\(externalGenerations.count - missingBeforeCommit.count) missing_before_commit_indices=\(receipts.filter { missingBeforeCommit.contains($0.generation) }.map(\.index)) actual_interval_min_ms=\(shortestInterval) median_ms=\(median) p95_ms=\(p95) max_ms=\(intervalsMs.last ?? 0) searches=\(searches) \(usage)")
        #if DEBUG
        let recorded = stages.withLock { $0 }
        var byStage: [String: [Int]] = [:]
        for receipt in receipts {
            let times = recorded[receipt.generation, default: [:]]
            byStage[outcome(for: Set(times.keys)), default: []].append(receipt.index)
        }
        let stored = byStage.removeValue(forKey: "stored")?.count ?? 0
        print("CAPTURE_MATRIX_STAGES mode=\(mode.rawValue) interval_ms=\(interval) stored=\(stored) "
              + byStage.keys.sorted().map { "\($0)=\(byStage[$0, default: []])" }.joined(separator: " "))
        for receipt in receipts where missingBeforeCommit.contains(receipt.generation) {
            let timeline = recorded[receipt.generation, default: [:]].sorted { $0.value < $1.value }
            if let start = timeline.first?.value {
                let phases = timeline.map { "\($0.key)=\(Resources.milliseconds(start.duration(to: $0.value)))" }
                print("CAPTURE_MISSING_TIMELINE mode=\(mode.rawValue) interval_ms=\(interval) input=\(receipt.index) stages_ms=\(phases.joined(separator: ","))")
            }
        }
        #expect(stored == actual.values.reduce(0, +))
        var generationMismatches = 0
        let byGeneration = Dictionary(uniqueKeysWithValues: receipts.map { ($0.generation, $0.index) })
        for capture in storedCaptures {
            guard let index = byGeneration[capture.generation] else {
                Issue.record("Unexpected committed generation \(capture.generation)")
                continue
            }
            let comparisons = [("read", acceptedByGeneration[capture.generation]), ("ingest", capture.payload),
                               ("database", originalByID[capture.id]), ("output", loadedByID[capture.id])]
            for (phase, payload) in comparisons where !matches(payload, fixture: fixtures[index]) {
                generationMismatches += 1
                let donors = payload?.items.flatMap(\.representations).map { representation in
                    let matching = fixtures.indices.filter { fixtures[$0].values[representation.type] == representation.data }
                    return "\(representation.type)=\(matching)"
                }.joined(separator: ",") ?? "unavailable"
                print("CAPTURE_GENERATION_MISMATCH mode=\(mode.rawValue) interval_ms=\(interval) phase=\(phase) input=\(index) generation=\(capture.generation) expected_types=\(fixtures[index].values.keys.sorted()) representation_donors=\(donors)")
            }
        }
        #expect(generationMismatches == 0)
        #endif
        #expect(extra == 0 && wrongBytes == 0 && wrongKinds == 0)
        #expect(sameCommitOrder)
        #if DEBUG
        if interval >= 30 { #expect(generations == externalGenerations) }
        #endif
        if interval >= 30 {
            #expect(missing == 0 && sameHistoryOrder)
        }
    }

    #if DEBUG
    private func matches(_ payload: ClipboardPayload?, fixture: Fixture) -> Bool {
        guard let payload, payload.items.count == 1,
              let representations = payload.items.first?.representations,
              representations.count == fixture.values.count else { return false }
        return representations.allSatisfy { fixture.values[$0.type] == $0.data }
    }

    private func outcome(for stages: Set<CaptureTrace>) -> String {
        if stages.contains(.stored) { return "stored" }
        for stage in stages {
            if case .skipped(let reason) = stage { return "skipped_\(reason.rawValue)" }
        }
        if stages.contains(.enqueued) { return "enqueued_unconfirmed" }
        if stages.contains(.queueUnavailable) { return "queue_unavailable" }
        if stages.contains(.bodyRead) { return "read_without_enqueue" }
        if stages.contains(.observed) { return "observed_without_completed_read" }
        return "not_observed"
    }
    #endif

    private func makeFixtures(count: Int, in root: URL) throws -> [Fixture] {
        let unique: [Fixture] = try (0..<((count + 1) / 2)).map { index in
            let text = Data("节奏-\(index)".utf8)
            switch index % 5 {
            case 0:
                return .init(values: [SupportedType.string: text], kind: .text)
            case 1:
                let html = Data("<strong>节奏-\(index)</strong>".utf8)
                return .init(values: [SupportedType.string: text, SupportedType.html: html], kind: .text)
            case 2:
                let png = try ImageFixtures.image(width: 16 + index / 5, height: 24)
                return .init(values: [SupportedType.png: png], kind: .image)
            case 3:
                let file = root.appendingPathComponent("cadence-\(index).txt")
                try text.write(to: file)
                return .init(values: [SupportedType.fileURL: Data(file.absoluteString.utf8)], kind: .file)
            default:
                return .init(values: [SupportedType.string: text, SupportedType.url: Data("https://example.invalid/\(index)".utf8)], kind: .url)
            }
        }
        return (0..<count).map { unique[$0 / 2] }
    }

    private func buildWriter(in root: URL) throws -> URL {
        let source = try #require(Bundle.module.resourceURL?.appendingPathComponent("PasteboardSoakWriter.m"))
        let executable = root.appendingPathComponent("writer")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/clang")
        compiler.arguments = ["-fobjc-arc", "-framework", "AppKit", source.path, "-o", executable.path]
        try compiler.run()
        compiler.waitUntilExit()
        try #require(compiler.terminationStatus == 0)
        return executable
    }

    private func write(writing count: Int, every interval: Int, to board: NSPasteboard,
                       using executable: URL, in root: URL, fixtures: URL? = nil) async throws -> [Receipt] {
        let receipts = root.appendingPathComponent(UUID().uuidString + ".receipts")
        let writer = Process()
        writer.executableURL = executable
        writer.environment = ProcessInfo.processInfo.environment.merging(["LOCALCLIP_CAPTURE_MATRIX_TIMED_RECEIPTS": "1"]) { _, new in new }
        var arguments = [board.name.rawValue, String(count), receipts.path, String(interval * 1_000), "0"]
        if let fixtures { arguments.append(fixtures.path) }
        writer.arguments = arguments
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            writer.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do { try writer.run() }
            catch { continuation.resume(throwing: error) }
        }
        try #require(status == 0)
        let entries = try String(contentsOf: receipts, encoding: .utf8).split(whereSeparator: \.isNewline).map { line -> Receipt in
            let fields = line.split(separator: " ")
            try #require(fields.count == 3)
            return try .init(index: #require(Int(fields[0])), nanoseconds: #require(UInt64(fields[1])), generation: #require(Int(fields[2])))
        }
        try #require(entries.map(\.index) == Array(0..<count))
        try #require(Set(entries.map(\.generation)).count == count)
        try #require(entries.last?.generation == board.changeCount)
        return entries
    }

    private func loadRows(in store: HistoryStore) async throws -> [ClipSummary] {
        let queryID = UUID()
        var rows: [ClipSummary] = []
        var cursor: SearchCursor?
        repeat {
            let page = try await store.searchSummaries(.init(cursor: cursor, queryID: queryID, pageSize: 100))
            rows.append(contentsOf: page.items)
            cursor = page.next
        } while cursor != nil
        return rows
    }
}
