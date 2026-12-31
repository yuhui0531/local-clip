// 只测应用打开合成库到采集基线建立的路径，窗口、菜单、热键及进程冷启动不在计时内。
import Foundation
import LocalClipCore
import Testing
@testable import LocalClipMac

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_STARTUP_AUDIT"] == "1"))
@MainActor struct StartupReadinessAuditTests {
    private nonisolated func seed(_ root: URL, size: Int, settings: SettingsSnapshot) async throws {
        let store = try HistoryStore(location: root, initialSettings: settings)
        let chunk = size == 260 ? 20 : 32
        for index in 0..<(size / chunk) {
            var bytes = Data(repeating: UInt8(index), count: chunk * Int(MiB))
            bytes.replaceSubrange(0..<4, with: "demo".utf8)
            let payload = ClipboardPayload([.init([.init(SupportedType.png, bytes)])])
            let result = try await store.ingest(.init(payload: payload), at: SystemClock().now())
            guard case .inserted = result else { throw StoreError.ioFailure }
        }
    }

    @Test(arguments: [0, 260, 2048])
    func firstPostBaselineCopy(size: Int) async throws {
        var settings = SettingsSnapshot()
        settings.quotaBytes = 4_096 * MiB
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try await seed(root, size: size, settings: settings)
        let file = root.appendingPathComponent("History/history.sqlite")
        let bytes = try #require(file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        try #require(bytes >= size * Int(MiB))
        var openings: [Double] = [], ready: [Double] = [], persisted: [Double] = []
        func elapsed(_ start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6 }
        for index in 0..<30 {
            let raw = RawBoard()
            raw.user("before-baseline")
            let start = DispatchTime.now().uptimeNanoseconds
            let store = try await AppDelegate.openStoreForLaunch(root, initialSettings: settings, prefetch: true)
            openings.append(elapsed(start))
            let capture = CaptureCoordinator(board: MacPasteboardClient(access: raw), store: store)
            defer { capture.stop() }
            try await capture.start()
            ready.append(elapsed(start))
            try #require(raw.reads.isEmpty)
            let token = "after-baseline-\(index)-end"
            let copy = DispatchTime.now().uptimeNanoseconds
            raw.user(token)
            await capture.poll()
            await capture.stopAndDrain()
            persisted.append(elapsed(copy))
            try #require(try await store.searchSummaries(.init(token)).items.count == 1)
            try #require(try await store.searchSummaries(.init("before-baseline")).items.isEmpty)
        }
        func summary(_ values: [Double]) -> String {
            let ordered = values.sorted()
            return "\(values[0])/\(ordered[14])/\(ordered[28])/\(ordered[29])"
        }
        print("STARTUP_AUDIT sizeMiB=\(size) initialBytes=\(bytes) count=\(persisted.count) first/p50/p95/max_ms open=\(summary(openings)) ready=\(summary(ready)) firstCopyPollAndDrain=\(summary(persisted))")
    }
}
