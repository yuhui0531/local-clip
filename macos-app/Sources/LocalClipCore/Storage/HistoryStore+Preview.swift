// 快速切换只保留项目索引，按显示顺序读取当前项。预览不恢复文件，也不改变原始输出。
import Foundation

public struct ClipPreviewIndex: Sendable {
    public let metadata: ClipMetadata
    public let types: [[String]]
    public let savedFileCopyIndexes: Set<Int>
    fileprivate let digests: [[String]]
}

extension HistoryStore {
    /// 不读图片或文件副本。保留同一类型在不同项中的顺序和摘要。
    public func previewIndex(id: ClipID, at: Instant) throws -> ClipPreviewIndex {
        let metadata = try metadata(id: id, at: at)
        guard metadata.summary.outputFingerprint != nil else { throw StoreError.corruptPayload }
        return try strategy.read { db in
            let rows = try db.rows("""
                SELECT i.itemIndex, r.type, r.blobDigest
                FROM items i LEFT JOIN representations r ON i.clipID=r.clipID AND i.itemIndex=r.itemIndex
                WHERE i.clipID=? ORDER BY i.itemIndex, r.type
                """, [.text(id)])
            let groups = Dictionary(grouping: rows) { Int($0.int("itemIndex")) }
            guard (1...32).contains(groups.count) else { throw StoreError.corruptPayload }
            var types: [[String]] = [], digests: [[String]] = []
            for index in 0..<groups.count {
                try Task.checkCancellation()
                guard let values = groups[index], values.allSatisfy({ SupportedType.all.contains($0.text("type")) })
                else { throw StoreError.corruptPayload }
                types.append(values.map { $0.text("type") })
                digests.append(values.map { $0.text("blobDigest") })
            }
            let copies = try db.rows("SELECT itemIndex FROM file_copies WHERE clipID=?", [.text(id)])
            return ClipPreviewIndex(metadata: metadata, types: types,
                                    savedFileCopyIndexes: Set(copies.map { Int($0.int("itemIndex")) }), digests: digests)
        }
    }

    /// 翻页时重新检查可见性和记录身份，逐个核对当前项的字节数与索引摘要。
    public func previewItem(_ index: ClipPreviewIndex, item: Int, at: Instant) throws -> PasteboardItemValue {
        let summary = index.metadata.summary
        guard index.types.indices.contains(item),
              try !settings().hideContents,
              try metadata(id: summary.id, at: at).summary.outputFingerprint == summary.outputFingerprint
        else { throw StoreError.stalePreview }
        return try strategy.read { db in
            let bindings: [SQLValue] = [.text(summary.id), .integer(Int64(item))]
            var representations: [Representation] = []
            for (type, digest) in zip(index.types[item], index.digests[item]) {
                try Task.checkCancellation()
                guard let row = try db.rows("""
                    SELECT byteCount, payload FROM representations JOIN blobs ON digest=blobDigest
                    WHERE clipID=? AND itemIndex=? AND type=? AND blobDigest=?
                    """, bindings + [.text(type), .text(digest)]).first else { throw StoreError.corruptPayload }
                let value = try VerifiedExportPayload(row.data("payload"), expectedDigest: digest, expectedByteCount: row.int("byteCount"))
                representations.append(.init(type, value.data))
            }
            try Task.checkCancellation()
            let text = try db.scalarText("SELECT plainText FROM text_content WHERE clipID=? AND itemIndex=?", bindings)
            let plain = BasicTextDecoder.indexedText(text, containsHTML: index.types[item].contains(SupportedType.html))
                ?? BasicTextDecoder.preferredText(in: .init(representations), using: extractor)
            return PasteboardItemValue(representations, plainText: plain)
        }
    }
}
