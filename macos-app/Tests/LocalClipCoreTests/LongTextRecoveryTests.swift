import Foundation
import Testing
@testable import LocalClipCore

struct LongTextRecoveryTests {
    @Test func damagedOrReplacedIndexNeverHidesMatches() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let filler = String(repeating: "x", count: 70_000)
        let original = filler + "alpha"
        let id = insertedID(try await store.ingest(fixture(original), at: SystemClock().now()))
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.configure()
        let saved = try #require(try db.rows("SELECT sketch FROM long_text_index").first?.data("sketch"))
        var damaged = saved
        // 保留版本和长度，单字节损坏恰好覆盖尾部命中的首字母。
        damaged[1024 - 5] = 0
        try db.run("UPDATE long_text_index SET sketch=?", [.blob(damaged)])
        let fresh = try HistoryStore(location: root)
        #expect(try await fresh.search(.init("alpha")).items.map(\.id) == [id])
        #if DEBUG
        #expect(await fresh.indexedLongTextCount == 0)
        #endif
        // 模拟另一版客户端在同一个库内重写规范化正文，不推进历史版本。
        try db.run("UPDATE long_text_index SET sketch=?", [.blob(saved)])
        let replacement = filler + "bravo"
        try db.run("UPDATE text_content SET plainText=?, normalizedText=?", [.text(replacement), .text(replacement)])
        #expect(try db.scalarInt("SELECT count(*) FROM long_text_index") == 0)
        #expect(try await fresh.search(.init("alpha")).items.isEmpty)
        #expect(try await fresh.search(.init("bravo")).items.map(\.id) == [id])
        try LongTextIndex.store(db, id: id, plain: replacement, normalized: replacement)
        #expect(try db.scalarInt("SELECT count(*) FROM long_text_index") == 1)
        try db.run("INSERT OR REPLACE INTO text_content VALUES(?,0,?,?)", [.text(id), .text(original), .text(original)])
        #expect(try db.scalarInt("SELECT count(*) FROM long_text_index") == 0)
        try db.close()
        #expect(try await fresh.search(.init("bravo")).items.isEmpty)
        #expect(try await fresh.search(.init("alpha")).items.map(\.id) == [id])
    }

    @Test func optionalIndexCannotRejectAnEditOrEvictHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = SettingsSnapshot()
        settings.quotaBytes = 4 * MiB
        let store = try HistoryStore(location: root, initialSettings: settings)
        let now = SystemClock().now()
        let other = insertedID(try await store.ingest(fixture("other"), at: now))
        let old = fixture(String(repeating: "x", count: 96_000) + "old")
        let id = insertedID(try await store.ingest(old, at: now + 1))
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.configure()
        #expect(try LongTextIndex.exists(db))
        try LongTextIndex.reclaim(db)
        // 仅留出正文自身所需的页，模拟首次索引建表和回填都没有余量。
        settings.quotaBytes = try CommitStrategy.pageBytes(db)
        try Schema.writeSettings(db, settings)
        let edited = String(repeating: "x", count: 96_000) + "new"
        try await store.updateText(id: id, text: edited, expectedFingerprint: old.payload.fingerprint)
        #expect(try !LongTextIndex.exists(db))
        #expect(try await store.rebuildSearchIndex() == 0)
        #expect(try !LongTextIndex.exists(db))
        #expect(try await store.search(.init("new")).items.map(\.id) == [id])
        #expect(try await store.search(.init("other")).items.map(\.id) == [other])
        #expect(await store.longTextRepairPending == false)
        settings.quotaBytes = 4 * MiB
        try Schema.writeSettings(db, settings)
        try await store.renameClip(id: other, title: "retained")
        #expect(await store.longTextRepairPending)
        #expect(try await store.rebuildSearchIndex() == 1)
        #expect(await store.longTextRepairPending == false)
        #expect(try db.scalarInt("SELECT count(*) FROM long_text_index") == 1)
        #expect(try await store.search(.init("new")).items.map(\.id) == [id])
        try db.close()
    }

    @Test func evictionCanFreeRoomForImmediateIndexRepair() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = SettingsSnapshot()
        settings.quotaBytes = 4 * MiB
        let store = try HistoryStore(location: root, initialSettings: settings)
        let now = SystemClock().now()
        func image(_ size: Int) -> ClipboardSnapshot {
            .init(payload: .init([.init([.init(SupportedType.png, Data(repeating: 7, count: size))])]))
        }
        let oldest = insertedID(try await store.ingest(image(512 * 1024), at: now))
        let id = insertedID(try await store.ingest(fixture(String(repeating: "x", count: 96_000) + "needle"), at: now + 1))
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.configure()
        settings.quotaBytes = try CommitStrategy.pageBytes(db)
        try Schema.writeSettings(db, settings)
        _ = try await store.ingest(image(160 * 1024), at: now + 2)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM clips WHERE id=?", [.text(oldest)]) == 0)
        #expect(await store.longTextRepairPending)
        #expect(try await store.rebuildSearchIndex() == 1)
        #expect(try db.scalarText("SELECT clipID FROM long_text_index") == id)
        #expect(try await store.search(.init("needle")).items.map(\.id) == [id])
        try db.close()
    }

    @Test func firstInteriorHitWinsOverTailAndCompactTextRecoversOriginal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let large = String(repeating: "x", count: 540_000)
        let text = large + " first marker " + large + " final MARKER"
        let id = insertedID(try await store.ingest(fixture(text), at: SystemClock().now()))
        let first = try await store.search(.init("marker"))
        #expect(first.items.first?.id == id)
        #expect(first.items.first?.context.contains("first marker") == true)
        let tail = try await store.search(.init("final marker"))
        #expect(tail.items.first?.context.hasSuffix("final MARKER") == true)
    }
}
