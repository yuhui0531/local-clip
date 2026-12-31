import Darwin
import Foundation

/// 手动换包协议。进程身份由宿主验证，私有目录只交换与本次进程身份匹配的阶段信号。
@MainActor final class ManualHandoffSession {
    static let argument = "--localclip-manual-handoff"
    static let versionKey = "LocalClipManualHandoffVersion"
    static let version = 1
    enum Signal: String { case hello, grant, ready, commit, started, accepted, cancel }
    enum Failure: Error { case invalidSession, cancelled, timeout, processExited }

    @MainActor struct Peer {
        let pid: pid_t
        let isAlive: () -> Bool
        let requestExit: () -> Void
    }

    @MainActor private final class LaunchAttempt {
        var continuation: CheckedContinuation<Peer?, Never>?
        var timeout: Task<Void, Never>?

        func finish(_ peer: Peer?) {
            guard let continuation else { return }
            self.continuation = nil
            timeout?.cancel()
            timeout = nil
            continuation.resume(returning: peer)
        }
    }

    /// 系统回调不能阻止旧进程恢复。迟到进程没有授权，必须自行通过会话检查退出。
    static func awaitLaunch(timeout: Duration = .seconds(8),
                            _ start: (@escaping @MainActor (Peer?) -> Void) -> Void) async -> Peer? {
        let attempt = LaunchAttempt()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                attempt.continuation = continuation
                attempt.timeout = Task {
                    do { try await Task.sleep(for: timeout) } catch { return }
                    attempt.finish(nil)
                }
                start { attempt.finish($0) }
            }
        } onCancel: {
            Task { @MainActor in attempt.finish(nil) }
        }
    }

    let id: UUID
    let owner: pid_t
    let directory: URL
    let now: () -> ContinuousClock.Instant
    let sleep: () async throws -> Void
    private static let deadline: Duration = .seconds(60)

    init(id: UUID, owner: pid_t, root: URL, namespace: String,
         now: @escaping () -> ContinuousClock.Instant = { .now },
         sleep: @escaping () async throws -> Void = { try await Task.sleep(for: .milliseconds(40)) }) {
        self.id = id
        self.owner = owner
        directory = root.appendingPathComponent(namespace + "-handoff-" + id.uuidString, isDirectory: true)
        self.now = now
        self.sleep = sleep
    }

    var arguments: [String] { [Self.argument, String(owner), id.uuidString] }

    func create() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    func validateDirectory() throws {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o777 == 0o700, info.st_uid == getuid() else { throw Failure.invalidSession }
    }

    func write(_ signal: Signal, from pid: pid_t, to recipient: pid_t? = nil) throws {
        try validateDirectory()
        let identity = recipient.map { "\(pid):\($0)" } ?? String(pid)
        try Data(identity.utf8).write(to: directory.appendingPathComponent(signal.rawValue), options: .atomic)
    }

    func has(_ signal: Signal, from pid: pid_t, to recipient: pid_t? = nil) -> Bool {
        let path = directory.appendingPathComponent(signal.rawValue).path
        let handle = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard handle >= 0 else { return false }
        defer { Darwin.close(handle) }
        let expected = Array((recipient.map { "\(pid):\($0)" } ?? String(pid)).utf8)
        var info = stat(), bytes = [UInt8](repeating: 0, count: expected.count + 1)
        guard fstat(handle, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_size == expected.count, Darwin.read(handle, &bytes, bytes.count) == expected.count else { return false }
        return bytes.prefix(expected.count).elementsEqual(expected)
    }

    func wait(for signal: Signal, from peer: Peer, to recipient: pid_t? = nil,
              timeout: Duration = ManualHandoffSession.deadline) async throws {
        let end = now() + timeout
        while true {
            try Task.checkCancellation()
            try validateDirectory()
            guard !has(.cancel, from: owner) else { throw Failure.cancelled }
            // 最终批准一旦写入即生效；候选可能在旧进程正常退出后才读到它。
            let alive = peer.isAlive()
            if (alive || signal == .accepted), has(signal, from: peer.pid, to: recipient) { return }
            guard alive else { throw Failure.processExited }
            guard now() < end else { throw Failure.timeout }
            try await sleep()
        }
    }

    /// 恢复和权限策略就绪后执行，批准前不开放系统剪贴板监听。
    func awaitCaptureApproval(for pid: pid_t, from parent: Peer) async throws {
        try Task.checkCancellation()
        guard parent.isAlive(), !has(.cancel, from: parent.pid) else { throw Failure.cancelled }
        try write(.ready, from: pid)
        try await wait(for: .commit, from: parent, to: pid)
        try Task.checkCancellation()
        try write(.started, from: pid)
        try await wait(for: .accepted, from: parent, to: pid)
    }

    /// 候选完成启动准备后仍等待最终批准；批准之后由候选接管清理，不再进入失败分支。
    func transfer(to replacement: Peer, grant: () async throws -> Void) async -> Bool {
        var granted = false
        do {
            try await wait(for: .hello, from: replacement, timeout: .seconds(8))
            try await grant()
            granted = true
            try Task.checkCancellation()
            try write(.grant, from: owner, to: replacement.pid)
            try await wait(for: .ready, from: replacement)
            try Task.checkCancellation()
            try write(.commit, from: owner, to: replacement.pid)
            try await wait(for: .started, from: replacement, timeout: .seconds(8))
            try Task.checkCancellation()
            try write(.accepted, from: owner, to: replacement.pid)
            return true
        } catch {
            try? write(.cancel, from: owner)
            if replacement.isAlive() { replacement.requestExit() }
            // 取消不能跳过退出屏障。候选自己检查取消，非响应进程不使用强杀。
            while granted && replacement.isAlive() {
                try? await Task.detached { try await Task.sleep(for: .milliseconds(40)) }.value
            }
            return false
        }
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}
