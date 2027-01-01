// 外部复制事件的串行读取与有界原字节队列，by AI.Coding。
import AppKit
import LocalClipCore
import os

/// 已声明的数据可能晚于变化计数就绪。仅在原世代内短暂保留补读机会，by AI.Coding。
struct PasteboardReadRetries {
    private var generation: Int?
    private var failures = 0
    private static let delays = [2, 6, 16, 40]

    /// 系统询问或拒绝授权时不自动重复请求。私有命名板无需访问通用剪贴板。
    static func permitted(on board: NSPasteboard) -> Bool {
        if #available(macOS 15.4, *), board.name == .general {
            return board.accessBehavior == .alwaysAllow
        }
        return true
    }

    /// 返回首次失败后的补读延迟；持续不可用时照常报告，不反复请求提供者。
    mutating func nextDelay(for count: Int) -> DispatchTimeInterval? {
        if generation != count { generation = count; failures = 0 }
        guard failures < Self.delays.count else { return nil }
        defer { failures += 1 }
        return .milliseconds(Self.delays[failures])
    }
}

struct PreReadEntry: Sendable {
    enum Body: Sendable {
        case payload(ClipboardPayload)
        case skipped(SkipReason)
    }
    let epoch: UUID
    let changeCount: Int
    let capturedAt: Instant
    var types: [[String]] = []
    // nil 表示没有声明。冲突或非法声明保留 unknown，禁止误用前台推断。
    var declaredSource: SourceAttribution?
    var inferredSource: SourceAttribution = .unknown
    let body: Body
    let captureID = UUID().uuidString
    var beforeWake = false
    var byteCount: Int64 {
        if case .payload(let payload) = body { return payload.byteCount }
        return 0
    }
    var isCompactText: Bool {
        if case .payload(let payload) = body { return payload.isCompactCaptureText }
        return false
    }
}

/// 预读队列和异步入库队列共用短文本判定，不把多格式、富文本或文件计入扩容。
extension ClipboardPayload {
    var isCompactCaptureText: Bool {
        guard items.count == 1, let item = items.first,
              item.representations.count == 1, let value = item.representations.first else { return false }
        return value.type == SupportedType.string && value.data.count <= 4096
            && (item.declaredTypes.isEmpty || item.declaredTypes == [SupportedType.string])
    }
}

/// 只记住装不下的那一代所需的字节数，不在队列外另存一份大图。
struct PreReadBuffer: Sendable {
    static let limit = 8
    static let textLimit = 32
    private static let byteLimit: Int64 = 64 * MiB
    private(set) var entries: [PreReadEntry] = []
    private(set) var bytes: Int64 = 0
    private var blocked: (count: Int, required: Int64, limit: Int)?

    /// 只有整个缓冲区都是短文本时才能继续读取第九条，正文仍须在 append 时复核。
    func canRead(_ count: Int) -> Bool {
        guard bytes < Self.byteLimit else { return false }
        if let blocked, blocked.count == count {
            return entries.count < blocked.limit && bytes + blocked.required <= Self.byteLimit
        }
        return entries.count < Self.limit || (entries.count < Self.textLimit && entries.allSatisfy(\.isCompactText))
    }

    /// 短文本最多 32 × 4 KiB；大图、文件和混合内容仍限 8 条、64 MiB。
    mutating func append(_ entry: PreReadEntry) -> Bool {
        let required = entry.byteCount
        let limit = entries.count >= Self.limit && entry.isCompactText && entries.allSatisfy(\.isCompactText)
            ? Self.textLimit : Self.limit
        guard entries.count < limit, bytes + required <= Self.byteLimit else {
            blocked = (entry.changeCount, required, limit)
            return false
        }
        entries.append(entry)
        bytes += required
        blocked = nil
        return true
    }

    mutating func consume(_ entry: PreReadEntry) {
        guard entries.first?.changeCount == entry.changeCount else { return }
        bytes -= entries.removeFirst().byteCount
    }

    mutating func markBeforeWake() {
        for index in entries.indices { entries[index].beforeWake = true }
        blocked = nil
    }
}

