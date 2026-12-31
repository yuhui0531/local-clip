// Quick Look 临时文件只在独占租约内存在，按归属记录安全回收，by AI.Coding。
import Darwin
import Foundation
import os

final class PreviewDocumentLease: Sendable {
    private static let marker = ".localclip-preview-lease"
    private static let markerVersion = "LocalClip document preview v1\n"
    static var defaultRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("local.localclip.preview-leases-v1", isDirectory: true)
    }

    let url: URL
    private struct Descriptors: Sendable {
        let root: Int32
        let directory: Int32
        let lock: Int32
    }
    private let descriptors: OSAllocatedUnfairLock<Descriptors?>
    private let identifier: String
    private let fileName: String

    private init(url: URL, root: Int32, directory: Int32, lock: Int32, identifier: String, fileName: String) {
        self.url = url
        self.identifier = identifier
        self.fileName = fileName
        self.descriptors = .init(initialState: .init(root: root, directory: directory, lock: lock))
    }

    deinit { release() }

    /// 先锁定并完整写入归属记录，然后才允许写入文件正文。
    static func create(_ data: Data, name: String, at location: URL) -> Self? {
        guard validDocumentName(name) else { return nil }
        let root = openRoot(location, create: true)
        guard root >= 0 else { return nil }
        let identifier = UUID().uuidString
        guard mkdirat(root, identifier, 0o700) == 0 else { Darwin.close(root); return nil }
        var created = stat()
        guard fstatat(root, identifier, &created, AT_SYMLINK_NOFOLLOW) == 0,
              created.st_mode & S_IFMT == S_IFDIR, created.st_uid == getuid() else {
            Darwin.close(root)
            return nil
        }
        let directory = openat(root, identifier, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        var opened = stat()
        guard privateDirectory(directory), fstat(directory, &opened) == 0, sameFile(opened, created) else {
            if directory >= 0 { Darwin.close(directory) }
            removeEmptyDirectory(root: root, created: created, identifier: identifier)
            Darwin.close(root)
            return nil
        }
        let lock = openat(directory, marker, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        var ready = false
        var hasDocument = false
        defer {
            if !ready {
                if hasDocument { _ = unlinkat(directory, name, 0) }
                if lock >= 0 { _ = unlinkat(directory, marker, 0); Darwin.close(lock) }
                removeEmptyDirectory(root: root, directory: directory, identifier: identifier)
                Darwin.close(directory); Darwin.close(root)
            }
        }
        guard lock >= 0, fchmod(lock, 0o600) == 0, flock(lock, LOCK_EX) == 0,
              write(Data((markerVersion + identifier + "\n" + name).utf8), to: lock) else { return nil }
        let file = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { return nil }
        hasDocument = true
        let saved = fchmod(file, 0o600) == 0 && write(data, to: file)
        Darwin.close(file)
        guard saved else { return nil }
        ready = true
        return .init(url: location.appendingPathComponent(identifier, isDirectory: true).appendingPathComponent(name),
                     root: root, directory: directory, lock: lock, identifier: identifier, fileName: name)
    }

    /// 完成或取消均清理当前租约；直到清理结束才释放锁。
    func release() { finish(removeFiles: true) }

    private func finish(removeFiles: Bool) {
        let owned = descriptors.withLock { current in
            let owned = current
            current = nil
            return owned
        }
        guard let owned else { return }
        defer { Darwin.close(owned.lock); Darwin.close(owned.directory); Darwin.close(owned.root) }
        if removeFiles {
            Self.removeContents(root: owned.root, directory: owned.directory, lock: owned.lock,
                                identifier: identifier, fileName: fileName)
        }
    }

    #if DEBUG
    /// 模拟进程退出释放文件描述符，让测试核对实际创建的归属记录。
    func abandonForTesting() { finish(removeFiles: false) }
    #endif

    /// 只检查本功能的专用根，不读取正文，也不回收其他实例仍持锁的条目。
    static func recoverInterrupted(at location: URL = defaultRoot) {
        let root = openRoot(location, create: false)
        guard root >= 0 else { return }
        defer { Darwin.close(root) }
        for identifier in names(in: root) ?? [] where UUID(uuidString: identifier)?.uuidString == identifier {
            recover(root: root, identifier: identifier)
        }
    }

    /// 目录和归属记录从已打开的父目录相对查找；跳过符号链接及外部文件。
    private static func recover(root: Int32, identifier: String) {
        let directory = openat(root, identifier, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return }
        defer { Darwin.close(directory) }
        guard privateDirectory(directory) else { return }
        let lock = openat(directory, marker, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard lock >= 0 else { return }
        defer { Darwin.close(lock) }
        var metadata = stat()
        guard fstat(lock, &metadata) == 0, privateFile(metadata), flock(lock, LOCK_EX | LOCK_NB) == 0,
              let data = try? FileHandle(fileDescriptor: lock, closeOnDealloc: false).read(upToCount: 512),
              data.count == metadata.st_size, data.count < 512, let record = String(data: data, encoding: .utf8) else { return }
        let prefix = markerVersion + identifier + "\n"
        guard record.hasPrefix(prefix) else { return }
        let fileName = String(record.dropFirst(prefix.count))
        guard validDocumentName(fileName) else { return }
        removeContents(root: root, directory: directory, lock: lock, identifier: identifier, fileName: fileName)
    }

    /// 只有归属记录和它指定的文件才能被删除；未知项目与目录不会递归处理。
    private static func removeContents(root: Int32, directory: Int32, lock: Int32, identifier: String, fileName: String) {
        guard let files = names(in: directory), files.contains(marker), files.isSubset(of: [marker, fileName]),
              matchesDescriptor(lock, in: directory, name: marker) else { return }
        if files.contains(fileName) {
            var info = stat()
            guard fstatat(directory, fileName, &info, AT_SYMLINK_NOFOLLOW) == 0, privateFile(info),
                  unlinkat(directory, fileName, 0) == 0 else { return }
        }
        guard unlinkat(directory, marker, 0) == 0 else { return }
        removeEmptyDirectory(root: root, directory: directory, identifier: identifier)
    }

    /// 文件名只允许是当前租约的一个路径分量。
    private static func validDocumentName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && !name.contains("/") && !name.contains("\0") && ![".", "..", marker].contains(name)
    }

    /// 只打开当前用户专用、权限受限的租约根，启动回收不创建目录。
    private static func openRoot(_ location: URL, create: Bool) -> Int32 {
        let path = location.path
        var created: stat?
        if create {
            if mkdir(path, 0o700) == 0 {
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { return -1 }
                created = info
            } else if errno != EEXIST { return -1 }
        }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        var opened = stat()
        if privateDirectory(fd), fstat(fd, &opened) == 0, created.map({ sameFile($0, opened) }) != false { return fd }
        if fd >= 0 { Darwin.close(fd) }
        if let created { removeEmptyDirectory(root: AT_FDCWD, created: created, identifier: path) }
        return -1
    }

    private static func privateDirectory(_ fd: Int32) -> Bool {
        var info = stat()
        return fd >= 0 && fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            && info.st_uid == getuid() && info.st_mode & 0o777 == 0o700
    }

    private static func privateFile(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid() && info.st_mode & 0o777 == 0o600 && info.st_nlink == 1
    }

    private static func write(_ bytes: Data, to descriptor: Int32) -> Bool {
        do { try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).write(contentsOf: bytes); return true }
        catch { return false }
    }

    /// 基于打开的目录枚举直接子项，回收中不按路径重新解析根。
    private static func names(in directory: Int32) -> Set<String>? {
        let cursor = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard cursor >= 0 else { return nil }
        guard let stream = fdopendir(cursor) else { Darwin.close(cursor); return nil }
        defer { closedir(stream) }
        var names: Set<String> = []
        while let item = readdir(stream) {
            let capacity = Int(item.pointee.d_namlen) + 1
            let name = withUnsafePointer(to: &item.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(validatingCString: $0) }
            }
            guard let name else { return nil }
            if name != ".", name != ".." { names.insert(name) }
        }
        return names
    }

    /// 租约名若已指向别的对象，就不对它执行任何删除。
    private static func matchesDescriptor(_ descriptor: Int32, in directory: Int32, name: String) -> Bool {
        var opened = stat(), current = stat()
        return fstat(descriptor, &opened) == 0 && fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0
            && sameFile(opened, current)
    }

    private static func removeEmptyDirectory(root: Int32, directory: Int32, identifier: String) {
        var opened = stat()
        guard fstat(directory, &opened) == 0 else { return }
        removeEmptyDirectory(root: root, created: opened, identifier: identifier)
    }

    private static func removeEmptyDirectory(root: Int32, created: stat, identifier: String) {
        var current = stat()
        guard fstatat(root, identifier, &current, AT_SYMLINK_NOFOLLOW) == 0, sameFile(current, created) else { return }
        _ = unlinkat(root, identifier, AT_REMOVEDIR)
    }

    private static func sameFile(_ first: stat, _ second: stat) -> Bool {
        first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }
}
