// 在隔离库逐次验证正文、旧索引和图片文字的搜索结果，by AI.Coding。
import Foundation
import Testing
@testable import LocalClipCore

#if DEBUG
struct SearchContinuityTests {
    private struct Source {
        let id: ClipID
        let text: String
        let bytes: Data
        let ocr: Bool

        init(_ id: ClipID, _ text: String, ocr: Bool = false) {
            self.id = id; self.text = text; bytes = Data(text.utf8); self.ocr = ocr
        }

        /// 固定输入只含 ASCII 和单码点中文。从原始字节先找命中，再按字素取窗口，不调用生产排名和片段代码。
        func expected(_ term: String) -> (ClipID, String, Bool)? {
            guard let match = bytes.range(of: Data(term.utf8)) else { return nil }
            let prefix = String(decoding: bytes[..<match.lowerBound].suffix(140), as: UTF8.self)
            let suffix = String(decoding: bytes[match.upperBound...].prefix(320), as: UTF8.self)
            let left = (prefix.count > 35 ? "…" : "") + String(prefix.suffix(35))
            let right = String(suffix.prefix(79)) + (suffix.count > 79 ? "…" : "")
            return (id, left + term + right, ocr)
        }
    }

    /// 均固定首个命中处于中段，长词只差末字节，避免把边缘缓存命中当作一般性能。
    private func term(_ mode: String, _ index: Int) -> String {
        let code = String(format: "%03d", index)
        switch mode {
        case "zh": return "中文稠密\(code)结束"
        case "128", "129": return "~\(code)~" + String(repeating: "w", count: mode == "128" ? 123 : 124)
        case "ocr": return "#识别\(code)#"
        default: return "|term\(code)|"
        }
    }

    private func sample(_ row: Int) -> String {
        var state = UInt32(7949 + row)
        let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyz".utf8)
        func randomText(_ size: Int) -> String {
            var buffer: [UInt8] = []
            buffer.reserveCapacity(size)
            for _ in 0..<size {
                state = state &* 1_664_525 &+ 1_013_904_223
                buffer.append(alphabet[Int(state >> 16) % alphabet.count])
            }
            return String(decoding: buffer, as: UTF8.self)
        }
        let middle = (0..<100).map { index in
            (index + row) % 7 == 0 ? " " : term("mixed", index) + term("zh", index) + term("129", index)
        }.joined()
        return randomText(40_960) + middle + randomText(40_960)
    }

    /// 原始语料按采集倒序排列。测试文字均不出现在来源或标题，没有前缀和整串相等的特例。
    private func measure(_ mode: String, at root: URL, store: HistoryStore, sources: [Source],
                         iterations: Int, allowChanges: Bool = false) async throws {
        let initial = await store.searchRepairInvalidations
        var queryTimes: [Double] = [], openings: [Double] = []
        var badOrder = 0, badTotal = 0, badContext = 0, missingOCR = 0, checked = 0, retries = 0
        for i in 0..<iterations {
            let needle = term(mode, mode == "hot" ? 23 : i % 100)
            let expected = sources.reversed().compactMap { $0.expected(needle) }
            var request = SearchRequest(needle); request.countTotal = true
            let reader: HistoryStore
            if mode == "reopen" {
                let begin = DispatchTime.now().uptimeNanoseconds
                reader = try HistoryStore(location: root)
                openings.append(elapsed(begin))
            } else { reader = store }
            let start = DispatchTime.now().uptimeNanoseconds
            let page: SearchPage
            do { page = try await reader.search(request) }
            catch is SearchSnapshotChanged where allowChanges {
                queryTimes.append(elapsed(start)); retries += 1; continue
            }
            queryTimes.append(elapsed(start))
            if page.items.map(\.id) != expected.map({ $0.0 }) { badOrder += 1 }
            if page.total != expected.count || page.next != nil { badTotal += 1 }
            for (item, oracle) in zip(page.items, expected) {
                checked += 1
                if oracle.2 {
                    if !item.context.contains(needle) { missingOCR += 1 }
                    // OCR 只参与检索。没有原始文字的图片应沿用图片摘要，不能把索引文本当作正文。
                    if item.context != item.preview || item.context.contains(needle) { badContext += 1 }
                }
                else if item.context != oracle.1 { badContext += 1 }
            }
        }
        let invalidations = await store.searchRepairInvalidations - initial
        let extra = openings.isEmpty ? "" : " openP95Ms=\(p(openings, 95))"
        print("SEARCH_AUDIT mode=\(mode) requests=\(iterations) matched=\(checked) orderDiff=\(badOrder) totalDiff=\(badTotal) contextDiff=\(badContext) ocrFallback=\(missingOCR) discarded=\(invalidations) retryable=\(retries) firstMs=\(queryTimes[0]) p50Ms=\(p(queryTimes, 50)) p95Ms=\(p(queryTimes, 95)) maxMs=\(p(queryTimes, 100))\(extra)")
        #expect(badOrder == 0 && badTotal == 0 && badContext == 0)
        #expect(checked > 0 || (allowChanges && retries == iterations))
    }

