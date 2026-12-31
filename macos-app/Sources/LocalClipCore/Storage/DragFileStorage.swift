// 同步请求时图片文件输出；actor入口和只读导出句柄复用原有空间/去重/回收规则，by AI.Coding。
import Darwin
import Foundation
import Synchronization

/// 只追踪本次尚未交付的独占副本。已交付路径继续沿用长期保留规则。
final class FileOutputLease: Sendable {
    struct File: Sendable {
        let url: URL
        let sharedURL: URL
    }

    private let files = Mutex<[File]?>([])

    func append(_ file: File) { files.withLock { $0?.append(file) } }

    func commit(referencedBy payload: ClipboardPayload) {
        let output = takeFiles()
        guard !output.isEmpty else { return }
        let references = Set(payload.items.compactMap { $0.fileURL?.absoluteString })
        // 交付后以硬链接加入已有的摘要缓存，后续请求复用字节，不产生额外完整副本。
        Task.detached(priority: .utility) {
            for file in output where references.contains(file.url.absoluteString) {
                try? FileManager.default.linkItem(at: file.url, to: file.sharedURL)
            }
            Self.removeProvisionalFiles(output.filter { !references.contains($0.url.absoluteString) })
        }
    }

    func discard() {
        Self.removeProvisionalFiles(takeFiles())
    }

    /// 直接返回载荷的调用方与拖放继续共用原有摘要路径，文件尚未对外可见时可以换成这个路径。
    func publishForReturn(_ payload: ClipboardPayload) -> ClipboardPayload {
        let output = takeFiles()
        guard !output.isEmpty else { return payload }
        let linked = output.filter { file in
            (try? FileManager.default.linkItem(at: file.url, to: file.sharedURL)) != nil
        }
        let sharedURLs = Dictionary(uniqueKeysWithValues: linked.map { ($0.url.absoluteString, $0.sharedURL) })
        let items = payload.items.map { item in
            guard let url = item.fileURL, let shared = sharedURLs[url.absoluteString] else { return item }
            return CachedFileCopy.replacingReference(in: item, original: url, with: shared)
        }
        Self.removeProvisionalFiles(linked)
        return ClipboardPayload(items)
    }

    private func takeFiles() -> [File] {
        files.withLock { value in
            let output = value ?? []
            value = nil
            return output
        }
    }

    deinit {
        let output = takeFiles()
        guard !output.isEmpty else { return }
        Task.detached(priority: .utility) {
            Self.removeProvisionalFiles(output)
        }
    }

    private static func removeProvisionalFiles(_ files: [File]) {
        for file in files {
            // 只移除自己写出的这一条路径。目录含有其他内容时 rmdir 会保留它。
            _ = Darwin.unlink(file.url.path)
            _ = Darwin.rmdir(file.url.deletingLastPathComponent().path)
        }
    }
}

package struct PreparedClipboardOutput: Sendable {
    package let payload: ClipboardPayload
    private let files: FileOutputLease?

    init(_ payload: ClipboardPayload, files: FileOutputLease? = nil) {
        self.payload = payload
        self.files = files
    }

    /// 成功写入原生剪贴板后，接收方可能立即打开 URL。
    package func markDelivered(in delivered: ClipboardPayload) { files?.commit(referencedBy: delivered) }

    func publishForReturn() -> ClipboardPayload { files?.publishForReturn(payload) ?? payload }
}

enum DragFileStorage {
    /// 复用准确匹配的已交付副本，否则生成仅本次请求持有的路径。
    static func stage(_ payload: VerifiedExportPayload, root: URL, fileName: String, lease: FileOutputLease) throws -> URL {
        guard !fileName.isEmpty, !fileName.contains("/"), fileName != ".", fileName != "..",
              payload.data.count <= 50 * MiB else { throw StoreError.invalidSettings }
        let sharedFolder = root.appendingPathComponent("DragFiles/" + payload.digest, isDirectory: true)
        let shared = sharedFolder.appendingPathComponent(fileName)
        if matches(shared, data: payload.data) { return shared }
        try requireFreeSpace(for: payload.data, root: root)
        let directory = sharedFolder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent(fileName)
        lease.append(.init(url: file, sharedURL: shared))
        try payload.data.write(to: file, options: .atomic)
        return file
    }

