import Foundation
import Testing
import LocalClipCore
@testable import LocalClipMac
@testable import LocalClipUpdateKit

#if DEBUG
@MainActor struct UpdateInstallationMatrixTests {
    enum Scenario: String, CaseIterable, Sendable {
        case beforeSnapshot, afterSnapshot, afterSwap, unwritableReceipt, mismatchedReceipt
        case timeout, exitAfterReceipt, rollbackInterrupted, insufficientSpace, success

        var phase: UpdatePhase {
            switch self {
            case .beforeSnapshot, .afterSnapshot, .insufficientSpace: .abortedBeforeSwap
            case .afterSwap, .unwritableReceipt, .mismatchedReceipt, .timeout, .exitAfterReceipt: .rolledBack
            case .rollbackInterrupted: .rescueRequired
            case .success: .succeeded
            }
        }
    }

    @Test(arguments: Scenario.allCases)
    func authenticatedInstallationFaultMatrix(_ scenario: Scenario) async throws {
        for run in 1...10 { try await verify(scenario, run: run) }
    }

    @Test func cancelledInstallationStillWaitsForCandidateToStop() async throws {
        let fixture = try UpdateJanitorTests.Fixture(parent: URL(fileURLWithPath: "/private/tmp"), writeLegacyHistoryMarker: false)
        defer { fixture.cleanUp() }
        let locations = try UpdateLocations.current(environment: ["LOCALCLIP_UPDATER_TEST_ROOT": fixture.root.path])
        let download = locations.updatesCache.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: download, withIntermediateDirectories: false)
        try UpdateJanitorTests.Fixture.app(fixture.target, build: 100)
        _ = try HistoryStore(location: locations.data)
        let candidateOnly = locations.data.appendingPathComponent("candidate-only")
        let request = InstallRequest(target: fixture.target, downloadDirectory: download, parentPID: 2, currentBuild: 100)
        var clock = ContinuousClock.now
        var running = false, requestedExit = false, forcedExit = false
        var cleanupWaits = 0, oldRelaunches = 0

        let installation = Task {
            await UpdateInstallation.run(request, targetBuild: 101, locations: locations, originalRunning: { false },
                launch: { app, arguments in
                    if arguments.isEmpty {
                        #expect(!running && UpdateJanitor.appBuild(app) == 100)
                        oldRelaunches += 1
                        return .init(isTerminated: { false }, terminate: {}, forceTerminate: {})
                    }
                    running = true
                    try Data([1]).write(to: candidateOnly)
                    return .init(isTerminated: { !running }, terminate: { requestedExit = true },
                                 forceTerminate: { forcedExit = true })
                }, now: { clock }, sleep: {
                    if !requestedExit { withUnsafeCurrentTask { $0?.cancel() } }
                    if Task.isCancelled {
                        // 旧实现即使不让出主线程也能在假时间上到期，失败时测试不会挂起。
                        clock += .seconds(6)
                        throw CancellationError()
                    }
                    cleanupWaits += 1
                    try await Task.sleep(for: .milliseconds(1))
                    running = false
                }, checkpoint: { _ in }, makeCandidate: { directory in
                    let app = directory.appendingPathComponent("LocalClip.app")
                    try UpdateJanitorTests.Fixture.app(app, build: 101)
                    return app
                })
        }
        await installation.value

