// 采集队列、独立暂停状态与精确自写过滤，by AI.Coding。
import AppKit
import LocalClipCore
import LocalClipPasteboardEvents
import os

/// 随 CaptureCoordinator 释放安全撤销原生事件监听与后台抢读器，不强引用协调器。
private final class PasteboardEventLifetime: Sendable {
    private let state = OSAllocatedUnfairLock<(token: UInt64, preReader: NativePasteboardPreReader?)>(initialState: (0, nil))

    func set(token: UInt64, preReader: NativePasteboardPreReader?) {
        let previous = state.withLock { current -> (UInt64, NativePasteboardPreReader?) in
            let old = current
            current = (token, preReader)
            return old
        }
        if previous.1 !== preReader { previous.1?.invalidate() }
        if previous.0 != 0 && previous.0 != token {
            LCInvalidatePasteboardEventToken(previous.0)
        }
    }

    func clear() {
        let previous = state.withLock { current -> (UInt64, NativePasteboardPreReader?) in
            let old = current
            current = (0, nil)
            return old
        }
        previous.1?.invalidate()
        if previous.0 != 0 {
            LCInvalidatePasteboardEventToken(previous.0)
        }
    }

    deinit {
        clear()
    }
}
@MainActor public final class CaptureCoordinator {
    private let board: any PasteboardClient
    private let store: any HistoryRepository
    private let clock: any ClipClock
    public private(set) var policy = SettingsSnapshot()
    public private(set) var state = "准备中"
    public private(set) var lastIgnored: (SkipReason, Instant)?
    public private(set) var capacityBlocked = false
    private var baseline: Int
    private var ownReceipt: WriteReceipt?
    private let preferChangeEvents: Bool
    public private(set) var usesChangeEvents = false
    private var lastHintedCount: Int?
    private var hintStarted = ContinuousClock.now
    private var hintReader: Task<Void, Never>?
    private var hintDelay: Task<Void, Never>?
    private var observationSession = UUID()
    private var preReader: NativePasteboardPreReader?
    private let eventLifetime = PasteboardEventLifetime()
    private var polling: Task<Void, Never>?
    private var draining: Task<Void, Never>?
    private var currentPreparation: Task<ClipboardSnapshot, Never>?
    // 只为队首图片预先生成同一份缩略图，提交顺序仍由 drain 决定。
    private var nextPreparation: Task<ClipboardSnapshot, Never>?
    private var finishing = false
    private var spaceWaiter: CheckedContinuation<Void, Never>?
    private var deferWorkerActivation = false
    private var activeReads = 0
    private var readWaiters: [CheckedContinuation<Void, Never>] = []
    private var queue: [ClipboardSnapshot] = []
    private var queueBytes: Int64 = 0
    /// 磁盘不足是唯一可确认未提交的瞬时错误：保留已解码快照（原captureID）有限重试；条数、字节、次数与退避都有上限，by AI.Coding。
    private var retries: [(snapshot: ClipboardSnapshot, epoch: UUID, attempt: Int)] = []
    private var retryTask: Task<Void, Never>?
    /// 首次重试等待；之后每次翻倍（默认1s/2s/4s，共3次）。测试可缩短。
    var retryDelay: Duration = .seconds(1)
    #if DEBUG
    /// 测试用屏障替代退避计时，按步骤放行重试而不依赖时间窗口，by AI.Coding。
    var retryBarrier: (() async -> Void)?
    #endif
    static let maxRetryAttempts = 3
    static let retryingState = "磁盘空间不足，稍后重试保存"
    /// 首次提交后不可用的那一条才是"结果未确认"；之后的复制在入口即被拒绝，确定未记录。
    private var storeUnavailable = false
    private var timedPauseActive = false
    private var pausePending = false
    // 新实例可恢复上次暂停；本次用户暂停一旦到达，启动不能再次覆盖，by AI.Coding。
    private var startupResumeAllowed = true
    private var captureEpoch = UUID()
    public var onState: ((String) -> Void)?
    public var onCommit: (() -> Void)?
    // 通过隐私策略后只使来源缓存失效，提交事件发布列表后才读取来源，by AI.Coding。
    public var onSourcePending: ((SourceAttribution) -> Void)?
    public init(board: any PasteboardClient, store: any HistoryRepository, clock: any ClipClock = SystemClock(), preferChangeEvents: Bool = false) {
        self.preferChangeEvents = preferChangeEvents
        self.board = board; self.store = store; self.clock = clock; baseline = board.changeCount
    }
    /// 恢复后按应用启动意图恢复手动开关，定时暂停与启动基线仍独立保留，by AI.Coding。
    public func start(resumeCapture: Bool = false) async throws {
        _ = try await store.recover()
        let stored = try await store.settings()
        if stored.revision >= policy.revision { policy = stored }
        // 已启用时不额外提交；只恢复手动暂停，不改隐私、期限或定时暂停，by AI.Coding。
        if resumeCapture && startupResumeAllowed && !pausePending && !policy.captureEnabled {
            var enabled = policy; enabled.captureEnabled = true
            let committed = try await store.updateCaptureSettings(enabled)
            // 等待提交时可能已有更新的暂停策略，不能发布旧版本，by AI.Coding。
            if committed.revision >= policy.revision { policy = committed }
        }
        _ = try await store.expire(at: clock.now())
        capacityBlocked = try await !store.canCapture()
        baseline = board.changeCount; timedPauseActive = (policy.pauseUntil ?? 0) > clock.now()
        setState(!policy.captureEnabled ? "用户暂停" : timedPauseActive ? "定时暂停" : capacityBlocked ? "容量已满" : "正常")
        polling?.cancel()
        stopObservingChanges()
        if preferChangeEvents {
            if let client = board as? MacPasteboardClient, let boardName = client.nativeEventBoardName {
                let reader = NativePasteboardPreReader(boardName: boardName, clock: client.eventClock, inferFrontmost: client.inferFrontmostForEvents) { [weak self] in
                    MainActor.assumeIsolated { self?.handlePreReaderWake() }
                }
                preReader = reader
                usesChangeEvents = true
                syncPreReader(discardFIFO: true)
                let token = LCStartPasteboardEventsOnQueue(self, reader.queue) { @Sendable [weak reader] in
                    reader?.handleEventOnWorkerQueue()
                }
                if token != 0 {
                    eventLifetime.set(token: token, preReader: reader)
                } else {
                    preReader = nil
                    usesChangeEvents = false
                    reader.invalidate()
                }
            } else {
                let token = LCStartPasteboardEventsOnQueue(self, nil) { [weak self] in
                    MainActor.assumeIsolated { self?.pasteboardDidChange() }
                }
                usesChangeEvents = token != 0
                if token != 0 {
                    eventLifetime.set(token: token, preReader: nil)
                }
            }
        }
        polling = Task { [weak self] in
            let clock = ContinuousClock()
            var previousStart = clock.now
            var burstUntil = previousStart
            while !Task.isCancelled {
                guard let interval = self?.pollInterval(inBurst: clock.now < burstUntil) else { return }
                do {
                    try await clock.sleep(until: previousStart + interval, tolerance: .milliseconds(2))
                } catch { return }
                guard let self, !Task.isCancelled else { return }
                previousStart = clock.now
                let previousHint = self.lastHintedCount
                let previousWorkerHint = self.preReader?.lastObservedEventCount
                let verifyHint = self.needsHintCheck(since: previousHint)
                let previousCount = self.baseline
                await self.poll()
                if verifyHint && self.usesChangeEvents && self.lastHintedCount == previousHint
                    && self.preReader?.lastObservedEventCount == previousWorkerHint {
                    // 对账先保存当前正文。给可能已在主队列排队的系统提示一次交接机会。
                    do { try await clock.sleep(for: .milliseconds(10)) } catch { return }
                    if !Task.isCancelled && !self.captureSuspended && self.lastHintedCount == previousHint
                        && self.preReader?.lastObservedEventCount == previousWorkerHint {
                        self.unsubscribe()
                    }
                }
                if self.baseline != previousCount { burstUntil = clock.now + .seconds(1) }
            }
        }
    }
    private var captureSuspended: Bool {
        pausePending || !policy.captureEnabled || capacityBlocked || (policy.pauseUntil ?? 0) > clock.now()
    }

