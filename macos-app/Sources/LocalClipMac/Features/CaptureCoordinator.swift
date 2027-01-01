// 采集队列、独立暂停状态与精确自写过滤，by AI.Coding。
import AppKit
import LocalClipCore
import LocalClipPasteboardEvents
import os

#if DEBUG
enum CaptureTrace: Hashable, Sendable {
    case observed, bodyRead, queueUnavailable, enqueued, stored, skipped(SkipReason)
    case emptyPublication, publicationSettling, temporarilyUnavailable, generationChanged, bodyScheduled, bodyStarted, bodyReturned
}
#endif

/// 只在连续观察到紧邻的变化时短暂加密采样。单次复制、空闲和事件对账保持原间隔。
struct PasteboardPollingCadence {
    private var previousChange: ContinuousClock.Instant?
    private var rapidUntil: ContinuousClock.Instant?

    mutating func observedChange(at now: ContinuousClock.Instant) {
        if let previousChange, previousChange.duration(to: now) < .milliseconds(20) {
            rapidUntil = now + .milliseconds(100)
        }
        previousChange = now
    }

    func interval(at now: ContinuousClock.Instant) -> Duration {
        if let rapidUntil, now < rapidUntil { return .milliseconds(5) }
        if let previousChange, previousChange.duration(to: now) < .seconds(1) { return .milliseconds(10) }
        return .milliseconds(24)
    }
}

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
    // 缺提示后保留订阅，下一次独立的真实变化可以恢复事件采集，不必重启应用。
    private var subscribed = false
    public var usesChangeEvents: Bool { subscribed && eventFallback == nil }
    /// 原生工作队列看到的系统提示，定时核对及手动补读不计入。
    var observedEventCount: Int? { preReader?.lastObservedEventCount }
    private var missedGeneration: Int?
    enum EventFallback { case registrationFailed, missingHint }
    private(set) var eventFallback: EventFallback?
    private var lastHintedCount: Int?
    private var hintStarted = ContinuousClock.now
    private var hintReader: Task<Void, Never>?
    private var hintDelay: Task<Void, Never>?
    private var observationSession = UUID()
    private var preReader: NativePasteboardPreReader?
    private let eventLifetime = PasteboardEventLifetime()
    private var polling: Task<Void, Never>?
    private var waitingForNextCheck = false
    private var draining: Task<Void, Never>?
    private var currentPreparation: Task<ClipboardSnapshot, Never>?
    // 只为队首图片预先生成同一份缩略图，提交顺序仍由 drain 决定。
    private var nextPreparation: Task<ClipboardSnapshot, Never>?
    private var finishing = false
    private var spaceWaiter: CheckedContinuation<Void, Never>?
    private var deferWorkerActivation = false
    private var activeReads = 0
    private var readPermission: PasteboardReadPermission?
    private var filePreparation: (source: SourceAttribution, permission: PasteboardReadPermission, task: Task<ClipboardSnapshot, Never>)?
    private var unavailable = PasteboardReadRetries()
    private var sleeping = false
    private var readWaiters: [CheckedContinuation<Void, Never>] = []
    private var queue: [ClipboardSnapshot] = []
    private var queueBytes: Int64 = 0
    private let captureSession = UUID().uuidString
    private var captureOrder: Int64 = 0
    /// 磁盘不足是唯一可确认未提交的瞬时错误：保留已解码快照（原captureID）有限重试；条数、字节、次数与退避都有上限，by AI.Coding。
    private var retries: [(snapshot: ClipboardSnapshot, epoch: UUID, attempt: Int)] = []
    private var retryTask: Task<Void, Never>?
    private var captureCommitBusy = false
    private var captureCommitWaiters: [CheckedContinuation<Void, Never>] = []
    private var pendingEnqueue: ClipboardSnapshot?
    private var pendingFirstWrite: ClipboardSnapshot?
    private var discardedCaptureIDs = Set<String>()
    // 同一代可能从后台转给主通路（或反向交接）。删除结果随世代保留，不绑定单次 IPC。
    private struct ReadDeletion {
        var cleared = false
        var fingerprints = Set<String>()
    }
    private var readDeletions: [Int: ReadDeletion] = [:]
    /// 首次重试等待；之后每次翻倍（默认1s/2s/4s，共3次）。测试可缩短。
    var retryDelay: Duration = .seconds(1)
    #if DEBUG
    /// 测试用屏障替代退避计时，按步骤放行重试而不依赖时间窗口，by AI.Coding。
    var retryBarrier: (() async -> Void)?
    /// 在截止前与恢复就绪之间插入可重复的测试操作。
    var timedResumeBarrier: (() async -> Void)?
    var afterPeriodicPollForTesting: ((ContinuousClock.Instant) -> Void)?
    var beforeCaptureCommit: ((Int) async -> Void)?
    var acceptedSnapshotForTesting: ((ClipboardSnapshot) -> Void)?
    var storedSnapshotForTesting: ((ClipboardSnapshot, IngestResult) -> Void)?
    var committingChangeCount: Int? { pendingFirstWrite?.changeCount }
    var waitingForQueueSpace: Bool { spaceWaiter != nil }
    var preparingFileCopiesForTesting: Bool { filePreparation != nil }
    var traceForTesting: (@Sendable (Int, CaptureTrace) -> Void)? {
        didSet {
            let trace = traceForTesting
            (board as? MacPasteboardClient)?.traceForTesting = trace
            preReader?.traceForTesting.withLock { $0 = trace }
        }
    }
    /// 仅用于命名板回归，屏障运行在后台读取线程，不能阻塞主线程。
    func beforeWorkerReadForTesting(_ callback: (@Sendable () -> Bool)?) {
        preReader?.beforeReadingBody.withLock { $0 = callback }
    }
    func enqueuePreReaderOperationForTesting(_ operation: @escaping @Sendable () -> Void) {
        preReader?.queue.async(execute: operation)
    }
    /// 注入已封存的内存快照。没有系统订阅，也不会打开剪贴板。
    func installSealedPreReadsForTesting(_ snapshots: [ClipboardSnapshot]) async {
        let reader = NativePasteboardPreReader(boardName: "", clock: clock, inferFrontmost: false) {}
        _ = await reader.reconcile(readLatest: false, seal: true)
        preReader = reader
        subscribed = true
        syncPreReader(discardFIFO: true)
        reader.bufferForTesting(snapshots)
    }
    #endif
    static let maxRetryAttempts = 3
    static let retryingState = "磁盘空间不足，稍后重试保存"
    /// 首次提交后不可用的那一条才是"结果未确认"；之后的复制在入口即被拒绝，确定未记录。
    private var storeUnavailable = false
    private var timedPauseActive = false
    private var timedResume: Task<Void, Never>?
    var isTimedPausePending: Bool { timedPauseActive }
    private var pausePending = false
    // 新实例可恢复上次暂停；本次用户暂停一旦到达，启动不能再次覆盖，by AI.Coding。
    private var startupResumeAllowed = true
    private var captureEpoch = UUID()
    /// 更新启动在完成存储恢复后等待安装器确认，之后才建立本次采集基线。
    var beforeMonitoring: (() async throws -> Void)?
    public var onState: ((String) -> Void)?
    public var onCommit: (() -> Void)?
    // 通过隐私策略后只使来源缓存失效，提交事件发布列表后才读取来源，by AI.Coding。
    public var onSourcePending: ((SourceAttribution) -> Void)?
    /// 只有原生剪贴板默认订阅，其他客户端须显式选择，避免占用进程唯一的系统监听。
    public init(board: any PasteboardClient, store: any HistoryRepository, clock: any ClipClock = SystemClock(), preferChangeEvents: Bool? = nil) {
        self.preferChangeEvents = preferChangeEvents ?? ((board as? MacPasteboardClient)?.nativeEventBoardName != nil)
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
        try await beforeMonitoring?()
        try Task.checkCancellation()
        beginMonitoring(initialStart: true)
    }

    /// 监听从当前世代起步；换包失败后也用新基线，不补读暂停监听期间的正文。
    private func beginMonitoring(initialStart: Bool) {
        let wasTimedPaused = timedPauseActive
        baseline = board.changeCount; timedPauseActive = (policy.pauseUntil ?? 0) > clock.now()
        if initialStart || (wasTimedPaused != timedPauseActive && !storeUnavailable) {
            setState(!policy.captureEnabled ? "用户暂停" : timedPauseActive ? "定时暂停" : capacityBlocked ? "容量已满" : "正常")
        }
        stopObservingChanges()
        eventFallback = nil
        if preferChangeEvents {
            if let client = board as? MacPasteboardClient, let boardName = client.nativeEventBoardName {
                let reader = NativePasteboardPreReader(boardName: boardName, clock: client.eventClock, inferFrontmost: client.inferFrontmostForEvents) { [weak self] in
                    MainActor.assumeIsolated { self?.handlePreReaderWake() }
                }
                preReader = reader
                subscribed = true
                syncPreReader(discardFIFO: true)
                let token = LCStartPasteboardEventsOnQueue(self, reader.queue) { @Sendable [weak reader] in
                    reader?.handleEventOnWorkerQueue()
                }
                // 注册失败仍可串行补读原生板。显式关闭事件时才完全走普通轮询。
                subscribed = token != 0
                eventLifetime.set(token: token, preReader: reader)
            } else {
                let token = LCStartPasteboardEventsOnQueue(self, nil) { [weak self] in
                    MainActor.assumeIsolated { self?.pasteboardDidChange() }
                }
                subscribed = token != 0
                if token != 0 {
                    eventLifetime.set(token: token, preReader: nil)
                }
            }
            if !usesChangeEvents { eventFallback = .registrationFailed }
            // 注册过程也可能发生外部复制。只补读新世代，不把旧内容算成新复制。
            if (usesChangeEvents || preReader != nil) && board.changeCount != baseline {
                preReader?.resumeAfterPolicyChange()
                pasteboardDidChange(genuineHint: false)
            }
        }
        startPeriodicChecks()
        scheduleTimedResume()
    }

    /// 到点单独重建隐私基线，常规轮询仍负责系统时间改变等情况。
    private func scheduleTimedResume() {
        timedResume?.cancel()
        timedResume = nil
        guard polling != nil, !sleeping, !pausePending, policy.captureEnabled, timedPauseActive,
              let deadline = policy.pauseUntil else { return }
        let now = clock.now()
        let (remaining, overflow) = deadline.subtractingReportingOverflow(now)
        let delay = Duration.milliseconds(deadline > now ? (overflow ? dayMS : min(remaining, dayMS)) : 0)
        timedResume = Task { [weak self] in
            do {
                #if DEBUG
                if let barrier = self?.timedResumeBarrier { await barrier() }
                else { try await Task.sleep(for: delay) }
                #else
                try await Task.sleep(for: delay)
                #endif
            } catch { return }
            guard let self, !Task.isCancelled, !self.finishing else { return }
            self.timedResume = nil
            if self.clock.now() < deadline { self.scheduleTimedResume(); return }
            if !self.checkCaptureActive(), self.waitingForNextCheck { self.startPeriodicChecks() }
        }
    }

    /// 更换采集策略时可以提前结束睡眠，不能取消已经开始的读取。
    private func startPeriodicChecks() {
        polling?.cancel()
        waitingForNextCheck = false
        polling = Task { [weak self] in
            let clock = ContinuousClock()
            var previousStart = clock.now
            var cadence = PasteboardPollingCadence()
            while !Task.isCancelled {
                guard let interval = self?.pollInterval(cadence: cadence) else { return }
                let timeSensitivePreflight = self?.requiresFrontmostPreflight == true && interval <= .milliseconds(20)
                self?.waitingForNextCheck = true
                if let reader = self?.preReader, self?.allowsBackgroundPreRead == true, interval == .milliseconds(500) {
                    await reader.waitForHealthCheck(until: previousStart + interval)
                } else {
                    do {
                        try await clock.sleep(until: previousStart + interval, tolerance: timeSensitivePreflight ? .zero : .milliseconds(2))
                    } catch { return }
                }
                guard let self, !Task.isCancelled else { return }
                self.waitingForNextCheck = false
                previousStart = clock.now
                let previousHint = self.lastHintedCount
                let previousWorkerHint = self.preReader?.lastObservedEventCount
                let unhintedGeneration = self.generationNeedingHintCheck(since: previousHint)
                let previousCount = self.baseline
                await self.poll()
                #if DEBUG
                self.afterPeriodicPollForTesting?(.now)
                #endif
                if let unhintedGeneration, self.usesChangeEvents, self.lastHintedCount == previousHint
                    && self.preReader?.lastObservedEventCount == previousWorkerHint {
                    // 对账先保存当前正文。给可能已在主队列排队的系统提示一次交接机会。
                    do { try await clock.sleep(for: .milliseconds(10)) } catch { return }
                    if !Task.isCancelled && !self.captureSuspended && self.lastHintedCount == previousHint
                        && self.preReader?.lastObservedEventCount == previousWorkerHint {
                        self.fallBackToPolling(missing: unhintedGeneration)
                    }
                }
                if !self.captureSuspended && !self.usesChangeEvents && self.baseline != previousCount {
                    cadence.observedChange(at: clock.now)
                }
            }
        }
    }
    private var captureSuspended: Bool {
        sleeping || timedPauseActive || pausePending || !policy.captureEnabled || capacityBlocked || (policy.pauseUntil ?? 0) > clock.now()
    }
    private var requiresFrontmostPreflight: Bool {
        policy.pauseWhenExcludedFrontmost && !policy.excludedBundleIDs.isEmpty
    }

    /// 订阅暂时漏提示时也保留原生串行抢读，避免让正在等待入库的主线程成为唯一采集入口。
    private var allowsBackgroundPreRead: Bool {
        preReader != nil
            && (usesChangeEvents || (board as? MacPasteboardClient)?.nativeEventBoardName != nil)
            && !sleeping
            && !deferWorkerActivation
            && !pausePending
            && policy.captureEnabled
            && !capacityBlocked
            && !timedPauseActive
            && !requiresFrontmostPreflight
    }

    private func syncPreReader(discardFIFO: Bool = false, skipToWakeBaseline: Bool = false) {
        preReader?.sync(
            // 停止订阅时仍持有预读器，直到已经获准的 FIFO 交给采集队列。
            active: true,
            epoch: captureEpoch,
            policy: policy,
            allowPreRead: allowsBackgroundPreRead,
            baseline: baseline,
            ownReceiptCount: ownReceipt?.count,
            discardFIFO: discardFIFO,
            skipToWakeBaseline: skipToWakeBaseline
        )
    }

    private func pollInterval(cadence: PasteboardPollingCadence) -> Duration {
        if captureSuspended { return .milliseconds(200) }
        // 原生后台在漏提示时也能唤醒消费者。主线程仅保留低频健康核对，避免两套高速定时器。
        if preReader != nil && allowsBackgroundPreRead { return .milliseconds(500) }
        // 前台排除检查走主线程的保底采样，事件失效时仍先核验前台再读取正文。
        if usesChangeEvents, preReader == nil { return .milliseconds(500) }
        let interval = cadence.interval(at: .now)
        return requiresFrontmostPreflight ? min(interval, .milliseconds(20)) : interval
    }

    private func generationNeedingHintCheck(since lastHint: Int?) -> Int? {
        guard usesChangeEvents, !captureSuspended else { return nil }
        let current = board.changeCount
        if preReader?.lastObservedEventCount == current || ownReceipt?.count == current { return nil }
        return (current != baseline || preReader?.unhintedGeneration == current) && current != lastHint ? current : nil
    }

    /// 消费后台唤醒；只有工作线程收到该代通知才允许结束降级。
    private func handlePreReaderWake() {
        preReader?.markMainWakeHandled()
        pasteboardDidChange(genuineHint: preReader?.lastObservedEventCount == board.changeCount)
    }

    /// 只有后续外部世代的通知可恢复事件模式。保底读取尚未结束时先完成交接。
    func pasteboardDidChange(genuineHint: Bool = true) {
        guard (subscribed || preReader != nil), !finishing else { return }
        let count = board.changeCount
        if eventFallback == .missingHint, genuineHint, !captureSuspended, count != missedGeneration,
           count != baseline, count != ownReceipt?.count {
            if preReader != nil && activeReads > 0 && !allowsBackgroundPreRead { deferWorkerActivation = true }
            eventFallback = nil
            missedGeneration = nil
            syncPreReader()
        }
        guard usesChangeEvents || (preReader != nil && allowsBackgroundPreRead) else { return }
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
                guard let self, self.usesChangeEvents || (self.preReader != nil && self.allowsBackgroundPreRead),
                      !self.finishing, !self.captureSuspended else { return }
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
                let interval: Duration
                if age < .milliseconds(10) { interval = .milliseconds(3) }
                else if age < .milliseconds(100) { interval = .milliseconds(10) }
                else { interval = .milliseconds(24) }
                let delay = Task<Void, Never> {
                    try? await ContinuousClock().sleep(for: interval, tolerance: age < .milliseconds(10) ? .zero : nil)
                }
                self.hintDelay = delay
                await delay.value
                guard self.observationSession == session else { return }
                self.hintDelay = nil
            }
        }
    }

    /// 缺少提示时恢复常规采样，订阅继续探测恢复，原生预读队列继续接受新条目。
    func fallBackToPolling(missing generation: Int? = nil) {
        guard usesChangeEvents, !finishing else { return }
        missedGeneration = generation ?? board.changeCount
        eventFallback = .missingHint
        lastHintedCount = nil
        hintDelay?.cancel()
        syncPreReader()
    }

    /// 降级中也必须释放订阅，避免下次启动无法接管。
    private func unsubscribe() {
        if subscribed { LCStopPasteboardEvents(self) }
        eventLifetime.clear()
        preReader = nil
        subscribed = false
        missedGeneration = nil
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
        scheduleTimedResume()
    }
    private var hasUnreadGeneration: Bool {
        polling != nil && !sleeping && !timedPauseActive && !pausePending && policy.captureEnabled
            && !capacityBlocked && (policy.pauseUntil ?? 0) <= clock.now() && board.changeCount != baseline
    }
    var hasPendingWork: Bool { preReader != nil || activeReads > 0 || draining != nil || retryTask != nil || hasUnreadGeneration || (preReader?.hasEntries == true) }

    /// 先截断新事件，再等待在途读取和有界队列，最后检查一次仍在板上的内容。
    func drainForTermination(reply: () -> Void) async {
        finishing = true
        preReader?.beginTermination()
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

    /// 手动换包在创建新进程前排空已有任务；老实例继续持锁，失败时用新监听接回。
    func prepareForManualRelaunch() async -> Bool {
        let wasMonitoring = polling != nil
        if hasPendingWork { await stopAndDrain() }
        else if wasMonitoring { stop() }
        return wasMonitoring
    }

    func resumeAfterFailedRelaunch() { beginMonitoring(initialStart: false) }

    /// 配置更新保留已采集队列；只有暂停状态转变需要丢弃和重建基线，by AI.Coding。
    public func updatePolicy(_ policy: SettingsSnapshot) {
        let previouslyHandledByWorker = allowsBackgroundPreRead
        let now = clock.now()
        // 到期与下一次状态检查之间可能先收到其他偏好变更，仍须丢弃暂停期间的内容。
        let wasPaused = timedPauseActive || pausePending || !self.policy.captureEnabled || (self.policy.pauseUntil ?? 0) > now
        let isPaused = !policy.captureEnabled || (policy.pauseUntil ?? 0) > now
        if !policy.captureEnabled { startupResumeAllowed = false }
        let sourceChanged = self.policy.excludedBundleIDs != policy.excludedBundleIDs
            || self.policy.pauseWhenExcludedFrontmost != policy.pauseWhenExcludedFrontmost
        if sourceChanged {
            readPermission?.revoke()
            if let filePreparation, policy.rejection(source: filePreparation.source, types: [], at: now) == .excluded {
                cancelFilePreparation()
            }
        }
        self.policy = policy; pausePending = false
        if preReader != nil, activeReads > 0, !previouslyHandledByWorker, allowsBackgroundPreRead {
            deferWorkerActivation = true
        }
        if wasPaused != isPaused || isPaused { rebaseline() }
        timedPauseActive = (policy.pauseUntil ?? 0) > now
        scheduleTimedResume()
        syncPreReader()
        // 切到前台排除检查时后台已停止抢读，不能再睡满原来的 500 ms。
        if preReader != nil, waitingForNextCheck, !captureSuspended, !allowsBackgroundPreRead,
           previouslyHandledByWorker || wasPaused { startPeriodicChecks() }
        // 旧会话可能在提供者返回时作废，不依赖同一代再发一次通知。
        if sourceChanged {
            if allowsBackgroundPreRead, let preReader { preReader.resumeAfterPolicyChange() }
            else if usesChangeEvents { pasteboardDidChange(genuineHint: false) }
        }
        setState(!policy.captureEnabled ? "用户暂停" : capacityBlocked ? "容量已满" : retries.isEmpty ? "正常" : Self.retryingState)
    }
    /// 用户删除或清理历史后丢弃待补存快照，避免数秒后把刚删除的内容写回，by AI.Coding。
    public func discardPendingRetries() {
        guard retryTask != nil || !retries.isEmpty else { return }
        retries.removeAll(); retryTask?.cancel(); retryTask = nil
        if state == Self.retryingState { setState(capacityBlocked ? "容量已满" : "正常") }
    }
    /// 只串行化删除和采集的最终提交。准备正文、读取设置、重试退避、用户确认都不占用提交位置。
    private func acquireCaptureCommit() async {
        if !captureCommitBusy { captureCommitBusy = true; return }
        await withCheckedContinuation { captureCommitWaiters.append($0) }
    }
    private func releaseCaptureCommit() {
        if captureCommitWaiters.isEmpty { captureCommitBusy = false }
        else { captureCommitWaiters.removeFirst().resume() }
    }
    /// 同一个 captureID 从预读 FIFO 一直沿用到补存。只作废删除提交前已接收的相应任务。
    private func pendingPayloads() -> [(id: String, payload: ClipboardPayload)] {
        var pending = preReader?.pendingPayloads ?? []
        for snapshot in queue { pending.append((snapshot.captureID, snapshot.payload)) }
        for retry in retries { pending.append((retry.snapshot.captureID, retry.snapshot.payload)) }
        if let pendingEnqueue { pending.append((pendingEnqueue.captureID, pendingEnqueue.payload)) }
        if let pendingFirstWrite { pending.append((pendingFirstWrite.captureID, pendingFirstWrite.payload)) }
        return pending
    }

    /// 以提交开始时的剪贴板世代划界。来源提供者未返回、队列已满或通知尚未送达时，
    /// 只登记计数，不读正文。此后用户主动复制同一内容时会有新的计数。
    private func pendingReadGenerations() -> Set<Int> {
        var generations = preReader?.pendingGenerations ?? []
        if let count = readPermission?.generation { generations.insert(count) }
        if !captureSuspended && !timedPauseActive {
            let current = board.changeCount
            if current != baseline { generations.insert(current) }
        }
        if !readDeletions.isEmpty {
            // 上一次删除登记的世代可能刚转入准备队列，交接完成前仍需保留旧结果。
            var inUse = generations
            inUse.formUnion(queue.map(\.changeCount))
            if let pendingEnqueue { inUse.insert(pendingEnqueue.changeCount) }
            if let pendingFirstWrite { inUse.insert(pendingFirstWrite.changeCount) }
            readDeletions = readDeletions.filter { inUse.contains($0.key) }
        }
        return generations
    }

    /// 先登记在途的系统读取，再收集已交接的快照。提交失败时不会给任一读取盖上删除标记。
    func applyHistoryChange(_ preview: ChangePreview) async throws -> ChangeResult {
        switch preview.operation {
        case .delete, .clearOrdinary: break
        default: return try await store.apply(preview.token)
        }
        await acquireCaptureCommit()
        defer { releaseCaptureCommit() }
        let epoch = captureEpoch
        let generations = pendingReadGenerations()
        for count in generations where readDeletions[count] == nil { readDeletions[count] = ReadDeletion() }
        let pending = pendingPayloads()
        let result = try await store.apply(preview.token)
        guard epoch == captureEpoch else { return result }
        for count in generations {
            if case .clearOrdinary = preview.operation { readDeletions[count]?.cleared = true }
            else { readDeletions[count]?.fingerprints.formUnion(result.removedFingerprints) }
        }
        guard !pending.isEmpty else { return result }
        let existing = Set(pending.map { $0.id })
        discardedCaptureIDs.formIntersection(existing)
        let cancelled: Set<String>
        if case .clearOrdinary = preview.operation {
            cancelled = existing
        } else {
            let removed = result.removedFingerprints
            guard !removed.isEmpty else { return result }
            cancelled = await Task.detached(priority: .utility) {
                Set(pending.compactMap { removed.contains($0.payload.fingerprint) ? $0.id : nil })
            }.value
        }
        retries.removeAll { cancelled.contains($0.snapshot.captureID) }
        discardedCaptureIDs.formUnion(cancelled)
        if retries.isEmpty { discardPendingRetries() }
        return result
    }

    /// 仅删除与采集重叠时等待事务结果。大对象的指纹计算不占用主线程或提交锁。
    private func deletedDuringRead(_ count: Int, payload: ClipboardPayload) async -> Bool {
        // 先计算，后取删除结果。计算过程中发生的第二次清空或删除也必须生效。
        let fingerprint = await Task.detached(priority: .utility) { payload.fingerprint }.value
        await acquireCaptureCommit()
        defer { releaseCaptureCommit() }
        guard let deletion = readDeletions[count] else { return false }
        return deletion.cleared || deletion.fingerprints.contains(fingerprint)
    }
    /// 睡眠期间不接收未知变化。已经完成读取的队列和磁盘补存仍按原策略提交。
    func prepareForSleep() {
        sleeping = true
        scheduleTimedResume()
        readPermission?.revoke()
        syncPreReader(skipToWakeBaseline: true)
    }
    func resumeAfterWake() {
        readPermission?.revoke()
        sleeping = false
        baseline = board.changeCount
        ownReceipt = nil
        let wasTimed = timedPauseActive
        timedPauseActive = (policy.pauseUntil ?? 0) > clock.now()
        scheduleTimedResume()
        syncPreReader(skipToWakeBaseline: true)
        if wasTimed && !timedPauseActive { setState(capacityBlocked ? "容量已满" : "正常") }
        if preReader?.hasEntries == true { pasteboardDidChange(genuineHint: false) }
    }
    /// 暂停、恢复和容量状态转变才失效在途快照，普通设置不能吞复制。
    public func rebaseline() {
        readPermission?.revoke()
        cancelFilePreparation()
        captureEpoch = UUID(); baseline = board.changeCount; queue.removeAll(); queueBytes = 0
        discardedCaptureIDs.removeAll()
        readDeletions.removeAll()
        unavailable = PasteboardReadRetries()
        pendingFirstWrite = nil
        pendingEnqueue = nil
        syncPreReader(discardFIFO: true)
        signalQueueSpace()
        currentPreparation?.cancel(); currentPreparation = nil
        nextPreparation?.cancel(); nextPreparation = nil
        retries.removeAll(); retryTask?.cancel(); retryTask = nil
    }
    /// 已进入 I/O 的提供者可自行返回；本次文件准备不得再打开其余文件。
    private func cancelFilePreparation() {
        filePreparation?.permission.revoke()
        filePreparation?.task.cancel()
    }
    /// 离开排除应用时推进计数，覆盖两次轮询之间的复制；关闭该选项时不影响采集。
    public func applicationDidDeactivate(_ bundleID: String?) {
        guard policy.pauseWhenExcludedFrontmost, let bundleID, policy.excludedBundleIDs.contains(bundleID) else { return }
        // 已通过过滤的队列仍须入库，只跳过离开前尚未读取的剪贴板世代。
        readPermission?.revoke()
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
    public func requestPause() {
        startupResumeAllowed = false
        pausePending = true
        scheduleTimedResume()
        rebaseline()
        setState("正在暂停")
    }
    /// 写入阶段同步在 MainActor 内完成，计数与指纹是精确收据。
    public func recordOwnWrite(_ receipt: WriteReceipt) {
        ownReceipt = receipt
        syncPreReader()
        if usesChangeEvents || allowsBackgroundPreRead { pasteboardDidChange(genuineHint: false) }
    }
    /// 容量恢复不覆盖主动暂停；不会重采旧剪贴板。
    public func refreshCapacity() async {
        do {
            let blocked = try await !store.canCapture()
            if blocked != capacityBlocked { capacityBlocked = blocked; rebaseline() }
            setState(!policy.captureEnabled ? "用户暂停" : capacityBlocked ? "容量已满" : retries.isEmpty ? "正常" : Self.retryingState)
        } catch { setState("存储异常") }
    }
    private func checkCaptureActive() -> Bool {
        guard !sleeping || finishing else { return false }
        let timed = (policy.pauseUntil ?? 0) > clock.now()
        if timed != timedPauseActive {
            timedPauseActive = timed
            rebaseline()
            scheduleTimedResume()
            setState(timed ? "定时暂停" : capacityBlocked ? "容量已满" : "正常")
            return false
        }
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
        if preReader != nil { pasteboardDidChange(genuineHint: false); return }
        guard !finishing, activeReads == 0, readPermission == nil, readyToRead() else { return }
        if let native = board as? MacPasteboardClient {
            let permission = PasteboardReadPermission()
            readPermission = permission
            let outcome = native.capture(after: baseline, policy: policy, permission: permission)
            readPermission = nil
            if permission.isValid { handle(outcome) }
        } else { handle(board.capture(after: baseline, policy: policy)) }
    }
    /// 系统IPC等待期间不占主线程；暂停世代失效后不发布旧读取结果。
    public func poll() async {
        guard !finishing else { return }
        await readCurrentGeneration()
    }

    /// 两条读取路径共用删除核验和有界入库队列，先消费已经完成的后台快照。
    private func readCurrentGeneration() async {
        guard activeReads == 0, !sleeping || finishing else { return }
        activeReads += 1
        defer {
            activeReads -= 1
            if activeReads == 0 && deferWorkerActivation {
                deferWorkerActivation = false
                syncPreReader()
                if allowsBackgroundPreRead { preReader?.resumeAfterPolicyChange() }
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
                let unread = !sleeping && board.changeCount != baseline
                // 已完成的 FIFO 正文可以立即消费。只有需要读新代或封存退出时才等串行工作线程。
                if finishing || (workerOwnsRead && unread && !preReader.hasEntries) {
                    let status = await preReader.reconcile(readLatest: workerOwnsRead && unread, seal: finishing, waitForPublication: false)
                    fallbackGeneration = status.fallback
                    needsSpace = status.needsSpace
                }
                guard !Task.isCancelled, epoch == captureEpoch, self.preReader === preReader else { return }
                var consumed = false
                while let entry = preReader.firstEntry(matching: epoch) {
                    guard checkCaptureActive(), !Task.isCancelled else { return }
                    if entry.beforeWake || entry.changeCount != baseline {
                        if case .payload = entry.body {
                            while !hasQueueSpace(for: entry.byteCount), !Task.isCancelled, capturable(epoch) {
                                await withCheckedContinuation { spaceWaiter = $0 }
                            }
                        }
                        // 等待空间期间可能已经唤醒或更新排除规则。按最新策略复核，基线不能退回睡前。
                        guard !Task.isCancelled, capturable(epoch),
                              let head = preReader.firstEntry(matching: epoch), head.changeCount == entry.changeCount else { return }
                        let outcome = client.materialize(head, policy: policy)
                        if case .snapshot(let snapshot) = outcome {
                            if accept(snapshot, advancingBaseline: !head.beforeWake) { enqueue(snapshot) }
                        } else if head.beforeWake, case .skipped(let reason, _) = outcome {
                            ignored(reason)
                        } else {
                            handle(outcome, alreadyRetried: true)
                        }
                    }
                    preReader.consume(entry)
                    consumed = true
                }
                if !finishing && consumed && fallbackGeneration != board.changeCount && board.changeCount != baseline {
                    needsSpace = true
                }
            } while needsSpace && workerOwnsRead && allowsBackgroundPreRead && !Task.isCancelled
            // 普通采集只由串行工作者读取。主线程只接手明确交给它的那一代，例如自写收据。
            if workerOwnsRead && allowsBackgroundPreRead {
                guard let expected = fallbackGeneration, board.changeCount == expected, baseline != expected else { return }
            } else {
                fallbackGeneration = nil
            }
        }
        guard !Task.isCancelled, !sleeping, readyToRead() else { return }
        let epoch = captureEpoch, readBaseline = baseline
        let outcome: CaptureOutcome
        if let native = board as? MacPasteboardClient {
            guard native.changeCount != readBaseline else { return }
            let permission = PasteboardReadPermission()
            readPermission = permission
            outcome = await native.captureAsync(after: readBaseline, policy: policy, only: fallbackGeneration, permission: permission)
            readPermission = nil
            guard permission.isValid else { return }
        } else {
            outcome = await board.captureAsync(after: readBaseline, policy: policy)
        }
        guard !Task.isCancelled, epoch == captureEpoch, readBaseline == baseline, !pausePending, policy.captureEnabled else { return }
        guard case .snapshot(let snapshot) = outcome else { handle(outcome); return }
        guard accept(snapshot) else { return }
        let bytes = snapshot.payload.byteCount
        pendingEnqueue = snapshot
        defer { pendingEnqueue = nil }
        // 在等待队列空间前核销这一代的收据。等待期间的新收据与离开排除应用的基线继续有效。
        let compactText = snapshot.payload.isCompactCaptureText
        while bytes <= 64 * MiB, !hasQueueSpace(for: bytes, compactText: compactText), !Task.isCancelled, capturable(epoch) {
            await withCheckedContinuation { spaceWaiter = $0 }
        }
        guard !Task.isCancelled, capturable(epoch) else { return }
        enqueue(snapshot, compactText: compactText)
    }
    /// 单项短文本只在一层扩容。预读 FIFO 已扩容时，后续准备队列仍限 8 项。
    private func hasQueueSpace(for bytes: Int64, compactText: Bool = false) -> Bool {
        guard queueBytes + bytes <= 64 * MiB else { return false }
        if queue.count < 8 { return true }
        return compactText && queue.count < PreReadBuffer.textLimit && queueBytes + bytes <= 128 * 1024
            && queue.allSatisfy { $0.payload.isCompactCaptureText }
    }

    private func signalQueueSpace() {
        spaceWaiter?.resume()
        spaceWaiter = nil
    }

    private func handle(_ outcome: CaptureOutcome, alreadyRetried: Bool = false) {
        switch outcome {
        case .noChange: return
        case .skipped(.changedDuringRead, _):
            // 最新一代可能刚刚稳定，下一轮重新核对类型、来源和正文。
            ignored(.changedDuringRead)
        case .skipped(let reason, let count):
            // 来源、正文或类型暂不可取时，下次事件或常规检查重走完整预检。
            if reason == .accessUnavailable, !alreadyRetried, !finishing,
               (board as? MacPasteboardClient)?.canRetryUnavailableRead == true,
               unavailable.nextDelay(for: count) != nil { return }
            #if DEBUG
            traceForTesting?(count, .skipped(reason))
            #endif
            baseline = count
            if let receipt = ownReceipt, receipt.count == count { ownReceipt = nil; syncPreReader(); ignored(.selfWrite); return }
            if let receipt = ownReceipt, receipt.count < count { ownReceipt = nil }
            syncPreReader()
            if reason == .excluded && policy.pauseWhenExcludedFrontmost { setState("排除应用在前台，未采集") }; ignored(reason)
        case .snapshot(let snapshot):
            if accept(snapshot) { enqueue(snapshot) }
        }
    }

    private func accept(_ snapshot: ClipboardSnapshot, advancingBaseline: Bool = true) -> Bool {
        #if DEBUG
        traceForTesting?(snapshot.changeCount, .bodyRead)
        acceptedSnapshotForTesting?(snapshot)
        #endif
        if advancingBaseline { baseline = snapshot.changeCount }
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

    private func enqueue(_ snapshot: ClipboardSnapshot, compactText: Bool = false) {
        let bytes = snapshot.payload.byteCount
        guard hasQueueSpace(for: bytes, compactText: compactText) else {
            #if DEBUG
            traceForTesting?(snapshot.changeCount, .queueUnavailable)
            #endif
            ignored(.busy)
            return
        }
        #if DEBUG
        traceForTesting?(snapshot.changeCount, .enqueued)
        #endif
        // 消费后台 FIFO 与普通读取时按原顺序编号，磁盘补存沿用第一次的编号。
        var snapshot = snapshot
        captureOrder += 1
        snapshot.captureSession = captureSession
        snapshot.captureOrder = captureOrder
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
        return Task.detached(priority: .utility) { Self.decodeForCapture(raw, timing: timing, checkThumbnail: true) }
    }

    private nonisolated static func decodeForCapture(_ raw: ClipboardSnapshot, timing: Bool, checkThumbnail: Bool) -> ClipboardSnapshot {
        let started = ContinuousClock.now
        guard !Task.isCancelled else { return raw }
        var decoded = ContentDecoder.decode(raw)
        if checkThumbnail, !Task.isCancelled, [.image, .mixed].contains(decoded.payload.kind),
           case .image(let data) = ThumbnailRenderer.render(decoded.payload) { decoded.thumbnail = data }
        if timing { StageTiming.record("capture_decode", since: started, count: decoded.payload.items.count) }
        return decoded
    }

    /// 同步、异步和事件预读都经过此处。按原始快照复核删除，切换采集路径不改变结果。
    private func drain() async {
        while !queue.isEmpty && !Task.isCancelled {
            let epoch = captureEpoch
            let raw = queue.removeFirst(); queueBytes -= raw.payload.byteCount
            pendingFirstWrite = raw
            defer {
                if pendingFirstWrite?.captureID == raw.captureID { pendingFirstWrite = nil }
                discardedCaptureIDs.remove(raw.captureID)
                if epoch == captureEpoch { readDeletions[raw.changeCount] = nil }
            }
            signalQueueSpace()
            let snapshot: ClipboardSnapshot
            if raw.payload.isCompactCaptureText && nextPreparation == nil {
                // 单项、单一 UTF-8 表示且不超过 4 KiB，不必等待后台富文本/缩略图任务。
                snapshot = Self.decodeForCapture(raw, timing: policy.timingEnabled, checkThumbnail: false)
                prepareNextImage()
            } else {
                let preparation = nextPreparation ?? prepare(raw)
                currentPreparation = preparation
                nextPreparation = nil
                prepareNextImage()
                snapshot = await preparation.value
            }
            // stop() 之后可能已有新的 drain 接管队列。
            guard !Task.isCancelled else { return }
            currentPreparation = nil
            guard !discardedCaptureIDs.contains(snapshot.captureID) else { continue }
            guard capturable(epoch) else { ignored(.paused); continue }
            if readDeletions[raw.changeCount] != nil,
               await deletedDuringRead(raw.changeCount, payload: raw.payload) { continue }
            await save(snapshot, epoch: epoch, attempt: 0)
        }
        if !Task.isCancelled { draining = nil }
    }
    /// 暂停、定时暂停与世代失效后，在途或等待重试的快照都不能落库。
    private func capturable(_ epoch: UUID) -> Bool { !pausePending && policy.captureEnabled && (policy.pauseUntil ?? 0) <= clock.now() && epoch == captureEpoch }
    /// 剪贴板读取与文件正文准备可能并行，两个阶段分别持有可跨线程撤销的许可。
    private func prepareFileCopies(_ snapshot: ClipboardSnapshot) async -> ClipboardSnapshot? {
        let permission = PasteboardReadPermission()
        let task = Task { [store] in
            await store.prepareFileCopies(snapshot, isAllowed: { permission.isValid })
        }
        filePreparation = (snapshot.source, permission, task)
        defer { filePreparation = nil }
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            permission.revoke()
            task.cancel()
        }
        return permission.isValid ? result : nil
    }
    /// attempt：已失败次数；每次提交前都用最新持久策略重新校验暂停、排除与敏感规则。
    private func save(_ snapshot: ClipboardSnapshot, epoch: UUID, attempt: Int) async {
        var snapshot = snapshot
        var shouldPrepareFileCopies = attempt == 0 && snapshot.payload.hasFileReferences
        do {
            // UI偏好、收藏、分类提交不改变复制资格；用最新策略重新校验并盖章。
            var result: IngestResult?
            for _ in 0..<3 {
                let persisted = try await store.settings()
                #if DEBUG
                await beforeCaptureCommit?(attempt)
                #endif
                await acquireCaptureCommit()
                defer { releaseCaptureCommit() }
                guard !Task.isCancelled, capturable(epoch), !discardedCaptureIDs.contains(snapshot.captureID) else { return }
                if attempt > 0 && !retries.contains(where: { $0.snapshot.captureID == snapshot.captureID }) { return }
                let types = snapshot.payload.items.map(\.declaredTypes), now = clock.now()
                if let reason = policy.rejection(source: snapshot.source, types: types, at: now)
                    ?? persisted.rejection(source: snapshot.source, types: types, at: now) {
                    result = .skipped(reason); break
                }
                if shouldPrepareFileCopies {
                    // 首次读取的文件版本随快照保留；即使持久策略变化，也不再次读取路径。
                    shouldPrepareFileCopies = false
                    guard let prepared = await prepareFileCopies(snapshot) else {
                        if !Task.isCancelled, capturable(epoch),
                           let reason = policy.rejection(source: snapshot.source, types: types, at: clock.now()) { ignored(reason) }
                        return
                    }
                    snapshot = prepared
                    guard !Task.isCancelled, capturable(epoch), !discardedCaptureIDs.contains(snapshot.captureID) else { return }
                }
                snapshot.policyRevision = persisted.revision
                onSourcePending?(snapshot.source)
                do { result = try await store.ingest(snapshot, at: snapshot.capturedAt, expiringAt: clock.now()); break }
                catch StoreError.policyChanged { continue }
            }
            guard let result else { ignored(epoch == captureEpoch ? .busy : .paused); return }
            switch result {
            case .inserted, .deduplicated:
                #if DEBUG
                traceForTesting?(snapshot.changeCount, .stored)
                storedSnapshotForTesting?(snapshot, result)
                #endif
                // 只为新内容出声；虚拟机/远程桌面同步会反复写回相同内容，去重命中不响，by AI.Coding。
                if case .inserted = result, policy.captureSounds { NSSound(named: "Pop")?.play() }
                setState("正常"); onCommit?()
                do { _ = try await store.expire(at: clock.now()) }
                catch { setState("已记录；期限清理失败，未报告释放") }
            // 空白复制静默丢弃，不进入“最近忽略”提示，by AI.Coding。
            case .skipped(let reason):
                #if DEBUG
                traceForTesting?(snapshot.changeCount, .skipped(reason))
                #endif
                if reason == .blank { setState("正常") }
                else { ignored(reason) }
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
        guard !Task.isCancelled, epoch == captureEpoch else { return false }
        if attempt > 1 { retries.removeAll { $0.snapshot.captureID == snapshot.captureID } }
        guard attempt <= Self.maxRetryAttempts, retries.count < 4,
              retries.reduce(snapshot.retryByteCount, { $0 + $1.snapshot.retryByteCount }) <= 64 * MiB else { return false }
        retries.append((snapshot, epoch, attempt))
        if retryTask == nil { retryTask = Task { [weak self] in await self?.runRetries() } }
        return true
    }
    /// 按入队顺序逐条退避重试；不阻塞新复制的drain，暂停或重建基线时整体作废。
    private func runRetries() async {
        while let next = retries.first {
            let attempt = next.attempt
            #if DEBUG
            if let retryBarrier { await retryBarrier() } else { do { try await Task.sleep(for: retryDelay * (1 << (attempt - 1))) } catch { return } }
            #else
            do { try await Task.sleep(for: retryDelay * (1 << (attempt - 1))) } catch { return }
            #endif
            // 删除可以精确移除队首，已到期的计时器不能替下一条跳过退避。
            guard !Task.isCancelled else { return }
            guard retries.first?.snapshot.captureID == next.snapshot.captureID else { continue }
            if capturable(next.epoch) {
                await save(next.snapshot, epoch: next.epoch, attempt: attempt)
            } else { ignored(.paused) }
            if Task.isCancelled { return }
            retries.removeAll { $0.snapshot.captureID == next.snapshot.captureID && $0.attempt == attempt }
        }
        retryTask = nil
        // 最后一次补存以跳过结束时不残留"稍后重试"。
        if state == Self.retryingState { setState(capacityBlocked ? "容量已满" : "正常") }
    }
    /// 忽略状态只有类别与时间，不包含正文或 URL。
    private func ignored(_ reason: SkipReason) { lastIgnored = (reason, clock.now()); onState?(state) }
    /// 暂停优先展示，独立容量状态仍保留。
    private func setState(_ value: String) {
        state = pausePending ? "正在暂停" : timedPauseActive || (policy.pauseUntil ?? 0) > clock.now() ? "定时暂停" : policy.captureEnabled ? value : "用户暂停"
        onState?(state)
    }
}
