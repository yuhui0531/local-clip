// 原格式恢复与一次直接粘贴尝试，by AI.Coding。
import Foundation
import LocalClipCore

struct SmartPastePlan {
    let target: TargetToken
    let targetKind: PasteTargetKind
    let contents: CodeFileContents
    let originalPayload: ClipboardPayload
    let originalFingerprint: String
    let textPayload: ClipboardPayload
    let textFingerprint: String
    /// 所有智能转换复查集中于一个点；真实应用接收仍由目标应用决定，by AI.Coding。
    func revalidate(settings: SettingsSnapshot, targetIsSame: Bool, targetIdentityReady: Bool,
                    fileIdentityCurrent: Bool, clipboardUnchanged: Bool) -> Bool {
        guard case .text = targetKind else { return false }
        let editorStillAuthorized = !target.bundleID.isEmpty && settings.smartPasteEditorBundleIDs.contains(target.bundleID)
        return settings.smartCodeFilePaste && editorStillAuthorized && targetIsSame && targetIdentityReady && fileIdentityCurrent && clipboardUnchanged
    }
}

/// UI 根据操作事实调整状态；公开 PasteResult 继续承载既有文案，by AI.Coding。
enum PasteOutcome {
    enum Failure {
        case changedContent, missingContent, changedClipboard, changedClipboardWhileRestoring, selectionInvalidated, plainTextUnavailable, other(String)

        /// 队列遇到确认的外部换板都能重试；实际写入失败沿用普通失败处理。
        var clipboardChanged: Bool {
            switch self {
            case .changedClipboard, .changedClipboardWhileRestoring: true
            default: false
            }
        }

        var message: String {
            switch self {
            case .changedContent: "内容已修改，请重新选择"
            case .missingContent: "内容已删除或到期，请重新选择"
            case .changedClipboard: "剪贴板已变化，请重新选择"
            case .changedClipboardWhileRestoring: "剪贴板已变化或复制失败，请重新选择"
            case .selectionInvalidated: "全选结果已过期，请重新选择"
            case .plainTextUnavailable: "所选内容包含无文本项目，不能纯文本输出；请使用原格式"
            case .other(let message): message
            }
        }
    }

    enum Fallback {
        case permissionRequired, other(String)

        var message: String {
            switch self {
            case .permissionRequired: "请授予当前LocalClip辅助功能权限，之后在目标应用重新打开历史"
            case .other(let message): message
            }
        }
    }

    case copied, commandSent, filesCopied(String), fallback(Fallback), failed(Failure)

    /// 面板提示、使用记录及公开调用沿用原结果的展示和完成语义。
    var result: PasteResult {
        switch self {
        case .copied: .copied
        case .commandSent: .commandSent
        case .filesCopied(let message): .filesCopied(message)
        case .fallback(let reason): .fallback(reason.message)
        case .failed(let reason): .failed(reason.message)
        }
    }
}

/// 全选的搜索范围在载荷准备期间失效，由最终写板前的校验报告，by AI.Coding。
struct PasteSelectionInvalidated: Error {}