    /// 仅在语义可证等价的原生事件路径启用后台抢读；排除列表非空时保留主线程原通路。
    private var allowsBackgroundPreRead: Bool {
        usesChangeEvents
            && !deferWorkerActivation
            && !pausePending
            && policy.captureEnabled
            && !capacityBlocked
            && !timedPauseActive
            && policy.excludedBundleIDs.isEmpty
    }

    private func syncPreReader(discardFIFO: Bool = false) {
        preReader?.sync(
            active: usesChangeEvents,
            epoch: captureEpoch,
            policy: policy,
            allowPreRead: allowsBackgroundPreRead,
            baseline: baseline,
            ownReceiptCount: ownReceipt?.count,
            discardFIFO: discardFIFO
        )
    }

    private func pollInterval(inBurst: Bool) -> Duration {
        if captureSuspended { return .milliseconds(200) }
        if usesChangeEvents { return .milliseconds(500) }
        return .milliseconds(inBurst ? 10 : 24)
    }

    private func needsHintCheck(since lastHint: Int?) -> Bool {
        guard usesChangeEvents, !captureSuspended else { return false }
        let current = board.changeCount
        if preReader?.lastObservedEventCount == current { return false }
        return current != baseline && current != lastHint
    }

    private func handlePreReaderWake() {
        preReader?.markMainWakeHandled()
        pasteboardDidChange(genuineHint: preReader?.lastObservedEventCount == board.changeCount)
    }