        #expect(requestedExit && !forcedExit && cleanupWaits == 1)
        #expect(!running && oldRelaunches == 1)
        #expect(!fixture.exists(candidateOnly))
        #expect(UpdateSessionStore.load(locations).first?.phase == .rolledBack)
    }

    private func verify(_ scenario: Scenario, run: Int) async throws {
        let fixture = try UpdateJanitorTests.Fixture(parent: URL(fileURLWithPath: "/private/tmp"), writeLegacyHistoryMarker: false)
        defer { fixture.cleanUp() }
        // Debug 回执与辅助程序使用同一隔离路径推导，所有应用、库、锁与会话都是本轮私有。
        let environment = ["LOCALCLIP_UPDATER_TEST_ROOT": fixture.root.path]
        let locations = try UpdateLocations.current(environment: environment)
        let download = locations.updatesCache.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: download, withIntermediateDirectories: false)
        try UpdateJanitorTests.Fixture.app(fixture.target, build: 100)
        let request = InstallRequest(target: fixture.target, downloadDirectory: download, parentPID: 2, currentBuild: 100)
        let seed = "seed-\(scenario.rawValue)-\(run)"
        let timestamp = SystemClock().now()
        let store = try HistoryStore(location: locations.data)
        let snapshot = ClipboardSnapshot(payload: .init([.init([.init(SupportedType.string, Data(seed.utf8))])]),
                                         count: 1, at: timestamp)
        _ = try await store.ingest(snapshot, at: timestamp)

        let board = RawBoard()
        board.user("confirmation-pending")
        let candidateSideEffect = locations.data.appendingPathComponent("startup-recovery")
        var candidateCapture: CaptureCoordinator?
        var candidateStartup: Task<Void, Never>?
        var active = false, exited = false, stopped = false
        var oldRelaunches = 0
        var clock = ContinuousClock.now
        var enteredConfirmation = false
        defer { candidateStartup?.cancel(); candidateCapture?.stop() }

        await UpdateInstallation.run(request, targetBuild: 101, locations: locations, originalRunning: { false },
            launch: { path, args in
                #expect(path == fixture.target)
                guard !args.isEmpty else {
                    #expect(!active)
                    #expect(UpdateJanitor.appBuild(path) == 100)
                    oldRelaunches += 1
                    return .init(isTerminated: { false }, terminate: {}, forceTerminate: {})
                }
                #expect(UpdateJanitor.appBuild(path) == 101)
                active = true
                if scenario == .unwritableReceipt {
                    try FileManager.default.createDirectory(at: download.appendingPathComponent("startup-ok"),
                                                            withIntermediateDirectories: false)
                }
                try Data("new-version-recovery".utf8).write(to: candidateSideEffect)
                let candidateStore = try HistoryStore(location: locations.data)
                let capture = CaptureCoordinator(board: MacPasteboardClient(access: board), store: candidateStore)
                candidateCapture = capture
                capture.beforeMonitoring = {
                    enteredConfirmation = true
                    #expect(board.reads.isEmpty)
                    #expect(try await candidateStore.search(.init()).items.map(\.preview) == [seed])
                    if scenario == .timeout { try await Task.sleep(for: .seconds(60)) }
                    let build = scenario == .mismatchedReceipt || scenario == .rollbackInterrupted ? "102" : "101"
                    try await UpdateInstaller.confirmStartup(arguments: ["fixture"] + args, environment: environment, build: build)
                }
                let task = Task {
                    do { try await capture.start() }
                    catch {
                        active = false
                        exited = true
                    }
                }
                candidateStartup = task
                if scenario == .unwritableReceipt { await task.value }
                else if scenario == .exitAfterReceipt {
                    let receipt = download.appendingPathComponent("startup-ok")
                    let deadline = ContinuousClock.now + .seconds(5)
                    while !fixture.exists(receipt) && !exited && ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(1))
                    }
                    let writtenBuild = try? String(contentsOf: receipt, encoding: .utf8)
                    task.cancel()
                    await task.value
                    #expect(writtenBuild == "101")
                } else {
                    let deadline = ContinuousClock.now + .seconds(5)
                    while !enteredConfirmation && !exited && ContinuousClock.now < deadline { await Task.yield() }
                    #expect(enteredConfirmation)
                }
                return .init(isTerminated: { !active }, terminate: {
                    stopped = true
                    task.cancel()
                }, forceTerminate: { Issue.record("假进程应能正常停止") })
            }, now: { clock }, sleep: {
                if scenario == .timeout && !stopped { clock += .seconds(46) }
                try await Task.sleep(for: .milliseconds(1))
            }, checkpoint: { checkpoint in
                switch (scenario, checkpoint) {
                case (.beforeSnapshot, .beforeSnapshot), (.afterSnapshot, .afterSnapshot), (.afterSwap, .afterSwap):
                    throw CocoaError(.fileWriteUnknown)
                case (.rollbackInterrupted, .beforeRestoringApp):
                    throw CocoaError(.fileWriteUnknown)
                case (.insufficientSpace, .snapshotCopy):
                    throw POSIXError(.ENOSPC)
                default: break
                }
            }, makeCandidate: { directory in
                let app = directory.appendingPathComponent("LocalClip.app")
                try UpdateJanitorTests.Fixture.app(app, build: 101)
                return app
            })

        await candidateStartup?.value
        let record = try #require(UpdateSessionStore.load(locations).first)
        #expect(record.phase == scenario.phase)
        #expect(record.result?.hasPrefix("更新成功") == (scenario == .success))
        #expect(board.reads.isEmpty)
        let retained = try HistoryStore(location: locations.data)
        #expect(try await retained.search(.init()).items.map(\.preview) == [seed])
        #expect(try String(contentsOf: fixture.sentinel, encoding: .utf8) == "keep")
        #expect(fixture.exists(fixture.target))
        let backup = try #require(record.backup(locations))
        switch scenario {
        case .success:
            #expect(active && oldRelaunches == 0)
            #expect(UpdateJanitor.appBuild(fixture.target) == 101)
            let old = try HistoryStore(location: backup.appendingPathComponent("data"))
            #expect(try await old.search(.init()).items.map(\.preview) == [seed])
            #expect(fixture.exists(candidateSideEffect) && !fixture.exists(backup.appendingPathComponent("data/startup-recovery")))
            let capture = try #require(candidateCapture)
            board.user("after-confirmation")
            await capture.poll()
            await capture.stopAndDrain()
            #expect(!board.reads.isEmpty)
            #expect(try await retained.search(.init("after-confirmation")).items.count == 1)
        case .rollbackInterrupted:
            #expect(!active && oldRelaunches == 0)
            #expect(UpdateJanitor.appBuild(fixture.target) == 101)
            let workspace = try #require(record.workspace)
            #expect(UpdateJanitor.appBuild(workspace.appendingPathComponent("candidate/LocalClip.app")) == 100)
            #expect(fixture.exists(backup.appendingPathComponent("data/startup-recovery")))
            #expect(record.result?.contains(backup.path) == true)
            _ = UpdateJanitor.run(locations)
            #expect(fixture.exists(backup))
        default:
            #expect(!active && oldRelaunches == 1)
            #expect(UpdateJanitor.appBuild(fixture.target) == 100)
            #expect(!fixture.exists(candidateSideEffect))
        }
    }
}
#endif
