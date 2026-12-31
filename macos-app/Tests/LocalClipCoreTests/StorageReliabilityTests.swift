// 使用隔离库、假钟和故障注入验证存储可靠性，by AI.Coding。
import Foundation
import Synchronization
import Testing
@testable import LocalClipCore

struct StorageReliabilityTests {
    /// 到期清理先于容量淘汰，并和新采集在同一事务中回滚。
    @Test func ingestPrunesExpiredBeforeEvictingRecentlyCapturedItems() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock(), start = clock.now()
        let fault = Fault()
        var settings = SettingsSnapshot()
        settings.retentionDays = 1
        settings.quotaBytes = 100 * MiB
        let store = try HistoryStore(location: root, clock: clock, faults: fault, initialSettings: settings)
        func image(_ byte: UInt8, size: Int) -> ClipboardSnapshot {
            .init(payload: .init([.init([.init(SupportedType.png, Data(repeating: byte, count: size * 1024))])]))
        }
        let expired = insertedID(try await store.ingest(image(1, size: 400), at: start))
        clock.advance(10)
        let valid = insertedID(try await store.ingest(image(2, size: 400), at: clock.now()))
        clock.advance(dayMS - 11)
        try await store.touch(ids: [expired], at: clock.now())
        let exports = root.appendingPathComponent("Exports")
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        // 用稀疏输出填满绝大部分正式配额，保留约 1,100 KiB 给库页。
        let filler = exports.appendingPathComponent("filler")
        try Data().write(to: filler)
        let handle = try FileHandle(forWritingTo: filler)
        try handle.truncate(atOffset: UInt64(settings.quotaBytes - 1_100 * 1024))
        try handle.close()
        let path = root.appendingPathComponent("History/history.sqlite")
        let originalDatabase = try Data(contentsOf: path)
        let newSnapshot = image(3, size: 300)
        clock.advance(1)
        fault.failCommit = true
        await #expect(throws: StoreError.diskFull) { try await store.ingest(newSnapshot, at: clock.now()) }
        #expect(try Data(contentsOf: path) == originalDatabase)
        fault.failCommit = false
        let new = insertedID(try await store.ingest(newSnapshot, at: start + dayMS))
        let rows = try SQLiteConnection(path, readonly: true)
        #expect(try rows.rows("SELECT id FROM clips ORDER BY lastCopiedAtMs DESC,id").map { $0.text("id") } == [new, valid])
        #expect(try rows.scalarInt("SELECT COUNT(*) FROM blobs") == 2)
        try rows.close()
    }

    /// 过期后立即重采同内容时建立新记录，并保留其他记录共享的载荷及保护项。
    @Test func ingestAtTheRetentionBoundaryKeepsTheNewCopyAndSharedBlobs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock(), start = clock.now()
        var settings = SettingsSnapshot()
        settings.retentionDays = 1
        let store = try HistoryStore(location: root, clock: clock, initialSettings: settings)
        let shared = Representation(SupportedType.png, Data([1, 2]))
        let original = ClipboardPayload([.init([shared])])
        let old = insertedID(try await store.ingest(.init(payload: original), at: start))
        let otherExpired = insertedID(try await store.ingest(fixture("also expired"), at: start))
        let favorite = insertedID(try await store.ingest(fixture("favorite"), at: start))
        let classified = insertedID(try await store.ingest(fixture("classified"), at: start))
        _ = try await store.apply(store.preview(.favorite(favorite, true)).token)
        let category = try await store.createCategory(name: "保留", colorHex: "123456")
        _ = try await store.apply(store.preview(.category([classified], category.id, true)).token)
        clock.advance(1)
        let unique = Representation(SupportedType.jpeg, Data([3, 4]))
        let sharing = ClipboardPayload([.init([shared, unique])])
        let valid = insertedID(try await store.ingest(.init(payload: sharing), at: clock.now()))
        clock.advance(dayMS - 1)
        let at = clock.now()
        let new = insertedID(try await store.ingest(.init(payload: original), at: at, expiringAt: at))
        #expect(new != old)
        #expect(try await store.detail(id: new, at: at).summary.copyCount == 1)
        #expect(try await store.loadPayload(id: valid, at: at).fingerprint == sharing.fingerprint)
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"), readonly: true)
        let ids = try db.rows("SELECT id FROM clips").map { $0.text("id") }
        #expect(Set(ids) == [new, valid, favorite, classified])
        #expect(!ids.contains(otherExpired))
        #expect(try db.scalarInt("SELECT COUNT(*) FROM representations WHERE blobDigest=?",
                                [.text(ContentFingerprint.hash(shared.data))]) == 2)
        try db.close()
    }

    /// 即使 SQLite 页和外键检查通过，修订元数据损坏也必须拒绝确认和重新开库。
    @Test func invalidRevisionSingletonCannotAuthorizeClearingHistory() async throws {
        for damage in [
            "DELETE FROM store_meta",
            "UPDATE store_meta SET schemaVersion=7",
            "UPDATE store_meta SET storeRevision='broken'",
            "UPDATE store_meta SET storeRevision=-1"
        ] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let clock = TestClock(), store = try HistoryStore(location: root, clock: clock)
            let id = insertedID(try await store.ingest(fixture("ordinary history"), at: clock.now()))
            let preview = try await store.preview(.clearOrdinary)
            let path = root.appendingPathComponent("History/history.sqlite")
            let external = try SQLiteConnection(path)
            try external.exec(damage)
            #expect(try external.scalarText("PRAGMA quick_check") == "ok")
            await #expect(throws: StoreError.corruptPayload) { try await store.apply(preview.token) }
            await #expect(throws: StoreError.corruptPayload) { try await store.recover() }
            #expect(throws: StoreError.corruptPayload) { _ = try HistoryStore(location: root, clock: clock) }
            #expect(try external.scalarText("SELECT id FROM clips") == id)
            try external.close()
        }
    }

    #if DEBUG
    /// 清空预览读出条数后，另一连接无法在修订读取前提交。之后新增记录也会令旧令牌失效。
    @Test func clearPreviewCountAndRevisionShareTheSameReadSnapshot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock(), store = try HistoryStore(location: root, clock: clock)
        let first = insertedID(try await store.ingest(fixture("old history"), at: clock.now()))
        let revision = try await store.metadata(id: first, at: clock.now()).revision
        let path = root.appendingPathComponent("History/history.sqlite")
        let competingCommitError = Mutex<StoreError?>(nil)
        await store.setBeforeClearPreviewRevision {
            let external = try SQLiteConnection(path)
            defer { try? external.close() }
            try external.exec("PRAGMA busy_timeout=0; BEGIN IMMEDIATE")
            try external.exec("UPDATE store_meta SET storeRevision=storeRevision+1 WHERE singletonID=1")
            do { try external.exec("COMMIT") }
            catch let error as StoreError {
                competingCommitError.withLock { $0 = error }
                try external.exec("ROLLBACK")
            }
        }
        let clear = try await store.preview(.clearOrdinary)
        #expect(competingCommitError.withLock { $0 } == .ioFailure)
        #expect(clear.affectedCount == 1)
        #expect(clear.storeRevision == revision)

        let writer = try HistoryStore(location: root, clock: clock)
        let added = insertedID(try await writer.ingest(fixture("arrived after preview"), at: clock.now()))
        await #expect(throws: StoreError.stalePreview) { try await store.apply(clear.token) }
        #expect(Set(try await store.search(.init()).items.map(\.id)) == [first, added])
    }
    #endif

    /// 已提交删除仍必须回报实际结果供采集端拦截旧快照。
    @Test func deletionReturnsCommittedFactsWhenSpaceMeasurementFails() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock(), fault = Fault()
        let store = try HistoryStore(location: root, clock: clock, faults: fault)
        let input = fixture("first"), second = fixture("second")
        let firstID = insertedID(try await store.ingest(input, at: clock.now()))
        let secondID = insertedID(try await store.ingest(second, at: clock.now()))
        let deletion = try await store.preview(.delete([firstID]))
        fault.failMeasurement = true
        let deleted = try await store.apply(deletion.token)
        #expect(deleted.removed == 1)
        #expect(deleted.revision == deletion.storeRevision + 1)
        #expect(deleted.removedFingerprints == [input.payload.fingerprint])
        #expect(!deleted.reclaimMeasurementAvailable)
        #expect(try await store.search(.init()).items.map(\.id) == [secondID])
        let clear = try await store.preview(.clearOrdinary)
        let cleared = try await store.apply(clear.token)
        #expect(cleared.removed == 1)
        #expect(cleared.revision == clear.storeRevision + 1)
        #expect(!cleared.reclaimMeasurementAvailable)
        #expect(try await store.search(.init()).items.isEmpty)
    }

    /// 文件类型筛选按原始项目完整检查，缺失派生文字不改变筛选身份和全选范围。
    @Test func imageFileFilterUsesAllOriginalItems() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock(), store = try HistoryStore(location: root, clock: clock)
        func files(_ paths: [String]) -> ClipboardSnapshot {
            ClipboardSnapshot(payload: .init(paths.map { path in
                .init([.init(SupportedType.fileURL, Data(URL(fileURLWithPath: path).absoluteString.utf8))])
            }))
        }
        let single = insertedID(try await store.ingest(files(["/a/window mark.png"]), at: clock.now()))
        clock.advance(1)
        let allImages = insertedID(try await store.ingest(files(["/a/window mark.jpg", "/a/screen.gif"]), at: clock.now()))
        clock.advance(1)
        let mixed = insertedID(try await store.ingest(files(["/a/window mark.png", "/a/doc.pdf"]), at: clock.now()))
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        try db.run("DELETE FROM text_content WHERE clipID=? OR (clipID=? AND itemIndex=1)", [.text(single), .text(mixed)])
        try db.close()
        for literal in ["", "window mark"] {
            let filter = SearchRequest(literal, kind: .image)
            let page = try await store.search(filter)
            #expect(page.items.map(\.id) == [allImages, single])
            #expect(try await store.selectionSnapshot(filter).rows.map(\.id) == [allImages, single])
        }
    }

    /// 详情、纯文本输出和编辑的来源只采用已经校验的原始表示。
    @Test func savedPayloadUsesOriginalTextInsteadOfCorruptDerivedText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock()
        let store = try HistoryStore(location: root, clock: clock, extractor: { value in
            value.type == SupportedType.rtf ? "rich original" : BasicTextDecoder.extract(value)
        })
        let dbPath = root.appendingPathComponent("History/history.sqlite")
        for (type, bytes, text) in [
            (SupportedType.string, " original text ", " original text "),
            (SupportedType.url, "https://example.invalid/original", "https://example.invalid/original"),
            (SupportedType.rtf, "{\\rtf1 rich original}", "rich original")
        ] {
            let representation = Representation(type, Data(bytes.utf8))
            let snapshot = ClipboardSnapshot(payload: .init([.init([representation])]))
            let id = insertedID(try await store.ingest(snapshot, at: clock.now()))
            let db = try SQLiteConnection(dbPath)
            try db.run("UPDATE text_content SET plainText='wrong derived',normalizedText='wrong derived' WHERE clipID=?", [.text(id)])
            try db.close()
            let output = try await store.loadPayload(id: id, at: clock.now())
            #expect(output.items.first?.plainText == text)
            #expect(output.items.first?.representations == [representation])
            let detail = try await store.detail(id: id, at: clock.now())
            #expect(detail.payload.items.first?.plainText == text)
        }
    }

    /// 首次成功预读的缓存文件随快照补存，同毫秒较早的积压任务不能覆盖新副本。
    @Test func diskRetryPreservesCapturedFileGeneration() async throws {
        for newestFirst in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let clock = TestClock(), fault = Fault()
            let store = try HistoryStore(location: root.appendingPathComponent("Store"), clock: clock, faults: fault)
            let source = root.appendingPathComponent("cached.png")
            let payload = ClipboardPayload([.init([.init(SupportedType.fileURL, Data(source.absoluteString.utf8))])])
            var older = ClipboardSnapshot(payload: payload, at: clock.now())
            older.captureSession = "test-capture-session"; older.captureOrder = 1
            try Data([1]).write(to: source)
            older = await store.prepareFileCopies(older)
            fault.failCommit = true
            await #expect(throws: StoreError.diskFull) { try await store.ingest(older, at: clock.now()) }
            fault.failCommit = false
            try Data([2]).write(to: source)
            var newer = ClipboardSnapshot(payload: payload, at: clock.now())
            newer.captureSession = older.captureSession; newer.captureOrder = 2
            newer = await store.prepareFileCopies(newer)
            // 第三版未复制。补存改读此路径时会错误绑定第三版。
            try Data([3]).write(to: source)
            let first = newestFirst ? newer : older
            let second = newestFirst ? older : newer
            let id = insertedID(try await store.ingest(first, at: clock.now()))
            #expect(try await store.exportAccess(id: id).savedFileData(index: 0) == (newestFirst ? Data([2]) : Data([1])))
            #expect(try await store.ingest(second, at: clock.now()) == .deduplicated(id))
            #expect(try await store.exportAccess(id: id).savedFileData(index: 0) == Data([2]))
            #expect(try await store.detail(id: id, at: clock.now()).summary.copyCount == 2)
        }
    }

    /// 首次原件不可读时也固定结果，等到原路径出现文件不能据此补造历史副本。
    @Test func diskRetryDoesNotReadFileThatAppearedAfterCapture() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock(), fault = Fault()
        let store = try HistoryStore(location: root.appendingPathComponent("Store"), clock: clock, faults: fault)
        let source = root.appendingPathComponent("missing.png")
        let payload = ClipboardPayload([.init([.init(SupportedType.fileURL, Data(source.absoluteString.utf8))])])
        let snapshot = await store.prepareFileCopies(.init(payload: payload, at: clock.now()))
        fault.failCommit = true
        await #expect(throws: StoreError.diskFull) { try await store.ingest(snapshot, at: clock.now()) }
        fault.failCommit = false
        try Data([2]).write(to: source)
        let id = insertedID(try await store.ingest(snapshot, at: clock.now()))
        #expect(try await store.detail(id: id, at: clock.now()).savedFileCopyIndexes.isEmpty)
    }

    #if DEBUG
    /// 慢文件读取在独立任务中阻塞时，已有记录的元数据仍可读取。
    @Test func filePreparationDoesNotBlockMetadataReads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock()
        let store = try HistoryStore(location: root.appendingPathComponent("Store"), clock: clock)
        let id = insertedID(try await store.ingest(fixture("available during file read"), at: clock.now()))
        let source = root.appendingPathComponent("cached.png")
        try Data([42]).write(to: source)
        let payload = ClipboardPayload([.init([.init(SupportedType.fileURL, Data(source.absoluteString.utf8))])])
        let readStarted = DispatchSemaphore(value: 0)
        let allowRead = DispatchSemaphore(value: 0)
        let releasedByTest = DispatchSemaphore(value: 0)
        await store.setBeforeFileCopyRead { _ in
            readStarted.signal()
            if allowRead.wait(timeout: .now() + .seconds(5)) == .success { releasedByTest.signal() }
        }
        let preparation = Task { await store.prepareFileCopies(.init(payload: payload, at: clock.now())) }
        let started = await Task.detached { waitForSignal(readStarted, timeout: .now() + .seconds(5)) }.value
        defer { allowRead.signal() }
        try #require(started)
        #expect(try await store.metadata(id: id, at: clock.now()).summary.id == id)
        allowRead.signal()
        let snapshot = await preparation.value
        #expect(waitForSignal(releasedByTest, timeout: .now()))
        #expect(snapshot.preparedFileCopies?.first?.1.data == Data([42]))
    }

    /// 多文件准备期间撤销授权后，晚到结果不保留副本，也不会开始准备下一项。
    @Test func revokingFilePreparationPermissionStopsBeforeTheNextFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root.appendingPathComponent("Store"))
        let files = ["first.png", "second.png"].map { root.appendingPathComponent($0) }
        for file in files { try Data([42]).write(to: file) }
        let payload = ClipboardPayload(files.map { .init([.init(SupportedType.fileURL, Data($0.absoluteString.utf8))]) })
        let permission = Mutex(true), started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let startedFiles = Mutex<[String]>([])
        await store.setBeforeFileCopyRead { file in
            startedFiles.withLock { $0.append(file.lastPathComponent) }
            if file.lastPathComponent == "first.png" {
                started.signal()
                _ = waitForSignal(resume, timeout: .now() + .seconds(5))
            }
        }
        let preparation = Task {
            await store.prepareFileCopies(.init(payload: payload), isAllowed: { permission.withLock { $0 } })
        }
        let firstStarted = await Task.detached { waitForSignal(started, timeout: .now() + .seconds(5)) }.value
        defer { resume.signal() }
        try #require(firstStarted)
        permission.withLock { $0 = false }
        resume.signal()
        let snapshot = await preparation.value
        #expect(startedFiles.withLock { $0 } == ["first.png"])
        #expect(snapshot.preparedFileFingerprint == nil)
        #expect(snapshot.retryByteCount == payload.byteCount)
    }

    /// 跨线程测试屏障在同步入口阻塞，调用方在独立任务中等待读取开始。
    private func waitForSignal(_ semaphore: DispatchSemaphore, timeout: DispatchTime) -> Bool {
        semaphore.wait(timeout: timeout) == .success
    }
    #endif

    /// 普通缩略图写入失败可保留内存副本。提交后不可用与其他写入走同一恢复状态。
    @Test func thumbnailReportsFailureAfterSuccessfulCommit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock(), fault = Fault()
        let store = try HistoryStore(location: root, clock: clock, faults: fault)
        let image = ClipboardSnapshot(payload: .init([.init([.init(SupportedType.png, Data([1]))])]))
        let id = insertedID(try await store.ingest(image, at: clock.now()))
        let revision = try await store.metadata(id: id, at: clock.now()).revision
        fault.failCommit = true
        #expect(try await store.cacheThumbnail(id: id, revision: revision, data: Data([2])))
        #expect(try await store.thumbnail(id: id, at: clock.now()) == Data([2]))
        fault.failCommit = false
        fault.failAfterCommit = true
        await #expect(throws: StoreError.postCommitUnavailable) {
            try await store.cacheThumbnail(id: id, revision: revision, data: Data([3]))
        }
        await #expect(throws: StoreError.postCommitUnavailable) { try await store.thumbnail(id: id, at: clock.now()) }
        fault.failAfterCommit = false
        #expect(try await store.recover().revision == revision)
        #expect(try await store.thumbnail(id: id, at: clock.now()) == Data([3]))
    }

    /// 故障开关仅供单个隔离库串行调用，测试按阶段等待写入结束再切换。
    private final class Fault: StorageFaultInjector, @unchecked Sendable {
        var failCommit = false
        var failMeasurement = false
        var failAfterCommit = false
        func check(_ point: FaultPoint) throws {
            if failCommit, point == .beforeReplace { throw StoreError.diskFull }
            if failAfterCommit, point == .afterReplace { throw StoreError.ioFailure }
        }
        func checkPostCommitMeasurement() throws {
            if failMeasurement { throw StoreError.ioFailure }
        }
    }
}
