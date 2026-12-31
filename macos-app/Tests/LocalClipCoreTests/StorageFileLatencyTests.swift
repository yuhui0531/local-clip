import Foundation
import Testing
@testable import LocalClipCore

#if DEBUG
/// 只用隔离历史库和合成文件。慢卷由屏障替代，不挂载卷或访问用户的剪贴板。
@Suite(.serialized)
struct StorageFileLatencyTests {
    private let now = SystemClock().now()
    private let fileSize = 50 * MiB - 4096

    @Test func disablingCaptureWhileDirectIngestIsReadingStopsBeforeTheNextFile() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root.appendingPathComponent("Store"))
        let sources = [root.appendingPathComponent("a.bin"), root.appendingPathComponent("b.bin")]
        for source in sources { try Data([1]).write(to: source) }
        let snapshot = ClipboardSnapshot(payload: .init(sources.flatMap { file($0).payload.items }))
        let (entered, signal) = AsyncStream<URL>.makeStream()
        let release = DispatchSemaphore(value: 0)
        await store.setBeforeFileCopyRead { source in
            signal.yield(source)
            if source == sources[0] { _ = release.wait(timeout: .now() + .seconds(5)) }
        }
        let pending = Task {
            defer { signal.finish() }
            return try await store.ingest(snapshot, at: now)
        }
        defer { release.signal(); pending.cancel() }
        var iterator = entered.makeAsyncIterator()
        try #require(await iterator.next() == sources[0])
        var settings = try await store.settings()
        settings.captureEnabled = false
        _ = try await store.updateCaptureSettings(settings)
        release.signal()
        #expect(try await pending.value == .skipped(.paused))
        #expect(await iterator.next() == nil)
        #expect(try await store.search(.init()).items.isEmpty)
    }

    @Test func deletingDuringFileResolutionPreventsOutput() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root.appendingPathComponent("Store"))
        let id = insertedID(try await store.ingest(fixture("available during file resolution"), at: now))
        let source = root.appendingPathComponent("cache.bin")
        try Data([1, 2, 3]).write(to: source)
        let fileID = insertedID(try await store.ingest(file(source), at: now))
        try #require(try await store.detail(id: fileID, at: now).savedFileCopyIndexes == [0])
        try FileManager.default.removeItem(at: source)

        let (entered, signal) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        await store.setBeforeFileResolution { _ in
            signal.yield(); signal.finish()
            _ = release.wait(timeout: .now() + .seconds(5))
        }
        let output = Task {
            defer { signal.finish() }
            return try await store.loadPayload(id: fileID, at: now)
        }
        defer { release.signal(); output.cancel() }
        var iterator = entered.makeAsyncIterator()
        try #require(await iterator.next() != nil)
        #expect(try await store.metadata(id: id, at: now).summary.id == id)
        _ = try await store.apply(store.preview(.delete([fileID])).token)
        release.signal()
        await #expect(throws: StoreError.notFound) { try await output.value }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Store/DragFiles").path))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_FILE_LATENCY_BENCHMARK"] == "1"))
    func fileIOAndMetadataLatency() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let location = root.appendingPathComponent("Store")
        let store = try HistoryStore(location: location)
        let id = insertedID(try await store.ingest(fixture("metadata latency sentinel"), at: now))
        try #require(!id.isEmpty)
        let fileBytes = Data(repeating: 0xac, count: Int(fileSize))
        let image = ClipboardPayload([.init([.init(SupportedType.png, Data(repeating: 0x39, count: Int(50 * MiB)))])])
        let imageID = insertedID(try await store.ingest(.init(payload: image), at: now))
        try #require(!imageID.isEmpty)

        var fileSamples: [Double] = [], duplicateSamples: [Double] = []
        for round in 1...5 {
            let source = root.appendingPathComponent("cache-\(round).bin")
            try fileBytes.write(to: source)
            let snapshot = file(source)
            let (entered, signal) = AsyncStream<Void>.makeStream()
            await store.setBeforeFileCopyRead { _ in signal.yield(); signal.finish() }
            let copy = Task {
                defer { signal.finish() }
                return try await store.ingest(snapshot, at: now)
            }
            fileSamples += try await measure("file-copy", round: round, store: store, id: id, entered: entered)
            let fileID = insertedID(try await copy.value)
            await store.setBeforeFileCopyRead(nil)
            try #require(!fileID.isEmpty)
            let access = try await store.exportAccess(id: fileID)
            #expect(try access.savedFileData(index: 0) == fileBytes)

            let (hashing, hashSignal) = AsyncStream<Void>.makeStream()
            await store.setBeforeLargeIngestFingerprint { hashSignal.yield(); hashSignal.finish() }
            let duplicate = Task {
                defer { hashSignal.finish() }
                return try await store.ingest(.init(payload: image), at: now)
            }
            duplicateSamples += try await measure("duplicate", round: round, store: store, id: id, entered: hashing)
            #expect(try await duplicate.value == .deduplicated(imageID))
            await store.setBeforeLargeIngestFingerprint(nil)
        }
        let exact = root.appendingPathComponent("exact-50MiB.bin")
        try Data(repeating: 0x5d, count: Int(50 * MiB)).write(to: exact)
        let exactID = insertedID(try await store.ingest(file(exact), at: now))
        try #require(!exactID.isEmpty)
        #expect(try await store.detail(id: exactID, at: now).savedFileCopyIndexes.isEmpty)
        #expect(try await store.loadPayload(id: exactID, at: now).fileURLs == [exact])

        let exports = location.appendingPathComponent("Exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        let filler = exports.appendingPathComponent("quota")
        try Data().write(to: filler)
        let quota = try await store.settings().quotaBytes
        let used = try await store.usage().measuredTotal
        let fillerSize = quota - used + MiB
        try #require(fillerSize > 0)
        let handle = try FileHandle(forWritingTo: filler)
        try handle.truncate(atOffset: UInt64(fillerSize))
        var fullSamples: [Double] = [], invalidatedSamples: [Double] = []
        for round in 1...5 {
            let reopened = try HistoryStore(location: location)
            #expect(try await reopened.usage().measuredTotal >= quota)
            fullSamples += try await measureCapacity("full-first", round: round, store: reopened, id: id)
            let previews = await reopened.captureCapacityPreviewCount
            #expect(previews == 1)
            try handle.truncate(atOffset: UInt64(fillerSize + Int64(round) * MiB))
            invalidatedSamples += try await measureCapacity("full-invalidated", round: round, store: reopened, id: id)
            #expect(await reopened.captureCapacityPreviewCount == previews + 1)
        }
        try handle.close()
        try FileManager.default.removeItem(at: filler)
        for (label, samples) in [("file-copy", fileSamples), ("duplicate", duplicateSamples),
                                 ("full-first", fullSamples), ("full-invalidated", invalidatedSamples)] {
            #expect(samples.count == 500)
            printSummary(label, round: 0, samples: samples)
            #expect(percentile95(samples) < 100, "\(label) metadata P95 in milliseconds")
        }

        let (entered, signal) = AsyncStream<Void>.makeStream()
        await store.setBeforeFileCopyRead { _ in
            signal.yield(); signal.finish()
            let never = DispatchSemaphore(value: 0)
            _ = never.wait(timeout: .now() + .seconds(5))
        }
        let slowSource = root.appendingPathComponent("slow.bin")
        try Data([0x29]).write(to: slowSource)
        let slow = Task {
            defer { signal.finish() }
            return try await store.ingest(file(slowSource), at: now)
        }
        let slowSamples = try await measure("slow-volume-5s", round: 1, store: store, id: id, entered: entered)
        #expect(percentile95(slowSamples) < 200)
        let slowID = insertedID(try await slow.value)
        #expect(try await store.exportAccess(id: slowID).savedFileData(index: 0) == Data([0x29]))
        let records = try SQLiteConnection(location.appendingPathComponent("History/history.sqlite"), readonly: true)
        defer { try? records.close() }
        #expect(try records.scalarInt("SELECT COUNT(*) FROM clips") == 9)
        #expect(try records.scalarInt("SELECT COUNT(*) FROM file_copies") == 6)
    }

    private func file(_ url: URL) -> ClipboardSnapshot {
        .init(payload: .init([.init([.init(SupportedType.fileURL, Data(url.absoluteString.utf8))])]))
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func measureCapacity(_ label: String, round: Int, store: HistoryStore, id: ClipID) async throws -> [Double] {
        let (entered, signal) = AsyncStream<Void>.makeStream()
        async let capacity = checkCapacity(store, signal: signal)
        let samples = try await measure(label, round: round, store: store, id: id, entered: entered)
        let allowed = try await capacity
        #expect(allowed)
        return samples
    }

    private func checkCapacity(_ store: isolated HistoryStore, signal: AsyncStream<Void>.Continuation) throws -> Bool {
        signal.yield(); signal.finish()
        return try store.canCapture()
    }

    private func measure(_ label: String, round: Int, store: HistoryStore, id: ClipID,
                         entered: AsyncStream<Void>) async throws -> [Double] {
        var iterator = entered.makeAsyncIterator()
        try #require(await iterator.next() != nil)
        let samples = try await withThrowingTaskGroup(of: Double.self, returning: [Double].self) { group in
            for _ in 0..<100 {
                group.addTask {
                    let start = ContinuousClock.now
                    let metadata = try await store.metadata(id: id, at: now)
                    #expect(metadata.summary.id == id)
                    let elapsed = start.duration(to: .now).components
                    return Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
                }
            }
            var samples: [Double] = []
            for try await sample in group { samples.append(sample) }
            return samples
        }
        printSummary(label, round: round, samples: samples)
        return samples
    }

    private func percentile95(_ samples: [Double]) -> Double {
        samples.sorted()[Int(ceil(Double(samples.count) * 0.95)) - 1]
    }

    private func printSummary(_ label: String, round: Int, samples: [Double]) {
        let sorted = samples.sorted()
        print("P2-13 \(label) round=\(round) n=\(samples.count) p50=\(sorted[sorted.count / 2]) p95=\(percentile95(samples)) max=\(sorted.last!) metadata-ms")
    }
}
#endif
