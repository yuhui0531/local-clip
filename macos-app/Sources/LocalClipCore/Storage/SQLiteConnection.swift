// 串行存储上下文内的 SQLite RAII 包装，by AI.Coding。
import Foundation
import CSQLite
enum SQLValue { case text(String), integer(Int64), blob(Data), null }
final class SQLiteConnection {
    private var handle: OpaquePointer?
    private static let busyTimeout: Int32 = 3000
    private let literalMatcher = SQLLiteralMatcher()
    var longTextMatches: LongTextMatches? {
        get { literalMatcher.windows }
        set { literalMatcher.windows = newValue }
    }
    var scannedRanks: [Int64: Int32] {
        get { literalMatcher.scannedRanks }
        set { literalMatcher.scannedRanks = newValue }
    }
    var pendingLongText: (id: ClipID, plain: String, normalized: String, mixedHTML: Bool)?
    var deferredLongText = false
    var indexedTailLookup = false
    // 写连接只服务一次事务。首次可能删除记录时才建立临时跟踪表。
    var tracksBlobRemovals = false
    let url: URL
    /// 打开后先只读检查版本，避免旧程序修改高版本库。
    init(_ url: URL, readonly: Bool = false) throws {
        self.url = url
        let flags = readonly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(url.path, &handle, flags | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            if let handle { sqlite3_close(handle) }; handle = nil; throw StoreError.ioFailure
        }
        sqlite3_busy_timeout(handle, Self.busyTimeout)
        // 仅在同一读快照的查询中安装匹配窗口。缓存未覆盖的记录由 COALESCE 惰性读取正文。
        let matcher = Unmanaged.passRetained(literalMatcher).toOpaque()
        guard sqlite3_create_function_v2(handle, "clip_literal_rank", 4, SQLITE_UTF8 | SQLITE_DETERMINISTIC, matcher, { context, count, values in
            guard count == 4, let context, let values, let pointer = sqlite3_user_data(context) else { sqlite3_result_int(context, 4); return }
            let matcher = Unmanaged<SQLLiteralMatcher>.fromOpaque(pointer).takeUnretainedValue()
            let bodyCount = Int(sqlite3_value_bytes(values[0])), needleCount = Int(sqlite3_value_bytes(values[1]))
            let body = sqlite3_value_blob(values[0]), needle = sqlite3_value_blob(values[1])
            let name = sqlite3_value_text(values[2])
            let row = bodyCount >= LongTextMatches.minimumSize ? sqlite3_value_int64(values[3]) : nil
            sqlite3_result_int(context, matcher.rank(row: row, body: body, count: bodyCount, needle: needle, needleCount: needleCount,
                                                   source: name, sourceCount: Int(sqlite3_value_bytes(values[2]))))
        }, nil, nil, { pointer in if let pointer { Unmanaged<SQLLiteralMatcher>.fromOpaque(pointer).release() } }) == SQLITE_OK else { throw StoreError.ioFailure }
        let lookup = Unmanaged.passRetained(literalMatcher).toOpaque()
        guard sqlite3_create_function_v2(handle, "clip_cached_rank", 3, SQLITE_UTF8, lookup, { context, count, values in
            guard count == 3, let context, let values, let pointer = sqlite3_user_data(context) else { return }
            let matcher = Unmanaged<SQLLiteralMatcher>.fromOpaque(pointer).takeUnretainedValue()
            let row = sqlite3_value_int64(values[0])
            guard let rank = matcher.scannedRanks[row] ?? matcher.windows?.rank(row: row) else {
                sqlite3_result_null(context); return
            }
            if rank < 4 { sqlite3_result_int(context, rank); return }
            let name = sqlite3_value_text(values[1])
            let result = matcher.rank(row: nil, body: nil, count: 0, needle: sqlite3_value_blob(values[2]),
                                      needleCount: Int(sqlite3_value_bytes(values[2])),
                                      source: name, sourceCount: Int(sqlite3_value_bytes(values[1])))
            sqlite3_result_int(context, result)
        }, nil, nil, { pointer in if let pointer { Unmanaged<SQLLiteralMatcher>.fromOpaque(pointer).release() } }) == SQLITE_OK else { throw StoreError.ioFailure }
        // 多项 HTML 的旧索引可能含段落换行或零宽空白，按采集规则逐项确认可见文字。
        guard sqlite3_create_function_v2(handle, "clip_has_text", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, count, values in
            guard count == 1, let values, let text = sqlite3_value_text(values[0]) else { sqlite3_result_int(context, 0); return }
            let bytes = UnsafeBufferPointer(start: text, count: Int(sqlite3_value_bytes(values[0])))
            guard !bytes.isEmpty, let value = String(bytes: bytes, encoding: .utf8) else { sqlite3_result_int(context, 0); return }
            sqlite3_result_int(context, BasicTextDecoder.isBlank(value) ? 0 : 1)
        }, nil, nil, nil) == SQLITE_OK else { throw StoreError.ioFailure }
        // 图片筛选与卡片共用原始本地文件 URL 的解析规则。
        guard sqlite3_create_function_v2(handle, "clip_image_file_url", 1, SQLITE_UTF8 | SQLITE_DETERMINISTIC, nil, { context, count, values in
            guard count == 1, let values, let bytes = sqlite3_value_blob(values[0]) else { sqlite3_result_int(context, 0); return }
            let data = Data(bytes: bytes, count: Int(sqlite3_value_bytes(values[0])))
            let file = PasteboardItemValue([.init(SupportedType.fileURL, data)]).fileURL
            sqlite3_result_int(context, file.map { ClipboardPayload.isImageFile($0.path) } == true ? 1 : 0)
        }, nil, nil, nil) == SQLITE_OK else { throw StoreError.ioFailure }
    }
    deinit { if let handle { sqlite3_close(handle) } }
    /// 关闭所有语句后方可原子替换。
    func close() throws {
        if let handle { guard sqlite3_close(handle) == SQLITE_OK else { throw StoreError.ioFailure }; self.handle = nil }
    }
    var isInAutocommit: Bool {
        guard let handle else { return false }
        return sqlite3_get_autocommit(handle) != 0
    }
    /// 路径在打开期间被换走又换回时，仅比较前后的路径属性不足以验证已打开的文件。
    var mainFileStillAtPath: Bool {
        guard let handle else { return false }
        var moved: Int32 = 1
        return sqlite3_file_control(handle, "main", SQLITE_FCNTL_HAS_MOVED, &moved) == SQLITE_OK && moved == 0
    }
    var needsWritableRecovery: Bool {
        guard let handle else { return false }
        let code = sqlite3_extended_errcode(handle)
        // SQLite 的扩展码是带位运算的 C 宏，Swift 未导入。
        let readonlyRecovery = SQLITE_READONLY | (1 << 8)
        let readonlyRollback = SQLITE_READONLY | (3 << 8)
        return code == readonlyRecovery || code == readonlyRollback
    }
    /// 仅在搜索专用连接启用。同步 SQLite 回调沿用当前 Swift 任务，写事务不安装中断器。
    func enableSearchCancellation() {
        sqlite3_progress_handler(handle, 2048, { _ in Task.isCancelled ? 1 : 0 }, nil)
    }
    /// 查询不输出 SQL 或正文，错误仅用类别表示。
    private func check(_ result: Int32) throws {
        if result == SQLITE_INTERRUPT && Task.isCancelled { throw CancellationError() }
        if result == SQLITE_FULL { throw StoreError.diskFull }
        // 无效数据库文件也属于完整性失败；权限和读写错误保留各自类别，by AI.Coding。
        if result == SQLITE_CORRUPT || result == SQLITE_NOTADB { throw StoreError.corruptPayload }
        guard result == SQLITE_OK || result == SQLITE_DONE || result == SQLITE_ROW else { throw StoreError.ioFailure }
    }
    /// 固定 SQL 的批量执行，用户输入只能通过绑定参数。
    func exec(_ sql: String) throws { try check(sqlite3_exec(handle, sql, nil, nil, nil)) }
    /// 同进程的只读连接先持有共享锁时，系统 SQLite 有时返回 IOERR_LOCK 而非 BUSY。
    /// 只重试未进入事务的 BEGIN，其他 I/O 错误及已开始的事务绝不重放。
    func beginWrite() throws {
        guard let handle, isInAutocommit else { throw StoreError.ioFailure }
        let ioLock = SQLITE_IOERR | (15 << 8) // SQLITE_IOERR_LOCK，C 位运算宏
        var attempt: Int32 = 0
        while true {
            let result = sqlite3_exec(handle, "BEGIN IMMEDIATE", nil, nil, nil)
            guard result != SQLITE_OK, sqlite3_extended_errcode(handle) == ioLock, isInAutocommit else {
                try check(result)
                return
            }
            let delay = Self.writeRetryDelay(attempt)
            guard delay > 0 else { throw StoreError.ioFailure }
            sqlite3_sleep(delay)
            attempt += 1
        }
    }
    /// 回滚日志提交需要等在途读者释放共享锁。首段短退避，持续竞争时降低重试频率。
    /// 保留原来的 3 秒等待预算，且只让 SQLite 重试取锁，绝不重放事务正文。
    func commitWrite() throws {
        guard let handle else { throw StoreError.ioFailure }
        try check(sqlite3_busy_handler(handle, { _, attempt in
            let delay = SQLiteConnection.writeRetryDelay(attempt)
            guard delay > 0 else { return 0 }
            sqlite3_sleep(delay)
            return 1
        }, nil))
        defer { sqlite3_busy_timeout(handle, Self.busyTimeout) }
        try exec("COMMIT")
    }

    static func writeRetryDelay(_ attempt: Int32) -> Int32 {
        // 1 + 2 + 3 + 4 + 48 × 5 = 250 ms，余下每次最多等 25 ms。
        if attempt < 4 { return attempt + 1 }
        if attempt < 52 { return 5 }
        return attempt - 52 < (busyTimeout - 250) / 25 ? 25 : 0
    }
    /// 语句生命周期完全限制在闭包内，不暴露给 UI。
    private func statement<T>(_ sql: String, _ values: [SQLValue], _ body: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        try check(sqlite3_prepare_v2(handle, sql, -1, &stmt, nil))
        guard let stmt else { throw StoreError.ioFailure }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .text(let text): try check(text.withCString { sqlite3_bind_text(stmt, index, $0, Int32(text.utf8.count), transient) })
            case .integer(let number): try check(sqlite3_bind_int64(stmt, index, number))
            case .blob(let data):
                if data.isEmpty { try check(sqlite3_bind_zeroblob(stmt, index, 0)) }
                else { try check(data.withUnsafeBytes { sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32(data.count), transient) }) }
            case .null: try check(sqlite3_bind_null(stmt, index))
            }
        }
        return try body(stmt)
    }
    /// 所有动态载荷参数绑定，不拼接正文。
    func run(_ sql: String, _ values: [SQLValue] = []) throws { try statement(sql, values) { try check(sqlite3_step($0)) } }
    /// 版本与文档取自同一行，直接复制 SQLite 的 UTF-8 字节，避免有损文本转换。
    func readSettingsDocument(expectedVersion: Int64) throws -> Data {
        try statement("SELECT schemaVersion,document FROM settings WHERE singletonID=1", []) { stmt in
            let result = sqlite3_step(stmt)
            try check(result)
            guard result == SQLITE_ROW,
                  sqlite3_column_type(stmt, 0) == SQLITE_INTEGER,
                  sqlite3_column_int64(stmt, 0) == expectedVersion else { throw StoreError.incompatibleSchema }
            guard sqlite3_column_type(stmt, 1) == SQLITE_TEXT,
                  let document = sqlite3_column_text(stmt, 1) else { throw StoreError.invalidSettings }
            return Data(bytes: document, count: Int(sqlite3_column_bytes(stmt, 1)))
        }
    }
    /// 读取轻量行；调用方选择是否包含 BLOB。
    func rows(_ sql: String, _ values: [SQLValue] = []) throws -> [[String: SQLValue]] {
        try mapRows(sql, values) { $0 }
    }
    /// 批量查询边读取边映射，避免先常驻一份全表行字典再转换成值对象。
    func mapRows<T>(_ sql: String, _ values: [SQLValue], transform: ([String: SQLValue]) throws -> T) throws -> [T] {
        try statement(sql, values) { stmt in
            var rows: [T] = []
            let names = (0..<sqlite3_column_count(stmt)).map { String(cString: sqlite3_column_name(stmt, $0)) }
            while true {
                let code = sqlite3_step(stmt); try check(code)
                if code == SQLITE_DONE { break }
                var row: [String: SQLValue] = [:]
                for column in 0..<sqlite3_column_count(stmt) {
                    let name = names[Int(column)]
                    switch sqlite3_column_type(stmt, column) {
                    case SQLITE_INTEGER: row[name] = .integer(sqlite3_column_int64(stmt, column))
                    case SQLITE_BLOB:
                        let count = Int(sqlite3_column_bytes(stmt, column))
                        row[name] = .blob(count == 0 ? Data() : Data(bytes: sqlite3_column_blob(stmt, column)!, count: count))
                    case SQLITE_TEXT:
                        let count = Int(sqlite3_column_bytes(stmt, column))
                        row[name] = .text(String(decoding: UnsafeBufferPointer(start: sqlite3_column_text(stmt, column), count: count), as: UTF8.self))
                    default: row[name] = .null
                    }
                }
                rows.append(try transform(row))
            }
            return rows
        }
    }
    /// 增量读取 BLOB 前缀；不经语句取列值，避免把整段溢出页读入内存，by AI.Coding。
    func blobPrefix(table: String, column: String, rowid: Int64, limit: Int) throws -> Data {
        var blob: OpaquePointer?
        try check(sqlite3_blob_open(handle, "main", table, column, rowid, 0, &blob))
        guard let blob else { throw StoreError.ioFailure }
        defer { sqlite3_blob_close(blob) }
        let count = max(0, min(limit, Int(sqlite3_blob_bytes(blob))))
        var data = Data(count: count)
        if count > 0 { try check(data.withUnsafeMutableBytes { sqlite3_blob_read(blob, $0.baseAddress, Int32(count), 0) }) }
        return data
    }
    /// 标量结果用于 schema 与 pragma 验证。
    func scalarInt(_ sql: String, _ values: [SQLValue] = []) throws -> Int64 { try rows(sql, values).first?.values.first?.int ?? 0 }
    /// 标量文本用于完整性检查。
    func scalarText(_ sql: String, _ values: [SQLValue] = []) throws -> String { try rows(sql, values).first?.values.first?.text ?? "" }
    /// 配置必须读回验证，不假设未知 pragma 会报错。
    func configure() throws {
        // 删除时清零空闲单元，避免正文残留在仍存活的数据库页中。
        try exec("PRAGMA foreign_keys=ON; PRAGMA secure_delete=ON; PRAGMA synchronous=FULL; PRAGMA journal_mode=DELETE; PRAGMA mmap_size=201326592; PRAGMA temp_store=MEMORY")
        guard try scalarInt("PRAGMA foreign_keys") == 1, try scalarInt("PRAGMA synchronous") == 2,
              try scalarInt("PRAGMA secure_delete") == 1,
              try scalarText("PRAGMA journal_mode") == "delete" else { throw StoreError.ioFailure }
    }
    /// 复用探测不能再消耗一次锁等待预算，遇到独占锁交由常规连接处理。
    func probeMetadataVersion(configuring: Bool = false) throws -> Int64 {
        guard let handle else { throw StoreError.ioFailure }
        sqlite3_busy_timeout(handle, 0)
        defer { sqlite3_busy_timeout(handle, Self.busyTimeout) }
        if configuring { try configureMetadataRead() }
        return try scalarInt("PRAGMA main.data_version")
    }
    /// 专用连接由 READONLY 打开，禁用临时写入，并限制读完后保留的页缓存。
    func configureMetadataRead() throws {
        try exec("PRAGMA query_only=ON; PRAGMA cache_size=-512; PRAGMA mmap_size=0")
        guard try scalarInt("PRAGMA query_only") == 1,
              try scalarText("PRAGMA main.journal_mode") == "delete" else { throw StoreError.ioFailure }
    }
}
extension SQLValue {
    var text: String { if case .text(let v) = self { return v }; return "" }
    var int: Int64 { if case .integer(let v) = self { return v }; return 0 }
    var data: Data { if case .blob(let v) = self { return v }; return Data() }
}
extension Dictionary where Key == String, Value == SQLValue {
    func text(_ key: String) -> String { self[key]?.text ?? "" }
    func int(_ key: String) -> Int64 { self[key]?.int ?? 0 }
    func data(_ key: String) -> Data { self[key]?.data ?? Data() }
}

