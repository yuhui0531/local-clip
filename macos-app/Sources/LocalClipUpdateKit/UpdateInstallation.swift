// 对已认证更新包执行替换、启动确认和回滚；进程边界与阶段时钟可独立验证。
import Foundation

@MainActor public enum UpdateInstallation {
    @MainActor public struct ProcessHandle {
        let isTerminated: @MainActor () -> Bool
        let terminate: @MainActor () -> Void
        let forceTerminate: @MainActor () -> Void

        public init(isTerminated: @escaping @MainActor () -> Bool, terminate: @escaping @MainActor () -> Void,
                    forceTerminate: @escaping @MainActor () -> Void) {
            self.isTerminated = isTerminated
            self.terminate = terminate
            self.forceTerminate = forceTerminate
        }
    }

    enum Checkpoint {
        case beforeSnapshot, snapshotCopy, afterSnapshot, afterSwap, beforeRestoringApp
    }

    /// 调用者已核验安装请求与签名，并负责从同一受信任归档提取候选程序。
    public static func run(_ request: InstallRequest, targetBuild: Int, locations: UpdateLocations,
                           originalRunning: () -> Bool, launch: @MainActor (URL, [String]) async throws -> ProcessHandle,
                           makeCandidate: (URL) throws -> URL) async {
        await run(request, targetBuild: targetBuild, locations: locations, originalRunning: originalRunning,
                  launch: launch, now: { .now }, sleep: { try await Task.sleep(for: .milliseconds(100)) },
                  checkpoint: { _ in }, makeCandidate: makeCandidate)
    }

    static func run(_ request: InstallRequest, targetBuild: Int, locations: UpdateLocations,
                    originalRunning: () -> Bool, launch: @MainActor (URL, [String]) async throws -> ProcessHandle,
                    now: @escaping @MainActor () -> ContinuousClock.Instant, sleep: @escaping @MainActor () async throws -> Void,
                    checkpoint: (Checkpoint) throws -> Void, makeCandidate: (URL) throws -> URL) async {
        let fm = FileManager.default
        let root = request.downloadDirectory
        let id = ".LocalClip-update-" + UUID().uuidString
        let workspace = request.target.deletingLastPathComponent().appendingPathComponent(id, isDirectory: true)
        let backup = locations.backups.appendingPathComponent(id, isDirectory: true)
        let result = root.appendingPathComponent("result.txt")
        let storeLock = UpdateStoreLock(identity: locations.storeLockIdentity, directory: locations.lockDirectory)
        var oldProcessExited = false
        var transaction: UpdateTransaction?
        var running: ProcessHandle?
        var session: SessionTracker?
        do {
            // 先落盘会话并持有全程会话锁，再创建任何产物。
            let tracker = try SessionTracker(locations, .init(id: id, sourceBuild: request.currentBuild,
                targetBuild: targetBuild, target: request.target, download: root, phase: .preparing))
            session = tracker
            try fm.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let candidate = try makeCandidate(workspace.appendingPathComponent("candidate"))
            // 数据快照与原数据同卷，跨磁盘安装应用仍能够原子恢复数据。
            let operation = try UpdateTransaction(target: request.target, candidate: candidate,
                                                  dataDirectory: locations.data, backupDirectory: backup)
            transaction = operation
            try tracker.advance(.ready)
            try Data("ready".utf8).write(to: root.appendingPathComponent("installer-ready"), options: .atomic)
            let deadline = now() + .seconds(45)
            while originalRunning() {
                guard now() < deadline else { throw UpdateFailure.invalid("应用未退出，更新已取消") }
                try await sleep()
            }
            oldProcessExited = true
            try tracker.advance(.snapshotting)
            try storeLock.acquire()
            try checkpoint(.beforeSnapshot)
            try operation.prepare { try checkpoint(.snapshotCopy) }
            try checkpoint(.afterSnapshot)
            // 必须在交换前落盘，防止补偿将换下的旧程序当候选回收。
            try tracker.advance(.swapping)
            try operation.replaceApp()
            try checkpoint(.afterSwap)
            try? tracker.advance(.awaitingReceipt)
            storeLock.release()
            let receipt = root.appendingPathComponent("startup-ok")
            running = try await launch(request.target, ["--localclip-update-receipt", receipt.path])
            let startupDeadline = now() + .seconds(45)
            while !fm.fileExists(atPath: receipt.path) {
                guard let running, !running.isTerminated(), now() < startupDeadline else {
                    throw UpdateFailure.invalid("新版本未能完成启动")
                }
                try await sleep()
            }
            guard try String(contentsOf: receipt, encoding: .utf8) == String(targetBuild) else {
                throw UpdateFailure.invalid("新版本启动回执不匹配")
            }
            guard running?.isTerminated() == false else {
                throw UpdateFailure.invalid("新版本在确认启动前退出")
            }
            let message = "更新成功；数据快照：\(backup.path)"
            // 持久成功状态先于兼容结果与清理；保存失败时保留回执，由已有补偿路径核验。
            guard (try? tracker.finish(.succeeded, result: message)) != nil else { return }
            try? Data(message.utf8).write(to: result, options: .atomic)
            try? Data("startup-confirmed".utf8).write(to: backup.appendingPathComponent("update-succeeded"), options: .atomic)
            tracker.cleanUp(keepDownload: false, download: root)
        } catch {
            var message = "更新失败：\(error.localizedDescription)"
            var phase = UpdatePhase.abortedBeforeSwap
            // 仅内置安装器保留既有强制退出策略；恢复前必须确认新进程实际停止。
            if let running, !running.isTerminated() {
                // 取消安装后仍需等待退出。独立任务的睡眠不会因安装任务已取消而立即返回。
                await Task { @MainActor in
                    running.terminate()
                    let deadline = now() + .seconds(5)
                    while !running.isTerminated() && now() < deadline { try? await sleep() }
                    if !running.isTerminated() { running.forceTerminate() }
                    let forceDeadline = now() + .seconds(5)
                    while !running.isTerminated() && now() < forceDeadline { try? await sleep() }
                }.value
            }
            var shouldRelaunchOld = false
            if oldProcessExited && (running == nil || running?.isTerminated() == true) {
                let swapped = transaction?.replaced == true
                if swapped { try? session?.advance(.rollingBack) }
                do {
                    try storeLock.acquire()
                    try transaction?.rollback { try checkpoint(.beforeRestoringApp) }
                    if swapped { phase = .rolledBack }
                    shouldRelaunchOld = true
                } catch {
                    phase = swapped ? .rescueRequired : .abortedBeforeSwap
                    if swapped { message += "；自动恢复失败，已保留恢复材料。应用工作区：\(workspace.path)；数据快照：\(backup.path)" }
                }
            } else if oldProcessExited {
                message += "；新进程未停止，未覆盖数据。应用工作区：\(workspace.path)；数据快照：\(backup.path)"
                phase = .rescueRequired
            }
            try? Data(message.utf8).write(to: result, options: .atomic)
            storeLock.release()
            // 父进程仍在时保留 result.txt。救援状态保留全部材料。
            if (try? session?.finish(phase, result: message)) != nil, phase != .rescueRequired {
                session?.cleanUp(keepDownload: !oldProcessExited, download: root)
            }
            if shouldRelaunchOld { _ = try? await launch(request.target, []) }
        }
    }
}

