// 缓存文件副本随历史持久化，原引用失效时按需生成可交给目标应用的文件，by AI.Coding。
import Darwin
import Foundation
import Synchronization

protocol FileCopyVersionRow {
    var id: ClipID { get }
    var kind: ClipKind { get }
    mutating func attachFileVersions(_ versions: [Int64: String])
}

extension ClipSummary: FileCopyVersionRow {
    mutating func attachFileVersions(_ versions: [Int64: String]) { fileCopyVersions = versions }
}

extension SelectionRow: FileCopyVersionRow {
    mutating func attachFileVersions(_ versions: [Int64: String]) {
        outputFingerprint = ClipSummary.outputFingerprint(for: outputFingerprint, versions: versions)
    }
}

/// 有快照仍可能提交时维持同内容的采集顺序状态，重启后无需恢复，by AI.Coding。
final class FileCopyCaptureGroup: Sendable {}

/// 配置在独立文件读取期间变化时，直接入库也能撤销这一轮的文件访问。
final class FileCopyReadRevision: Sendable {
    private let value = Mutex<UInt64>(0)
    var current: UInt64 { value.withLock { $0 } }
    func advance() { value.withLock { $0 &+= 1 } }
}

enum CachedFileCopy {
    /// 原始表示和文件副本共用单条 50 MiB 预算。在首次尝试时固定已读取的版本。
    static func capture(_ payload: ClipboardPayload, storeRoot: URL, isAllowed: () -> Bool = { true },
                        beforeRead: ((URL) -> Void)? = nil) -> [(Int, VerifiedExportPayload)] {
        var remaining = Int(50 * MiB - payload.byteCount)
        guard remaining >= 0, payload.items.count <= 32, payload.fileURLs != nil else { return [] }
        var copies: [(Int, VerifiedExportPayload)] = []
        for (index, item) in payload.items.enumerated() {
            guard !Task.isCancelled, isAllowed() else { break }
            guard let url = item.fileURL else { continue }
            beforeRead?(url)
            guard !Task.isCancelled, isAllowed() else { break }
            guard let data = capture(url, limit: remaining, storeRoot: storeRoot, isAllowed: isAllowed) else { continue }
            guard !Task.isCancelled, isAllowed() else { break }
            copies.append((index, VerifiedExportPayload(data)))
            remaining -= data.count
        }
        return copies
    }

    /// 仅采集缓存和临时目录中的普通文件，排除历史库自身及指向其他目录的符号链接。
    private static func capture(_ url: URL, limit: Int, storeRoot: URL, isAllowed: () -> Bool) -> Data? {
        let file = url.standardizedFileURL
        let resolved = file.resolvingSymlinksInPath()
        // macOS 的 /var 与 /tmp 可经系统链接到 /private，检查源父目录和最终路径。
        let parent = file.deletingLastPathComponent().resolvingSymlinksInPath().path + "/"
        guard isTransient(parent), isTransient(resolved.path),
              !resolved.path.hasPrefix(storeRoot.resolvingSymlinksInPath().path + "/") else { return nil }

        // 非阻塞打开并校验文件描述符，避免缓存被替换为链接或管道时跟随链接或卡住采集。
        guard !Task.isCancelled, isAllowed() else { return nil }
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, info.st_size <= limit else { return nil }

        // 最多读取原大小加一个字节，文件在采集中增长时也不会超过预算。
        let size = Int(info.st_size)
        guard !Task.isCancelled, isAllowed() else { return nil }
        do {
            let data = try handle.read(upToCount: size + 1) ?? Data()
            // 同长度改写、替换和删除也会让刚读取的字节失去版本依据。
            var current = stat()
            guard !Task.isCancelled, isAllowed(), data.count == size, lstat(file.path, &current) == 0,
                  info.st_dev == current.st_dev, info.st_ino == current.st_ino, info.st_size == current.st_size,
                  info.st_mtimespec.tv_sec == current.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec == current.st_mtimespec.tv_nsec,
                  info.st_ctimespec.tv_sec == current.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec == current.st_ctimespec.tv_nsec
            else { return nil }
            return data
        } catch { return nil }
    }