    func pasteboardDidChange(genuineHint: Bool = true) {
        guard usesChangeEvents, !finishing else { return }
        let count = board.changeCount
        let hasPreRead = preReader?.hasEntries == true
        if count != lastHintedCount {
            hintStarted = .now
            hintDelay?.cancel()
        } else if hasPreRead {
            hintDelay?.cancel()
        }
        if genuineHint { lastHintedCount = count }
        guard !captureSuspended, (count != baseline || hasPreRead), hintReader == nil else { return }
        let session = observationSession
        hintReader = Task { [weak self] in
            defer { if self?.observationSession == session { self?.hintReader = nil } }
            while !Task.isCancelled {
                guard let self, self.usesChangeEvents, !self.finishing, !self.captureSuspended else { return }
                if self.activeReads > 0 {
                    await withCheckedContinuation { self.readWaiters.append($0) }
                    continue
                }
                let before = self.board.changeCount
                await self.poll()
                if self.preReader?.hasEntries == true { continue }
                if self.preReader != nil && self.allowsBackgroundPreRead { return }
                let current = self.board.changeCount
                guard current != self.baseline else { return }
                if current != before { continue }
                // clearContents 可先通知，再由写入方在同一代填入正文。只在该代未处理时补读。
                let age = self.hintStarted.duration(to: .now)
                // 持续空板保留未读基线，交由对账或下一次事件接手，避免永久高频补读。
                guard age < .seconds(1) else { return }
                let interval = Duration.milliseconds(age < .milliseconds(100) ? 10 : 24)
                let delay = Task<Void, Never> { try? await Task.sleep(for: interval) }
                self.hintDelay = delay
                await delay.value
                guard self.observationSession == session else { return }
                self.hintDelay = nil
            }
        }
    }