@MainActor public final class PasteCoordinator {
    /// 读取当前进程真实权限；状态刷新不触发授权引导或补发粘贴。
    var pastePermissionGranted: Bool { applications.permitted }
    private let board: any PasteboardClient
    private let applications: any ApplicationClient
    private let store: any HistoryRepository
    private let capture: CaptureCoordinator
    private let clock: any ClipClock
    private let finder = FinderFileService()
    private(set) var isPerforming = false
    #if DEBUG
    var codeReadForTesting: (() async throws -> Void)?
    var outputPreparedForTesting: (() async throws -> Void)?
    #endif
    public private(set) var smartPasteNotice: String?
    /// 参数为是否淡出；粘贴与队列触发的关闭立即隐藏，by AI.Coding。
    public var closePanel: ((Bool) -> Void)?
    /// Finder 复制暂存登记目录；nil 时保持原有进程内收尾（测试默认）。
    public var copyJournal: URL?
    public init(board: any PasteboardClient, applications: any ApplicationClient, store: any HistoryRepository, capture: CaptureCoordinator, clock: any ClipClock = SystemClock()) {
        self.board = board; self.applications = applications; self.store = store; self.capture = capture; self.clock = clock
    }
    /// 输出格式与操作动作正交；写失败或剪贴板变更不虚报已复制。
    public func perform(_ request: PasteRequest, copyFilesToFinder: Bool = false,
                        expectedFingerprints: [ClipID: String] = [:],
                        isCurrent: @MainActor () -> Bool = { true }) async -> PasteResult {
        await performOutcome(request, copyFilesToFinder: copyFilesToFinder,
                             expectedFingerprints: expectedFingerprints, isCurrent: isCurrent).result
    }
    /// 队列按键时就取得独立会话；仅复制不需要访问目标控件。
    func queueSession(for target: TargetToken?, action: PasteAction) -> any ApplicationClient {
        guard action == .directPaste, let target, let provider = applications as? any PasteSessionProviding else { return applications }
        return provider.queuePasteSession(for: target)
    }
    /// 队列在按键时固定剪贴板代次，回退时只交还本次写入的收据，by AI.Coding。
    func performOutcome(_ request: PasteRequest, session: (any ApplicationClient)? = nil, copyFilesToFinder: Bool = false,
                        expectedFingerprints: [ClipID: String] = [:], useQueueFileVersions: Bool = false,
                        expectedChangeCount: Int? = nil, onFallback: @MainActor (WriteReceipt) -> Void = { _ in },
                        validateSelection: (@MainActor () async throws -> Void)? = nil,
                        isCurrent: @MainActor () -> Bool = { true }) async -> PasteOutcome {
        let session = session ?? pasteSession(for: request.target)
        guard !isPerforming else { return .failed(.other("正在处理，请稍后")) }
        isPerforming = true; smartPasteNotice = nil; defer { isPerforming = false }
        do {
            try Task.checkCancellation()
            // 查焦点或跳过失效项期间的新复制也必须保留，写前仍会再次核对。
            let initialCount = expectedChangeCount ?? board.changeCount
            if let expectedChangeCount, board.changeCount != expectedChangeCount { return .failed(.changedClipboard) }
            var records: [ClipboardPayload] = []
            var pendingFiles: [PreparedClipboardOutput] = []
            do {
                try await OutputBudget.preflight(request.ids, store: store, at: clock.now(), transform: request.transform != nil,
                                                 expectedFingerprints: expectedFingerprints)
                for id in request.ids {
                    try Task.checkCancellation()
                    if let outputStore = store as? any ClipboardOutputRepository {
                        let confirmed = useQueueFileVersions ? expectedFingerprints[id] : nil
                        let output = try await outputStore.prepareClipboardOutput(id: id, at: clock.now(), confirmedFingerprint: confirmed)
                        pendingFiles.append(output)
                        records.append(output.payload)
                    } else {
                        records.append(try await store.loadPayload(id: id, at: clock.now()))
                    }
                }
            } catch StoreError.corruptPayload {
                return .failed(.other("这条记录的内容已损坏，无法读取"))
            }
            let started = ContinuousClock.now
            // 目标分类延后到应用焦点恢复后；分类前始终保留原文件表示，by AI.Coding。
            let settings = try await store.settings()
            // 转换不与代码文件智能粘贴叠加；先按纯文本合并再转换，在关闭面板前完成，失败时面板保持打开，by AI.Coding。
            if request.transform != nil, records.contains(where: \.hasFileReferences) { return .failed(.other("文件记录无法转换")) }
            let smartFiles = request.transform == nil && request.join == .newline && settings.smartCodeFilePaste && !records.isEmpty && records.allSatisfy { $0.fileURLs != nil }
            let worker = Task.detached {
                // 文本和链接可原地编辑，核对实际字节可防止编辑后又改回。图片和文件引用无需重复哈希。
                for (id, payload) in zip(request.ids, records) {
                    if let expected = expectedFingerprints[id], payload.kind == .text || payload.kind == .url,
                       payload.fingerprint != expected { throw StoreError.stalePreview }
                }
                return try OutputComposer.combine(records, format: request.transform != nil ? .plainText : smartFiles ? .original : request.format, join: request.join)
            }
            let combined: ClipboardPayload
            do { combined = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() } }
            catch StoreError.corruptPayload { return .failed(textOutputFailure(request)) }
            let raw: ClipboardPayload
            if let transform = request.transform {
                // 围栏标签只用合并后全文的验证结论；多项混合或未确定时不带猜测标签。
                let language = transform == .markdownCodeBlock ? await SyntaxHighlighter.shared.guess(of: combined.plainText ?? "").verifiedLanguage : nil
                raw = try await Task.detached { try OutputComposer.transform(combined, transform, language: language) }.value
            } else { raw = combined }
            let smartPasteEligible = smartFiles && request.action == .directPaste && !copyFilesToFinder
                && session.permitted && request.target.map { !$0.bundleID.isEmpty && settings.smartPasteEditorBundleIDs.contains($0.bundleID) } == true
            var fileIdentity: Result<CodeFileReader.IdentitySnapshot, CodeFileReadError>?
            if smartPasteEligible, let urls = raw.fileURLs {
                do { fileIdentity = .success(try await Task.detached { try CodeFileReader.identitySnapshot(urls) }.value) }
                catch let error as CodeFileReadError { fileIdentity = .failure(error) }
                catch { fileIdentity = .failure(.unavailable) }
            }
            let fingerprint = await Task.detached { raw.fingerprint }.value
            #if DEBUG
            try await outputPreparedForTesting?()
            #endif
            return try await writeAndSend(raw, fingerprint: fingerprint, request: request, expectedChangeCount: initialCount,
                                          applications: session, expectedFingerprints: expectedFingerprints,
                                          copyFilesToFinder: copyFilesToFinder, fileIdentity: fileIdentity,
                                          started: settings.timingEnabled ? started : nil, onFallback: onFallback,
                                          pendingFiles: pendingFiles,
                                          validateSelection: validateSelection, isCurrent: isCurrent)
        } catch is OutputBudget { return .failed(.other(OutputBudget.message)) }
        catch let error as TransformError { return .failed(.other(error.message)) }
        // 写入前复核也可能报告载荷损坏。保留原提示，但只有正文组装失败才提供改用原格式的动作。
        catch StoreError.corruptPayload { return .failed(.other(textOutputFailure(request).message)) }
        catch StoreError.notFound { return .failed(.missingContent) }
        catch StoreError.stalePreview { return .failed(.changedContent) }
        catch is QueueFileUnavailable { return .failed(.other("原文件不可读，历史没有副本。请恢复原文件后重试")) }
        catch is PasteSelectionInvalidated { return .failed(.selectionInvalidated) }
        catch { return .failed(.other("复制失败，请重试")) }
    }
    /// 组装纯文本、合并与转换各自保留现有提示；队列只针对纯文本格式提供单项补救。
    private func textOutputFailure(_ request: PasteRequest) -> PasteOutcome.Failure {
        if request.transform != nil { return .other("所选内容包含无文本项目，无法转换") }
        if request.join != .newline { return .other("所选内容包含无文本项目，无法合并") }
        return .plainTextUnavailable
    }
    private func pasteSession(for target: TargetToken?) -> any ApplicationClient {
        guard let target, let provider = applications as? any PasteSessionProviding else { return applications }
        return provider.pasteSession(for: target)
    }
    private func revalidate(_ ids: [ClipID], expectedFingerprints: [ClipID: String]) async throws {
        for id in ids {
            let metadata = try await store.metadata(id: id, at: clock.now())
            if let expected = expectedFingerprints[id], metadata.summary.outputFingerprint != expected { throw StoreError.stalePreview }
        }
    }
    /// 历史载荷与已识别文字共用写入、焦点恢复及发送前的收据核对，回退只交付最后有效的收据，by AI.Coding。
    private func writeAndSend(_ raw: ClipboardPayload, fingerprint originalFingerprint: String, request: PasteRequest,
                              expectedChangeCount: Int, applications: any ApplicationClient, expectedFingerprints: [ClipID: String] = [:],
                              copyFilesToFinder: Bool = false,
                              fileIdentity: Result<CodeFileReader.IdentitySnapshot, CodeFileReadError>? = nil,
                              started: ContinuousClock.Instant? = nil,
                              onFallback: @MainActor (WriteReceipt) -> Void = { _ in },
                              pendingFiles: [PreparedClipboardOutput] = [],
                              validateSelection: (@MainActor () async throws -> Void)? = nil,
                              isCurrent: @MainActor () -> Bool = { true }) async throws -> PasteOutcome {
        var converted = false
        var smartPlan: SmartPastePlan?
        // 计算期间删除/到期时不允许恢复。取值再次验证，UI不直接触碰存储。
        try await revalidate(request.ids, expectedFingerprints: expectedFingerprints)
        // 跨页查询的派生条件可能变化，即使每个待输出项仍有相同原始指纹。
        try await validateSelection?()
        guard isCurrent() else { return .failed(.other("查询已变化，请重新选择")) }
        guard board.changeCount == expectedChangeCount else { return .failed(.changedClipboard) }
        try Task.checkCancellation()
        guard var receipt = board.write(raw, fingerprint: originalFingerprint, expectedCount: expectedChangeCount) else {
            return .failed(.changedClipboard)
        }
        if receipt.successful { pendingFiles.forEach { $0.markDelivered(in: raw) } }
        capture.recordOwnWrite(receipt)
        // 不确定或关闭开关时恢复原文件；只改自己仍持有的剪贴板，不覆盖用户的新复制，by AI.Coding。
        func restoreFiles() -> PasteOutcome.Failure? {
            guard converted else { return nil }
            let failed = PasteOutcome.Failure.other("剪贴板已变化或复制失败，请重新选择")
            guard !Task.isCancelled else { return failed }
            guard board.matches(receipt) else {
                return board.changeCount != receipt.count ? .changedClipboardWhileRestoring : failed
            }
            guard let restored = board.write(smartPlan?.originalPayload ?? raw,
                                             fingerprint: smartPlan?.originalFingerprint ?? originalFingerprint,
                                             expectedCount: receipt.count) else { return .changedClipboardWhileRestoring }
            receipt = restored
            capture.recordOwnWrite(receipt)
            converted = false
            return receipt.successful ? nil : failed
        }
        /// 智能文件转换可能改写过剪贴板，恢复原文件后再通知队列。
        func safeFallback(_ reason: PasteOutcome.Fallback) -> PasteOutcome {
            if let failure = restoreFiles() { return .failed(failure) }
            let result = fallback(reason, receipt: receipt)
            if case .fallback = result { onFallback(receipt) }
            return result
        }
        if let started { StageTiming.record("output_write", since: started, count: raw.items.count) }
        guard receipt.successful else { return .failed(.other("复制失败，请重试")) }
        if copyFilesToFinder, let sources = raw.fileURLs {
            return await copyFiles(sources, request: request, receipt: receipt, expectedFingerprints: expectedFingerprints)
        }
        if request.action == .copy { return board.matches(receipt) ? .copied : .failed(.changedClipboard) }
        // 权限失败留在面板显示原因，不能先关闭面板让用户以为粘贴无响应。
        guard applications.permitted else {
            applications.requestPastePermission()
            return safeFallback(.permissionRequired)
        }
        guard let target = request.target, applications.isAlive(target) else { return safeFallback(.other("请选择目标应用后粘贴")) }
        // 没有可恢复的原始目标时，保留当前项供手动粘贴，不激活应用或空等焦点。
        let focusSession = applications as? any PasteSessionProviding
        if let reason = focusSession?.terminalFocusFailure { return safeFallback(.other(reason)) }
        // 用户已经转向其他应用时不把焦点抢回旧目标。
        if let current = applications.target(), current.pid != target.pid || current.bundleID != target.bundleID || current.launchedAt != target.launchedAt {
            return safeFallback(.other("目标已变化，请确认输入位置后手动粘贴"))
        }
        try Task.checkCancellation()
        closePanel?(false)
        guard applications.isFrontmost(target) || applications.activate(target) else { return safeFallback(.other("请确认目标位置后手动粘贴")) }
        let deadline = ContinuousClock.now + .milliseconds(500)
        while !applications.isFrontmost(target) && ContinuousClock.now < deadline {
            // 激活等待只允许原面板或目标；用户转向另一个真实应用立即停止。
            if let current = applications.target(), current.pid != target.pid { return safeFallback(.other("请确认目标位置后手动粘贴")) }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard board.matches(receipt) else { return .failed(.changedClipboard) }
        guard applications.permitted, applications.isAlive(target), applications.isFrontmost(target) else { return safeFallback(.other("请确认目标位置后手动粘贴")) }
        // 应用成为前台不代表原焦点已恢复；目标可以是编辑器/文档/画布，不限定文本框。
        _ = applications.restorePasteFocus(target)
        let focusDeadline = ContinuousClock.now + .milliseconds(700)
        var readySince: ContinuousClock.Instant?
        var focusReady = false
        // 每次休眠后先采样再判截止：系统繁忙时一次休眠可能越过截止时间，不能因少采一次就误判焦点未恢复；稳定40ms要求不变，by AI.Coding。
        while true {
            try Task.checkCancellation()
            guard board.matches(receipt) else { return .failed(.changedClipboard) }
            guard applications.permitted, applications.isAlive(target), applications.isFrontmost(target) else {
                return safeFallback(.other("目标已变化，请确认输入位置后手动粘贴"))
            }
            if applications.isPasteFocusReady(target) {
                if let readySince, ContinuousClock.now - readySince >= .milliseconds(40) { focusReady = true; break }
                if readySince == nil { readySince = ContinuousClock.now }
            } else if let reason = focusSession?.terminalFocusFailure {
                return safeFallback(.other(reason + "，请手动粘贴"))
            } else { readySince = nil }
            guard ContinuousClock.now < focusDeadline else { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard focusReady else { return safeFallback(.other((applications.pasteFailureReason ?? "原目标焦点未恢复") + "，请手动粘贴")) }
        // 文件正文读取前、写入前和发送前分别核对名单和实时控件，不信任之前的文本角色。
        func canConvert(_ settings: SettingsSnapshot) -> Bool {
            settings.smartCodeFilePaste && settings.smartPasteEditorBundleIDs.contains(target.bundleID)
                && applications.permitted && applications.isFrontmost(target) && applications.isPasteFocusReady(target)
                && applications.pasteTargetKind(target, smartPasteEditorBundleIDs: settings.smartPasteEditorBundleIDs) == .text
        }
        let pasteSettings = try await store.settings()
        if let fileIdentity, let urls = raw.fileURLs, canConvert(pasteSettings), board.matches(receipt) {
            do {
                let sourceIdentity = try fileIdentity.get()
                if sourceIdentity.isCurrent() {
                    let contents = try await Task.detached(priority: .userInitiated) { try CodeFileReader.snapshot(urls) }.value
                    #if DEBUG
                    try await codeReadForTesting?()
                    #endif
                    guard sourceIdentity.matches(contents) else { throw CodeFileReadError.changed }
                    let textPayload = self.textPayload(contents.text)
                    let textFingerprint = await Task.detached { textPayload.fingerprint }.value
                    let plan = SmartPastePlan(target: target, targetKind: .text,
                                              contents: contents,
                                              originalPayload: raw, originalFingerprint: originalFingerprint,
                                              textPayload: textPayload, textFingerprint: textFingerprint)
                    smartPlan = plan
                    let currentFiles = await Task.detached { contents.isCurrent() && sourceIdentity.isCurrent() }.value
                    try await revalidate(request.ids, expectedFingerprints: expectedFingerprints)
                    let currentSettings = try await store.settings()
                    guard board.matches(receipt) else { return .failed(.changedClipboard) }
                    let currentTarget = applications.target()
                    let sameTarget = currentTarget.map { $0.pid == plan.target.pid && $0.bundleID == plan.target.bundleID && $0.launchedAt == plan.target.launchedAt } ?? false
                    let identityReady = applications.permitted && applications.isAlive(target) && applications.isFrontmost(target) && applications.isPasteFocusReady(target)
                    if !identityReady { return safeFallback(.other("目标已变化，请确认输入位置后手动粘贴")) }
                    if canConvert(currentSettings), plan.revalidate(settings: currentSettings, targetIsSame: sameTarget,
                                       targetIdentityReady: identityReady, fileIdentityCurrent: currentFiles,
                                       clipboardUnchanged: board.matches(receipt)) {
                        try Task.checkCancellation()
                        guard let convertedReceipt = board.write(plan.textPayload, fingerprint: plan.textFingerprint, expectedCount: receipt.count) else {
                            return .failed(.changedClipboard)
                        }
                        converted = true
                        receipt = convertedReceipt
                        capture.recordOwnWrite(receipt)
                        guard receipt.successful else { return .failed(.other("复制失败，请重试")) }
                    } else if !currentFiles { smartPasteNotice = CodeFileReadError.changed.message }
                } else { throw CodeFileReadError.changed }
            }
            catch let error as CodeFileReadError {
                // 普通非代码文件不是降级失败；候选代码的读取/大小错误仍提示。
                if error != .unsupported { smartPasteNotice = error.message }
            }
        }
        do {
            // 焦点等待期间删除的记录不能重新发往目标，by AI.Coding。
            try Task.checkCancellation()
            try await revalidate(request.ids, expectedFingerprints: expectedFingerprints)
            if let plan = smartPlan, case .success(let sourceIdentity) = fileIdentity {
                let currentFiles = await Task.detached { plan.contents.isCurrent() && sourceIdentity.isCurrent() }.value
                let currentSettings = try await store.settings()
                try Task.checkCancellation()
                guard board.matches(receipt) else { return .failed(.changedClipboard) }
                let currentTarget = applications.target()
                let sameTarget = currentTarget.map { $0.pid == plan.target.pid && $0.bundleID == plan.target.bundleID && $0.launchedAt == plan.target.launchedAt } ?? false
                let identityReady = applications.permitted && applications.isAlive(target) && applications.isFrontmost(target) && applications.isPasteFocusReady(target)
                if !identityReady { return safeFallback(.other("目标已变化，请确认输入位置后手动粘贴")) }
                if converted, !canConvert(currentSettings) || !plan.revalidate(settings: currentSettings, targetIsSame: sameTarget,
                                    targetIdentityReady: identityReady, fileIdentityCurrent: currentFiles,
                                    clipboardUnchanged: board.matches(receipt)) {
                    if let failure = restoreFiles() { return .failed(failure) }
                }
            }
            guard applications.isAlive(target), applications.isFrontmost(target), applications.isPasteFocusReady(target) else {
                return safeFallback(.other("目标已变化，请确认输入位置后手动粘贴"))
            }
            try Task.checkCancellation()
            guard applications.sendPaste(target, ifClipboardUnchanged: { self.board.matches(receipt) }) else {
                return safeFallback(.other((applications.pasteFailureReason ?? "粘贴指令未发出") + "，请手动粘贴"))
            }
            return .commandSent
        } catch {
            // 转换后异常只恢复仍有效的原文件，且绝不覆盖用户随后复制的新世代。
            if converted, board.matches(receipt) {
                let valid = await Task { @MainActor in
                    do {
                        try await self.revalidate(request.ids, expectedFingerprints: expectedFingerprints)
                        return true
                    } catch { return false }
                }.value
                if valid, board.matches(receipt), let restored = board.write(raw, fingerprint: originalFingerprint, expectedCount: receipt.count) {
                    capture.recordOwnWrite(restored)
                }
            }
            throw error
        }
    }
    /// 识别结果在发起时记住的剪贴板和目标上输出，by AI.Coding。
    public func pasteText(_ text: String, target: TargetToken?, expectedChangeCount: Int) async -> PasteResult {
        await pasteTextOutcome(text, target: target, expectedChangeCount: expectedChangeCount).result
    }
    /// OCR 与历史输出共享回退分类，仍核对发起时记住的目标和剪贴板。
    func pasteTextOutcome(_ text: String, target: TargetToken?, expectedChangeCount: Int) async -> PasteOutcome {
        guard !isPerforming else { return .failed(.other("正在处理，请稍后")) }
        isPerforming = true; smartPasteNotice = nil; defer { isPerforming = false }
        let payload = textPayload(text)
        do {
            return try await writeAndSend(payload, fingerprint: payload.fingerprint,
                                          request: .init(ids: [], format: .plainText, action: .directPaste, target: target),
                                          expectedChangeCount: expectedChangeCount, applications: pasteSession(for: target))
        } catch { return .failed(.other("粘贴失败，请重试")) }
    }
    private func textPayload(_ text: String) -> ClipboardPayload {
        ClipboardPayload([.init([.init(SupportedType.string, Data(text.utf8))], plainText: text)])
    }
    /// 识别发起时记录剪贴板计数，by AI.Coding。
    public var clipboardChangeCount: Int { board.changeCount }
    /// 仅核对写入代次及自写标记，不读取用户随后复制的正文，by AI.Coding。
    func stillOwns(_ receipt: WriteReceipt) -> Bool { board.matches(receipt) }
    /// OCR准备期间的新复制不得被旧结果覆盖，by AI.Coding。
    public func copyText(_ text: String, expectedChangeCount: Int? = nil) -> PasteResult {
        let expectedCount = expectedChangeCount ?? board.changeCount
        let changed = "识别完成，剪贴板已变化；请重新选择复制图中文字"
        guard expectedCount == board.changeCount else { return .failed(changed) }
        let payload = textPayload(text)
        guard let receipt = board.write(payload, fingerprint: payload.fingerprint, expectedCount: expectedCount) else { return .failed(changed) }
        capture.recordOwnWrite(receipt)
        return receipt.successful ? .copied : .failed("复制失败，请重试")
    }
    /// Finder文件复制通过实际文件操作报告结果，不把Command-V发送当成复制完成。
    private func copyFiles(_ sources: [URL], request: PasteRequest, receipt: WriteReceipt, expectedFingerprints: [ClipID: String]) async -> PasteOutcome {
        guard let target = request.target, target.bundleID == "com.apple.finder", applications.isAlive(target) else {
            return fallback(.other("请打开Finder文件夹后重试"), receipt: receipt)
        }
        // 允许前台仍为自身面板；用户已切到别的应用时不抢回Finder执行文件操作。
        if let current = applications.target(), current.pid != target.pid || current.bundleID != target.bundleID || current.launchedAt != target.launchedAt {
            return fallback(.other("目标已变化，请在Finder手动粘贴"), receipt: receipt)
        }
        closePanel?(false)
        guard applications.activate(target) else { return fallback(.other("请在Finder手动粘贴"), receipt: receipt) }
        let deadline = ContinuousClock.now + .milliseconds(500)
        while !applications.isFrontmost(target) && ContinuousClock.now < deadline {
            if let current = applications.target(), current.pid != target.pid { return fallback(.other("目标已变化，请在Finder手动粘贴"), receipt: receipt) }
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return fallback(.other("操作已取消，请在Finder手动粘贴"), receipt: receipt) }
        }
        guard applications.isAlive(target), applications.isFrontmost(target), board.matches(receipt) else {
            return fallback(.other("目标或剪贴板已变化，请重新选择"), receipt: receipt)
        }
        let destination: FinderDestination
        switch await finder.destination() {
        case .success(let value): destination = value
        case .failure(let error): return fallback(.other(error.message), receipt: receipt)
        }
        // 查询可能触发系统自动化授权；授权结束后再次核对窗口、应用、剪贴板及历史。
        guard applications.isAlive(target), applications.isFrontmost(target), board.matches(receipt) else {
            return fallback(.other("目标或剪贴板已变化，请重新选择"), receipt: receipt)
        }
        do { try await revalidate(request.ids, expectedFingerprints: expectedFingerprints) }
        catch StoreError.stalePreview { return .failed(.changedContent) }
        catch { return .failed(.other("内容已删除或到期，未复制文件")) }
        guard case .success(let current) = await finder.destination(), current == destination,
              applications.isFrontmost(target), board.matches(receipt) else {
            return fallback(.other("Finder目录或剪贴板已变化，请重新选择"), receipt: receipt)
        }
        let journal = copyJournal
        let report = await Task.detached(priority: .userInitiated) { FileObjectCopier.copy(sources, to: destination.directory, journal: journal) }.value
        // 已发布的项目不自动回滚；失败结果准确陈述实际完成数量。
        return report.failure == nil ? .filesCopied(report.message) : .failed(.other(report.message))
    }
    /// 所有提前回退也核对收据，切焦点并复制新内容时不能宣称旧内容已复制。
    private func fallback(_ reason: PasteOutcome.Fallback, receipt: WriteReceipt) -> PasteOutcome {
        board.matches(receipt) ? .fallback(reason) : .failed(.changedClipboard)
    }
}
