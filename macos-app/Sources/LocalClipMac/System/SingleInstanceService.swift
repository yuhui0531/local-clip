// 新实例接替旧实例；历史数据库/采集/快捷键仅在获得进程锁后启动，by AI.Coding。
import AppKit
import CryptoKit
import Darwin

@MainActor public final class SingleInstanceService {
    public enum StartupError: Error {
        case superseded, identityUnavailable, lockUnavailable, previousInstanceBusy
        public var message: String {
            switch self {
            case .superseded: "已有更新的LocalClip实例正在启动"
            case .identityUnavailable: "无法确认当前启动身份，未启用新实例"
            case .lockUnavailable: "无法获得LocalClip实例锁，未启用采集或存储"
            case .previousInstanceBusy: "旧LocalClip尚未退出，新实例未启用。请退出旧实例后重新打开。"
            }
        }
    }
    private var descriptor: Int32 = -1
    private var reservation: Int32 = -1
    private let identifier: String
    private let root: URL

    private var namespace: String {
        let digest = SHA256.hash(data: Data(identifier.utf8)).map { String(format: "%02x", $0) }.joined()
        return "localclip-\(getuid())-\(digest)"
    }
    private var lockURL: URL { root.appendingPathComponent(namespace + ".lock") }
    private var reservationURL: URL { root.appendingPathComponent(namespace + ".handoff-lock") }

    public convenience init() {
        self.init(root: FileManager.default.temporaryDirectory, identifier: Bundle.main.bundleIdentifier ?? "local.localclip.dev")
    }

    init(root: URL, identifier: String) {
        self.root = root
        self.identifier = identifier
    }

