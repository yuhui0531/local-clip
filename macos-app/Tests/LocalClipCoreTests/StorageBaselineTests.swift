// 合成库仅用于测量，夹具构造与清理不计入样本，by AI.Coding。
import Foundation
import Testing
@testable import LocalClipCore

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_STORAGE_BASELINE"] == "1"))
struct StorageBaselineTests {
    private let now = SystemClock().now()

    @Test func metadataDuringStorageOperations() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let location = root.appendingPathComponent("Store")
        let database = try seed(location, count: 13, bytes: Int(20 * MiB), text: false)
        let store = try HistoryStore(location: location)
        let image = ClipboardSnapshot(payload: .init([.init([.init(SupportedType.png, Data(repeating: 170, count: Int(50 * MiB)))])]))
        let id = insertedID(try await store.ingest(image, at: now))
        try #require(!id.isEmpty)
        try await measureQueue("duplicate-50MiB", store: store) { store in
            let result = try await store.ingest(.init(payload: image.payload), at: image.capturedAt)
            #expect(result == .deduplicated(id))
        }

        let source = root.appendingPathComponent("synthetic.bin")
        let file = ClipboardSnapshot(payload: .init([.init([.init(SupportedType.fileURL, Data(source.absoluteString.utf8))])]))
        try Data(repeating: 171, count: Int(50 * MiB) - 4096).write(to: source)
        try await measureQueue("file-copy-50MiB", store: store) { store in
            let fileID = insertedID(try await store.ingest(file, at: file.capturedAt))
            try #require(!fileID.isEmpty)
        }
        let check = try SQLiteConnection(database, readonly: true)
        #expect(try check.scalarInt("SELECT MAX(byteCount) FROM file_copies") == 50 * MiB - 4096)
        try check.close()

        // 临时占用填到上限，确保实际进入 canCapture 的回滚预演，by AI.Coding。
        let exports = location.appendingPathComponent("Exports")
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        let filler = exports.appendingPathComponent("filler")
        try Data().write(to: filler)
        let handle = try FileHandle(forWritingTo: filler)
        let quota = try await store.settings().quotaBytes
        let before = try await store.usage().measuredTotal
        try handle.truncate(atOffset: UInt64(quota - before + MiB))
        try handle.close()
        #expect(try await store.usage().measuredTotal >= quota)
        for phase in ["first", "cached", "invalidated"] {
            // 改变临时占用但仍超额，单独测量缓存失效后的首次重算，by AI.Coding。
            if phase == "invalidated" {
                let resized = try FileHandle(forWritingTo: filler)
                defer { try? resized.close() }
                try resized.truncate(atOffset: UInt64(quota - before + 2 * MiB))
            }
            try await measureQueue("canCapture-at-quota-\(phase)", store: store) { store in
                let canCapture = try store.canCapture()
                #expect(canCapture)
            }
        }
        try FileManager.default.removeItem(at: filler)