/// 持有会话锁直到进程退出；每次阶段推进都原子写入记录。
@MainActor final class SessionTracker {
    let locations: UpdateLocations
    var record: UpdateSessionRecord
    private let lock: UpdateSessionLock
    init(_ locations: UpdateLocations, _ record: UpdateSessionRecord) throws {
        self.locations = locations; self.record = record
        lock = UpdateSessionLock(id: record.id, locations: locations)
        guard lock.tryAcquire() else { throw UpdateFailure.invalid("无法获得更新会话锁") }
        try UpdateSessionStore.save(record, in: locations)
    }
    func advance(_ phase: UpdatePhase) throws {
        record.phase = phase; record.updatedAt = Date()
        try UpdateSessionStore.save(record, in: locations)
    }
    func finish(_ phase: UpdatePhase, result: String) throws {
        record.result = result; record.finishedAt = Date()
        try advance(phase)
    }
    /// 清理只产生告警：本会话产物按终态回收，其余会话只参与成功快照保留；旧会话迁移只由主程序执行。
    func cleanUp(keepDownload: Bool, download: URL) {
        var report = UpdateJanitorReport()
        UpdateJanitor.process(&record, locations, keepDownload: keepDownload, report: &report)
        let others = UpdateJanitor.run(locations, excludedDownloads: [download.path], ownSessionID: record.id, migrate: false)
        let failures = report.failures + others.failures
        guard !failures.isEmpty, let result = record.result else { return }
        record.warnings = failures
        if record.phase == .succeeded, let range = result.range(of: "；数据快照：") {
            record.result = "更新成功；部分临时文件未清理：\(failures.joined(separator: "、"))" + result[range.lowerBound...]
        }
        try? UpdateSessionStore.save(record, in: locations)
    }
}
