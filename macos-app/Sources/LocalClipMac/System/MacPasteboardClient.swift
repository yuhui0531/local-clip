// 系统剪贴板 adapter 与可测试的原始读取边界，by AI.Coding。
import AppKit
import LocalClipCore
import os

/// 主线程可在正文 IPC 期间撤销后续读取，不等待系统提供者返回。
final class PasteboardReadPermission: Sendable {
    private let allowed = OSAllocatedUnfairLock(initialState: true)
    var isValid: Bool { allowed.withLock { $0 } }
    func revoke() { allowed.withLock { $0 = false } }

    // 系统提供者已经接到读取请求、正文尚未返回时，协调器还拿不到 captureID。
    @MainActor private(set) var generation: Int?
    /// 删除结果由协调器按剪贴板世代保管，切换读取路径时仍然有效。
    @MainActor func beginReading(_ count: Int) { generation = count }
}

@MainActor public protocol PasteboardAccess: AnyObject {
    var count: Int { get }
    var types: [[String]]? { get }
    func data(item: Int, type: String) -> Data?
    /// 成功结果必须是完成全部表示读取后仍通过 expectedCount 校验的独立快照。
    func readBody(types: [[String]], expectedCount: Int) async -> PasteboardBody
    func write(_ payload: ClipboardPayload, fingerprint: String) -> Bool
}
public enum PasteboardBody: Sendable {
    case payload(ClipboardPayload), failure(SkipReason)
    /// 来源应为简短的应用标识。超过 4 KiB 时跳过本次复制，避免大块元数据滞留或绕开来源排除。
    /// 缺失数据和无效 UTF-8 仍按已有但无效的声明处理。
    static func sourceDeclaration(_ data: Data?) -> String? {
        guard let data else { return "" }
        guard data.count <= 4096 else { return nil }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// 延迟提供者可能在同一代补充声明。每次读取后复查类型，避免再读下一种表示或发布已变敏感的内容。
    static func readApproved(types: [[String]], expectedCount: Int, currentCount: () -> Int,
                             currentTypes: () -> [[String]]?, data: (Int, String) -> Data?) -> PasteboardBody {
        guard currentCount() == expectedCount else { return .failure(.changedDuringRead) }
        guard let actualTypes = currentTypes() else { return .failure(.accessUnavailable) }
        guard currentCount() == expectedCount else { return .failure(.changedDuringRead) }
        let approved = types.map { Set($0) }
        func mismatch(_ lists: [[String]]) -> SkipReason? {
            if lists.contains(where: { !SupportedType.markers.isDisjoint(with: $0) }) { return .sensitive }
            return lists == types || lists.map({ Set($0) }) == approved ? nil : .changedDuringRead
        }
        if let reason = mismatch(actualTypes) { return .failure(reason) }
        guard !actualTypes.isEmpty else { return .failure(.unsupported) }
        guard actualTypes.count <= 32 else { return .failure(.tooLarge) }
        var invalid: SkipReason?
        let body = read(types: actualTypes) { index, type in
            guard currentCount() == expectedCount else { return nil }
            guard let bytes = data(index, type), currentCount() == expectedCount,
                  let refreshed = currentTypes() else { return nil }
            invalid = mismatch(refreshed)
            return invalid == nil ? bytes : nil
        }
        guard currentCount() == expectedCount else { return .failure(.changedDuringRead) }
        if let invalid { return .failure(invalid) }
        return body
    }
    /// 保留全部支持表示和项目顺序；正文最多50MiB，不触发文件promise。
    static func read(types: [[String]], data: (Int, String) -> Data?) -> PasteboardBody {
        var items: [PasteboardItemValue] = []; var size: Int64 = 0
        for (index, list) in types.enumerated() {
            if list.contains("com.apple.pasteboard.promised-file-url"), !list.contains(SupportedType.fileURL) { return .failure(.unsupported) }
            // PNG不能替代尚未读取的TIFF；页数、精度与元数据可能不同。
            let supported = list.filter { SupportedType.all.contains($0) }.sorted()
            guard !supported.isEmpty else { return .failure(.unsupported) }
            var values: [Representation] = []
            for type in supported {
                guard let bytes = data(index, type) else { return .failure(.accessUnavailable) }
                size += Int64(bytes.count)
                guard size <= 50 * MiB else { return .failure(.tooLarge) }
                if type == SupportedType.fileURL, PasteboardItemValue([.init(type, bytes)]).fileURL == nil { return .failure(.unsupported) }
                if type == SupportedType.url, let text = String(data: bytes, encoding: .utf8), URL(string: text)?.isFileURL == true,
                   !list.contains(SupportedType.fileURL) { return .failure(.unsupported) }
                values.append(.init(type, bytes))
            }
            items.append(.init(values, declaredTypes: list.filter { $0 != "local.localclip.self-write" && $0 != "org.nspasteboard.source" }))
        }
        let payload = ClipboardPayload(items)
        if payload.hasFileReferences, payload.fileURLs == nil { return .failure(.unsupported) }
        return .payload(payload)
    }
}
extension PasteboardAccess {
    /// 假系统同步执行相同正文校验；原生适配器把IPC读取移出主线程。
    public func readBody(types: [[String]], expectedCount: Int) async -> PasteboardBody {
        PasteboardBody.readApproved(types: types, expectedCount: expectedCount, currentCount: { count }, currentTypes: { self.types }, data: data)
    }
}
@MainActor public final class NativePasteboardAccess: PasteboardAccess {
    public let board: NSPasteboard
    public nonisolated static let ownType = "local.localclip.self-write"
    public init(_ board: NSPasteboard = .general) { self.board = board }
    public var count: Int { board.changeCount }
    public var types: [[String]]? { board.pasteboardItems?.map { $0.types.map(\.rawValue) } }
    /// 不调用文件 promise，不隐式读取文件本体。
    public func data(item: Int, type: String) -> Data? {
        guard let items = board.pasteboardItems, items.indices.contains(item) else { return nil }
        return items[item].data(forType: .init(type))
    }
    /// 工作者自行打开相同命名剪贴板，不跨actor传递AppKit对象。
    public func readBody(types: [[String]], expectedCount: Int) async -> PasteboardBody {
        await readBody(types: types, expectedCount: expectedCount, permission: nil)
    }
    func readBody(types: [[String]], expectedCount: Int, permission: PasteboardReadPermission?) async -> PasteboardBody {
        let name = board.name.rawValue
        return await Task.detached(priority: .utility) {
            let board = NSPasteboard(name: .init(name))
            var items: [NSPasteboardItem] = []
            return PasteboardBody.readApproved(types: types, expectedCount: expectedCount, currentCount: { board.changeCount }, currentTypes: {
                guard let current = board.pasteboardItems else { return nil }
                items = current
                return current.map { $0.types.map(\.rawValue) }
            }) { index, type in
                guard permission?.isValid != false, items.indices.contains(index) else { return nil }
                return items[index].data(forType: .init(type))
            }
        }.value
    }
    /// 原始多项和全部支持表示保持；自写标记不纳入历史内容身份。
    public func write(_ payload: ClipboardPayload, fingerprint: String) -> Bool {
        let objects = payload.items.map { item in
            let object = NSPasteboardItem()
            for representation in item.representations {
                object.setData(representation.data, forType: .init(representation.type))
            }
            // 只存了PNG的图片仍声明TIFF，只有目标应用实际索取时才转换，旧应用照常可粘贴。
            if let png = item.representations.first(where: { $0.type == SupportedType.png })?.data,
               !item.representations.contains(where: { $0.type == SupportedType.tiff }) {
                object.setDataProvider(TIFFFromPNGProvider(png: png), forTypes: [.tiff])
            }
            object.setString(fingerprint, forType: .init(Self.ownType))
            return object
        }
        board.clearContents()
        return board.writeObjects(objects)
    }
}
/// 剪贴板项持有提供者直到被替换；只在被索取时由PNG生成TIFF，by AI.Coding。
final class TIFFFromPNGProvider: NSObject, NSPasteboardItemDataProvider, Sendable {
    let png: Data
    init(png: Data) { self.png = png }
    nonisolated func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        if let tiff = NSBitmapImageRep(data: png)?.tiffRepresentation { item.setData(tiff, forType: .tiff) }
    }
}
@MainActor public final class MacPasteboardClient: PasteboardClient {
    private let access: any PasteboardAccess
    private let clock: any ClipClock
    private let observedSource: (Int) -> SourceAttribution
    let inferFrontmostForEvents: Bool
    public init(access: any PasteboardAccess = NativePasteboardAccess(), clock: any ClipClock = SystemClock(), inferFrontmostForEvents: Bool = false, observedSource: @escaping (Int) -> SourceAttribution = { _ in .unknown }) {
        self.inferFrontmostForEvents = inferFrontmostForEvents
        self.access = access; self.clock = clock; self.observedSource = observedSource
    }
    public var changeCount: Int { access.count }
    var nativeEventBoardName: String? { (access as? NativePasteboardAccess)?.board.name.rawValue }
    var canRetryUnavailableRead: Bool {
        guard let native = access as? NativePasteboardAccess else { return true }
        return PasteboardReadRetries.permitted(on: native.board)
    }
    var eventClock: any ClipClock { clock }
    private struct ReadPlan {
        let count: Int, types: [[String]], source: SourceAttribution, at: Instant
    }
    private enum Preparation { case outcome(CaptureOutcome), read(ReadPlan) }
    private var sourceNames: [String: (name: String, expires: ContinuousClock.Instant)] = [:]
    /// 仅在正文成功且来源获准后解析展示名称，短期缓存也涵盖未安装的声明来源。
    private func resolveDeclaredSourceName(_ source: SourceAttribution) -> SourceAttribution {
        guard source.basis == "declared", let id = source.bundleID, source.name == id else { return source }
        var resolved = source
        if let cached = sourceNames[id], cached.expires > .now {
            resolved.name = cached.name
            return resolved
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            resolved.name = NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.localizedName
                ?? FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        if sourceNames.count >= 64 { sourceNames.removeAll(keepingCapacity: true) }
        sourceNames[id] = (resolved.name, .now + .seconds(60))
        return resolved
    }
    /// 先检查标记及排除来源；只有批准的快照才能读取正文。
    private func prepare(after: Int, policy: SettingsSnapshot) -> Preparation {
        guard access.count != after else { return .outcome(.noChange) }
        let before = access.count
        guard let types = access.types else { return .outcome(.skipped(.accessUnavailable, before)) }
        if before != access.count { return .outcome(.skipped(.changedDuringRead, access.count)) }
        // clearContents 已推进计数、写入尚未到达时剪贴板为空，随后写入不再改计数；不推进基线，下一轮重读同一世代，by AI.Coding。
        guard !types.isEmpty else { return .outcome(.noChange) }
        if let reason = policy.rejection(source: .unknown, types: types, at: clock.now()) { return .outcome(.skipped(reason, before)) }
        if policy.pauseWhenExcludedFrontmost, !policy.excludedBundleIDs.isEmpty,
           let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, policy.excludedBundleIDs.contains(id) {
            return .outcome(.skipped(.excluded, before))
        }
        guard types.count <= 32 else { return .outcome(.skipped(.tooLarge, before)) }
        var sources: [String] = []
        for (index, list) in types.enumerated() where list.contains("org.nspasteboard.source") {
            let data = access.data(item: index, type: "org.nspasteboard.source")
            guard access.count == before else { return .outcome(.skipped(.changedDuringRead, access.count)) }
            guard let declaration = PasteboardBody.sourceDeclaration(data) else {
                return .outcome(.skipped(.tooLarge, before))
            }
            sources.append(declaration)
        }
        if before != access.count { return .outcome(.skipped(.changedDuringRead, access.count)) }
        var source = SourceAttribution.declared(sources)
        // 用户追加来源展示：只有完全没有声明时才使用前台推断；冲突/非法声明仍未知。
        // 自写计数由CaptureCoordinator精确过滤，不把自身恢复归因给原目标应用。
        if sources.isEmpty, !types.contains(where: { $0.contains(NativePasteboardAccess.ownType) }) {
            source = observedSource(before)
        }
        if before != access.count { return .outcome(.skipped(.changedDuringRead, access.count)) }
        if let reason = policy.rejection(source: source, types: types, at: clock.now()) { return .outcome(.skipped(reason, before)) }
        return .read(.init(count: before, types: types, source: source, at: clock.now()))
    }
    /// 在主线程恢复后按最新策略复核后台抢读条目，并为仍处于当前世代的无声明快照补全前台来源。
    func materialize(_ entry: PreReadEntry, policy: SettingsSnapshot) -> CaptureOutcome {
        switch entry.body {
        case .skipped(let reason):
            return .skipped(reason, entry.changeCount)
        case .payload(let payload):
            let now = clock.now()
            if let reason = policy.rejection(source: .unknown, types: entry.types, at: now) {
                return .skipped(reason, entry.changeCount)
            }
            if policy.pauseWhenExcludedFrontmost, !policy.excludedBundleIDs.isEmpty,
               let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
               policy.excludedBundleIDs.contains(id) {
                return .skipped(.excluded, entry.changeCount)
            }
            var source = entry.declaredSource ?? entry.inferredSource
            // 仅当剪贴板仍停留在同一世代且无协作声明时才用前台推断，避免把被覆盖的旧代错误标记为当前窗口。
            if !entry.beforeWake, entry.declaredSource == nil,
               !entry.types.contains(where: { $0.contains(NativePasteboardAccess.ownType) }),
               entry.changeCount == access.count {
                source = observedSource(entry.changeCount)
            }
            if let reason = policy.rejection(source: source, types: entry.types, at: now) {
                return .skipped(reason, entry.changeCount)
            }
            return .snapshot(.init(
                payload: payload,
                count: entry.changeCount,
                at: entry.capturedAt,
                source: resolveDeclaredSourceName(source),
                revision: policy.revision,
                id: entry.captureID
            ))
        }
    }
    /// 同步入口保留给假系统和独立命名板单元验证；生产轮询使用异步入口。
    public func capture(after: Int, policy: SettingsSnapshot) -> CaptureOutcome {
        capture(after: after, policy: policy, permission: nil)
    }
    func capture(after: Int, policy: SettingsSnapshot, permission: PasteboardReadPermission?) -> CaptureOutcome {
        for _ in 0..<3 {
            guard permission?.isValid != false else { return .noChange }
            switch prepare(after: after, policy: policy) {
            case .outcome(.skipped(.changedDuringRead, _)): continue
            case .outcome(let outcome): return outcome
            case .read(let plan):
                let body = PasteboardBody.readApproved(types: plan.types, expectedCount: plan.count,
                                                       currentCount: { access.count }, currentTypes: { access.types }) { index, type in
                    guard permission?.isValid != false else { return nil }
                    return access.data(item: index, type: type)
                }
                guard permission?.isValid != false else { return .noChange }
                guard plan.count == access.count else { continue }
                if case .failure(.changedDuringRead) = body { continue }
                return finish(plan, body: body, policy: policy)
            }
        }
        return .skipped(.changedDuringRead, access.count)
    }
    /// 工人校验成功即固定该代的全部正文；等待主线程期间系统可能已经进入下一代。
    public func captureAsync(after: Int, policy: SettingsSnapshot) async -> CaptureOutcome {
        await captureAsync(after: after, policy: policy, only: nil)
    }
    func captureAsync(after: Int, policy: SettingsSnapshot, only expected: Int?, permission: PasteboardReadPermission? = nil) async -> CaptureOutcome {
        for _ in 0..<3 {
            guard !Task.isCancelled, permission?.isValid != false else { return .noChange }
            if let expected, access.count != expected { return .noChange }
            switch prepare(after: after, policy: policy) {
            case .outcome(.skipped(.changedDuringRead, _)): continue
            case .outcome(let outcome): return expected == nil || access.count == expected ? outcome : .noChange
            case .read(let plan):
                if let expected, plan.count != expected { return .noChange }
                guard !Task.isCancelled, permission?.isValid != false else { return .noChange }
                permission?.beginReading(plan.count)
                let body: PasteboardBody
                if let native = access as? NativePasteboardAccess {
                    body = await native.readBody(types: plan.types, expectedCount: plan.count, permission: permission)
                } else {
                    body = await access.readBody(types: plan.types, expectedCount: plan.count)
                }
                guard !Task.isCancelled, permission?.isValid != false else { return .noChange }
                if case .failure(let reason) = body, reason == .changedDuringRead || plan.count != access.count { continue }
                return finish(plan, body: body, policy: policy)
            }
        }
        return .skipped(.changedDuringRead, access.count)
    }
    private func finish(_ plan: ReadPlan, body: PasteboardBody, policy: SettingsSnapshot) -> CaptureOutcome {
        switch body {
        case .failure(let reason): .skipped(reason, plan.count)
        case .payload(let payload): .snapshot(.init(payload: payload, count: plan.count, at: plan.at, source: resolveDeclaredSourceName(plan.source), revision: policy.revision))
        }
    }
    /// 调用方预先在后台计算指纹，adapter 不在主线程哈希大图。
    public func write(_ payload: ClipboardPayload, fingerprint: String) -> WriteReceipt {
        let successful = access.write(payload, fingerprint: fingerprint)
        return .init(count: access.count, fingerprint: fingerprint, successful: successful)
    }
    /// exact count + 指纹控制标记；用户随后复制会立即使 receipt 失效。
    public func matches(_ receipt: WriteReceipt) -> Bool {
        guard receipt.successful, access.count == receipt.count,
              let bytes = access.data(item: 0, type: NativePasteboardAccess.ownType),
              String(data: bytes, encoding: .utf8) == receipt.fingerprint else { return false }
        return true
    }
}
