// 系统剪贴板 adapter 与可测试的原始读取边界，by AI.Coding。
import AppKit
import LocalClipCore
import os

/// 一个计数可以先出现部分声明，再补齐其余表示。只在活跃读取中短暂确认类型集合。
struct PasteboardPublication: Sendable {
    static let settleTime = Duration.milliseconds(2)
    static let maximumWait = Duration.milliseconds(10)
    enum Decision: Equatable { case ready, waiting(until: ContinuousClock.Instant), unstable }

    private var generation: Int?
    private var types: [Set<String>] = []
    private var firstSeen: ContinuousClock.Instant?
    private var lastChanged: ContinuousClock.Instant?

    /// 空隙打断同代稳定样本，但不重新起算已开始的发布预算。
    mutating func observeUnpublished(generation: Int, now: ContinuousClock.Instant = .now) -> Decision {
        guard self.generation == generation, let firstSeen else { return .waiting(until: now + Self.settleTime) }
        types.removeAll(keepingCapacity: true)
        lastChanged = nil
        let cutoff = firstSeen + Self.maximumWait
        if now >= cutoff { return .unstable }
        return .waiting(until: min(now + Self.settleTime, cutoff))
    }

    mutating func observe(generation: Int, types: [[String]], now: ContinuousClock.Instant = .now) -> Decision {
        let declared = types.map { Set($0) }
        if self.generation != generation {
            self.generation = generation
            firstSeen = now
            lastChanged = now
            self.types = declared
        } else if self.types != declared {
            self.types = declared
            lastChanged = now
        }
        let deadline = (lastChanged ?? now) + Self.settleTime
        if now >= deadline { return .ready }
        let cutoff = (firstSeen ?? now) + Self.maximumWait
        if now >= cutoff { return .unstable }
        return .waiting(until: min(deadline, cutoff))
    }
}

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
    func write(_ payload: ClipboardPayload, fingerprint: String, expectedCount: Int) -> Bool?
}
public enum PasteboardBody: Sendable {
    case payload(ClipboardPayload), failure(SkipReason)
    enum SourceDeclarations { case values([String]), failure(SkipReason) }
    /// 来源应是短应用标识，超限不能当作普通未知来源。
    static func sourceDeclaration(_ data: Data) -> String? {
        guard data.count <= 4096 else { return nil }
        return String(data: data, encoding: .utf8) ?? ""
    }
    /// nil 表示已声明的来源暂不可取；存在来源排除时先保留同代重试机会。无效字节仍按未知来源处理。
    static func sourceDeclarations(types: [[String]], hasExclusions: Bool, read: (Int, String) -> Data?) -> SourceDeclarations {
        let sourceType = "org.nspasteboard.source"
        var values: [String] = []
        for (index, list) in types.enumerated() where list.contains(sourceType) {
            guard let data = read(index, sourceType) else {
                if hasExclusions { return .failure(.accessUnavailable) }
                values.append("")
                continue
            }
            guard let declaration = sourceDeclaration(data) else { return .failure(.tooLarge) }
            values.append(declaration)
        }
        return .values(values)
    }