    private func unsubscribe() {
        if usesChangeEvents { LCStopPasteboardEvents(self) }
        eventLifetime.clear()
        preReader = nil
        usesChangeEvents = false
        lastHintedCount = nil
    }

    private func stopObservingChanges() {
        unsubscribe()
        observationSession = UUID()
        hintDelay?.cancel()
        hintDelay = nil
        hintReader?.cancel()
        hintReader = nil
    }

    /// 停止采集，不主动替换系统剪贴板。
    public func stop() {
        stopObservingChanges()
        polling?.cancel(); polling = nil; draining?.cancel(); draining = nil; rebaseline()
    }
    private var hasUnreadGeneration: Bool {
        polling != nil && !timedPauseActive && !pausePending && policy.captureEnabled
            && !capacityBlocked && (policy.pauseUntil ?? 0) <= clock.now() && board.changeCount != baseline
    }
    var hasPendingWork: Bool { preReader != nil || activeReads > 0 || draining != nil || retryTask != nil || hasUnreadGeneration || (preReader?.hasEntries == true) }

    /// 轮询期间发起退出时，先完成在途读取，再按原策略检查一次尚未读取的剪贴板。
    func drainForTermination(reply: () -> Void) async {
        finishing = true
        syncPreReader()
        defer { finishing = false; syncPreReader() }
        if activeReads > 0 {
            await withCheckedContinuation { readWaiters.append($0) }
        }
        if hasUnreadGeneration || preReader != nil { await readCurrentGeneration() }
        await draining?.value
        await retryTask?.value
        reply()
    }

    public func stopAndDrain() async {
        await drainForTermination { stop() }
    }