    private func elapsed(_ start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }
    private func p(_ values: [Double], _ rank: Int) -> Double { values.sorted()[(values.count * rank + 99) / 100 - 1] }

    /// 只在显式性能分组运行。测试库及写入都使用合成数据，不读取现有历史。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_SEARCH_CONTINUITY"] == "1"))
    func verifyFullContextsWhileWriting() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = SystemClock().now(), store = try HistoryStore(location: root)
        var sources: [Source] = []
        let repeats = 100
        for row in 0..<12 {
            let text = sample(row)
            let id = insertedID(try await store.ingest(fixture(text), at: now + Int64(row)))
            try #require(!id.isEmpty)
            sources.append(Source(id, text))
        }
        let db = try SQLiteConnection(root.appendingPathComponent("History/history.sqlite"))
        defer { try? db.close() }
        try db.configure()
        try #require(try db.scalarInt("SELECT COUNT(*) FROM long_text_index") == 12)
        for mode in ["mixed", "zh", "128", "129", "hot", "reopen"] {
            try await measure(mode, at: root, store: store, sources: sources, iterations: repeats)
        }

        let htmlText = sample(12)
        let html = PasteboardItemValue([.init(SupportedType.html, Data(("<p>" + htmlText + "</p>").utf8))])
        let htmlID = insertedID(try await store.ingest(.init(payload: .init([html])), at: now + 12))
        try #require(!htmlID.isEmpty)
        sources.append(Source(htmlID, htmlText))
        try db.run("UPDATE text_content SET plainText='stale', normalizedText='stale' WHERE clipID=?", [.text(htmlID)])
        try db.run("DELETE FROM long_text_index WHERE clipID=?", [.text(htmlID)])
        let reader = try HistoryStore(location: root)
        try await measure("legacyHTML", at: root, store: reader, sources: sources, iterations: repeats)
        let image = Data(repeating: 47, count: 256)
        let picture = PasteboardItemValue([.init(SupportedType.png, image)])
        let imageID = insertedID(try await reader.ingest(.init(payload: .init([picture])), at: now + 13))
        var settings = try await reader.settings()
        settings.imageTextSearchSince = 1
        let preferences = try await reader.updateCaptureSettings(settings)
        let ocr = (0..<100).map { term("ocr", $0) }.joined()
        try #require(try await reader.saveImageText(.init(clipID: imageID, itemIndex: 0), digest: ContentFingerprint.hash(image), text: ocr))
        sources.append(Source(imageID, ocr, ocr: true))
        try await measure("ocr", at: root, store: reader, sources: sources, iterations: repeats)
        // 刻意保留缺行与部分补建状态。真正的 50 ms 节奏另开任务，统计实际完成写入数和相邻间隔。
        try db.exec("DELETE FROM text_content WHERE clipID IN (SELECT clipID FROM text_content ORDER BY clipID LIMIT 10)")
        _ = try await reader.rebuildSearchIndex(limit: 2)
        let missing = try db.scalarInt("SELECT COUNT(*) FROM clips c WHERE kind='text' AND NOT EXISTS(SELECT 1 FROM text_content t WHERE c.id=t.clipID)")
        try #require(missing > 0)
        let partial = try HistoryStore(location: root)
        try await measure("partial", at: root, store: partial, sources: sources, iterations: repeats)
        let writer = Task {
            var stamps: [UInt64] = []
            while !Task.isCancelled && stamps.count < 2000 {
                var fresh = fixture("writer-control-\(stamps.count)")
                fresh.policyRevision = preferences.revision
                let requested = ContinuousClock.now
                do {
                    let result = try await partial.ingest(fresh, at: SystemClock().now())
                    guard case .inserted = result else { throw StoreError.ioFailure }
                } catch is CancellationError where Task.isCancelled { break }
                stamps.append(DispatchTime.now().uptimeNanoseconds)
                do { try await Task.sleep(until: requested + .milliseconds(50), clock: .continuous) } catch { break }
            }
            return stamps
        }
        defer { writer.cancel() }
        try await measure("writing", at: root, store: partial, sources: sources, iterations: repeats, allowChanges: true)
        writer.cancel()
        let stamps = try await writer.value
        let gaps = zip(stamps.dropFirst(), stamps).map { Double($0.0 - $0.1) / 1_000_000 }
        try #require(!gaps.isEmpty)
        print("SEARCH_AUDIT writes=\(stamps.count) initiallyMissing=\(missing) intervalP50Ms=\(p(gaps, 50)) intervalP95Ms=\(p(gaps, 95))")
        try await measure("quiescent", at: root, store: partial, sources: sources, iterations: 10)
        let canceled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await partial.search(.init("cancel-check"))
        }
        await #expect(throws: CancellationError.self) { try await canceled.value }
    }
}
#endif