/// 原生事件模式的后台串行抢读器：先复核策略、隐私标记、声明来源与世代再调用 readApproved 读正文，
/// 结果按 FIFO 暂存供主线程恢复后按序消费；控制状态切换仅持短锁，不阻塞主线程等待 IPC。
final class NativePasteboardPreReader: @unchecked Sendable {
    private struct State: Sendable {
        var active = false
        var epoch = UUID()
        var readSession: UInt64 = 0
        var policy = SettingsSnapshot()
        var allowPreRead = false
        var baseline = 0
        var ownReceiptCount: Int?
        var lastObservedEventCount: Int?
        var lastProcessedCount: Int?
        var reading: Int?
        var blockedGeneration: Int?
        var unhintedGeneration: Int?
        var deliveryVerified = false
        var unavailable = PasteboardReadRetries()
        var publication = PasteboardPublication()
        var fifo = PreReadBuffer()
        var mainWakePending = false
        var emptyRetryCount: Int?
        var emptyRetryStarted: ContinuousClock.Instant?
        var healthCheck: (earliest: ContinuousClock.Instant, id: UUID, signal: AsyncStream<Void>.Continuation)?
    }

    // These fields belong exclusively to the serial worker, including the exit fence.
    private var acceptingHints = true
    private var sealed = false
    private var deferredGeneration: Int?
    private var waitingForSpace = false
    private var pendingPublication: Int?
    // 只在串行队列上调度。空闲时仅读计数，短时加密仅由实际的新世代触发。
    private var recoveryTimer: DispatchSourceTimer?
    private var repeatingIdleCheck = false
    // 仅为这次监控复用计数查询对象。正文、类型和来源仍逐代重新读取。
    private var recoveryBoard: NSPasteboard?
    private var monitoringStarted = ContinuousClock.now
    private var lastActivity: ContinuousClock.Instant?

    struct ReadStatus: Sendable {
        let fallback: Int?
        let needsSpace: Bool
    }

    /// 策略交接后立即检查当前代，即便既有主线程消费者尚未退出。
    func resumeAfterPolicyChange() {
        queue.async { [weak self] in self?.handleEventOnWorkerQueue(systemHint: false) }
    }

    /// 在主线程等待消费者前排入屏障。已有读取可完成，此后只允许退出流程显式核对最后一代。
    func beginTermination() {
        queue.async { [self] in
            acceptingHints = false
            let previousPublication = pendingPublication
            cancelRecovery()
            // 已在退出前收到提示的这代仍需完成。之后的新代只能由退出对账显式读取。
            if let previousPublication {
                readOnWorkerQueue(systemHint: false, only: previousPublication)
            }
        }
    }

    /// 等串行读取和已经封存的正文就绪，主线程可在此期间继续处理界面。
    func reconcile(readLatest: Bool, seal: Bool, waitForPublication: Bool = true) async -> ReadStatus {
        await withCheckedContinuation { reply in
            queue.async { [self] in
                if readLatest && !sealed { readOnWorkerQueue(systemHint: false) }
                if !readLatest { waitingForSpace = false }
                if seal && !waitingForSpace { sealed = true; cancelRecovery() }
                if waitForPublication && pendingPublication != nil && !sealed {
                    queue.asyncAfter(deadline: .now() + .milliseconds(10)) { [self] in
                        reply.resume(returning: ReadStatus(fallback: deferredGeneration, needsSpace: waitingForSpace))
                    }
                } else {
                    reply.resume(returning: ReadStatus(fallback: deferredGeneration, needsSpace: waitingForSpace))
                }
            }
        }
    }

    private enum WorkerReadResult {
        case noChange
        case invalidated
        case changedDuringRead
        case empty(Int)
        case publishing(Int, until: ContinuousClock.Instant)
        case deferToMain(Int)
        case entry(PreReadEntry)
    }

    let queue: DispatchQueue
    private let inferFrontmost: Bool
    private let boardName: String
    private let clock: any ClipClock
    private let onMainWake: @Sendable () -> Void
    private let lock = OSAllocatedUnfairLock(initialState: State())
    // 仅在 queue 上访问。
    private var retryWork: DispatchSourceTimer?
    private var pendingUnavailable: (generation: Int, session: UInt64)?

    init(boardName: String, clock: any ClipClock, inferFrontmost: Bool, onMainWake: @escaping @Sendable () -> Void) {
        self.inferFrontmost = inferFrontmost
        self.boardName = boardName
        self.clock = clock
        self.onMainWake = onMainWake
        self.queue = DispatchQueue(label: "local.localclip.pasteboard-events", qos: .userInitiated)
    }