    /// 配置更新保留已采集队列；只有暂停状态转变需要丢弃和重建基线，by AI.Coding。
    public func updatePolicy(_ policy: SettingsSnapshot) {
        let previouslyHandledByWorker = allowsBackgroundPreRead
        let now = clock.now()
        let wasPaused = pausePending || !self.policy.captureEnabled || (self.policy.pauseUntil ?? 0) > now
        let isPaused = !policy.captureEnabled || (policy.pauseUntil ?? 0) > now
        if !policy.captureEnabled { startupResumeAllowed = false }
        self.policy = policy; pausePending = false
        if preReader != nil, activeReads > 0, !previouslyHandledByWorker, allowsBackgroundPreRead {
            deferWorkerActivation = true
        }
        if wasPaused != isPaused || isPaused { rebaseline() }
        timedPauseActive = (policy.pauseUntil ?? 0) > now
        syncPreReader()
        setState(!policy.captureEnabled ? "用户暂停" : capacityBlocked ? "容量已满" : retries.isEmpty ? "正常" : Self.retryingState)
    }
    /// 用户删除或清理历史后丢弃待补存快照，避免数秒后把刚删除的内容写回，by AI.Coding。
    public func discardPendingRetries() {
        guard !retries.isEmpty else { return }
        retries.removeAll(); retryTask?.cancel(); retryTask = nil
        setState(capacityBlocked ? "容量已满" : "正常")
    }
    /// 暂停、恢复和容量状态转变才失效在途快照，普通设置不能吞复制。
    public func rebaseline() {
        captureEpoch = UUID(); baseline = board.changeCount; queue.removeAll(); queueBytes = 0
        syncPreReader(discardFIFO: true)
        signalQueueSpace()
        currentPreparation?.cancel(); currentPreparation = nil
        nextPreparation?.cancel(); nextPreparation = nil
        retries.removeAll(); retryTask?.cancel(); retryTask = nil
    }
    /// 离开排除应用时推进计数，覆盖两次轮询之间的复制；关闭该选项时不影响采集。
    public func applicationDidDeactivate(_ bundleID: String?) {
        guard policy.pauseWhenExcludedFrontmost, let bundleID, policy.excludedBundleIDs.contains(bundleID) else { return }
        // 已通过过滤的队列仍须入库，只跳过离开前尚未读取的剪贴板世代。
        baseline = board.changeCount
        syncPreReader(discardFIFO: true)
    }
    /// 激活事实只刷新滞留文案，不修改采集基线；排除应用之间切换仍保留提示，by AI.Coding。
    func applicationDidActivate(_ bundleID: String?) {
        guard state == "排除应用在前台，未采集", let bundleID,
              !policy.excludedBundleIDs.contains(bundleID) else { return }
        setState(capacityBlocked ? "容量已满" : "正常")
    }
    /// 用户请求暂停即阻止在途快照，持久化完成前不假装配置已经保存，by AI.Coding。
    public func requestPause() { startupResumeAllowed = false; pausePending = true; rebaseline(); setState("正在暂停") }
    /// 写入阶段同步在 MainActor 内完成，计数与指纹是精确收据。
    public func recordOwnWrite(_ receipt: WriteReceipt) {
        ownReceipt = receipt
        syncPreReader()
        if usesChangeEvents { pasteboardDidChange() }
    }
    /// 容量恢复不覆盖主动暂停；不会重采旧剪贴板。
    public func refreshCapacity() async {
        do {
            let blocked = try await !store.canCapture()
            if blocked != capacityBlocked { capacityBlocked = blocked; rebaseline() }
            setState(!policy.captureEnabled ? "用户暂停" : capacityBlocked ? "容量已满" : "正常")
        } catch { setState("存储异常") }
    }
    private func checkCaptureActive() -> Bool {
        let timed = (policy.pauseUntil ?? 0) > clock.now()
        if timed != timedPauseActive { timedPauseActive = timed; rebaseline(); setState(timed ? "定时暂停" : "正常"); return false }
        if timed || pausePending || !policy.captureEnabled || capacityBlocked {
            baseline = board.changeCount
            syncPreReader(discardFIFO: true)
            return false
        }
        return true
    }
    private func checkOwnReceiptIfCurrent() -> Bool {
        // 精确自写收据先于正文读取，避免为随后丢弃的PNG恢复触发昂贵的TIFF生成。
        // matches读取标记期间也可能发生用户复制，因此再次核对计数，不能跳过新世代。
        if let receipt = ownReceipt, receipt.successful, board.changeCount == receipt.count,
           board.matches(receipt), board.changeCount == receipt.count {
            baseline = receipt.count; ownReceipt = nil; syncPreReader(); ignored(.selfWrite); return false
        }
        return true
    }
    /// 每轮仅观察一次变化，有界队列不吞掉已排队内容。
    private func readyToRead() -> Bool {
        checkCaptureActive() && checkOwnReceiptIfCurrent()
    }
    public func tick() {
        if preReader != nil && usesChangeEvents { pasteboardDidChange(); return }
        guard !finishing, readyToRead() else { return }
        handle(board.capture(after: baseline, policy: policy))
    }
    /// 系统IPC等待期间不占主线程；暂停世代失效后不发布旧读取结果。
    public func poll() async {
        guard !finishing else { return }
        await readCurrentGeneration()
    }