    /// 缓存/临时目录，以及其他应用沙盒容器内的 tmp/temp/Caches 子目录（如微信 temp/RWTemp）；
    /// 这类文件会被来源应用清理，复制时存副本，by AI.Coding。
    static func isTransient(_ path: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let manager = FileManager.default
        let roots = [home.appendingPathComponent("Library/Caches"), manager.temporaryDirectory, URL(fileURLWithPath: "/private/tmp")]
            .map { $0.resolvingSymlinksInPath().path + "/" }
        if roots.contains(where: path.hasPrefix) { return true }
        for container in ["Library/Containers/", "Library/Group Containers/"] {
            let prefix = home.resolvingSymlinksInPath().path + "/" + container
            guard path.hasPrefix(prefix) else { continue }
            // 首段是容器名，只看容器内部的目录，不把以 temp 命名的容器整体算作临时。
            let inner = path.dropFirst(prefix.count).split(separator: "/").dropFirst()
            return inner.contains { ["tmp", "temp", "caches"].contains($0.lowercased()) }
        }
        return false
    }

    /// 只在原引用不可读时查找副本；旧记录没有副本时仍返回原引用。
    static func restoreIfNeeded(_ original: URL, db: SQLiteConnection, id: ClipID, index: Int, root: URL) throws -> URL? {
        guard !FileManager.default.isReadableFile(atPath: original.path),
              let payload = try read(db, id: id, index: index) else { return nil }
        return try DragFileStorage.write(payload, root: root, fileName: original.lastPathComponent, isFileCopy: true).url
    }

    /// public.url 也可能声明同一原件。只联动同一本地路径，避免修改独立网址或其他文件引用。
    static func referencesSameFile(_ candidate: URL, as original: URL) -> Bool {
        candidate.path == original.path && candidate.query == original.query && candidate.fragment == original.fragment
    }

    /// 只改写当前项中指向同一原件的 URL 字节。
    static func replacingReference(in item: PasteboardItemValue, original: URL, with restored: URL) -> PasteboardItemValue {
        let bytes = Data(restored.absoluteString.utf8)
        let representations = item.representations.map { representation in
            if representation.type == SupportedType.fileURL { return Representation(representation.type, bytes) }
            if representation.type == SupportedType.url,
               let alias = PasteboardItemValue([.init(SupportedType.fileURL, representation.data)]).fileURL,
               referencesSameFile(alias, as: original) {
                return Representation(representation.type, bytes)
            }
            return representation
        }
        return PasteboardItemValue(representations, declaredTypes: item.declaredTypes, plainText: item.plainText)
    }

    /// 同路径再次复制时引用指纹不变，延迟导出另行核对各项的副本摘要，不预读正文。
    static func versions(_ db: SQLiteConnection, id: ClipID) throws -> [Int64: String] {
        try versions(db, ids: [id])[id] ?? [:]
    }

    /// 跨页选择按批读取副本索引，不加载文件 BLOB，也不为每条文件单独准备 SQL。
    private static func versions(_ db: SQLiteConnection, ids: [ClipID]) throws -> [ClipID: [Int64: String]] {
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        let rows = try db.rows("SELECT clipID,itemIndex,digest FROM file_copies WHERE clipID IN (\(placeholders))", ids.map(SQLValue.text))
        var versions: [ClipID: [Int64: String]] = [:]
        for row in rows {
            guard case .integer(let index) = row["itemIndex"], (0..<32).contains(index),
                  versions[row.text("clipID"), default: [:]].updateValue(row.text("digest"), forKey: index) == nil else { throw StoreError.corruptPayload }
        }
        return versions
    }

    static func attachVersions<Row: FileCopyVersionRow>(_ db: SQLiteConnection, to items: inout [Row]) throws {
        let indexes = items.indices.filter { items[$0].kind == .file || items[$0].kind == .mixed }
        for start in stride(from: 0, to: indexes.count, by: 256) {
            try Task.checkCancellation()
            let batch = indexes[start..<min(indexes.count, start + 256)]
            let copies = try versions(db, ids: batch.map { items[$0].id })
            for index in batch {
                if let versions = copies[items[index].id] { items[index].attachFileVersions(versions) }
            }
        }
    }

    /// 导出前验证副本的长度及摘要，避免返回损坏的字节。
    static func read(_ db: SQLiteConnection, id: ClipID, index: Int) throws -> VerifiedExportPayload? {
        try row(db, id: id, index: index).map(verified)
    }

    static func row(_ db: SQLiteConnection, id: ClipID, index: Int) throws -> [String: SQLValue]? {
        try db.rows("SELECT digest,byteCount,payload FROM file_copies WHERE clipID=? AND itemIndex=?",
                    [.text(id), .integer(Int64(index))]).first
    }

    static func verified(_ row: [String: SQLValue]) throws -> VerifiedExportPayload {
        try VerifiedExportPayload(row.data("payload"), expectedDigest: row.text("digest"), expectedByteCount: row.int("byteCount"))
    }
}