        let integrityRoot = root.appendingPathComponent("Integrity")
        _ = try seed(integrityRoot, count: 13, bytes: Int(20 * MiB), text: false)
        let integrityStore = try HistoryStore(location: integrityRoot)
        try await measureQueue("integrityCheck-260MiB", store: integrityStore) { store in
            let valid = try store.integrityCheck()
            #expect(valid)
        }
    }

    @Test(arguments: [false, true]) func literalPaging(longText: Bool) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let count = longText ? 1000 : 50_000
        _ = try seed(root, count: count, bytes: longText ? Int(MiB) : 96, text: true)
        let store = try HistoryStore(location: root)
        var samples: [Double] = []
        for index in 0..<10 {
            var request = SearchRequest("needle-\(index):", pageSize: 50)
            request.countTotal = true
            request.offset = index.isMultiple(of: 2) ? 0 : count / 10 - 50
            let start = ContinuousClock.now
            let page = try await store.search(request)
            samples.append(milliseconds(since: start))
            #expect(page.total == count / 10 && page.items.count == 50)
        }
        printSamples("M4 rows=\(count)", samples)
        if longText {
            print("M4 initial rows=\(count) ms=\(samples[0])")
            printSamples("M4 same-leading-byte rows=\(count)", Array(samples.dropFirst()))
        }
    }

    /// 每个词都重新打开存储，排除进程内候选、首页和片段缓存。保留系统文件缓存。
    @Test func uncachedLongTextQueries() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let count = 1000
        _ = try seed(root, count: count, bytes: Int(MiB), text: true, includeTail: true)
        let recent = Array((0..<count).reversed())
        let queries: [(String, [(String, [Int])])] = [
            ("different", [("needle-0:", recent.filter { $0 % 10 == 0 }),
                           ("eedle-1:", recent.filter { $0 % 10 == 1 }),
                           ("dle-2:", recent.filter { $0 % 10 == 2 }),
                           ("le-3:", recent.filter { $0 % 10 == 3 })]),
            ("miss", [("absent", []), ("needle-12:", []), ("tail-1001!", [])]),
            ("dense", [("xxxx", recent), ("x|tail-216!", [216]), ("xxx|absent", [])]),
            ("tail", [("tail-0!", [0]), ("tail-999!", [999]), ("|tail-", recent)])
        ]
        for (label, cases) in queries {
            var samples: [Double] = []
            for (index, pair) in cases.enumerated() {
                let (term, expected) = pair
                let store = try HistoryStore(location: root)
                var request = SearchRequest(term, pageSize: 50)
                request.countTotal = true
                request.offset = index.isMultiple(of: 2) ? 0 : max(0, expected.count - 50)
                let start = ContinuousClock.now
                let page = try await store.search(request)
                samples.append(milliseconds(since: start))
                let ids = expected.dropFirst(request.offset).prefix(50).map { "baseline-\($0)" }
                #expect(page.total == expected.count, "查询词 \(term)")
                #expect(page.items.map(\.id) == ids, "查询词 \(term)")
                #expect(page.items.allSatisfy { $0.context.contains(term) }, "查询词 \(term)")
            }
            printSamples("M4 uncached-\(label) rows=\(count)", samples)
        }
    }

    /// 同库只切换长文索引。每对查询交替先后顺序，建表、回收和重开均不计时。
    @Test(arguments: [1, 17, 64])
    func mixedShortTextQueries(longCount: Int) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let count = 50_000
        let url = try seed(root, count: count, bytes: 96, text: true)
        let writer = try HistoryStore(location: root)
        var longRows: [(id: ClipID, body: String)] = []
        for index in 0..<longCount {
            let body = "fixture-long needle-0: " + String(repeating: "x", count: 70 * 1024) + String(index)
            let id = insertedID(try await writer.ingest(fixture(body), at: now + Int64(count + index)))
            try #require(!id.isEmpty)
            longRows.append((id, body))
        }
        let db = try SQLiteConnection(url)
        defer { try? db.close() }
        try db.configure()
        try #require(try db.scalarInt("SELECT COUNT(*) FROM long_text_index") == Int64(longCount))
        var indexed: [Double] = [], full: [Double] = []
        for digit in 0..<10 {
            // 每条短文恰有一处「末位数字加冒号」，长文只在第一对命中。
            let term = "\(digit):"
            var ids = stride(from: count - 10 + digit, through: digit, by: -10).map { "baseline-\($0)" }
            if digit == 0 { ids.insert(contentsOf: longRows.reversed().map(\.id), at: 0) }
            var request = SearchRequest(term, pageSize: 50)
            request.countTotal = true
            request.offset = digit.isMultiple(of: 2) ? 0 : ids.count - 50
            var first: SearchPage?
            for enabled in [digit.isMultiple(of: 2), !digit.isMultiple(of: 2)] {
                if try LongTextIndex.exists(db) != enabled {
                    try db.exec("BEGIN IMMEDIATE")
                    if enabled {
                        for row in longRows {
                            try LongTextIndex.store(db, id: row.id, plain: row.body, normalized: row.body)
                        }
                    } else { try LongTextIndex.reclaim(db) }
                    try db.exec("COMMIT")
                }
                let reader = try HistoryStore(location: root)
                let start = ContinuousClock.now
                let page = try await reader.search(request)
                let elapsed = milliseconds(since: start)
                if enabled { indexed.append(elapsed) } else { full.append(elapsed) }
                #expect(page.total == ids.count)
                #expect(page.items.map(\.id) == Array(ids.dropFirst(request.offset).prefix(50)))
                #expect(page.items.allSatisfy { $0.context.contains(term) })
                if let first { #expect(page.items == first.items) }
                first = page
            }
        }
        printSamples("M4 mixed-short-index rows=\(count + longCount)", indexed)
        printSamples("M4 mixed-short-full rows=\(count + longCount)", full)
    }

    /// 同一组长文分别以纯文本和纯文本附带 HTML 采集，逐词重开，包含首次索引检查。
    @Test func mixedHTMLFirstQueries() async throws {
        let filler = String(repeating: "x", count: 512 * 1024)
        for html in [false, true] {
            let root = try temporaryRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let writer = try HistoryStore(location: root)
            var ids: [ClipID] = []
            for index in 0..<16 {
                let body = "start-\(index)! " + filler + " tail-\(index)!"
                var representations = [Representation(SupportedType.string, Data(body.utf8))]
                if html {
                    let markup = "<div title=\"attribute-only > hidden\">\(body)</div>"
                    representations.append(.init(SupportedType.html, Data(markup.utf8)))
                }
                let snapshot = ClipboardSnapshot(payload: .init([.init(representations)]))
                let id = insertedID(try await writer.ingest(snapshot, at: now + Int64(index)))
                try #require(!id.isEmpty)
                ids.append(id)
            }
            let cases: [(String, [ClipID])] = [
                ("start-1!", [ids[1]]), ("tail-3!", [ids[3]]), ("attribute-only", []),
                ("hidden", []), (" tail-", Array(ids.reversed()))
            ]
            var samples: [Double] = []
            for (term, expected) in cases {
                let reader = try HistoryStore(location: root)
                var request = SearchRequest(term)
                request.countTotal = true
                let start = ContinuousClock.now
                let page = try await reader.search(request)
                samples.append(milliseconds(since: start))
                #expect(page.total == expected.count && page.items.map(\.id) == expected)
                #expect(page.items.allSatisfy { $0.context.contains(term) })
            }
            printSamples("M4 mixed-html-\(html ? "both" : "plain") rows=16", samples)
        }
    }

    /// 使用真实采集写入超过 1 MiB 的中文，覆盖稀疏命中、首字节变更、密集匹配与尾部片段。
    @Test func mixedLongTextQueries() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let filler = String(repeating: "中文段落", count: 88_000)
        for index in 0..<16 {
            let text = "start-\(index) " + filler + " 末尾-\(index)!"
            _ = try await store.ingest(fixture(text), at: now + Int64(index))
        }
        for (label, terms) in [("different", ["start-1 ", "末尾-3!", "absent", "段落", "start-8 "]),
                               ("dense", ["中文段落", "中文段落中", "中不存在", "中文段", "中段"]),
                               ("tail", ["末尾-1!", "末尾-2!", "末尾-4!", "末尾-6!", "末尾-8!"])] {
            var samples: [Double] = []
            for term in terms {
                let start = ContinuousClock.now
                let page = try await store.search(.init(term))
                samples.append(milliseconds(since: start))
                let expected = (0..<16).filter { "start-\($0) ".contains(term) || filler.contains(term) || " 末尾-\($0)!".contains(term) }
                #expect(page.items.count == expected.count)
                #expect(page.items.allSatisfy { $0.context.contains(term) })
            }
            printSamples("M4 \(label) rows=16", samples)
        }
    }

    @Test(arguments: [260, 2048]) func openAndRecover(sizeMiB: Int) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let chunk = sizeMiB == 260 ? 20 : 32
        let url = try seed(root, count: sizeMiB / chunk, bytes: Int(Int64(chunk) * MiB), text: false)
        let bytes = try #require(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        var samples: [Double] = []
        for _ in 0..<10 {
            let start = ContinuousClock.now
            let store = try HistoryStore(location: root)
            _ = try await store.recover()
            samples.append(milliseconds(since: start))
        }
        printSamples("M5 size=\(sizeMiB)MiB actualBytes=\(bytes)", samples)
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    // 使用实际 Schema 和有效摘要批量造库，避免逐条同步提交主导夹具构造，by AI.Coding。
    private func seed(_ root: URL, count: Int, bytes: Int, text: Bool, includeTail: Bool = false) throws -> URL {
        var settings = SettingsSnapshot()
        settings.quotaBytes = 4096 * MiB
        _ = try HistoryStore(location: root, initialSettings: settings)
        let database = root.appendingPathComponent("History/history.sqlite")
        let db = try SQLiteConnection(database)
        try db.configure()
        try db.exec("BEGIN IMMEDIATE")
        var indexTime = 0.0
        for index in 0..<count {
            let prefix = "fixture-\(index) needle-\(index % 10): "
            let suffix = includeTail ? "|tail-\(index)!" : ""
            let value = text ? prefix + String(repeating: "x", count: bytes - prefix.utf8.count - suffix.utf8.count) + suffix : ""
            var data = text ? Data(value.utf8) : Data(repeating: 0x5a, count: bytes)
            if !text { data.replaceSubrange(0..<prefix.utf8.count, with: prefix.utf8) }
            let type = text ? SupportedType.string : SupportedType.png
            let payload = ClipboardPayload([.init([.init(type, data)])])
            let digest = ContentFingerprint.hash(data)
            let id = "baseline-\(index)"
            try db.run("INSERT INTO clips(id,contentHash,firstCopiedAtMs,lastCopiedAtMs,copyCount,kind,isFavorite,sourceName,sourceBasis,previewText) VALUES(?,?,?,?,1,?,0,'来源未知','unknown',?)",
                       [.text(id), .text(payload.fingerprint), .integer(now), .integer(now + Int64(index)), .text(payload.kind.rawValue), .text(String(prefix.prefix(180)))])
            try db.run("INSERT INTO items VALUES(?,?,?)", [.text(id), .integer(0), .text("[\"\(type)\"]")])
            try db.run("INSERT INTO blobs VALUES(?,?,?)", [.text(digest), .integer(Int64(bytes)), .blob(data)])
            try db.run("INSERT INTO representations VALUES(?,?,?,?)", [.text(id), .integer(0), .text(type), .text(digest)])
            if text {
                // 合成文本全为小写 ASCII，已经符合检索规范化规则，by AI.Coding。
                try db.run("INSERT INTO text_content VALUES(?,?,?,?)", [.text(id), .integer(0), .text(value), .text(value)])
                // 批量造库使用与正式写入相同的派生索引，耗时单独记录。
                if bytes >= LongTextMatches.minimumSize {
                    let start = ContinuousClock.now
                    try LongTextIndex.store(db, id: id, plain: value, normalized: value)
                    indexTime += milliseconds(since: start)
                }
            }
        }
        if indexTime > 0 { print("M4 index rows=\(count) ms=\(indexTime)") }
        try db.exec("COMMIT")
        try db.close()
        return database
    }

    // 重操作先进入 actor；发出信号后到操作结束之间没有挂起点，by AI.Coding。
    private func run(_ store: isolated HistoryStore, entered: AsyncStream<Void>.Continuation,
                     operation: @Sendable (isolated HistoryStore) async throws -> Void) async throws {
        entered.yield()
        entered.finish()
        try await operation(store)
    }

    private func measureQueue(_ label: String, store: HistoryStore,
                              operation: @escaping @Sendable (isolated HistoryStore) async throws -> Void) async throws {
        let (entered, signal) = AsyncStream<Void>.makeStream()
        async let heavy: Void = run(store, entered: signal, operation: operation)
        for await _ in entered {
            let samples = try await withThrowingTaskGroup(of: Double.self, returning: [Double].self) { group in
                for _ in 0..<100 {
                    group.addTask {
                        let start = ContinuousClock.now
                        _ = try await store.metadata(id: "baseline-0", at: now)
                        return milliseconds(since: start)
                    }
                }
                var result: [Double] = []
                for try await sample in group { result.append(sample) }
                return result
            }
            printSamples("M3 \(label)", samples)
        }
        try await heavy
    }

    private func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
    }

    private func printSamples(_ name: String, _ samples: [Double]) {
        let sorted = samples.sorted()
        let median = (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
        print("\(name) n=\(samples.count) p50=\(median) p95=\(sorted[Int(ceil(Double(samples.count) * 0.95)) - 1]) max=\(sorted.last!) samples=\(samples)")
    }
}