    private func readCurrentGeneration() async {
        guard activeReads == 0 else { return }
        activeReads += 1
        defer {
            activeReads -= 1
            if activeReads == 0 && deferWorkerActivation {
                deferWorkerActivation = false
                syncPreReader()
                if usesChangeEvents && allowsBackgroundPreRead { preReader?.resumeAfterPolicyChange() }
            }
            if activeReads == 0 && !readWaiters.isEmpty {
                let waiters = readWaiters
                readWaiters.removeAll()
                for waiter in waiters { waiter.resume() }
            }
        }
        var fallbackGeneration: Int?
        if let preReader, let client = board as? MacPasteboardClient {
            let epoch = captureEpoch
            let workerOwnsRead = allowsBackgroundPreRead
            var needsSpace: Bool
            repeat {
                needsSpace = false
                let unread = board.changeCount != baseline
                if unread || finishing || preReader.hasEntries {
                    let status = await preReader.reconcile(readLatest: workerOwnsRead && unread, seal: finishing)
                    fallbackGeneration = status.fallback
                    needsSpace = status.needsSpace
                }
                guard !Task.isCancelled, epoch == captureEpoch, self.preReader === preReader else { return }
                var consumed = false
                while let entry = preReader.firstEntry(matching: epoch) {
                    guard checkCaptureActive(), !Task.isCancelled else { return }
                    if entry.changeCount != baseline {
                        let outcome = client.materialize(entry, policy: policy)
                        if case .snapshot(let snapshot) = outcome {
                            let bytes = snapshot.payload.byteCount
                            while !hasQueueSpace(for: bytes), !Task.isCancelled, capturable(epoch) {
                                await withCheckedContinuation { spaceWaiter = $0 }
                            }
                            guard !Task.isCancelled, capturable(epoch) else { return }
                            if accept(snapshot) { enqueue(snapshot) }
                        } else {
                            handle(outcome)
                        }
                    }
                    preReader.consume(entry)
                    consumed = true
                }
                if !finishing && consumed && fallbackGeneration != board.changeCount && board.changeCount != baseline {
                    needsSpace = true
                }
            } while needsSpace && workerOwnsRead && !Task.isCancelled
            // 普通采集只由串行工作者读取。主线程只接手明确交给它的那一代，例如自写收据。
            if workerOwnsRead && allowsBackgroundPreRead {
                guard let expected = fallbackGeneration, board.changeCount == expected, baseline != expected else { return }
            } else {
                fallbackGeneration = nil
            }
        }
        guard !Task.isCancelled, readyToRead() else { return }
        let epoch = captureEpoch, readBaseline = baseline
        let outcome: CaptureOutcome
        if let expected = fallbackGeneration, let native = board as? MacPasteboardClient {
            outcome = await native.captureAsync(after: readBaseline, policy: policy, only: expected)
        } else {
            outcome = await board.captureAsync(after: readBaseline, policy: policy)
        }
        guard !Task.isCancelled, epoch == captureEpoch, readBaseline == baseline, !pausePending, policy.captureEnabled else { return }
        guard case .snapshot(let snapshot) = outcome else { handle(outcome); return }
        guard accept(snapshot) else { return }
        let bytes = snapshot.payload.byteCount
        // 在等待队列空间前核销这一代的收据。等待期间的新收据与离开排除应用的基线继续有效。
        while bytes <= 64 * MiB, !hasQueueSpace(for: bytes), !Task.isCancelled, capturable(epoch) {
            await withCheckedContinuation { spaceWaiter = $0 }
        }
        guard !Task.isCancelled, capturable(epoch) else { return }
        enqueue(snapshot)
    }
    private func hasQueueSpace(for bytes: Int64) -> Bool {
        queue.count < 8 && queueBytes + bytes <= 64 * MiB
    }

    private func signalQueueSpace() {
        spaceWaiter?.resume()
        spaceWaiter = nil
    }

    private func handle(_ outcome: CaptureOutcome) {
        switch outcome {
        case .noChange: return
        case .skipped(.changedDuringRead, _):
            // 最新一代可能刚刚稳定，下一轮重新核对类型、来源和正文。
            ignored(.changedDuringRead)
        case .skipped(let reason, let count):
            baseline = count
            if let receipt = ownReceipt, receipt.count == count { ownReceipt = nil; syncPreReader(); ignored(.selfWrite); return }
            if let receipt = ownReceipt, receipt.count < count { ownReceipt = nil }
            syncPreReader()
            if reason == .excluded && policy.pauseWhenExcludedFrontmost { setState("排除应用在前台，未采集") }; ignored(reason)
        case .snapshot(let snapshot):
            if accept(snapshot) { enqueue(snapshot) }
        }
    }

