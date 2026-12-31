// 独立、无提权安装器：只有显式启动才工作，退出应用本身不会触发安装，by AI.Coding。
import AppKit
import Darwin
import LocalClipUpdateKit

@main struct UpdaterMain {
    /// 请求文件由主程序创建；结论写入持久会话记录，下载目录 result.txt 仅为兼容旧读取方保留。
    @MainActor static func main() async {
        guard CommandLine.arguments.count == 2 else { return }
        let requestURL = URL(fileURLWithPath: CommandLine.arguments[1])
        let root = requestURL.deletingLastPathComponent()
        do {
            let value = try JSONDecoder().decode(InstallRequest.self, from: Data(contentsOf: requestURL))
            guard value.downloadDirectory.standardizedFileURL.path == root.standardizedFileURL.path else { throw UpdateFailure.invalid("安装请求的下载目录不匹配") }
            // Foundation 会把 /private/tmp 规范为 /tmp，不能用字符串相等判断符号链接。
            guard value.target.pathExtension == "app", try value.target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw UpdateFailure.invalid("安装目标不是独立应用目录") }
            guard value.parentPID > 1, kill(value.parentPID, 0) == 0 else { throw UpdateFailure.invalid("原应用进程不可访问：\(errno)") }
            // T-01：Debug 隔离根与主程序回执校验共用同一函数；Release 恒为生产路径。
            let locations = try UpdateLocations.current()
            #if DEBUG
            if let testRoot = ProcessInfo.processInfo.environment["LOCALCLIP_UPDATER_TEST_ROOT"] {
                let isolated = URL(fileURLWithPath: testRoot).resolvingSymlinksInPath().path + "/"
                guard value.target.resolvingSymlinksInPath().path.hasPrefix(isolated) else { throw UpdateFailure.invalid("测试目录未隔离") }
            }
            #endif
            // 下载目录必须是受信任缓存根的直接子目录，补偿清理才能按同一边界回收。
            guard locations.isDownloadDirectory(root) else { throw UpdateFailure.invalid("安装请求的下载目录不受信任") }
            let manifest = try UpdatePackage.authenticate(directory: root, installedApp: value.target, currentBuild: value.currentBuild)
            await UpdateInstallation.run(value, targetBuild: manifest.build, locations: locations,
                originalRunning: { kill(value.parentPID, 0) == 0 }, launch: launch) { destination in
                try UpdatePackage.extract(directory: root, manifest: manifest, destination: destination)
            }
        } catch {
            try? Data("更新失败：\(error.localizedDescription)".utf8)
                .write(to: root.appendingPathComponent("result.txt"), options: .atomic)
        }
    }

    /// LaunchServices 完成回调只证明进程启动，业务就绪由独立回执确认。
    @MainActor private static func launch(_ app: URL, arguments: [String]) async throws -> UpdateInstallation.ProcessHandle {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = arguments; configuration.createsNewApplicationInstance = true
        configuration.activates = false
        let application = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
        return .init(isTerminated: { application.isTerminated }, terminate: { _ = application.terminate() },
                     forceTerminate: { _ = application.forceTerminate() })
    }
}
