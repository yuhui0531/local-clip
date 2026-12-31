import Foundation
import Testing
@testable import LocalClipCore
@testable import LocalClipMac

@MainActor struct ManualHandoffTests {
    enum Scenario: Sendable {
        case started(milliseconds: Int)
        case noHello, openFailed, recoveryFailed, crashed, neverReady, cancelledAfterCommit, thirdPeer

        var expectsSuccess: Bool {
            if case .started = self { return true }
            return false
        }
    }

    @Test(arguments: [Scenario.started(milliseconds: 5900), .started(milliseconds: 6100),
                      .started(milliseconds: 7000), .started(milliseconds: 28000),
                      .noHello, .openFailed, .recoveryFailed, .crashed, .neverReady, .cancelledAfterCommit, .thirdPeer])
    func transferKeepsExactlyOneWorkingStore(_ scenario: Scenario) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let location = root.appendingPathComponent("Store")
        let owner: Int32 = 1001, replacement: Int32 = 1002, third: Int32 = 1003
        let old = try HistoryStore(location: location)
        let seed = "before-handoff"
        try await record(seed, in: old)

        let clockStart = ContinuousClock.now
        var tick = clockStart
        var directory: ManualHandoffSession?
        var paused = false, alive = true, requestedExit = false, candidateReady = false
        var candidate: HistoryStore?
        let session = ManualHandoffSession(id: UUID(), owner: owner, root: root, namespace: "fixture", now: { tick }, sleep: {
            let session = try #require(directory)
            tick += .milliseconds(100)
            guard session.has(.grant, from: owner, to: replacement) else { return }
            #expect(paused)
            #expect(!session.has(.grant, from: owner, to: third))
            do {
                try await self.record("unexpected-old-write", in: old)
                Issue.record("未持实例锁的旧存储接受了写入")
            } catch StoreError.ioFailure {}
            switch scenario {
            case .started, .cancelledAfterCommit:
                let milliseconds: Int
                if case .started(let delay) = scenario { milliseconds = delay } else { milliseconds = 0 }
                if !candidateReady && clockStart.duration(to: tick) >= .milliseconds(milliseconds) {
                    let opened = try HistoryStore(location: location, allowSchemaChanges: false)
                    _ = try await opened.recover()
                    candidate = opened
                    try session.write(.ready, from: replacement)
                    candidateReady = true
                }
                if session.has(.commit, from: owner, to: replacement) {
                    #expect(!session.has(.commit, from: owner, to: third))
                    #expect(!session.has(.accepted, from: owner, to: replacement))
                    try session.write(.started, from: replacement)
                    if case .cancelledAfterCommit = scenario { withUnsafeCurrentTask { $0?.cancel() } }
                }
            case .openFailed:
                let blocked = root.appendingPathComponent("blocked")
                try Data().write(to: blocked)
                do { _ = try HistoryStore(location: blocked); Issue.record("候选开库应失败") }
                catch { alive = false }
            case .recoveryFailed:
                let opened = try HistoryStore(location: location)
                let staging = location.appendingPathComponent("Staging")
                let saved = root.appendingPathComponent("saved-staging")
                try FileManager.default.moveItem(at: staging, to: saved)
                defer {
                    try? FileManager.default.removeItem(at: staging)
                    try? FileManager.default.moveItem(at: saved, to: staging)
                }
                try Data().write(to: staging)
                do { _ = try await opened.recover(); Issue.record("候选恢复应失败") }
                catch { alive = false }
            case .crashed:
                alive = false
            case .neverReady, .noHello, .thirdPeer:
                break
            }
        })
        directory = session
        try session.create()
        switch scenario {
        case .noHello: break
        case .thirdPeer: try session.write(.hello, from: third)
        default: try session.write(.hello, from: replacement)
        }
        let result = await Task {
            await session.transfer(to: .init(pid: replacement, isAlive: { alive }, requestExit: {
                requestedExit = true
                alive = false
            })) {
                try #require(!paused)
                try #require(!session.has(.grant, from: owner, to: replacement))
                await old.pauseForManualHandoff()
                paused = true
            }
        }.value
        #expect(result == scenario.expectsSuccess)
        if result {
            #expect(alive && paused && !requestedExit)
            let working = try #require(candidate)
            // 候选也能在旧方已经退出后读取属于自己的最终批准。
            let exitedOwner = ManualHandoffSession.Peer(pid: owner, isAlive: { false }, requestExit: {})
            try await session.wait(for: .accepted, from: exitedOwner, to: replacement)
            try await record("new-instance-listening", in: working)
            #expect(try await working.search(.init()).items.map(\.preview).sorted() == [seed, "new-instance-listening"])
        } else {
            #expect(!alive)
            #expect(session.has(.cancel, from: owner))
            #expect(!session.has(.accepted, from: owner, to: replacement))
            if paused { await old.resumeAfterManualHandoff() }
            try await record("old-instance-listening", in: old)
            #expect(try await old.search(.init()).items.map(\.preview).sorted() == [seed, "old-instance-listening"])
        }
    }

    @Test(arguments: [false, true])
    func unresponsiveLaunchCanTimeoutOrCancelBeforeLateCallback(cancelled: Bool) async throws {
        var late: (@MainActor (ManualHandoffSession.Peer?) -> Void)?
        let launch = Task {
            await ManualHandoffSession.awaitLaunch(timeout: cancelled ? .seconds(5) : .milliseconds(30)) { late = $0 }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while late == nil && ContinuousClock.now < deadline { await Task.yield() }
        let deliver = try #require(late)
        let cancelledAt = ContinuousClock.now
        if cancelled { launch.cancel() }
        #expect(await launch.value == nil)
        if cancelled { #expect(cancelledAt.duration(to: .now) < .seconds(2)) }
        deliver(.init(pid: 1002, isAlive: { true }, requestExit: { Issue.record("过期回调未获得候选授权") }))
    }

    @Test func finalApprovalSurvivesOwnerExitingDuringItsObservation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner: Int32 = 1001, candidate: Int32 = 1002
        let session = ManualHandoffSession(id: UUID(), owner: owner, root: root, namespace: "fixture")
        try session.create()
        let parent = ManualHandoffSession.Peer(pid: owner, isAlive: {
            do { try session.write(.accepted, from: owner, to: candidate) }
            catch { Issue.record(error) }
            return false
        }, requestExit: {})
        try await session.wait(for: .accepted, from: parent, to: candidate)
    }

    @Test(arguments: [false, true])
    func candidateDoesNotReadClipboardBeforeFinalApproval(approved: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner: Int32 = 1001, candidate: Int32 = 1002
        let session = ManualHandoffSession(id: UUID(), owner: owner, root: root, namespace: "fixture",
                                           sleep: { try await Task.sleep(for: .milliseconds(1)) })
        try session.create()
        let store = try HistoryStore(location: root.appendingPathComponent("Store"))
        let board = RawBoard()
        board.user("before-final-decision")
        let capture = CaptureCoordinator(board: MacPasteboardClient(access: board), store: store, preferChangeEvents: false)
        var ownerAlive = true
        let parent = ManualHandoffSession.Peer(pid: owner, isAlive: { ownerAlive }, requestExit: {})
        capture.beforeMonitoring = { try await session.awaitCaptureApproval(for: candidate, from: parent) }
        let child = Task { try await capture.start() }
        defer { child.cancel(); capture.stop() }

        func waitFor(_ signal: ManualHandoffSession.Signal) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !session.has(signal, from: candidate) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            try #require(session.has(signal, from: candidate))
        }
        try await waitFor(.ready)
        try session.write(.commit, from: owner, to: candidate)
        try await waitFor(.started)
        #expect(board.reads.isEmpty)
        if approved {
            try session.write(.accepted, from: owner, to: candidate)
            ownerAlive = false
            try await child.value
            board.user("after-final-decision")
            await capture.poll()
            await capture.stopAndDrain()
            #expect(try await store.search(.init()).items.map(\.preview) == ["after-final-decision"])
        } else {
            board.user("after-denial")
            try session.write(.cancel, from: owner)
            await #expect(throws: ManualHandoffSession.Failure.self) { try await child.value }
            #expect(board.reads.isEmpty)
            #expect(try await store.search(.init()).items.isEmpty)
        }
    }

    @Test func sessionRejectsNonPrivateDirectoryAndSymlinkSignal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = ManualHandoffSession(id: UUID(), owner: 1001, root: root, namespace: "fixture")
        try session.create()
        let value = root.appendingPathComponent("external")
        try Data("1002".utf8).write(to: value)
        try FileManager.default.createSymbolicLink(at: session.directory.appendingPathComponent("hello"), withDestinationURL: value)
        #expect(!session.has(.hello, from: 1002))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: session.directory.path)
        #expect(throws: ManualHandoffSession.Failure.self) { try session.write(.grant, from: 1001, to: 1002) }
        #expect(try String(contentsOf: value, encoding: .utf8) == "1002")
    }

    @Test func reservationExcludesOrdinaryContenderWhileStoreLockIsTransferred() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = SingleInstanceService(root: root, identifier: "local.fixture.manual-handoff")
        try service.acquireGrantedStore()
        let session = try service.beginHandoff()
        defer { service.endHandoff(session) }
        let locks = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let reservation = try #require(locks.first { $0.lastPathComponent.hasSuffix(".handoff-lock") })
        let store = try #require(locks.first { $0.pathExtension == "lock" })
        // 独立进程核对真实 POSIX 记录锁，避免同一进程的锁天然合并而产生误判。
        let source = """
        import fcntl, sys
        with open(sys.argv[1], 'r+b') as lock:
            mode = fcntl.LOCK_SH if sys.argv[2] == 'shared' else fcntl.LOCK_EX
            try:
                fcntl.lockf(lock, mode | fcntl.LOCK_NB)
            except BlockingIOError:
                sys.exit(4)
        """
        func probe(_ lock: URL, shared: Bool) throws -> Int32 {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            child.arguments = ["-c", source, lock.path, shared ? "shared" : "exclusive"]
            child.standardOutput = FileHandle.nullDevice
            try child.run()
            child.waitUntilExit()
            return child.terminationStatus
        }
        #expect(try probe(store, shared: false) == 4)
        #expect(try probe(reservation, shared: true) == 4)
        try service.yieldStoreForHandoff()
        #expect(try probe(reservation, shared: true) == 4)
        #expect(try probe(store, shared: false) == 0)
        try await service.restoreStoreAfterHandoff()
        #expect(try probe(store, shared: false) == 4)
        #expect(try probe(reservation, shared: true) == 4)
    }

    @Test func provisionalOpenRejectsSchemaMigrationAndPreservesOriginalLayout() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let original = "legacy-layout-keeper"
        try await record(original, in: store)
        let database = root.appendingPathComponent("History/history.sqlite")
        let setup = try SQLiteConnection(database)
        try setup.exec("DROP TABLE image_text")
        try setup.close()
        #expect(throws: StoreError.incompatibleSchema) { try HistoryStore(location: root, allowSchemaChanges: false) }
        let inspect = try SQLiteConnection(database, readonly: true)
        #expect(try inspect.scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE name='image_text'") == 0)
        try inspect.close()
        let ordinaryLaunch = try HistoryStore(location: root)
        #expect(ordinaryLaunch.imageTextReady)
        #expect(try await ordinaryLaunch.search(.init()).items.map(\.preview) == [original])
    }

    private func record(_ text: String, in store: HistoryStore) async throws {
        let payload = ClipboardPayload([.init([.init(SupportedType.string, Data(text.utf8))])])
        _ = try await store.ingest(ClipboardSnapshot(payload: payload), at: SystemClock().now())
    }
}