    /// 只在目标实际索取URL时写出独立的完整原始字节，不影响历史配额或原始表示。
    static func write(_ data: Data, root: URL, fileName: String) throws -> (url: URL, created: Bool) {
        guard data.count <= 50 * MiB else { throw StoreError.invalidSettings }
        return try write(VerifiedExportPayload(data), root: root, fileName: fileName)
    }
    /// 命中缓存先核验字节；已被外部修改的路径保留，新的拖出使用独立副本。
    /// 历史副本保留来源文件名和扩展名，普通图片导出仍限定已有的图片格式。
    static func write(_ payload: VerifiedExportPayload, root: URL, fileName: String, isFileCopy: Bool = false) throws -> (url: URL, created: Bool) {
        let data = payload.data
        guard !fileName.isEmpty, !fileName.contains("/"), fileName != ".", fileName != "..",
              data.count <= 50 * MiB else { throw StoreError.invalidSettings }
        if !isFileCopy {
            guard !fileName.hasPrefix("."), ["png", "tiff", "jpg"].contains(URL(fileURLWithPath: fileName).pathExtension) else { throw StoreError.invalidSettings }
        }
        let folder = root.appendingPathComponent("DragFiles/" + payload.digest, isDirectory: true)
        var file = folder.appendingPathComponent(fileName)
        let fm = FileManager.default
        if let attributes = try? fm.attributesOfItem(atPath: file.path) {
            if matches(file, data: data, attributes: attributes) { return (file, false) }
            // 旧路径可能被文档引用，不覆盖、不删除；新副本仍来自已验证原始载荷。
            let extensionSuffix = file.pathExtension.isEmpty ? "" : "." + file.pathExtension
            file = folder.appendingPathComponent(file.deletingPathExtension().lastPathComponent + "-" + UUID().uuidString + extensionSuffix)
        }
        try requireFreeSpace(for: data, root: root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        return (file, true)
    }

    private static func matches(_ url: URL, data: Data, attributes: [FileAttributeKey: Any]? = nil) -> Bool {
        guard let values = attributes ?? (try? FileManager.default.attributesOfItem(atPath: url.path)),
              values[.type] as? FileAttributeType == .typeRegular,
              values[.size] as? Int == data.count else { return false }
        return (try? Data(contentsOf: url, options: .mappedIfSafe)) == data
    }

    private static func requireFreeSpace(for data: Data, root: URL) throws {
        let filesystem = try FileManager.default.attributesOfFileSystem(forPath: root.path)
        guard let free = filesystem[.systemFreeSize] as? NSNumber,
              free.int64Value > Int64(data.count) * 2 + 8 * MiB else { throw StoreError.diskFull }
    }
    /// 仅清理本次新建路径，拒绝自有拖出目录以外的文件。
    static func remove(_ files: [URL], root: URL) throws {
        let fm = FileManager.default
        let root = root.appendingPathComponent("DragFiles").standardizedFileURL
        for file in files {
            let folder = file.deletingLastPathComponent().standardizedFileURL
            guard folder.deletingLastPathComponent().path == root.path,
                  folder.resolvingSymlinksInPath().deletingLastPathComponent().path == root.resolvingSymlinksInPath().path,
                  folder.lastPathComponent.count == 64,
                  folder.lastPathComponent.allSatisfy({ "0123456789abcdef".contains($0) }),
                  file.standardizedFileURL.deletingLastPathComponent().path == folder.path else { throw StoreError.invalidSettings }
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
            if fm.fileExists(atPath: folder.path), try fm.contentsOfDirectory(atPath: folder.path).isEmpty { try fm.removeItem(at: folder) }
        }
    }
}