    private func accept(_ snapshot: ClipboardSnapshot) -> Bool {
        baseline = snapshot.changeCount
        guard !pausePending, policy.captureEnabled else { syncPreReader(); ignored(.paused); return false }
        defer {
            if let receipt = ownReceipt, receipt.count <= snapshot.changeCount { ownReceipt = nil }
            syncPreReader()
        }
        if let receipt = ownReceipt, receipt.count == snapshot.changeCount,
           !receipt.successful || board.matches(receipt) {
            ignored(.selfWrite)
            return false
        }
        return true
    }

    private func enqueue(_ snapshot: ClipboardSnapshot) {
        let bytes = snapshot.payload.byteCount
        guard hasQueueSpace(for: bytes) else { ignored(.busy); return }
        queue.append(snapshot)
        queueBytes += bytes
        if queue.count == 1 { prepareNextImage() }
        if draining == nil { draining = Task { [weak self] in await self?.drain() } }
    }
    private func prepareNextImage() {
        guard let raw = queue.first,
              raw.payload.items.contains(where: { item in
                  item.representations.contains { [SupportedType.png, SupportedType.tiff, SupportedType.jpeg].contains($0.type) }
              }) else { return }
        nextPreparation = prepare(raw)
    }

    private func prepare(_ raw: ClipboardSnapshot) -> Task<ClipboardSnapshot, Never> {
        let timing = policy.timingEnabled
        return Task.detached(priority: .utility) {
            let started = ContinuousClock.now
            guard !Task.isCancelled else { return raw }
            var decoded = ContentDecoder.decode(raw)
            if !Task.isCancelled, [.image, .mixed].contains(decoded.payload.kind),
               case .image(let data) = ThumbnailRenderer.render(decoded.payload) { decoded.thumbnail = data }
            if timing { StageTiming.record("capture_decode", since: started, count: decoded.payload.items.count) }
            return decoded
        }
    }