// 每个只读连接独占匹配器，NFC规范化仅对有限来源名称做一次，by AI.Coding。
private final class SQLLiteralMatcher {
    var windows: LongTextMatches?
    var scannedRanks: [Int64: Int32] = [:]
    private var sources: [String: Data] = [:]
    private var lastQuery = Data()
    private var lastSource = Data()
    private var lastNormalizedSource = Data()

    /// SQLite 字节仅在本次回调期间有效，跨行复用的查询和来源都持有独立副本。
    func rank(row: Int64?, body: UnsafeRawPointer?, count: Int, needle: UnsafeRawPointer?, needleCount: Int,
              source: UnsafePointer<UInt8>?, sourceCount: Int) -> Int32 {
        guard let needle, needleCount > 0 else { return 4 }
        if let body, count >= needleCount, memcmp(body, needle, needleCount) == 0 {
            return count == needleCount ? 0 : 1
        }
        if let row, let body, let windows, let rank = windows.collect(row: row, body: body, count: count) {
            if rank < 4 { return rank }
            return sourceRank(source, sourceCount, needle, needleCount)
        }
        if let body, count > needleCount, contains(body, count: count, needle: needle, length: needleCount) { return 2 }
        return sourceRank(source, sourceCount, needle, needleCount)
    }
    private func sourceRank(_ source: UnsafePointer<UInt8>?, _ sourceCount: Int,
                            _ needle: UnsafeRawPointer, _ needleCount: Int) -> Int32 {
        guard let source, sourceCount > 0 else { return 4 }
        if !matches(lastSource, bytes: source, count: sourceCount) {
            let name = String(decoding: UnsafeBufferPointer(start: source, count: sourceCount), as: UTF8.self)
            if let cached = sources[name] { lastNormalizedSource = cached }
            else {
                lastNormalizedSource = Data(SearchNormalizer.normalize(name).utf8)
                if sources.count < 128 { sources[name] = lastNormalizedSource }
            }
            lastSource = Data(bytes: source, count: sourceCount)
        }
        guard lastNormalizedSource.count >= needleCount else { return 4 }
        return lastNormalizedSource.withUnsafeBytes { bytes in
            memmem(bytes.baseAddress!, bytes.count, needle, needleCount) == nil ? 4 : 3
        }
    }
    /// 开头已核对过。短查询先找首字节，常见的稀疏未命中只需一次向量化扫描。
    private func contains(_ body: UnsafeRawPointer, count: Int, needle: UnsafeRawPointer, length: Int) -> Bool {
        var start = body + 1
        if length <= 128 {
            let first = Int32(needle.load(as: UInt8.self)), end = body + (count - length + 1)
            for _ in 0..<8 {
                guard start < end, let hit = memchr(start, first, end - start) else { return false }
                if length == 1 || memcmp(hit, needle, length) == 0 { return true }
                start = UnsafeRawPointer(hit) + 1
            }
            // 密集首字节可用词中不同的字节定位。偏移还原后仍需逐字节核实整个词。
            if let anchor = (1..<length).last(where: { needle.load(fromByteOffset: $0, as: UInt8.self) != first }) {
                let byte = Int32(needle.load(fromByteOffset: anchor, as: UInt8.self))
                for _ in 0..<8 {
                    guard start < end, let found = memchr(start + anchor, byte, end - start) else { return false }
                    let hit = UnsafeRawPointer(found) - anchor
                    if memcmp(hit, needle, length) == 0 { return true }
                    start = hit + 1
                }
            }
        }
        // 密集首字节或长查询转回 Foundation，只检查尚未排除的后缀，限制重复前缀的比较次数。
        let remaining = count - (start - body)
        guard remaining >= length else { return false }
        if !matches(lastQuery, bytes: needle, count: length) { lastQuery = Data(bytes: needle, count: length) }
        let data = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: start), count: remaining, deallocator: .none)
        return data.range(of: lastQuery) != nil
    }
    /// 比较借用字节与连接私有缓存，不保留 SQLite 内部指针。
    private func matches(_ cached: Data, bytes: UnsafeRawPointer, count: Int) -> Bool {
        cached.count == count && cached.withUnsafeBytes { memcmp($0.baseAddress!, bytes, count) == 0 }
    }
}
