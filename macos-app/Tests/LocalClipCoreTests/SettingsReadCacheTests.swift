// 用独立 SQLite 连接更改临时库，验证设置解码缓存的复用和失效，by AI.Coding。
import Foundation
import Testing
@testable import LocalClipCore

struct SettingsReadCacheTests {
    /// 每次读取仍核对数据库中的版本和完整文档，即使设置修订号没有推进。
    @Test func unchangedSettingsReuseDecodeButExternalEditsStayVisible() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let original = try await store.settings()
        #expect(try await store.settings() == original)
        #if DEBUG
        #expect(await store.settingsDecodeCount == 1)
        #endif

        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        defer { try? db.close() }
        var updated = original
        updated.captureEnabled.toggle()
        try Schema.writeSettings(db, updated)
        #expect(try await store.settings() == updated)
        #if DEBUG
        #expect(await store.settingsDecodeCount == 2)
        #endif

        // 文档未变时，错误的数据库设置版本也必须立即阻止返回旧值。
        try db.run("UPDATE settings SET schemaVersion=?", [.integer(Schema.version + 1)])
        await #expect(throws: StoreError.incompatibleSchema) { try await store.settings() }
        try db.run("UPDATE settings SET schemaVersion=?,document=?", [.integer(Schema.version), .text("{")])
        await #expect(throws: StoreError.invalidSettings) { try await store.settings() }
        try Schema.writeSettings(db, updated)
        #expect(try await store.settings() == updated)
    }

    /// 规范等价的字符串可能拥有不同的字节，且异常 UTF-8 不能通过替换字符与缓存碰撞。
    @Test func matchingUsesOriginalDocumentBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        defer { try? db.close() }

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var settings = SettingsSnapshot()
        settings.excludedBundleIDs = ["local.fixture.caf\u{00E9}"]
        let composed = String(decoding: try encoder.encode(settings), as: UTF8.self)
        settings.excludedBundleIDs = ["local.fixture.cafe\u{0301}"]
        let decomposed = String(decoding: try encoder.encode(settings), as: UTF8.self)
        #expect(composed == decomposed)

        try db.run("UPDATE settings SET document=?", [.text(composed)])
        let first = try await store.settings()
        try db.run("UPDATE settings SET document=?", [.text(decomposed)])
        let second = try await store.settings()
        #expect(first.excludedBundleIDs.first.map { Data($0.utf8) } == Data("local.fixture.caf\u{00E9}".utf8))
        #expect(second.excludedBundleIDs.first.map { Data($0.utf8) } == Data("local.fixture.cafe\u{0301}".utf8))

        // 如果先经有损 String 转换，损坏文档会被错误地视为同一个合法缓存键。
        settings.excludedBundleIDs = ["local.fixture.\u{FFFD}"]
        var malformed = try encoder.encode(settings)
        let replacement = try #require(malformed.range(of: Data("\u{FFFD}".utf8)))
        try db.run("UPDATE settings SET document=?", [.text(String(decoding: malformed, as: UTF8.self))])
        #expect(try await store.settings() == settings)
        malformed.replaceSubrange(replacement, with: [UInt8(0xff)])
        try db.run("UPDATE settings SET document=CAST(? AS TEXT)", [.blob(malformed)])
        await #expect(throws: StoreError.invalidSettings) { try await store.settings() }
    }

    /// 小配额的校验许可仅属于显式启用它的实例。
    @Test func smallQuotaValidationRemainsInstanceScoped() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let standard = try HistoryStore(location: root)
        _ = try await standard.settings()

        var settings = SettingsSnapshot()
        settings.quotaBytes = 32 * MiB
        let relaxed = try HistoryStore(location: root, initialSettings: settings)
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        defer { try? db.close() }
        // 两个实例读取同一个文档，严格实例仍需拒绝宽松实例可以读取的小配额。
        try Schema.writeSettings(db, settings)
        #expect(try await relaxed.settings() == settings)
        await #expect(throws: StoreError.invalidSettings) { try await standard.settings() }
    }

    /// 交接期间拒绝读取，恢复后按替换库的文档重新判断，即使修订号与旧库相同。
    @Test func resumesReadingFromTheReplacementDatabase() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        var replacementSettings = try await store.settings()
        replacementSettings.captureEnabled.toggle()
        let candidate = root.appendingPathComponent("candidate")
        _ = try HistoryStore(location: candidate, initialSettings: replacementSettings)

        await store.pauseForManualHandoff()
        await #expect(throws: StoreError.ioFailure) { try await store.settings() }
        let live = root.appendingPathComponent("History/history.sqlite")
        try files.moveItem(at: live, to: root.appendingPathComponent("previous.sqlite"))
        try files.moveItem(at: candidate.appendingPathComponent("History/history.sqlite"), to: live)
        await store.resumeAfterManualHandoff()

        #expect(try await store.settings() == replacementSettings)
    }
}
