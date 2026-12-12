// 仅用合成内容、临时 SQLite 和测试时钟复查删除、复用、采集与派生数据边界，by AI.Coding。
import Foundation
import Testing
@testable import LocalClipCore

struct HistoryPolicyRegressionTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let clock = TestClock()
    private let png = Data(repeating: 7, count: 64)
    private var picture: ClipboardSnapshot { .init(payload: .init([.init([.init(SupportedType.png, png)])])) }

    /// 声明来源已排除时整批明确确认，前台推断不计入排除数量，提交只回报真实移除的内容。
    @Test func undoOfExcludedSource() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root, clock: clock)
        let excluded = fixture("old", source: .init(bundleID: "local.a", name: "A"))
        let inferred = fixture("other", source: .init(bundleID: "local.a", name: "A", basis: "inferred"))
        let old = insertedID(try await store.ingest(excluded, at: clock.now()))
        let other = insertedID(try await store.ingest(inferred, at: clock.now()))
        var settings = try await store.settings()
        settings.excludedBundleIDs.insert("local.a")
        _ = try await store.updateCaptureSettings(settings)
        #expect(try await store.preview(.delete([other])).canUndo == true)
        let preview = try await store.preview(.delete([old, other, old, "missing"]))
        #expect(preview.requiresConfirmation && preview.canUndo == false && preview.affectedCount == 2)
        #expect(preview.message.contains("1条") && preview.message.contains("排除"))
        #expect(try await store.search(.init()).items.count == 2)
        let result = try await store.apply(preview.token)
        #expect(result.removedFingerprints == [excluded.payload.fingerprint, inferred.payload.fingerprint])
        #expect(!(await store.undoAvailable()))
    }

    /// 删除后才排除来源时，恢复会复查新策略，整批回滚并给出可区分的错误。
    @Test func exclusionAddedAfterDelete() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root, clock: clock)
        let first = insertedID(try await store.ingest(fixture("first"), at: clock.now()))
        let source = SourceAttribution(bundleID: "local.a", name: "A")
        let second = insertedID(try await store.ingest(fixture("second", source: source), at: clock.now()))
        _ = try await store.apply(try await store.preview(.delete([first, second])).token)
        var settings = try await store.settings()
        settings.excludedBundleIDs.insert("local.a")
        _ = try await store.updateCaptureSettings(settings)
        await #expect(throws: StoreError.policyChanged) { try await store.undoDelete() }
        #expect(try await store.search(.init()).items.isEmpty)
    }

    /// 可撤销窗口内会到期时不承诺整段时间都能恢复。重新复制相同内容后不覆盖新记录。
    @Test func deletionChecksDeadlineAndDuplicate() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root, clock: clock)
        let id = insertedID(try await store.ingest(fixture("near"), at: clock.now() - 30 * dayMS + 31_000))
        let preview = try await store.preview(.delete([id]))
        #expect(preview.canUndo == true)
        clock.advance(2_000)
        await #expect(throws: StoreError.stalePreview) { try await store.apply(preview.token) }
        let latest = try await store.preview(.delete([id]))
        #expect(latest.requiresConfirmation && latest.canUndo == false && latest.message.contains("到期"))
        _ = try await store.apply(try await store.preview(.favorite(id, true)).token)
        let protected = try await store.preview(.delete([id]))
        #expect(protected.canUndo == true)
        _ = try await store.apply(protected.token)
        let replacement = insertedID(try await store.ingest(fixture("near"), at: clock.now()))
        await #expect(throws: StoreError.stalePreview) { try await store.undoDelete() }
        #expect(try await store.search(.init()).items.map(\.id) == [replacement])
    }

    /// 预览到提交之间过期时，混合批次的收藏和分类都应整体拒绝，保护中的旧记录仍可整理。
    @Test func expiryAndBatchFavorite() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root, clock: clock)
        let expired = insertedID(try await store.ingest(fixture("expired"), at: clock.now()))
        let kept = insertedID(try await store.ingest(fixture("protected"), at: clock.now()))
        _ = try await store.apply(try await store.preview(.favorite(kept, true)).token)
        let category = try await store.createCategory(name: "keep", colorHex: "123456")
        clock.advance(30 * dayMS - 1)
        let fresh = insertedID(try await store.ingest(fixture("fresh"), at: clock.now()))
        let changes: [HistoryChange] = [.favorites([fresh, expired], true), .category([fresh, expired], category.id, true)]
        let favorite = try await store.preview(changes[0]), inclusion = try await store.preview(changes[1])
        clock.advance(1)
        for preview in [favorite, inclusion] {
            await #expect(throws: StoreError.notFound) { try await store.apply(preview.token) }
            await #expect(throws: StoreError.notFound) { try await store.preview(preview.operation) }
        }
        #expect(try await store.metadata(id: fresh, at: clock.now()).summary.isProtected == false)
        _ = try await store.apply(try await store.preview(.category([kept], category.id, true)).token)
        _ = try await store.apply(try await store.preview(.favorites([kept], false)).token)
        #expect(try await store.search(.init()).items.map(\.id) == [fresh, kept])
    }

    /// 清除索引保留原图的撤销能力，旧任务在清除或停用再开启后均不能回填。
    @Test(arguments: [false, true]) func clearOCRThenUndo(combined: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = SettingsSnapshot()
        settings.imageTextSearchSince = 1
        let store = try HistoryStore(location: root, clock: clock, initialSettings: settings)
        let id = insertedID(try await store.ingest(picture, at: clock.now()))
        let job = try #require(try await store.pendingImageText(since: nil).first)
        let digest = ContentFingerprint.hash(png)
        try #require(try await store.saveImageText(job, digest: digest, text: "ocrword"))
        _ = try await store.apply(try await store.preview(.delete([id])).token)
        settings.imageTextSearchSince = clock.now() + 1
        if combined {
            settings = try await store.updateCaptureSettings(settings, clearImageText: true)
        } else {
            settings = try await store.updateCaptureSettings(settings)
            try await store.clearImageText()
        }
        try await store.undoDelete()
        #expect(try await store.saveImageText(job, digest: digest, text: "ocrword") == false)
        let old = try #require(try await store.pendingImageText(since: nil).first)
        settings.imageTextSearchSince = nil
        settings = try await store.updateCaptureSettings(settings)
        settings.imageTextSearchSince = clock.now() + 1
        _ = try await store.updateCaptureSettings(settings)
        #expect(try await store.saveImageText(old, digest: digest, text: "ocrword") == false)
        let reopened = try HistoryStore(location: root, clock: clock)
        #expect(try await reopened.search(.init()).items.map(\.id) == [id])
        #expect(try await reopened.search(.init("ocrword")).items.isEmpty)
        let manual = try #require(try await store.pendingImageText(since: nil).first)
        #expect(try await store.saveImageText(manual, digest: digest, text: "manual"))
    }

    /// 触发器在 DELETE 时模拟事务失败，失败不清空撤销包中的旧索引。
    @Test func failedClearPreservesUndoIndex() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = SettingsSnapshot()
        settings.imageTextSearchSince = 1
        let store = try HistoryStore(location: root, clock: clock, initialSettings: settings)
        let first = insertedID(try await store.ingest(picture, at: clock.now()))
        let other = Data([4])
        let next = insertedID(try await store.ingest(.init(payload: .init([.init([.init(SupportedType.png, other)])])), at: clock.now()))
        for (id, data) in [(first, png), (next, other)] {
            try #require(try await store.saveImageText(.init(clipID: id, itemIndex: 0), digest: ContentFingerprint.hash(data), text: "stored"))
        }
        _ = try await store.apply(try await store.preview(.delete([first])).token)
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.exec("CREATE TRIGGER fail_clear BEFORE DELETE ON image_text BEGIN SELECT RAISE(ABORT,'test'); END")
        try db.close()
        await #expect(throws: StoreError.ioFailure) { try await store.clearImageText() }
        var advancing = settings
        advancing.imageTextSearchSince = clock.now() + 1
        await #expect(throws: StoreError.ioFailure) { try await store.updateCaptureSettings(advancing, clearImageText: true) }
        #expect(try await store.settings() == settings)
        try await store.undoDelete()
        #expect(try await store.search(.init("stored")).items.count == 2)
    }

    /// 复原没有独立采集时间的旧版 v6 结构，同时移除引用新列的表达式索引。
    private func makeLegacyStore() throws {
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.exec("""
            DROP INDEX retention_expiry;
            ALTER TABLE clips DROP COLUMN legacyRetentionAtMs;
            ALTER TABLE clips DROP COLUMN lastCapturedAtMs;
            """)
        try db.close()
    }

    /// 旧库先复制、后开启识别、再应用内置前。升级和后续复用均不能把置前冒充成外部复制。
    @Test func legacyTouchDoesNotQualifyForAutomaticRecognition() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let time = TestClock(100)
        var settings = SettingsSnapshot()
        settings.imageTextSearchSince = 200
        let original = try HistoryStore(location: root, clock: time, initialSettings: settings)
        let id = insertedID(try await original.ingest(picture, at: time.now()))
        try makeLegacyStore()
        let database = root.appendingPathComponent("History/history.sqlite")
        let legacy = try SQLiteConnection(database)
        try legacy.exec("UPDATE clips SET lastCopiedAtMs=300,copyCount=2")
        try legacy.close()
        time.advance(300)
        let upgraded = try HistoryStore(location: root, clock: time)
        #expect(try await upgraded.pendingImageText(since: 200).isEmpty)
        #expect(try await upgraded.pendingImageText(since: nil).map(\.clipID) == [id])
        try await upgraded.touch(ids: [id], at: time.now())
        time.advance(100)
        try await upgraded.touch(ids: [id], at: time.now())
        let reopened = try HistoryStore(location: root, clock: time)
        #expect(try await reopened.pendingImageText(since: 200).isEmpty)
        let summary = try await reopened.metadata(id: id, at: time.now()).summary
        #expect(summary.lastCopiedAt == 500 && summary.retentionAnchor == 300)
        let db = try SQLiteConnection(database, readonly: true)
        #expect(try db.scalarInt("SELECT lastCapturedAtMs IS NULL FROM clips") == 1)
        try db.close()
        #expect(try await reopened.ingest(picture, at: time.now()) == .deduplicated(id))
        #expect(try await reopened.pendingImageText(since: 200).map(\.clipID) == [id])
        #expect(try await reopened.metadata(id: id, at: time.now()).summary.retentionAnchor == 500)
    }

    /// 旧库既有记录沿用原时间，应用内置前不续期、不触发自动识别；外部重复制仍可续期。
    @Test(arguments: [false, true]) func reuseAndImageSearchStart(legacy: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = SettingsSnapshot()
        settings.imageTextSearchSince = clock.now() + 1
        let original = try HistoryStore(location: root, clock: clock, initialSettings: settings)
        let id = insertedID(try await original.ingest(picture, at: clock.now()))
        let text = insertedID(try await original.ingest(fixture("old"), at: clock.now()))
        if legacy {
            try makeLegacyStore()
            #expect(throws: StoreError.diskFull) { _ = try HistoryStore(location: root, clock: clock, faults: ThrowAt(point: .beforeReplace)) }
        }
        let store = try HistoryStore(location: root, clock: clock)
        // 两种库的计数和清理都按联合索引范围查找，不能只匹配 isFavorite 后遍历全部普通记录。
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"), readonly: true)
        for verb in ["SELECT COUNT(*)", "DELETE"] {
            let plan = try db.rows("EXPLAIN QUERY PLAN \(verb) FROM clips WHERE \(ordinarySQL) AND \(captureTimeSQL)<=?", [.integer(0)])
            #expect(plan.contains { $0.text("detail").contains("retention_expiry") && $0.text("detail").contains("<?") })
        }
        try db.close()
        clock.advance(30 * dayMS - 1)
        try await store.touch(ids: [id, text], at: clock.now())
        let access = try await store.exportAccess(id: text)
        #expect(try await store.pendingImageText(since: 1).isEmpty)
        #expect(try await store.pendingImageText(since: nil).map(\.clipID) == [id])
        #expect(try await store.ingest(picture, at: clock.now()) == .deduplicated(id))
        #expect(try await store.pendingImageText(since: 1).map(\.clipID) == [id])
        clock.advance(1)
        let reopened = try HistoryStore(location: root, clock: clock)
        #expect(try await reopened.search(.init()).items.map(\.id) == [id])
        #expect(throws: StoreError.notFound) { try access.checkValid() }
        #expect(try await reopened.expire(at: clock.now()).removed == 1)
    }

    /// 有正文的备用表示在两种顺序下都参与预览、索引与恢复，原始字节保持不变。
    @Test func nonblankAlternate() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root, clock: clock)
        let blank = Representation(SupportedType.string, Data(" \u{200b}".utf8))
        let link = Representation(SupportedType.url, Data("https://example.invalid/".utf8))
        let rich = Representation(SupportedType.html, Data("<b>alternate</b>".utf8))
        for representations in [[blank, link], [link, blank], [blank, rich]] {
            let payload = ClipboardPayload([.init([blank]), .init(representations)])
            let id = insertedID(try await store.ingest(.init(payload: payload), at: clock.now()))
            let detail = try await store.detail(id: id, at: clock.now())
            let expected = representations.contains(link) ? "https://example.invalid/" : "alternate"
            #expect(detail.summary.preview.hasPrefix(expected))
            #expect(detail.payload.items.last?.plainText == expected)
            #expect(detail.payload.canonicalData == payload.canonicalData)
            #expect(try await store.search(.init(expected)).items.map(\.id) == [id])
        }
        let empty = ClipboardPayload([.init([blank, .init(SupportedType.html, Data("<b> </b>".utf8))])])
        #expect(try await store.ingest(.init(payload: empty), at: clock.now()) == .skipped(.blank))
    }

    /// 同路径改写后逐项取舍副本，超限和读取失败不借用旧字节，延迟补存也不能覆盖新版本。
    @Test func oldFileShouldNotStandInForLatest() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let location = root.appendingPathComponent("store")
        let store = try HistoryStore(location: location, clock: clock)
        let files = (0..<3).map { root.appendingPathComponent("item-\($0).txt") }
        for file in files { try Data("v1".utf8).write(to: file) }
        let ref = ClipboardPayload(files.map { .init([.init(SupportedType.fileURL, Data($0.absoluteString.utf8))]) })
        let id = insertedID(try await store.ingest(.init(payload: ref), at: clock.now()))
        let access = try await store.exportAccess(id: id)
        let handle = try FileHandle(forWritingTo: files[0])
        try handle.truncate(atOffset: 51 * 1024 * 1024)
        try handle.close()
        try FileManager.default.removeItem(at: files[1])
        try Data("v2".utf8).write(to: files[2])
        clock.advance(2)
        #expect(try await store.ingest(.init(payload: ref), at: clock.now()) == .deduplicated(id))
        #expect(throws: StoreError.stalePreview) { try access.savedFileData(index: 2) }
        for file in [files[0], files[2]] { try FileManager.default.removeItem(at: file) }
        _ = try await store.ingest(.init(payload: ref), at: clock.now() - 1)
        let reopened = try HistoryStore(location: location, clock: clock)
        #expect(try await reopened.detail(id: id, at: clock.now()).savedFileCopyIndexes == [2])
        let urls = try #require(try await reopened.loadPayload(id: id, at: clock.now()).fileURLs)
        #expect(Array(urls.prefix(2)) == Array(files.prefix(2)))
        #expect(try Data(contentsOf: urls[2]) == Data("v2".utf8))
    }
}
