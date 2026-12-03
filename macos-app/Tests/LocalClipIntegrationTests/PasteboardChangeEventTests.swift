// 验证事件注册的拥有者、静默退回定时采集，以及停止后能重新注册。
import Foundation
import Testing
import LocalClipCore
@testable import LocalClipMac

@Suite(.serialized) @MainActor struct PasteboardChangeEventTests {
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
        // 假板没有系统通知；对账应保留仍在板上的正文，并恢复常规采集。
        raw.count += 1
        raw.items = [[SupportedType.string: Data("silent-writer".utf8)]]
        let deadline = ContinuousClock.now + .seconds(3)
        while capture.usesChangeEvents && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!capture.usesChangeEvents)
        await capture.stopAndDrain()
        #expect(try await store.search(.init("silent-writer")).items.count == 1)
        try await capture.start()
        #expect(capture.usesChangeEvents)
        await capture.stopAndDrain()
        #expect(!capture.usesChangeEvents)
    }
}