    /// 延迟提供者可能在同一代补充声明。每次读取后复查类型，避免再读下一种表示或发布已变敏感的内容。
    static func readApproved(types: [[String]], expectedCount: Int, currentCount: () -> Int,
                             currentTypes: () -> [[String]]?, beforeData: (() -> SkipReason?)? = nil,
                             data: (Int, String) -> Data?) -> PasteboardBody {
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
        if let beforeData {
            let rejection = beforeData()
            guard currentCount() == expectedCount else { return .failure(.changedDuringRead) }
            guard let refreshed = currentTypes() else { return .failure(.accessUnavailable) }
            guard currentCount() == expectedCount else { return .failure(.changedDuringRead) }
            if let reason = mismatch(refreshed) ?? rejection { return .failure(reason) }
        }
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

    /// 每种表示都来自最初通过校验的同一组项目。后续刷新只检查类型和隐私标记。
    static func readPinnedApproved<Item>(types: [[String]], expectedCount: Int, approvedItems: [Item]? = nil,
                                        currentCount: () -> Int, currentItems: () -> [Item]?,
                                        itemTypes: (Item) -> [String], beforeData: (([Item]) -> SkipReason?)? = nil,
                                        data: (Item, String) -> Data?) -> PasteboardBody {
        guard currentCount() == expectedCount else { return .failure(.changedDuringRead) }
        guard let pinned = approvedItems ?? currentItems() else { return .failure(.accessUnavailable) }
        let pinnedTypes = pinned.map(itemTypes)
        if pinnedTypes.contains(where: { !SupportedType.markers.isDisjoint(with: $0) }) { return .failure(.sensitive) }
        guard pinnedTypes == types || pinnedTypes.map({ Set($0) }) == types.map({ Set($0) }) else {
            return .failure(.changedDuringRead)
        }
        let validate = beforeData.map { check in { check(pinned) } }
        return readApproved(types: types, expectedCount: expectedCount, currentCount: currentCount,
                            currentTypes: { currentItems()?.map(itemTypes) }, beforeData: validate) { index, type in
            guard pinned.indices.contains(index) else { return nil }
            return data(pinned[index], type)
        }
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
    /// 同步替身可在读取计数后直接写入；原生适配器在构建完所有对象后才检查。
    public func write(_ payload: ClipboardPayload, fingerprint: String, expectedCount: Int) -> Bool? {
        guard count == expectedCount else { return nil }
        return write(payload, fingerprint: fingerprint)
    }
}
@MainActor public final class NativePasteboardAccess: PasteboardAccess {
    public let board: NSPasteboard
    public nonisolated static let ownType = "local.localclip.self-write"
    #if DEBUG
    var beforeClearingForTesting: (() -> Void)?
    var traceForTesting: (@Sendable (Int, CaptureTrace) -> Void)?
    #endif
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
    func readBody(types: [[String]], expectedCount: Int, permission: PasteboardReadPermission?,
                  policy: SettingsSnapshot? = nil, now: Instant = SystemClock().now()) async -> PasteboardBody {
        let name = board.name.rawValue
        let priority: TaskPriority = if let policy, policy.pauseWhenExcludedFrontmost, !policy.excludedBundleIDs.isEmpty {
            .userInitiated
        } else { .utility }
        #if DEBUG
        let trace = traceForTesting
        trace?(expectedCount, .bodyScheduled)
        #endif
        return await Task.detached(priority: priority) {
            #if DEBUG
            trace?(expectedCount, .bodyStarted)
            #endif
            let board = NSPasteboard(name: .init(name))
            let body = Self.readPinnedBody(on: board, types: types, expectedCount: expectedCount, permission: permission, policy: policy, now: now)
            #if DEBUG
            switch body {
            case .payload: trace?(expectedCount, .bodyReturned)
            case .failure(.accessUnavailable): trace?(expectedCount, .temporarilyUnavailable)
            case .failure(.changedDuringRead): trace?(expectedCount, .generationChanged)
            case .failure: break
            }
            #endif
            return body
        }.value
    }

    nonisolated static func readPinnedBody(on board: NSPasteboard, types: [[String]], expectedCount: Int,
                                          permission: PasteboardReadPermission?, policy: SettingsSnapshot?, now: Instant) -> PasteboardBody {
        let sourceType = "org.nspasteboard.source"
        var validateSource: (([NSPasteboardItem]) -> SkipReason?)?
        if let policy, !policy.excludedBundleIDs.isEmpty, types.contains(where: { $0.contains(sourceType) }) {
            validateSource = { items in
                let result = PasteboardBody.sourceDeclarations(types: types, hasExclusions: true) { index, type in
                    guard permission?.isValid != false, board.changeCount == expectedCount else { return nil }
                    return items[index].data(forType: .init(type))
                }
                switch result {
                case .values(let sources): return policy.rejection(source: .declared(sources), types: types, at: now)
                case .failure(let reason): return reason
                }
            }
        }
        return PasteboardBody.readPinnedApproved(types: types, expectedCount: expectedCount, currentCount: { board.changeCount },
                                                  currentItems: { board.pasteboardItems }, itemTypes: { $0.types.map(\.rawValue) },
                                                  beforeData: validateSource) { item, type in
            guard permission?.isValid != false else { return nil }
            return item.data(forType: .init(type))
        }
    }
    /// 原始多项和全部支持表示保持；自写标记不纳入历史内容身份。
    public func write(_ payload: ClipboardPayload, fingerprint: String) -> Bool {
        writeObjects(payload, fingerprint: fingerprint, expectedCount: nil) ?? false
    }
    public func write(_ payload: ClipboardPayload, fingerprint: String, expectedCount: Int) -> Bool? {
        writeObjects(payload, fingerprint: fingerprint, expectedCount: expectedCount)
    }
    private func writeObjects(_ payload: ClipboardPayload, fingerprint: String, expectedCount: Int?) -> Bool? {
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
        #if DEBUG
        beforeClearingForTesting?()
        #endif
        // 尽量缩短系统检查与清板之间的竞争窗口，两次 AppKit 调用仍各自执行。
        if let expectedCount, board.changeCount != expectedCount { return nil }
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
    #if DEBUG
    var traceForTesting: (@Sendable (Int, CaptureTrace) -> Void)? {
        didSet { (access as? NativePasteboardAccess)?.traceForTesting = traceForTesting }
    }
    var frontmostBundleIDForTesting: (() -> String?)?
    var beforePublicationWaitForTesting: (() -> Void)?
    #endif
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
    private enum Preparation { case outcome(CaptureOutcome), publishing(until: ContinuousClock.Instant), read(ReadPlan) }
    private var frontmostBundleID: String? {
        #if DEBUG
        if let frontmostBundleIDForTesting { return frontmostBundleIDForTesting() }
        #endif
        return NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }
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
    private func prepare(after: Int, policy: SettingsSnapshot, permission: PasteboardReadPermission?,
                         verifyPublication: ((Int, [[String]]) -> PasteboardPublication.Decision)? = nil) -> Preparation {
        let before = access.count
        guard before != after else { return .outcome(.noChange) }
        #if DEBUG
        traceForTesting?(before, .observed)
        #endif
        guard let types = access.types else {
            #if DEBUG
            traceForTesting?(before, .temporarilyUnavailable)
            #endif
            return .outcome(.skipped(.accessUnavailable, before))
        }
        let afterTypes = access.count
        if before != afterTypes {
            #if DEBUG
            traceForTesting?(before, .generationChanged)
            #endif
            return .outcome(.skipped(.changedDuringRead, afterTypes))
        }
        // clearContents 已推进计数、写入尚未到达时剪贴板为空，随后写入不再改计数；不推进基线，下一轮重读同一世代，by AI.Coding。
        guard !types.isEmpty, !types.contains(where: \.isEmpty) else {
            #if DEBUG
            traceForTesting?(before, .emptyPublication)
            #endif
            if let decision = verifyPublication?(before, []), case .waiting(let deadline) = decision {
                return .publishing(until: deadline)
            }
            return .outcome(.noChange)
        }
        if let reason = policy.rejection(source: .unknown, types: types, at: clock.now()) { return .outcome(.skipped(reason, before)) }
        if policy.pauseWhenExcludedFrontmost, !policy.excludedBundleIDs.isEmpty,
           let id = frontmostBundleID, policy.excludedBundleIDs.contains(id) {
            return .outcome(.skipped(.excluded, before))
        }
        guard types.count <= 32 else { return .outcome(.skipped(.tooLarge, before)) }
        if let verifyPublication {
            switch verifyPublication(before, types) {
            case .ready: break
            case .waiting(let deadline):
                #if DEBUG
                traceForTesting?(before, .publicationSettling)
                #endif
                return .publishing(until: deadline)
            case .unstable: return .outcome(.noChange)
            }
        }
        let declarations = PasteboardBody.sourceDeclarations(types: types, hasExclusions: !policy.excludedBundleIDs.isEmpty) { index, type in
            guard permission?.isValid != false, access.count == before else { return nil }
            return access.data(item: index, type: type)
        }
        guard permission?.isValid != false else { return .outcome(.noChange) }
        if before != access.count { return .outcome(.skipped(.changedDuringRead, access.count)) }
        let sources: [String]
        switch declarations {
        case .values(let values): sources = values
        case .failure(let reason): return .outcome(.skipped(reason, before))
        }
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
               let id = frontmostBundleID,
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
            switch prepare(after: after, policy: policy, permission: permission) {
            case .outcome(.skipped(.changedDuringRead, _)): continue
            case .outcome(let outcome): return outcome
            case .publishing: return .noChange
            case .read(let plan):
                let body: PasteboardBody
                if let native = access as? NativePasteboardAccess {
                    body = NativePasteboardAccess.readPinnedBody(on: native.board, types: plan.types, expectedCount: plan.count,
                                                                permission: permission, policy: policy, now: clock.now())
                } else {
                    body = PasteboardBody.readApproved(types: plan.types, expectedCount: plan.count,
                                                       currentCount: { access.count }, currentTypes: { access.types }) { index, type in
                        guard permission?.isValid != false else { return nil }
                        return access.data(item: index, type: type)
                    }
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
        var verifyPublication = access is NativePasteboardAccess
        #if DEBUG
        verifyPublication = verifyPublication || beforePublicationWaitForTesting != nil
        #endif
        var publication = PasteboardPublication()
        var publicationWaits = 0
        var attempts = 0
        while attempts < 3 {
            guard !Task.isCancelled, permission?.isValid != false else { return .noChange }
            if let expected, access.count != expected { return .noChange }
            let readiness: ((Int, [[String]]) -> PasteboardPublication.Decision)? = verifyPublication ? { count, types in
                if types.isEmpty { return publication.observeUnpublished(generation: count) }
                return publication.observe(generation: count, types: types)
            } : nil
            switch prepare(after: after, policy: policy, permission: permission, verifyPublication: readiness) {
            case .outcome(.skipped(.changedDuringRead, _)): attempts += 1
            case .outcome(let outcome): return expected == nil || access.count == expected ? outcome : .noChange
            case .publishing(let deadline):
                guard publicationWaits < 4 else { return .noChange }
                publicationWaits += 1
                #if DEBUG
                beforePublicationWaitForTesting?()
                #endif
                do { try await ContinuousClock().sleep(until: deadline, tolerance: .zero) }
                catch { return .noChange }
            case .read(let plan):
                if let expected, plan.count != expected { return .noChange }
                guard !Task.isCancelled, permission?.isValid != false else { return .noChange }
                permission?.beginReading(plan.count)
                let body: PasteboardBody
                if let native = access as? NativePasteboardAccess {
                    body = await native.readBody(types: plan.types, expectedCount: plan.count, permission: permission,
                                                 policy: policy, now: clock.now())
                } else {
                    body = await access.readBody(types: plan.types, expectedCount: plan.count)
                }
                guard !Task.isCancelled, permission?.isValid != false else { return .noChange }
                if case .failure(let reason) = body, reason == .changedDuringRead || plan.count != access.count {
                    attempts += 1
                    continue
                }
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
    /// 原生写入如果未通过清板前的代次检查，不把外部复制登记为自身写入。
    public func write(_ payload: ClipboardPayload, fingerprint: String, expectedCount: Int) -> WriteReceipt? {
        guard let successful = access.write(payload, fingerprint: fingerprint, expectedCount: expectedCount) else { return nil }
        return .init(count: access.count, fingerprint: fingerprint, successful: successful)
    }
    /// exact count + 指纹控制标记；用户随后复制会立即使 receipt 失效。
    public func matches(_ receipt: WriteReceipt) -> Bool {
        guard receipt.successful, access.count == receipt.count,
              let bytes = access.data(item: 0, type: NativePasteboardAccess.ownType),
              String(data: bytes, encoding: .utf8) == receipt.fingerprint else { return false }
        // 提供者可能在返回旧标记之前已经被新复制取代。
        return access.count == receipt.count
    }
}
