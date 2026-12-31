// 搜索结果的排名和排序只定义一次，分页、管理器全选与面板 End 使用一致的顺序，by AI.Coding。
import Foundation

/// 管理器只需要批量操作的身份和汇总字段，不加载预览正文与原始表示。
public struct SelectionRow: Sendable {
    public let id: ClipID
    public internal(set) var outputFingerprint: String
    public let kind: ClipKind
    public let isFavorite: Bool
    public let lastCopiedAt: Instant

    /// 只接受由查询显式投影的轻量字段。
    init(_ row: [String: SQLValue]) {
        id = row.text("id")
        outputFingerprint = row.text("contentHash")
        kind = ClipKind(rawValue: row.text("kind")) ?? .mixed
        isFavorite = row.int("isFavorite") == 1
        lastCopiedAt = row.int("lastCopiedAtMs")
    }
}

/// 跨页收集过程中，分类读取必须仍属于这一版有序集合。
public struct SelectionSnapshot: Sendable {
    public let rows: [SelectionRow]
    public let revision: Int64
    package let validity: SearchValidity
    /// 与 SearchPage 保持一致，未参与图片文字检索的查询使用零。
    public var derivedGeneration: Int64 { validity.imageGeneration ?? 0 }
}

/// 图片文字开启时只检索与当前原图摘要相符的索引。关闭时兼容没有派生表的库。
struct RankedSearch {
    let matchOrder: String
    let pageOrder: String
    let bindings: [SQLValue]
    let common: String

    /// 先物化参与排序的窄列，之后由调用方选择页内摘要或全量轻量字段。
    init(_ request: SearchRequest, needle: String, condition: String, filters: [SQLValue],
         indexed: String, includeImageText: Bool, cachedRows: [Int64]? = []) {
        let imageText = includeImageText ? """
             UNION ALL SELECT o.itemIndex,o.normalizedText FROM image_text o WHERE o.clipID=clips.id AND o.normalizedText<>''
               AND EXISTS(SELECT 1 FROM representations x WHERE x.clipID=o.clipID AND x.itemIndex=o.itemIndex AND x.blobDigest=o.blobDigest)
            """ : ""
        // 命中量大时只物化当前排序需要的列，分类位置的参数只在手动排序时绑定。
        let manualCategory = request.sort == .manual && request.categoryIDs.count == 1 ? request.categoryIDs.first : nil
        let sortColumns: String
        switch request.sort {
        case .manual:
            let position = manualCategory == nil ? "clips.manualPosition" : "(SELECT position FROM clip_categories WHERE clipID=clips.id AND categoryID=?2)"
            sortColumns = "\(position) AS sortPosition"
            matchOrder = "matchRank,sortPosition,id"
            pageOrder = "page.matchRank,page.sortPosition,page.id"
        case .recentDesc:
            sortColumns = "clips.lastCopiedAtMs"
            matchOrder = "matchRank,lastCopiedAtMs DESC,id"
            pageOrder = "page.matchRank,page.lastCopiedAtMs DESC,page.id"
        case .recentAsc:
            sortColumns = "clips.lastCopiedAtMs"
            matchOrder = "matchRank,lastCopiedAtMs ASC,id"
            pageOrder = "page.matchRank,page.lastCopiedAtMs ASC,page.id"
        case .copyCountDesc:
            sortColumns = "clips.copyCount, clips.lastCopiedAtMs"
            matchOrder = "matchRank,copyCount DESC,lastCopiedAtMs DESC,id"
            pageOrder = "page.matchRank,page.copyCount DESC,page.lastCopiedAtMs DESC,page.id"
        case .firstCopiedDesc:
            sortColumns = "clips.firstCopiedAtMs"
            matchOrder = "matchRank,firstCopiedAtMs DESC,id"
            pageOrder = "page.matchRank,page.firstCopiedAtMs DESC,page.id"
        }
        bindings = [.text(needle)] + (manualCategory.map { [.text($0)] } ?? []) + filters
        // 单项正文直接交给字节匹配器，避免 group_concat 给每份长文再分配整篇副本。
        // 多项、临时补索引或 OCR 仍按原顺序以换行拼接，保留跨项命中及内嵌 NUL。
        let combined = """
            (SELECT CAST(group_concat(normalizedText,char(10)) AS BLOB)
             FROM (SELECT itemIndex,normalizedText FROM \(indexed) WHERE clipID=clips.id\(imageText) ORDER BY itemIndex))
            """
        let direct = indexed == "text_content" && !includeImageText
        let source = direct ? "LEFT JOIN text_content AS firstText ON firstText.clipID=clips.id AND firstText.itemIndex=0" : ""
        // 无筛选的全库查询只需在覆盖索引上查一次是否存在后续项。小范围查询直接点查，
        // 避免刷新少数指定 ID 时反而遍历全库。多项库仍逐行判断并按原顺序拼接。
        let checkAll = filters.count == 2 && request.kind == nil && !request.favoritesOnly && request.categoryIDs.isEmpty
        let hasLaterItem = checkAll ? "EXISTS(SELECT 1 FROM text_content WHERE itemIndex>0) AND " : ""
        let body = direct ? """
            CASE WHEN \(hasLaterItem)EXISTS(SELECT 1 FROM text_content WHERE clipID=clips.id AND itemIndex>0)
                 THEN \(combined) ELSE firstText.normalizedText END
            """ : combined
        let fullRank = "clip_literal_rank(\(body), CAST(?1 AS BLOB),sourceName,clips.rowid)"
        let lookup = "clip_cached_rank(clips.rowid,sourceName,?1)"
        let rank: String
        if let cachedRows, let first = cachedRows.first, let last = cachedRows.last {
            // 仅内插本次读快照中的 Int64 行号。少量长文不应让全部短文也跨语言查询缓存。
            let test: String
            if first == last { test = "=\(first)" }
            else if last &- first == Int64(cachedRows.count - 1) {
                test = "BETWEEN \(first) AND \(last)"
            } else {
                test = "IN (\(cachedRows.map(String.init).joined(separator: ",")))"
            }
            rank = "COALESCE(CASE WHEN clips.rowid \(test) THEN \(lookup) END, \(fullRank))"
        } else if cachedRows != nil {
            rank = fullRank
        } else {
            rank = "COALESCE(\(lookup), \(fullRank))"
        }
        // 昂贵的正文排名只计算一次，过滤层可直接读取该结果，避免重复物化全部命中。
        common = """
        WITH matches AS MATERIALIZED (
            SELECT clips.id, \(sortColumns),
            -- 自定义名称命中与正文开头同级；正文排名规则不变，by AI.Coding。
            MIN(CASE WHEN instr(normalizedTitle,?1)>0 THEN 1 ELSE 4 END,
                \(rank)) AS matchRank
            FROM clips \(source) WHERE \(condition)
        ), matching AS NOT MATERIALIZED (
            SELECT * FROM matches WHERE matchRank<4
        )
        """
    }
}