    /// 交接策略并撤销旧会话。来源规则调整时即使仍可后台读取，也不能沿用旧授权。
    func sync(
        active: Bool,
        epoch: UUID,
        policy: SettingsSnapshot,
        allowPreRead: Bool,
        baseline: Int,
        ownReceiptCount: Int?,
        discardFIFO: Bool = false,
        skipToWakeBaseline: Bool = false
    ) {
        let changed = lock.withLock { state in
            let wasEnabled = state.active && state.allowPreRead
            if !wasEnabled { state.deliveryVerified = false }
            let epochChanged = state.epoch != epoch
            if epochChanged || discardFIFO || skipToWakeBaseline || state.allowPreRead != allowPreRead
                || state.policy.excludedBundleIDs != policy.excludedBundleIDs
                || state.policy.pauseWhenExcludedFrontmost != policy.pauseWhenExcludedFrontmost {
                state.readSession &+= 1
                state.blockedGeneration = nil
                state.unhintedGeneration = nil
                state.unavailable = PasteboardReadRetries()
                state.publication = PasteboardPublication()
            }
            state.active = active
            state.epoch = epoch
            state.policy = policy
            state.allowPreRead = allowPreRead
            state.baseline = baseline
            state.ownReceiptCount = ownReceiptCount
            if epochChanged || discardFIFO || !active || skipToWakeBaseline {
                state.reading = nil
                if skipToWakeBaseline && !epochChanged && !discardFIFO && active {
                    state.fifo.markBeforeWake()
                } else { state.fifo = PreReadBuffer() }
                state.lastProcessedCount = baseline
                state.emptyRetryCount = nil
                state.emptyRetryStarted = nil
                if !active {
                    state.lastObservedEventCount = nil
                    state.mainWakePending = false
                }
            } else if state.lastProcessedCount == nil {
                state.lastProcessedCount = baseline
            }
            return wasEnabled != (active && allowPreRead)
        }
        if changed {
            queue.async { [weak self] in self?.updateRecoveryTimer() }
        }
    }

    func invalidate() {
        lock.withLock { state in
            state.active = false
            state.reading = nil
            state.allowPreRead = false
            state.fifo = PreReadBuffer()
            state.lastObservedEventCount = nil
            state.lastProcessedCount = nil
            state.emptyRetryCount = nil
            state.emptyRetryStarted = nil
            state.mainWakePending = false
        }
        queue.async { [weak self] in self?.cancelRecovery() }
    }

    func firstEntry(matching epoch: UUID) -> PreReadEntry? {
        lock.withLock { state in state.epoch == epoch ? state.fifo.entries.first : nil }
    }

    var pendingPayloads: [(id: String, payload: ClipboardPayload)] {
        lock.withLock { state in
            state.fifo.entries.compactMap { entry in
                guard case .payload(let payload) = entry.body else { return nil }
                return (entry.captureID, payload)
            }
        }
    }

    /// 读取世代和缓冲区必须在同一把锁下取出，避免恰好错过正文交接。
    var pendingGenerations: Set<Int> {
        lock.withLock { state in
            var counts = Set(state.fifo.entries.map(\.changeCount))
            if let count = state.reading { counts.insert(count) }
            return counts
        }
    }

    /// 在请求正文前登记。若同一代因类型变动或队列满而重试，保留已有删除标记。
    private func beginReading(_ count: Int, session: UInt64) -> Bool {
        lock.withLock { state in
            guard state.active, state.allowPreRead, state.readSession == session else { return false }
            state.reading = count
            return true
        }
    }

    #if DEBUG
    /// 专项测试可以阻塞或返回 false，模拟外部提供者尚未归还正文。
    let beforeReadingBody = OSAllocatedUnfairLock<(@Sendable () -> Bool)?>(initialState: nil)
    let readSourceForTesting = OSAllocatedUnfairLock<(@Sendable () -> Data?)?>(initialState: nil)
    let traceForTesting = OSAllocatedUnfairLock<(@Sendable (Int, CaptureTrace) -> Void)?>(initialState: nil)
    let afterRecoverySampleForTesting = OSAllocatedUnfairLock<(@Sendable (ContinuousClock.Instant) -> Void)?>(initialState: nil)
    var verifiedDeliveryForTesting: Bool { lock.withLock { $0.deliveryVerified } }

    func cancelPendingEmptyRetryForTesting(generation: Int) async -> Bool {
        await withCheckedContinuation { reply in
            queue.async { [self] in
                let scheduled = lock.withLock { $0.emptyRetryCount == generation } && retryWork != nil && pendingUnavailable == nil
                if scheduled {
                    retryWork?.cancel()
                    retryWork = nil
                }
                reply.resume(returning: scheduled)
            }
        }
    }

