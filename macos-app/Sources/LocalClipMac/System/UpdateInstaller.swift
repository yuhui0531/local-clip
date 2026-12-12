// 显式安装入口先等待辅助进程预检，辅助进程未就绪绝不退出当前应用，by AI.Coding。
import AppKit
import LocalClipUpdateKit

/// 用户取消退出且已确认辅助程序退出：替换从未发生，下载包可直接恢复为就绪状态，by AI.Coding。
struct UpdateQuitCancelled: Error, LocalizedError {
    var errorDescription: String? { "应用退出已取消" }
}

@MainActor enum UpdateInstaller {
    static let lastAttemptKey = "lastUpdateAttemptDirectory"
    private static var attemptFiles: [String] { ["LocalClipUpdater", "installer-ready", "startup-ok", "result.txt"] }
    private static let receiptFlag = "--localclip-update-receipt"
    static var isUpdateLaunch: Bool { CommandLine.arguments.contains(receiptFlag) }

    /// 下载目录保留安装结果；辅助程序副本不随应用原子交换而失效。
    static func begin(_ update: DownloadedUpdate) async throws {
        let fm = FileManager.default, bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app", try bundle.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw UpdateFailure.invalid("请先将 LocalClip 安装到可写的应用程序目录") }
        let build = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0
        let request = InstallRequest(target: bundle, downloadDirectory: update.directory, parentPID: ProcessInfo.processInfo.processIdentifier, currentBuild: build)
        let files = attemptFiles
        // 验签、复制和 codesign 均为阻塞 I/O；只把准备工作移出主线程，退出仍在主线程。
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            _ = try UpdatePackage.authenticate(directory: request.downloadDirectory, installedApp: request.target, currentBuild: request.currentBuild)
            let helper = request.downloadDirectory.appendingPathComponent("LocalClipUpdater")
            for name in files {
                let file = request.downloadDirectory.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            }
            try Task.checkCancellation()
            try FileManager.default.copyItem(at: request.target.appendingPathComponent("Contents/Helpers/LocalClipUpdater"), to: helper)
            _ = try UpdatePackage.runTool("/usr/bin/codesign", ["--verify", "--strict", helper.path])
            let requestURL = request.downloadDirectory.appendingPathComponent("request.json")
            try JSONEncoder().encode(request).write(to: requestURL, options: .atomic)
            return (helper, requestURL)
        }
        let (helper, requestURL) = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = helper; process.arguments = [requestURL.path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        // 取消或异常离开准备流程时不遗留仍等待父进程的安装器。
        defer { if process.isRunning { process.terminate() } }
        UserDefaults.standard.set(update.directory.path, forKey: lastAttemptKey)
        let deadline = Date().addingTimeInterval(60)
        while !fm.fileExists(atPath: update.directory.appendingPathComponent("installer-ready").path) {
            guard process.isRunning, Date() < deadline else {
                if process.isRunning { process.terminate(); _ = await exited(process) }
                let reason = (try? String(contentsOf: update.directory.appendingPathComponent("result.txt"), encoding: .utf8)) ?? "安装准备失败，请检查磁盘空间和安装目录权限"
                throw UpdateFailure.invalid(reason)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard process.isRunning else { throw UpdateFailure.invalid("安装器提前退出") }
        await withCheckedContinuation { continuation in
            AppDelegate.requestAppKitTermination { continuation.resume() }
        }
        // 终止被用户/系统取消时，仍存活的父进程不能留下等待安装的辅助程序。
        if process.isRunning { process.terminate() }
        // F-01：发送信号不等于已退出；确认退出后父进程仍在，可证明替换未发生，才把包恢复为就绪。
        guard await exited(process) else { throw UpdateFailure.invalid("应用退出已取消；安装器仍在退出，稍后自动回收") }
        for name in attemptFiles + ["request.json"] {
            try? fm.removeItem(at: update.directory.appendingPathComponent(name))
        }
        throw UpdateQuitCancelled()
    }

    /// 异步等待而不阻塞主线程；超时返回 false，由后续补偿在会话锁释放后处理。
    private static func exited(_ process: Process, timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline { try? await Task.sleep(for: .milliseconds(100)) }
        return !process.isRunning
    }

    /// 完成存储恢复后才确认启动；限定自己的更新缓存，避免任意命令行路径写入。
    /// T-01：可信根与辅助程序同源（UpdateLocations.current），Debug 隔离根可用，Release 恒为生产缓存。
    @discardableResult
    static func acknowledgeStartup(arguments: [String] = CommandLine.arguments, environment: [String: String] = ProcessInfo.processInfo.environment,
                                   build: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) -> Bool {
        guard let flag = arguments.firstIndex(of: receiptFlag), arguments.indices.contains(flag + 1),
              let locations = try? UpdateLocations.current(environment: environment) else { return false }
        let receipt = URL(fileURLWithPath: arguments[flag + 1]).standardizedFileURL
        guard locations.isTrustedReceipt(receipt), let build else { return false }
        return (try? Data(build.utf8).write(to: receipt, options: .atomic)) != nil
    }

    /// 回执可写仅表示新版完成恢复。安装器可能已超时决定回滚，必须等它确认本次构建再开放采集。
    static func confirmStartup(arguments: [String] = CommandLine.arguments,
                               environment: [String: String] = ProcessInfo.processInfo.environment,
                               build: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                               timeout: Duration = .seconds(45)) async throws {
        guard let flag = arguments.firstIndex(of: receiptFlag) else { return }
        try Task.checkCancellation()
        let locations = try UpdateLocations.current(environment: environment)
        guard arguments.indices.contains(flag + 1), let build, let targetBuild = Int(build) else {
            throw UpdateFailure.invalid("启动回执参数不完整")
        }
        let receipt = URL(fileURLWithPath: arguments[flag + 1]).standardizedFileURL
        guard locations.isTrustedReceipt(receipt) else { throw UpdateFailure.invalid("启动回执目录无效") }
        let directory = receipt.deletingLastPathComponent()
        // 成功后安装器会清理下载目录并清掉记录中的路径，写回执前先锁定会话身份。
        let session = UpdateSessionStore.load(locations).first {
            guard let download = $0.download else { return false }
            return URL(fileURLWithPath: download).standardizedFileURL.path == directory.path &&
                $0.targetBuild == targetBuild && [.swapping, .awaitingReceipt].contains($0.phase)
        }
        let legacyResult = directory.appendingPathComponent("result.txt")
        guard !FileManager.default.fileExists(atPath: legacyResult.path),
              acknowledgeStartup(arguments: arguments, environment: environment, build: build) else {
            throw UpdateFailure.invalid("无法写入本次更新启动回执")
        }
        let deadline = ContinuousClock.now + timeout
        var nextRecovery = ContinuousClock.now + .seconds(1)
        repeat {
            try Task.checkCancellation()
            if let session {
                // 辅助程序可能在构建号核对成功后、终态落盘前退出。只使用持锁、双构建和回执
                // 核验后的持久结果，不能凭 result.txt 或进程已退出单独放行。
                if ContinuousClock.now >= nextRecovery || ContinuousClock.now >= deadline {
                    await Task.detached(priority: .utility) { UpdateJanitor.recoverStartup(session, in: locations) }.value
                    try Task.checkCancellation()
                    nextRecovery = ContinuousClock.now + .seconds(1)
                }
                if let record = UpdateSessionStore.load(session.id, in: locations) {
                    guard record.targetBuild == targetBuild else { break }
                    if record.phase == .succeeded { return }
                    if record.phase != .swapping && record.phase != .awaitingReceipt { break }
                }
            } else if let result = try? String(contentsOf: legacyResult, encoding: .utf8) {
                // 旧安装器只在核对本次构建号后才写成功结果。
                if result.hasPrefix("更新成功") { return }
                break
            }
            if ContinuousClock.now >= deadline { break }
            try await Task.sleep(for: .milliseconds(100))
        } while true
        throw UpdateFailure.invalid("安装器未确认更新完成，未启动采集")
    }
}