    private func drain() async {
        while !queue.isEmpty && !Task.isCancelled {
            let epoch = captureEpoch
            let raw = queue.removeFirst(); queueBytes -= raw.payload.byteCount
            signalQueueSpace()
            let preparation = nextPreparation ?? prepare(raw)
            currentPreparation = preparation
            nextPreparation = nil
            prepareNextImage()
            let snapshot = await preparation.value
            // stop() 之后可能已有新的 drain 接管队列。
            guard !Task.isCancelled else { return }
            currentPreparation = nil
            guard capturable(epoch) else { ignored(.paused); continue }
            await save(snapshot, epoch: epoch, attempt: 0)
        }
        if !Task.isCancelled { draining = nil }
    }
    /// 暂停、定时暂停与世代失效后，在途或等待重试的快照都不能落库。
    private func capturable(_ epoch: UUID) -> Bool { !pausePending && policy.captureEnabled && (policy.pauseUntil ?? 0) <= clock.now() && epoch == captureEpoch }
    /// attempt：已失败次数；每次提交前都用最新持久策略重新校验暂停、排除与敏感规则。
    private func save(_ snapshot: ClipboardSnapshot, epoch: UUID, attempt: Int) async {
        var snapshot = snapshot
        do {
            // UI偏好、收藏、分类提交不改变复制资格；用最新策略重新校验并盖章。
            var result: IngestResult?
            for _ in 0..<3 {
                let persisted = try await store.settings()
                guard epoch == captureEpoch, !pausePending else { break }
                if let reason = persisted.rejection(source: snapshot.source, types: snapshot.payload.items.map(\.declaredTypes), at: clock.now()) {
                    result = .skipped(reason); break
                }
                snapshot.policyRevision = persisted.revision
                onSourcePending?(snapshot.source)
                do { result = try await store.ingest(snapshot, at: snapshot.capturedAt); break }
                catch StoreError.policyChanged { continue }
            }
            guard let result else { ignored(epoch == captureEpoch ? .busy : .paused); return }
            switch result {
            case .inserted, .deduplicated:
                // 只为新内容出声；虚拟机/远程桌面同步会反复写回相同内容，去重命中不响，by AI.Coding。
                if case .inserted = result, policy.captureSounds { NSSound(named: "Pop")?.play() }
                setState("正常"); onCommit?()
                do { _ = try await store.expire(at: clock.now()) }
                catch { setState("已记录；期限清理失败，未报告释放") }
            // 空白复制静默丢弃，不进入“最近忽略”提示，by AI.Coding。
            case .skipped(.blank): setState("正常")
            case .skipped(let reason): ignored(reason)
            }
        } catch StoreError.policyChanged { ignored(.paused) }
        catch StoreError.quotaExceeded {
            do {
                capacityBlocked = try await !store.canCapture()
                if capacityBlocked { rebaseline() }
                setState(capacityBlocked ? "容量已满，未记录新内容" : "容量不足，本条未记录")
            } catch { setState("容量状态读取失败，未记录") }
        }
        // SQLITE_FULL与空间预检都在COMMIT成功之前，事务已回滚，可确认未提交；超出次数或上限后如实报告未记录。
        catch StoreError.diskFull { setState(scheduleRetry(snapshot, epoch: epoch, attempt: attempt + 1) ? Self.retryingState : "磁盘空间不足，未记录") }
        // 已提交但随后不可用：结果无法确认，不自动重放，等待存储恢复；此后的复制在入口即被拒绝。
        catch StoreError.postCommitUnavailable {
            setState(storeUnavailable ? "存储需恢复，未记录" : "存储需恢复，本条结果尚未确认"); storeUnavailable = true
        }
        catch { setState("存储异常，未记录") }
    }
    private func scheduleRetry(_ snapshot: ClipboardSnapshot, epoch: UUID, attempt: Int) -> Bool {
        guard attempt <= Self.maxRetryAttempts, epoch == captureEpoch, retries.count < 4,
              retries.reduce(snapshot.payload.byteCount, { $0 + $1.snapshot.payload.byteCount }) <= 64 * MiB else { return false }
        retries.append((snapshot, epoch, attempt))
        if retryTask == nil { retryTask = Task { [weak self] in await self?.runRetries() } }
        return true
    }
    /// 按入队顺序逐条退避重试；不阻塞新复制的drain，暂停或重建基线时整体作废。
    private func runRetries() async {
        while let attempt = retries.first?.attempt {
            #if DEBUG
            if let retryBarrier { await retryBarrier() } else { do { try await Task.sleep(for: retryDelay * (1 << (attempt - 1))) } catch { return } }
            #else
            do { try await Task.sleep(for: retryDelay * (1 << (attempt - 1))) } catch { return }
            #endif
            // 计时器到点后才被取消时sleep不再抛错；先复核，再弹出实际要处理的条目。
            guard !Task.isCancelled else { return }
            guard !retries.isEmpty else { break }
            let next = retries.removeFirst()
            guard capturable(next.epoch) else { ignored(.paused); continue }
            await save(next.snapshot, epoch: next.epoch, attempt: next.attempt)
            if Task.isCancelled { return }
        }
        retryTask = nil
        // 最后一次补存以跳过结束时不残留"稍后重试"。
        if state == Self.retryingState { setState(capacityBlocked ? "容量已满" : "正常") }
    }
    /// 忽略状态只有类别与时间，不包含正文或 URL。
    private func ignored(_ reason: SkipReason) { lastIgnored = (reason, clock.now()); onState?(state) }
    /// 暂停优先展示，独立容量状态仍保留。
    private func setState(_ value: String) { state = pausePending ? "正在暂停" : (policy.pauseUntil ?? 0) > clock.now() ? "定时暂停" : policy.captureEnabled ? value : "用户暂停"; onState?(state) }
}
