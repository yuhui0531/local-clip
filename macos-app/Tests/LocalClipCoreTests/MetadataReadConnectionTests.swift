import Darwin
import Foundation
import Testing
@testable import LocalClipCore

struct MetadataReadConnectionTests {
    private let readValue = "SELECT value FROM fixture"

    @Test func cardReadsObserveDeletionAndDoNotReuseOldText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = TestClock(), store = try HistoryStore(location: root, clock: clock)
        let first = insertedID(try await store.ingest(fixture("旧文"), at: clock.now()))
        let second = insertedID(try await store.ingest(fixture("另一条"), at: clock.now()))
        #expect(try await store.metadata(id: first, at: clock.now()).hasTextRepresentations)
        #expect(try await store.textCharacterCount(id: first, at: clock.now()) == 2)
        #expect(try await store.canCopyAsText([first, second], at: clock.now()))
        let preview = try await store.preview(.delete([first]))
        _ = try await store.apply(preview.token)
        #expect(try await !store.canCopyAsText([first, second], at: clock.now()))
        #expect(try await store.canCopyAsText([second], at: clock.now()))
        await #expect(throws: StoreError.notFound) { _ = try await store.metadata(id: first, at: clock.now()) }
        await #expect(throws: StoreError.notFound) { _ = try await store.textCharacterCount(id: first, at: clock.now()) }
        #expect(try await store.textCharacterCount(id: second, at: clock.now()) == 3)
    }

    @Test func onlyPreviewCountsCandidateRows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let strategy = try makeStore(root)
        try strategy.commit(quota: 64 * MiB) { db in
            try db.exec("CREATE TABLE clips(id INTEGER PRIMARY KEY); INSERT INTO clips VALUES(1),(2)")
        }
        #expect(strategy.lastPreviewClipCount == 0)
        try strategy.commit(quota: 64 * MiB, dryRun: true) { db in
            try db.exec("DELETE FROM clips WHERE id=1")
        }
        #expect(strategy.lastPreviewClipCount == 1)
        #expect(try strategy.readMetadata { try $0.scalarInt("SELECT COUNT(*) FROM clips") } == 2)
    }

    @Test func reuseProbeDoesNotSpendAnotherBusyTimeout() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let strategy = try makeStore(root)
        let reader = try SQLiteConnection(strategy.databaseURL, readonly: true)
        let version = try reader.probeMetadataVersion(configuring: true)
        let writer = try SQLiteConnection(strategy.databaseURL)
        try writer.exec("BEGIN EXCLUSIVE")
        defer { try? writer.close() }
        let start = ContinuousClock.now
        #expect(throws: StoreError.ioFailure) { try reader.probeMetadataVersion() }
        #expect(start.duration(to: .now) < .seconds(1))
        try writer.exec("ROLLBACK")
        #expect(try reader.scalarInt("PRAGMA busy_timeout") == 3000)
        #expect(try reader.probeMetadataVersion() == version)
    }

    private func makeStore(_ root: URL) throws -> CommitStrategy {
        let strategy = try CommitStrategy(root: root)
        try strategy.initialize { db in
            try db.exec("CREATE TABLE fixture(value TEXT); INSERT INTO fixture VALUES('marker-original')")
        }
        return strategy
    }

    @Test func reuseReadsCommittedRowsAndLeavesNoReaderLock() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let strategy = try makeStore(root)
        var firstConnection: SQLiteConnection?
        try strategy.readMetadata { db throws -> Void in
            firstConnection = db
            #expect(try db.scalarText(readValue) == "marker-original")
            #expect(try db.scalarInt("PRAGMA query_only") == 1)
            #expect(try db.scalarInt("PRAGMA mmap_size") == 0)
        }
        try strategy.readMetadata { db throws -> Void in
            #expect(db === firstConnection)
            #expect(try db.scalarText(readValue) == "marker-original")
        }
        try strategy.commit(quota: .max) { try $0.exec("UPDATE fixture SET value='committed'") }
        try strategy.readMetadata { db throws -> Void in
            #expect(db === firstConnection)
            #expect(try db.scalarText(readValue) == "committed")
        }
        let external = try SQLiteConnection(strategy.databaseURL)
        try external.exec("UPDATE fixture SET value='external'")
        try external.close()
        try strategy.readMetadata { db throws -> Void in
            #expect(db === firstConnection)
            #expect(try db.scalarText(readValue) == "external")
        }
        try strategy.commit(quota: .max, dryRun: true) { try $0.exec("UPDATE fixture SET value='rolled back'") }
        #expect(try strategy.readMetadata { try $0.scalarText(readValue) } == "external")
    }

    @Test func rawEditsAndAtomicReplacementReopenTheReader() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let strategy = try makeStore(root)
        var firstConnection: SQLiteConnection?
        try strategy.readMetadata { db throws -> Void in
            firstConnection = db
            #expect(try db.scalarText(readValue) == "marker-original")
        }

        // 保留 inode 和 SQLite 页头，只覆盖元数据页中的等长值。
        let database = try Data(contentsOf: strategy.databaseURL)
        let marker = try #require(database.range(of: Data("marker-original".utf8)))
        let writer = try FileHandle(forWritingTo: strategy.databaseURL)
        try writer.seek(toOffset: UInt64(marker.lowerBound))
        try writer.write(contentsOf: Data("marker-replaced".utf8))
        try writer.close()
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: strategy.databaseURL.path)

        var secondConnection: SQLiteConnection?
        try strategy.readMetadata { db throws -> Void in
            secondConnection = db
            #expect(db !== firstConnection)
            #expect(try db.scalarText(readValue) == "marker-replaced")
        }
        let replacement = try makeStore(root.appendingPathComponent("Replacement"))
        try replacement.commit(quota: .max) { try $0.exec("UPDATE fixture SET value='new file'") }
        #expect(secondConnection?.mainFileStillAtPath == true)
        try #require(Darwin.rename(replacement.databaseURL.path, strategy.databaseURL.path) == 0)
        #expect(secondConnection?.mainFileStillAtPath == false)
        try strategy.readMetadata { db throws -> Void in
            #expect(db !== secondConnection)
            #expect(try db.scalarText(readValue) == "new file")
        }

        try Data(repeating: 0, count: 4096).write(to: strategy.databaseURL, options: .atomic)
        #expect(throws: StoreError.corruptPayload) { try strategy.readMetadata { try $0.scalarText(readValue) } }
    }

    @Test func handoffAndJournalDiscardReaderWhileOrdinaryReadsKeepTempTables() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let strategy = try makeStore(root)
        weak var cachedConnection: SQLiteConnection?
        try strategy.readMetadata { cachedConnection = $0 }
        #expect(cachedConnection != nil)

        strategy.pausedForHandoff = true
        #expect(cachedConnection == nil)
        #expect(throws: StoreError.ioFailure) { try strategy.readMetadata { try $0.scalarText(readValue) } }
        strategy.pausedForHandoff = false
        try strategy.readMetadata { cachedConnection = $0 }
        let journal = URL(fileURLWithPath: strategy.databaseURL.path + "-journal")
        try Data().write(to: journal)
        try strategy.readMetadata { db throws -> Void in
            #expect(cachedConnection == nil)
            #expect(try db.scalarText(readValue) == "marker-original")
            #expect(try db.scalarInt("PRAGMA query_only") == 1)
        }
        try strategy.read { db in
            try db.exec("CREATE TEMP TABLE ordinary(value TEXT); INSERT INTO ordinary VALUES('temporary')")
            #expect(try db.scalarText("SELECT value FROM ordinary") == "temporary")
        }
        if FileManager.default.fileExists(atPath: journal.path) { try FileManager.default.removeItem(at: journal) }
        try strategy.readMetadata { db throws -> Void in
            #expect(throws: StoreError.ioFailure) { try db.exec("UPDATE fixture SET value='changed'") }
            #expect(throws: StoreError.ioFailure) { try db.exec("CREATE TEMP TABLE denied(value TEXT)") }
            try db.exec("BEGIN")
            cachedConnection = db
            #expect(try db.scalarText(readValue) == "marker-original")
        }
        #expect(cachedConnection == nil)
        try strategy.commit(quota: .max) { try $0.exec("UPDATE fixture SET value='writer proceeded'") }
        #expect(try strategy.readMetadata { try $0.scalarText(readValue) } == "writer proceeded")
    }

    @Test func permissionChangesAreCheckedEvenWithAnOpenReader() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let strategy = try makeStore(root)
        weak var cachedConnection: SQLiteConnection?
        try strategy.readMetadata { cachedConnection = $0 }
        #expect(cachedConnection != nil)

        let path = strategy.databaseURL.path
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path) }
        #expect(try strategy.readMetadata { try $0.scalarText(readValue) } == "marker-original")
        #expect(cachedConnection == nil)

        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        if access(path, R_OK) != 0 {
            #expect(throws: StoreError.ioFailure) { try strategy.readMetadata { try $0.scalarText(readValue) } }
        }
    }
}