    func bufferForTesting(_ snapshots: [ClipboardSnapshot]) {
        lock.withLock { state in
            for snapshot in snapshots {
                let entry = PreReadEntry(epoch: state.epoch, changeCount: snapshot.changeCount,
                                         capturedAt: snapshot.capturedAt, types: snapshot.payload.items.map(\.declaredTypes),
                                         body: .payload(snapshot.payload))
                precondition(state.fifo.append(entry))
                state.lastProcessedCount = entry.changeCount
            }
        }
    }
    #endif

    func consume(_ entry: PreReadEntry) {
        let resume = lock.withLock { state -> Bool in
            guard state.epoch == entry.epoch else { return false }
            state.fifo.consume(entry)
            // 慢写入可能一直占着准备队列。首个可用空位就补读，不能等所有旧条目排空。
            guard let blocked = state.blockedGeneration, state.fifo.canRead(blocked) else { return false }
            state.blockedGeneration = nil
            return true
        }
        if resume { queue.async { [weak self] in self?.handleEventOnWorkerQueue(systemHint: false) } }
    }

    var hasEntries: Bool {
        lock.withLock { !$0.fifo.entries.isEmpty }
    }

    var lastObservedEventCount: Int? {
        lock.withLock { $0.lastObservedEventCount }
    }

    /// 补读先于提示入队时仍可检测订阅失效，不把自行取得的计数当成真实回调。
    var unhintedGeneration: Int? { lock.withLock { $0.unhintedGeneration } }

