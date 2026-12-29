import Foundation
import Synchronization
import Testing
@testable import LocalClipCore

struct LongTextAuditTests {
    /// 让高密度字节组合填满位图的一部分。预期值直接在独立字节数组中求取，不经过搜索或索引代码。
    @Test func mixedLengthsAgreeWithByteSearch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root), now = SystemClock().now()
        var state: UInt32 = 381
        let alphabet = Array("AbcdefGHij0123%_\0".utf8)
        var ids: [ClipID] = [], bodies: [Data] = []
        for length in [65_535, 65_536, 960, 65_537, 70_000, 71_000] {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(length)
            for _ in 0..<length {
                state = state &* 1_664_525 &+ 1_013_904_223
                bytes.append(alphabet[Int(state >> 16) % alphabet.count])
            }
            let body = String(decoding: bytes, as: UTF8.self)
            ids.append(insertedID(try await store.ingest(fixture(body), at: now + Int64(ids.count))))
            bodies.append(Data(body.lowercased().utf8))
        }
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        #expect(try db.scalarInt("SELECT COUNT(*) FROM long_text_index") == 4)
        try db.close()
        let sample = bodies[1]
        for start in [0, 385, 511, 16_384, sample.count - 513, sample.count - 385] {
            for length in [1, 2, 3, 9, 127, 128, 129] {
                let term = sample.subdata(in: start..<(start + length))
                let literal = String(decoding: term, as: UTF8.self).uppercased()
                var request = SearchRequest(literal)
                request.countTotal = true
                let page = try await store.search(request)
                let rows = bodies.indices.reversed()
                let leading = rows.filter { bodies[$0].starts(with: term) }
                let inside = rows.filter { !bodies[$0].starts(with: term) && bodies[$0].range(of: term) != nil }
                let expected = (leading + inside).map { ids[$0] }
                #expect(page.items.map(\.id) == expected)
                #expect(page.total == expected.count)
                #expect(page.items.allSatisfy { Data($0.context.lowercased().utf8).range(of: term) != nil })
            }
        }
    }

    @Test func backfillSkipsRepeatedMissingTextScans() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = try HistoryStore(location: root), now = SystemClock().now()
        var ids: [ClipID] = []
        for i in 0..<3 {
            let text = String(repeating: "x", count: 70_000) + " row-\(i)"
            ids.append(insertedID(try await writer.ingest(fixture(text), at: now + Int64(i))))
        }
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.configure()
        try LongTextIndex.reclaim(db)
        let store = try HistoryStore(location: root)
        for _ in ids { #expect(try await store.rebuildSearchIndex(limit: 1) == 1) }
        #expect(try await store.rebuildSearchIndex(limit: 1) == 0)
        #if DEBUG
        #expect(await store.missingTextScans == 1)
        #endif
        try db.run("DELETE FROM text_content WHERE clipID=?", [.text(ids[0])])
        #expect(try await store.rebuildSearchIndex(limit: 1) == 1)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM text_content") == 3)
        #if DEBUG
        #expect(await store.missingTextScans == 2)
        #endif
        #expect(try await store.rebuildSearchIndex(limit: 1) == 1)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM long_text_index") == 3)
        #expect(try await store.rebuildSearchIndex() == 0)
        // 另一连接覆盖现有正文，未删除全文行，也未推进修订号。
        let replacement = String(repeating: "y", count: 70_000) + " rebuilt"
        try db.run("UPDATE text_content SET plainText=?,normalizedText=? WHERE clipID=?",
                   [.text(replacement), .text(replacement), .text(ids[1])])
        #expect(try db.scalarInt("SELECT COUNT(*) FROM long_text_index") == 2)
        #expect(try await store.rebuildSearchIndex() == 1)
        #expect(try db.scalarInt("SELECT COUNT(*) FROM long_text_index") == 3)
        #expect(try await store.search(.init("rebuilt")).items.map(\.id) == [ids[1]])
        try db.close()
    }

    @Test func derivedWritesKeepMissingTextVerification() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = SettingsSnapshot()
        settings.imageTextSearchSince = 1
        let store = try HistoryStore(location: root, initialSettings: settings)
        let data = Data(repeating: 42, count: 64)
        let item = PasteboardItemValue([.init(SupportedType.png, data)])
        let id = insertedID(try await store.ingest(.init(payload: .init([item])), at: SystemClock().now()))
        #expect(try await store.rebuildSearchIndex() == 0)
        let revision = try await store.metadata(id: id, at: SystemClock().now()).revision
        #expect(try await store.cacheThumbnail(id: id, revision: revision, data: Data([1, 2])))
        #expect(try await store.rebuildSearchIndex() == 0)
        for text in ["", "visible"] {
            let job = ImageTextJob(clipID: id, itemIndex: 0)
            #expect(try await store.saveImageText(job, digest: ContentFingerprint.hash(data), text: text))
            #expect(try await store.rebuildSearchIndex() == 0)
        }
        #if DEBUG
        #expect(await store.missingTextScans == 1)
        #endif
    }

    @Test func legacyBlankHTMLDoesNotAddExtraSeparator() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let html = "<div><img src='x'></div>"
        let payload = ClipboardPayload([.init([.init(SupportedType.string, Data("left".utf8))]),
                                        .init([.init(SupportedType.png, Data([1])), .init(SupportedType.html, Data(html.utf8))]),
                                        .init([.init(SupportedType.string, Data("right".utf8))])])
        let id = insertedID(try await store.ingest(.init(payload: payload), at: SystemClock().now()))
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.exec("UPDATE text_content SET plainText=char(10),normalizedText=char(10) WHERE itemIndex=1")
        try db.close()
        #expect(try await store.search(.init("left\n\nright")).items.map(\.id) == [id])
        #expect(try await store.search(.init("left\n\n\nright")).items.isEmpty)
    }

    @Test(arguments: [false, true])
    func mixedHTMLUsesVerifiedTextAndRechecksExternalChanges(shortHTML: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = try HistoryStore(location: root)
        let body = "visible " + String(repeating: "x", count: 70_000) + " correct-tail"
        let html = shortHTML ? "<b>visible</b>" : "<span title='hidden > attribute'>\(body)</span>"
        let item = PasteboardItemValue([.init(SupportedType.string, Data(body.utf8)), .init(SupportedType.html, Data(html.utf8))])
        let id = insertedID(try await writer.ingest(.init(payload: .init([item])), at: SystemClock().now()))
        let reads = Mutex(0)
        let store = try HistoryStore(location: root, extractor: { rep in
            reads.withLock { $0 += 1 }
            return BasicTextDecoder.extract(rep)
        })
        #expect(try await store.search(.init("correct-tail")).items.map(\.id) == [id])
        #expect(try await store.search(.init("attribute")).items.isEmpty)
        #expect(reads.withLock { $0 } == 0)
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.exec("UPDATE text_content SET plainText='attribute',normalizedText='attribute'")
        // 纯文本优先。HTML 没有可疑属性也不能沿用已经失效的证明。
        #expect(try await store.search(.init("attribute")).items.isEmpty)
        #expect(try await store.search(.init("correct-tail")).items.map(\.id) == [id])
        #expect(reads.withLock { $0 } > 0)
        #expect(try await store.rebuildSearchIndex() == 1)
        try db.exec("UPDATE blobs SET payload=zeroblob(byteCount)")
        await #expect(throws: StoreError.corruptPayload) { try await store.search(.init("visible")) }
        try db.close()
    }

    @Test func undoDoesNotReuseHTMLVerificationFromRecapture() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root), now = SystemClock().now()
        let html = "<span title='hidden > attribute'>visible</span>"
        let item = PasteboardItemValue([.init(SupportedType.string, Data("visible".utf8)), .init(SupportedType.html, Data(html.utf8))])
        let payload = ClipboardPayload([item])
        let original = insertedID(try await store.ingest(.init(payload: payload), at: now))
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.exec("UPDATE text_content SET plainText='attribute',normalizedText='attribute'")
        try db.close()
        let deletion = try await store.preview(.delete([original]))
        _ = try await store.apply(deletion.token)
        let copy = insertedID(try await store.ingest(.init(payload: payload), at: now + 1))
        #expect(try await store.search(.init("visible")).items.map(\.id) == [copy])
        #expect(try await store.rebuildSearchIndex() == 0)
        try await store.updateText(id: copy, text: "other", expectedFingerprint: payload.fingerprint)
        try await store.undoDelete()
        #expect(try await store.search(.init("attribute")).items.isEmpty)
        #expect(try await store.search(.init("visible")).items.map(\.id) == [original])
        #expect(try await store.rebuildSearchIndex() == 1)
    }

    @Test(arguments: ["preview", "payload", "replace", "reclaim"])
    func mixedHTMLGuardInvalidation(change: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let text = "visible " + String(repeating: "x", count: 70_000)
        let html = "<p>\(text)</p>"
        let item = PasteboardItemValue([.init(SupportedType.string, Data(text.utf8)), .init(SupportedType.html, Data(html.utf8))])
        let id = insertedID(try await store.ingest(.init(payload: .init([item])), at: SystemClock().now()))
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.configure()
        #expect(try LongTextIndex.verifiedMixedHTML(db, id: id))
        switch change {
        case "preview":
            try db.exec("UPDATE clips SET previewText='incorrect'")
            #expect(try await store.search(.init("visible")).items.first?.preview.hasPrefix("visible") == true)
        case "reclaim":
            try LongTextIndex.reclaim(db)
            #expect(try db.scalarInt("SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name LIKE 'long_text_%'") == 0)
            _ = try await store.ingest(fixture("after reclaim"), at: SystemClock().now())
        default:
            if change == "replace" {
                try db.exec("INSERT OR REPLACE INTO blobs SELECT digest,byteCount,zeroblob(byteCount) FROM blobs")
            } else {
                try db.exec("UPDATE blobs SET payload=zeroblob(byteCount)")
            }
            await #expect(throws: StoreError.corruptPayload) { try await store.search(.init("visible")) }
        }
        #expect(try !LongTextIndex.verifiedMixedHTML(db, id: id))
        try db.close()
    }

    @Test(arguments: [false, true])
    func contextKeepsEmptyItems(compact: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let prefix = String(repeating: "x", count: compact ? Int(MiB) + 1 : 70_000)
        let items = [prefix + "A", "", "B"].map { PasteboardItemValue([.init(SupportedType.string, Data($0.utf8))]) }
        let id = insertedID(try await store.ingest(.init(payload: .init(items)), at: SystemClock().now()))
        let page = try await store.search(.init("A\n\nB"))
        #expect(page.items.map(\.id) == [id])
        #expect(page.items.first?.context.hasSuffix("A\n\nB") == true)
        #expect(try await store.search(.init("A\nB")).items.isEmpty)
    }

    @Test func undoRestartsCompletedIndexRepair() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let id = insertedID(try await store.ingest(fixture(String(repeating: "x", count: 70_000) + " undo-term"), at: SystemClock().now()))
        #expect(try await store.rebuildSearchIndex() == 0)
        let deletion = try await store.preview(.delete([id]))
        _ = try await store.apply(deletion.token)
        try await store.undoDelete()
        #expect(try await store.search(.init("undo-term")).items.map(\.id) == [id])
        #expect(await store.longTextRepairPending)
        #expect(try await store.rebuildSearchIndex() == 1)
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        #expect(try db.scalarText("SELECT clipID FROM long_text_index") == id)
        try db.close()
    }

    /// 从另一连接回收已预热的全文索引。历史修订不变，普通写入也不能把缺失状态标为完整。
    @Test(arguments: [false, true])
    func missingIndexAfterWarmSearch(localWrite: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root), now = SystemClock().now()
        let id = insertedID(try await store.ingest(fixture(String(repeating: "x", count: 70_000) + " recover-hit"), at: now))
        var query = SearchRequest("recover-hit")
        query.countTotal = true
        let initial = try await store.search(query)
        #expect(initial.items.map(\.id) == [id])
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.run("DELETE FROM text_content WHERE clipID=?", [.text(id)])
        #expect(try db.scalarInt("SELECT COUNT(*) FROM long_text_index") == 0)
        try db.close()
        if localWrite { _ = try await store.ingest(fixture("unrelated"), at: now + 1) }
        let hot = try await store.search(query)
        let reopened = try HistoryStore(location: root)
        let cold = try await reopened.search(query)
        #expect(cold.items.map(\.id) == [id])
        #expect(hot.items.map(\.id) == [id])
        #expect(hot.total == 1)
        #expect(hot.items.first?.context == cold.items.first?.context)
        #expect(try await store.selectionSnapshot(query).rows.map(\.id) == [id])
    }

    @Test func changedTextMustNotUseOldPreview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root), now = SystemClock().now()
        let gap = String(repeating: "x", count: 70_000)
        let id = insertedID(try await store.ingest(fixture("needle OLD " + gap), at: now))
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        let newText = gap + " needle NEW"
        try db.run("UPDATE text_content SET plainText=?,normalizedText=? WHERE clipID=?",
                   [.text(newText), .text(SearchNormalizer.normalize(newText)), .text(id)])
        try db.close()
        let page = try await store.search(.init("needle"))
        #expect(page.items.first?.context.hasSuffix("needle NEW") == true)
    }

    @Test func compactLeadingHitValidatesOriginal() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let text = "leading-hit " + String(repeating: "x", count: Int(MiB))
        _ = try await store.ingest(fixture(text), at: SystemClock().now())
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.exec("UPDATE blobs SET payload=zeroblob(byteCount)")
        try db.close()
        await #expect(throws: StoreError.corruptPayload) { try await store.search(.init("leading-hit")) }
    }
}