    /// 所有GUI包副本按同一bundle ID接替；Debug命令行探针不进入此流程。
    public func takeOver() async throws {
        let current = NSRunningApplication.current
        guard let launchedAt = current.launchDate else { throw StartupError.identityUnavailable }
        let coordination = try Self.openLock(reservationURL)
        defer { Darwin.close(coordination) }
        descriptor = try Self.openLock(lockURL)
        // 不删除锁文件；同一inode上的POSIX记录锁在进程退出时释放，不能在退出回调中过早解锁。
        let deadline = ContinuousClock.now + .seconds(6)
        var requested: [pid_t: NSRunningApplication] = [:]
        do {
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                // 普通启动在接管会话期间不能发出退出请求，也不能取得暂时让出的写者锁。
                guard try Self.claim(coordination, type: F_RDLCK) else {
                    try await Task.sleep(for: .milliseconds(40))
                    continue
                }
                let peers = NSWorkspace.shared.runningApplications.filter {
                    $0.processIdentifier != current.processIdentifier && $0.bundleIdentifier == identifier && !$0.isTerminated
                }
                // 并发启动时较晚启动者胜出；相同时间用PID确定顺序，避免相互请求退出。
                if peers.contains(where: { peer in
                    guard let date = peer.launchDate else { return false }
                    return date > launchedAt || (date == launchedAt && peer.processIdentifier > current.processIdentifier)
                }) { throw StartupError.superseded }
                for peer in peers {
                    guard let date = peer.launchDate,
                          date < launchedAt || (date == launchedAt && peer.processIdentifier < current.processIdentifier),
                          requested[peer.processIdentifier] == nil else { continue }
                    requested[peer.processIdentifier] = peer
                    _ = peer.terminate()
                }
                // 不把terminate()返回或从列表消失当作退出完成，仍等已请求的进程真正终止。
                if peers.isEmpty && requested.values.allSatisfy({ $0.isTerminated }) {
                    if try Self.claim(descriptor, type: F_WRLCK) { return }
                }
                try await Task.sleep(for: .milliseconds(40))
            }
            throw StartupError.previousInstanceBusy
        } catch {
            Darwin.close(descriptor); descriptor = -1
            throw error
        }
    }

    func beginHandoff() throws -> ManualHandoffSession {
        guard descriptor >= 0, reservation < 0 else { throw StartupError.lockUnavailable }
        let handle = try Self.openLock(reservationURL)
        do {
            guard try Self.claim(handle, type: F_WRLCK) else { throw StartupError.previousInstanceBusy }
            let session = ManualHandoffSession(id: UUID(), owner: getpid(), root: root, namespace: namespace)
            try session.create()
            reservation = handle
            return session
        } catch {
            Darwin.close(handle)
            throw error
        }
    }

    func endHandoff(_ session: ManualHandoffSession) {
        session.remove()
        if reservation >= 0 { Darwin.close(reservation); reservation = -1 }
    }

    /// 旧存储 actor 已冻结且监听已排空后才允许调用。
    func yieldStoreForHandoff() throws {
        guard reservation >= 0, descriptor >= 0, try Self.claim(descriptor, type: F_UNLCK) else {
            throw StartupError.lockUnavailable
        }
    }

    func restoreStoreAfterHandoff() async throws {
        guard reservation >= 0, descriptor >= 0 else { throw StartupError.lockUnavailable }
        while try !Self.claim(descriptor, type: F_WRLCK) {
            try? await Task.detached { try await Task.sleep(for: .milliseconds(40)) }.value
        }
    }

    @MainActor struct IncomingHandoff {
        let session: ManualHandoffSession
        let parent: ManualHandoffSession.Peer

        var cancelled: Bool { !parent.isAlive() || session.has(.cancel, from: parent.pid) }
    }

    /// 外部参数不是授权。必须找到同标识、较早启动且实际持有本次接替预留锁的活进程。
    func incomingHandoff(arguments: [String] = CommandLine.arguments) throws -> IncomingHandoff? {
        guard let i = arguments.firstIndex(of: ManualHandoffSession.argument) else { return nil }
        guard i + 2 < arguments.count, !arguments.contains("--localclip-update-receipt"),
              let pid = pid_t(arguments[i + 1]), pid > 1, pid != getpid(),
              let id = UUID(uuidString: arguments[i + 2]),
              Bundle.main.object(forInfoDictionaryKey: ManualHandoffSession.versionKey) as? Int == ManualHandoffSession.version,
              let parent = NSRunningApplication(processIdentifier: pid), !parent.isTerminated,
              parent.bundleIdentifier == identifier,
              parent.bundleURL?.standardizedFileURL.path == Bundle.main.bundleURL.standardizedFileURL.path,
              let parentDate = parent.launchDate,
              let childDate = NSRunningApplication.current.launchDate, parentDate <= childDate else {
            throw ManualHandoffSession.Failure.invalidSession
        }
        let coordination = try Self.openLock(reservationURL)
        defer { Darwin.close(coordination) }
        var request = Self.lockRequest(F_WRLCK)
        guard fcntl(coordination, F_GETLK, &request) == 0,
              request.l_type == Int16(F_WRLCK), request.l_pid == pid else { throw ManualHandoffSession.Failure.invalidSession }
        let session = ManualHandoffSession(id: id, owner: pid, root: root, namespace: namespace)
        try session.validateDirectory()
        return IncomingHandoff(session: session, parent: .init(pid: pid, isAlive: { !parent.isTerminated }, requestExit: {}))
    }

    func takeOver(_ incoming: IncomingHandoff) async throws {
        try incoming.session.write(.hello, from: getpid())
        try await incoming.session.wait(for: .grant, from: incoming.parent, to: getpid())
        guard !incoming.cancelled else { throw ManualHandoffSession.Failure.cancelled }
        try acquireGrantedStore()
        guard !incoming.cancelled else { throw ManualHandoffSession.Failure.cancelled }
    }

    func acquireGrantedStore() throws {
        descriptor = try Self.openLock(lockURL)
        guard try Self.claim(descriptor, type: F_WRLCK) else { throw StartupError.lockUnavailable }
    }

    private static func openLock(_ url: URL) throws -> Int32 {
        let handle = Darwin.open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, mode_t(0o600))
        guard handle >= 0 else { throw StartupError.lockUnavailable }
        var info = stat()
        guard fstat(handle, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else {
            Darwin.close(handle)
            throw StartupError.lockUnavailable
        }
        return handle
    }

    private static func lockRequest(_ type: Int32) -> flock {
        var request = flock()
        request.l_type = Int16(type)
        request.l_whence = Int16(SEEK_SET)
        request.l_start = 0
        request.l_len = 0
        return request
    }

    private static func claim(_ handle: Int32, type: Int32) throws -> Bool {
        var request = lockRequest(type)
        if fcntl(handle, F_SETLK, &request) == 0 { return true }
        guard errno == EACCES || errno == EAGAIN else { throw StartupError.lockUnavailable }
        return false
    }

    deinit {
        if descriptor >= 0 { Darwin.close(descriptor) }
        if reservation >= 0 { Darwin.close(reservation) }
    }
}