    /// 没有前台排除检查、暂停或退出限制时才在工作队列核对计数，避免占用主线程。
    private func updateRecoveryTimer() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard acceptingHints, !sealed, !boardName.isEmpty, lock.withLock({ $0.active && $0.allowPreRead })
        else { cancelRecovery(); return }
        guard recoveryTimer == nil else { return }
        // 30ms 连写中还需给声明稳定和正文 IPC 留出时间，防止系统合并推迟首次补读。
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.setEventHandler { [weak self] in self?.recoverMissedChange() }
        recoveryBoard = NSPasteboard(name: .init(boardName))
        recoveryTimer = timer
        monitoringStarted = .now
        armRecoveryTimer()
        timer.activate()
    }

    /// 重复通知、空板和无关剪贴板不延长加密窗口。
    private func armRecoveryTimer() {
        let now = ContinuousClock.now
        let age = lastActivity?.duration(to: now) ?? .seconds(1)
        let delay: Int
        if age < .milliseconds(48) { delay = 5 }
        else if age < .milliseconds(200) { delay = 15 }
        // 注册成功不等于能收到通知。确认前保护启动首批写入；确认后仍要覆盖首次静默失效。
        else if !lock.withLock({ $0.deliveryVerified }) && monitoringStarted.duration(to: now) < .milliseconds(500) { delay = 8 }
        else { delay = 24 }
        // 空闲期间复用固定节拍，避免每次无变化的 IPC 后都重新注册定时器。
        // 一旦收到新内容立即切回原来的单次快速核对，队列仍然串行。
        if delay == 24 {
            guard !repeatingIdleCheck else { return }
            repeatingIdleCheck = true
            recoveryTimer?.schedule(deadline: .now() + .milliseconds(24), repeating: .milliseconds(24), leeway: .nanoseconds(0))
        } else {
            repeatingIdleCheck = false
            recoveryTimer?.schedule(deadline: .now() + .milliseconds(delay), leeway: .nanoseconds(0))
        }
    }

    /// 保留独立的健康检查截止时间。工作队列正常时借用最后一次计数核对唤醒，
    /// 队列被外部提供者阻塞、暂停或退出时仍可独立到期或取消。
    @MainActor func waitForHealthCheck(until deadline: ContinuousClock.Instant) async {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero, !Task.isCancelled else { return }
        // 提前结束 Task.sleep 仍可能留下原到期点的唤醒。独立定时器在任一路径结束时撤销。
        let id = UUID()
        let (events, signal) = AsyncStream<Void>.makeStream()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.setEventHandler { signal.finish() }
        timer.schedule(deadline: .now() + (remaining / Duration.seconds(1)), leeway: .milliseconds(2))
        timer.activate()
        lock.withLock { $0.healthCheck = (deadline - .milliseconds(27), id, signal) }
        defer {
            timer.cancel()
            lock.withLock { state in
                if state.healthCheck?.id == id { state.healthCheck = nil }
            }
        }
        // 主任务取消时 AsyncStream 会结束等待，不依赖预读队列或下一个定时周期。
        for await _ in events {}
    }

    /// 定时核对只弥补系统提示空洞。没有变化时不打开项目。
    private func recoverMissedChange() {
        guard acceptingHints, !sealed, lock.withLock({ $0.active && $0.allowPreRead })
        else { cancelRecovery(); return }
        guard let count = recoveryBoard?.changeCount else { return }
        #if DEBUG
        afterRecoverySampleForTesting.withLock { $0 }?(.now)
        #endif
        let hasScheduledRetry = retryWork != nil
        let (unread, healthCheck) = lock.withLock { state -> (Bool, AsyncStream<Void>.Continuation?) in
            var healthCheck: AsyncStream<Void>.Continuation?
            if let check = state.healthCheck, ContinuousClock.now >= check.earliest {
                healthCheck = check.signal
                state.healthCheck = nil
            }
            guard count != state.baseline, count != state.lastProcessedCount,
                  count != state.blockedGeneration, count != state.ownReceiptCount else { return (false, healthCheck) }
            guard count == state.emptyRetryCount, let started = state.emptyRetryStarted else { return (true, healthCheck) }
            // 若专用任务已取消，保底仍可核对这一代。持续空板到达上限后停止补读。
            return (!hasScheduledRetry && started.duration(to: .now) < .seconds(1), healthCheck)
        }
        healthCheck?.finish()
        if unread { handleEventOnWorkerQueue(systemHint: false) }
        if !repeatingIdleCheck { armRecoveryTimer() }
    }

    private func cancelRecovery() {
        recoveryTimer?.cancel()
        recoveryTimer = nil
        repeatingIdleCheck = false
        recoveryBoard = nil
        lastActivity = nil
        retryWork?.cancel()
        retryWork = nil
        pendingUnavailable = nil
        pendingPublication = nil
    }

    func markMainWakeHandled() {
        lock.withLock { $0.mainWakePending = false }
    }

    /// 系统提示、延迟补读和策略刷新均受退出屏障控制。
    func handleEventOnWorkerQueue(systemHint: Bool = true) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard acceptingHints else { return }
        readOnWorkerQueue(systemHint: systemHint)
    }

    /// 只在串行队列调用。退出收尾不再追逐持续到达的新世代。
    private func readOnWorkerQueue(systemHint: Bool, only expected: Int? = nil) {
        guard !sealed else { return }
        waitingForSpace = false
        pendingPublication = nil
        dispatchPrecondition(condition: .onQueue(queue))

        let board = NSPasteboard(name: .init(boardName))
        var processedInWave = 0

        while processedInWave < (acceptingHints ? PreReadBuffer.limit : 1) {
            let currentCount = board.changeCount
            if let expected, currentCount != expected { return }
            let observedHint = systemHint && processedInWave == 0
            let snapshot = lock.withLock { state in
                if state.active && observedHint {
                    state.lastObservedEventCount = currentCount
                    if state.unhintedGeneration == currentCount {
                        state.deliveryVerified = true
                        state.unhintedGeneration = nil
                    }
                }
                let canRead = state.fifo.canRead(currentCount)
                // 记录阻塞和判断容量必须与消费共用临界区，避免释放空位后才登记等待。
                state.blockedGeneration = canRead ? nil : currentCount
                return (
                    active: state.active,
                    epoch: state.epoch,
                    readSession: state.readSession,
                    policy: state.policy,
                    allowPreRead: state.allowPreRead,
                    baseline: state.baseline,
                    ownReceiptCount: state.ownReceiptCount,
                    lastProcessedCount: state.lastProcessedCount,
                    hasEntries: !state.fifo.entries.isEmpty,
                    canRead: canRead
                )
            }
            guard snapshot.active else { return }

            // 保底核对、重复提示、主线程对账都不能提前耗尽同一代提供者的重试预算。
            if acceptingHints, let pendingUnavailable, pendingUnavailable.generation == currentCount,
               pendingUnavailable.session == snapshot.readSession { return }
            retryWork?.cancel()
            retryWork = nil
            pendingUnavailable = nil

            if currentCount == snapshot.baseline || currentCount == snapshot.lastProcessedCount {
                if systemHint && snapshot.hasEntries { scheduleMainWake() }
                return
            }
            // 未满足后台抢读前提（暂停、容量满、或开启排除应用前台暂停）时绝不读正文，交回主线程原通路。
            let now = clock.now()
            guard snapshot.allowPreRead,
                  snapshot.policy.captureEnabled,
                  (snapshot.policy.pauseUntil ?? 0) <= now else {
                if systemHint && snapshot.policy.captureEnabled && (snapshot.policy.pauseUntil ?? 0) <= now { scheduleMainWake() }
                return
            }

            if let ownCount = snapshot.ownReceiptCount, currentCount == ownCount {
                deferredGeneration = currentCount
                scheduleMainWake()
                return
            }

            guard snapshot.canRead else {
                #if DEBUG
                traceForTesting.withLock { $0 }?(currentCount, .queueUnavailable)
                #endif
                waitingForSpace = true
                scheduleMainWake()
                return
            }

            switch readOneGeneration(board: board, epoch: snapshot.epoch, readSession: snapshot.readSession, only: expected) {
            case .noChange, .invalidated:
                return
            case .changedDuringRead:
                scheduleMainWake()
                return
            case .deferToMain(let count):
                deferredGeneration = count
                lock.withLock { state in
                    guard state.active, state.readSession == snapshot.readSession else { return }
                    state.lastProcessedCount = count
                    state.emptyRetryCount = nil
                    state.emptyRetryStarted = nil
                }
                scheduleMainWake()
                return
            case .empty(let count):
                #if DEBUG
                traceForTesting.withLock { $0 }?(count, .emptyPublication)
                #endif
                scheduleEmptyRetry(for: count, epoch: snapshot.epoch)
                return
            case .publishing(let count, let deadline):
                #if DEBUG
                traceForTesting.withLock { $0 }?(count, .publicationSettling)
                #endif
                pendingPublication = count
                let dispatchNow = DispatchTime.now()
                let remaining = max(.zero, ContinuousClock.now.duration(to: deadline)).components
                let nanoseconds = Int(remaining.seconds * 1_000_000_000 + remaining.attoseconds / 1_000_000_000)
                scheduleRetry(at: dispatchNow + .nanoseconds(nanoseconds))
                return
            case .entry(let entry):
                #if DEBUG
                switch entry.body {
                case .payload:
                    traceForTesting.withLock { $0 }?(entry.changeCount, .bodyRead)
                case .skipped(.accessUnavailable):
                    traceForTesting.withLock { $0 }?(entry.changeCount, .temporarilyUnavailable)
                case .skipped: break
                }
                #endif
                if case .skipped(.accessUnavailable) = entry.body, acceptingHints, PasteboardReadRetries.permitted(on: board),
                   let delay = lock.withLock({ state -> DispatchTimeInterval? in
                       guard state.readSession == snapshot.readSession else { return nil }
                       return state.unavailable.nextDelay(for: entry.changeCount)
                   }) {
                    pendingUnavailable = (entry.changeCount, snapshot.readSession)
                    scheduleRetry(after: delay)
                    return
                }
                let stored = lock.withLock { state -> Bool in
                    guard state.active, state.allowPreRead, state.readSession == snapshot.readSession else { return true }
                    if entry.changeCount == state.baseline || entry.changeCount == state.lastProcessedCount {
                        return true
                    }
                    guard state.fifo.append(entry) else {
                        state.blockedGeneration = entry.changeCount
                        return false
                    }
                    state.reading = nil
                    state.lastProcessedCount = entry.changeCount
                    state.deliveryVerified = state.lastObservedEventCount == entry.changeCount
                    state.unhintedGeneration = state.deliveryVerified ? nil : entry.changeCount
                    state.emptyRetryCount = nil
                    state.emptyRetryStarted = nil
                    return true
                }
                scheduleMainWake()
                guard stored else {
                    #if DEBUG
                    traceForTesting.withLock { $0 }?(entry.changeCount, .queueUnavailable)
                    #endif
                    waitingForSpace = true
                    return
                }
                lastActivity = .now
                armRecoveryTimer()
                processedInWave += 1
                if board.changeCount == entry.changeCount { return }
            }
        }
    }

    /// 读取每一代时按最新会话复核来源和类型，并在正文 IPC 前登记删除凭据。
    private func readOneGeneration(board: NSPasteboard, epoch: UUID, readSession: UInt64, only expected: Int?) -> WorkerReadResult {
        for _ in 0..<3 {
            let control = lock.withLock { state in
                (
                    active: state.active,
                    readSession: state.readSession,
                    policy: state.policy,
                    allowPreRead: state.allowPreRead,
                    baseline: state.baseline,
                    lastProcessedCount: state.lastProcessedCount,
                    ownReceiptCount: state.ownReceiptCount
                )
            }
            let now = clock.now()
            guard control.active,
                  control.readSession == readSession,
                  control.allowPreRead,
                  control.policy.captureEnabled,
                  (control.policy.pauseUntil ?? 0) <= now else {
                return .invalidated
            }

            let before = board.changeCount
            if let expected, before != expected { return .noChange }
            guard before != control.baseline && before != control.lastProcessedCount else {
                return .noChange
            }
            #if DEBUG
            traceForTesting.withLock { $0 }?(before, .observed)
            #endif
            if let ownCount = control.ownReceiptCount, before == ownCount {
                return .deferToMain(before)
            }

            guard let items = board.pasteboardItems else {
                guard board.changeCount == before else { continue }
                return .entry(.init(epoch: epoch, changeCount: before, capturedAt: now, body: .skipped(.accessUnavailable)))
            }
            let actualTypes = items.map { $0.types.map(\.rawValue) }
            guard board.changeCount == before else {
                #if DEBUG
                traceForTesting.withLock { $0 }?(before, .generationChanged)
                #endif
                continue
            }
            guard !actualTypes.isEmpty, !actualTypes.contains(where: \.isEmpty) else {
                lock.withLock { state in
                    guard state.active, state.allowPreRead, state.readSession == readSession else { return }
                    _ = state.publication.observeUnpublished(generation: before)
                }
                return .empty(before)
            }

            // 检测到本应用自写标记时不在后台读正文，交主线程核销收据，避免触发 PNG->TIFF 延迟生成。
            if actualTypes.contains(where: { $0.contains(NativePasteboardAccess.ownType) }) {
                return .deferToMain(before)
            }

            // 1. 先检查隐私标记与暂停策略（零正文读取）。
            if let reason = control.policy.rejection(source: .unknown, types: actualTypes, at: clock.now()) {
                guard board.changeCount == before else { continue }
                if reason == .paused { return .invalidated }
                return .entry(.init(epoch: epoch, changeCount: before, capturedAt: clock.now(),
                                    body: .skipped(reason)))
            }

            // 2. 项目数量上限与主通路保持一致。
            guard actualTypes.count <= 32 else {
                guard board.changeCount == before else { continue }
                return .entry(.init(epoch: epoch, changeCount: before, capturedAt: clock.now(),
                                    body: .skipped(.tooLarge)))
            }

            // 退出屏障仍对当前代做最后一次完整核验；活跃监听通过异步短补读确认声明已稳定。
            if acceptingHints {
                let publication = lock.withLock { state -> PasteboardPublication.Decision? in
                    guard state.active, state.allowPreRead, state.readSession == readSession else { return nil }
                    return state.publication.observe(generation: before, types: actualTypes)
                }
                guard let publication else { return .invalidated }
                switch publication {
                case .ready: break
                case .waiting(let deadline): return .publishing(before, until: deadline)
                // 超时后交回普通通知和保底检查。不能靠唤醒主线程立即发起下一轮稳定等待。
                case .unstable: return .noChange
                }
            }

            // 3. 仅读取协作来源标记，再执行来源排除判定（仍零正文读取）。
            let declarations = PasteboardBody.sourceDeclarations(types: actualTypes, hasExclusions: !control.policy.excludedBundleIDs.isEmpty) { index, type in
                guard isStillValid(readSession: readSession, at: clock.now()), board.changeCount == before else { return nil }
                #if DEBUG
                if let source = readSourceForTesting.withLock({ $0 }) { return source() }
                #endif
                return items[index].data(forType: .init(type))
            }
            guard isStillValid(readSession: readSession, at: clock.now()) else { return .invalidated }
            guard board.changeCount == before else { continue }
            let sources: [String]
            switch declarations {
            case .values(let values): sources = values
            case .failure(let reason):
                return .entry(.init(epoch: epoch, changeCount: before, capturedAt: clock.now(), body: .skipped(reason)))
            }
            let declaredSource = SourceAttribution.declared(sources)
            if let reason = control.policy.rejection(source: declaredSource, types: actualTypes, at: clock.now()) {
                guard board.changeCount == before else { continue }
                if reason == .paused { return .invalidated }
                return .entry(.init(epoch: epoch, changeCount: before, capturedAt: clock.now(),
                                    body: .skipped(reason)))
            }

            // 4. 全部预检通过后复用 readApproved 校验全部类型、世代并读取所有支持表示原字节。
            guard beginReading(before, session: readSession) else { return .invalidated }
            #if DEBUG
            let available = beforeReadingBody.withLock { $0 }?() ?? true
            traceForTesting.withLock { $0 }?(before, .bodyStarted)
            #endif
            let body = PasteboardBody.readPinnedApproved(
                types: actualTypes,
                expectedCount: before,
                approvedItems: items,
                currentCount: { board.changeCount },
                currentItems: { board.pasteboardItems },
                itemTypes: { $0.types.map(\.rawValue) },
                data: { [weak self] item, type in
                    guard let self, self.isStillValid(readSession: readSession, at: self.clock.now()) else { return nil }
                    #if DEBUG
                    if !available { return nil }
                    #endif
                    return item.data(forType: .init(type))
                }
            )
            guard isStillValid(readSession: readSession, at: clock.now()) else { return .invalidated }
            switch body {
            case .failure(let reason):
                if reason == .changedDuringRead || board.changeCount != before {
                    #if DEBUG
                    traceForTesting.withLock { $0 }?(before, .generationChanged)
                    #endif
                    continue
                }
                return .entry(.init(epoch: epoch, changeCount: before, capturedAt: clock.now(),
                                    body: .skipped(reason)))
            case .payload(let payload):
                // 展示用身份查询不阻塞本代正文的固定。期间若被覆盖则放弃推断，保留已完成的内容。
                let captured = clock.now()
                var inferred = SourceAttribution.unknown
                if inferFrontmost, sources.isEmpty, board.changeCount == before,
                   let app = NSWorkspace.shared.frontmostApplication, !app.isTerminated,
                   app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                   let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier, board.changeCount == before {
                    inferred = .init(bundleID: id, name: app.localizedName ?? id, basis: "frontmost")
                }
                return .entry(.init(epoch: epoch, changeCount: before, capturedAt: captured,
                                    types: actualTypes, declaredSource: sources.isEmpty ? nil : declaredSource,
                                    inferredSource: inferred, body: .payload(payload)))
            }
        }
        return .changedDuringRead
    }

    private func isStillValid(readSession: UInt64, at now: Instant) -> Bool {
        lock.withLock { state in
            state.active
                && state.readSession == readSession
                && state.allowPreRead
                && state.policy.captureEnabled
                && (state.policy.pauseUntil ?? 0) <= now
        }
    }

    private func scheduleEmptyRetry(for count: Int, epoch: UUID) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard acceptingHints else { return }
        let delay: DispatchTimeInterval? = lock.withLock { state in
            guard state.active, state.epoch == epoch, state.allowPreRead else { return nil }
            let now = ContinuousClock.now
            if state.emptyRetryCount != count {
                state.emptyRetryCount = count
                state.emptyRetryStarted = now
            }
            let started = state.emptyRetryStarted ?? now
            let age = started.duration(to: now)
            // clearContents 先于 writeObjects 到达时在后台短窗口补读，持续空板 1 秒后停止，不提高空闲轮询。
            guard age < .seconds(1) else { return nil }
            // 初次唤醒常落在 clear 与 write 之间。优先抢回首条，避免下一次快速复制覆盖。
            if age < .milliseconds(3) { return .milliseconds(1) }
            if age < .milliseconds(20) { return .milliseconds(4) }
            if age < .milliseconds(100) { return .milliseconds(10) }
            return .milliseconds(24)
        }
        guard let delay else { return }
        scheduleRetry(after: delay)
    }

    /// 每次从计数、类型、隐私与来源预检重新开始，不沿用读取许可或部分正文。
    private func scheduleRetry(after delay: DispatchTimeInterval) {
        scheduleRetry(at: .now() + delay)
    }

    private func scheduleRetry(at deadline: DispatchTime) {
        // 声明稳定的 2ms 等待不能被合并到下一次兜底。空板及提供者退避仍使用普通调度。
        let work = DispatchSource.makeTimerSource(flags: pendingPublication == nil ? [] : .strict, queue: queue)
        work.setEventHandler { [weak self] in
            guard let self else { return }
            self.pendingUnavailable = nil
            self.retryWork?.cancel()
            self.retryWork = nil
            self.handleEventOnWorkerQueue(systemHint: false)
        }
        retryWork = work
        work.schedule(deadline: deadline)
        work.activate()
    }

    private func scheduleMainWake() {
        let shouldDispatch = lock.withLock { state -> Bool in
            guard state.active, !state.mainWakePending else { return false }
            state.mainWakePending = true
            return true
        }
        guard shouldDispatch else { return }
        let wake = onMainWake
        DispatchQueue.main.async { wake() }
    }
}
