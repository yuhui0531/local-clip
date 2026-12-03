// 外部复制事件的串行读取与有界原字节队列。
import AppKit
import LocalClipCore
import os

struct PreReadEntry: Sendable {
    enum Body: Sendable {
        case payload(ClipboardPayload)
        case skipped(SkipReason)
    }
    let epoch: UUID
    let changeCount: Int
    let capturedAt: Instant
    let types: [[String]]
    let declaredSources: [String]
    var inferredSource: SourceAttribution = .unknown
    let body: Body
    var byteCount: Int64 {
        if case .payload(let payload) = body { return payload.byteCount }
        return 0
    }
}

/// 原生事件模式的后台串行抢读器：先复核策略、隐私标记、声明来源与世代再调用 readApproved 读正文，
/// 结果按 FIFO 暂存供主线程恢复后按序消费；控制状态切换仅持短锁，不阻塞主线程等待 IPC。
final class NativePasteboardPreReader: @unchecked Sendable {
    private struct State: Sendable {
        var active = false
        var epoch = UUID()
        var policy = SettingsSnapshot()
        var allowPreRead = false
        var baseline = 0
        var ownReceiptCount: Int?
        var lastObservedEventCount: Int?
        var lastProcessedCount: Int?
        var fifo: [PreReadEntry] = []
        var fifoBytes: Int64 = 0
        var mainWakePending = false
        var emptyRetryCount: Int?
        var emptyRetryStarted: ContinuousClock.Instant?
    }

    // These fields belong exclusively to the serial worker, including the exit fence.
    private var sealed = false
    private var deferredGeneration: Int?
    private var waitingForSpace = false

    struct ReadStatus: Sendable {
        let fallback: Int?
        let needsSpace: Bool
    }

    /// 策略交接后立即检查当前代，即便既有主线程消费者尚未退出。
    func resumeAfterPolicyChange() {
        queue.async { [weak self] in self?.handleEventOnWorkerQueue(systemHint: false) }
    }

    /// 等串行读取和已经封存的正文就绪，主线程可在此期间继续处理界面。
    func reconcile(readLatest: Bool, seal: Bool) async -> ReadStatus {
        await withCheckedContinuation { reply in
            queue.async { [self] in
                if readLatest && !sealed { handleEventOnWorkerQueue(systemHint: false) }
                if !readLatest { waitingForSpace = false }
                if seal && !waitingForSpace { sealed = true; emptyRetryWork?.cancel() }
                reply.resume(returning: ReadStatus(fallback: deferredGeneration, needsSpace: waitingForSpace))
            }
        }
    }

    private enum WorkerReadResult {
        case noChange
        case invalidated
        case changedDuringRead
        case empty(Int)
        case deferToMain(Int)
        case entry(PreReadEntry)
    }

    private static let maxBufferedEntries = 8
    private static let maxBufferedBytes: Int64 = 64 * MiB

    let queue: DispatchQueue
    private let inferFrontmost: Bool
    private let boardName: String
    private let clock: any ClipClock
    private let onMainWake: @Sendable () -> Void
    private let lock = OSAllocatedUnfairLock(initialState: State())
    // 仅在 queue 上访问。
    private var emptyRetryWork: DispatchWorkItem?

    init(boardName: String, clock: any ClipClock, inferFrontmost: Bool, onMainWake: @escaping @Sendable () -> Void) {
        self.inferFrontmost = inferFrontmost
        self.boardName = boardName
        self.clock = clock
        self.onMainWake = onMainWake
        self.queue = DispatchQueue(label: "local.localclip.pasteboard-events", qos: .userInitiated)
    }

    func sync(
        active: Bool,
        epoch: UUID,
        policy: SettingsSnapshot,
        allowPreRead: Bool,
        baseline: Int,
        ownReceiptCount: Int?,
        discardFIFO: Bool = false
    ) {
        lock.withLock { state in
            let epochChanged = state.epoch != epoch
            state.active = active
            state.epoch = epoch
            state.policy = policy
            state.allowPreRead = allowPreRead
            state.baseline = baseline
            state.ownReceiptCount = ownReceiptCount
            if epochChanged || discardFIFO || !active {
                state.fifo.removeAll()
                state.fifoBytes = 0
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
        }
    }

    func invalidate() {
        lock.withLock { state in
            state.active = false
            state.allowPreRead = false
            state.fifo.removeAll()
            state.fifoBytes = 0
            state.lastObservedEventCount = nil
            state.lastProcessedCount = nil
            state.emptyRetryCount = nil
            state.emptyRetryStarted = nil
            state.mainWakePending = false
        }
    }

    func firstEntry(matching epoch: UUID) -> PreReadEntry? {
        lock.withLock { state in state.epoch == epoch ? state.fifo.first : nil }
    }

    func consume(_ entry: PreReadEntry) {
        lock.withLock { state in
            guard state.epoch == entry.epoch, state.fifo.first?.changeCount == entry.changeCount else { return }
            state.fifoBytes -= state.fifo.removeFirst().byteCount
        }
    }

    var hasEntries: Bool {
        lock.withLock { !$0.fifo.isEmpty }
    }

    var lastObservedEventCount: Int? {
        lock.withLock { $0.lastObservedEventCount }
    }

    func markMainWakeHandled() {
        lock.withLock { $0.mainWakePending = false }
    }

    func handleEventOnWorkerQueue(systemHint: Bool = true) {
        guard !sealed else { return }
        waitingForSpace = false
        dispatchPrecondition(condition: .onQueue(queue))
        emptyRetryWork?.cancel()
        emptyRetryWork = nil

        let board = NSPasteboard(name: .init(boardName))
        var processedInWave = 0

        while processedInWave < Self.maxBufferedEntries {
            let snapshot = lock.withLock { state in
                (
                    active: state.active,
                    epoch: state.epoch,
                    policy: state.policy,
                    allowPreRead: state.allowPreRead,
                    baseline: state.baseline,
                    ownReceiptCount: state.ownReceiptCount,
                    lastProcessedCount: state.lastProcessedCount,
                    fifoCount: state.fifo.count,
                    fifoBytes: state.fifoBytes
                )
            }
            guard snapshot.active else { return }

            let currentCount = board.changeCount
            lock.withLock { state in
                guard state.active, state.epoch == snapshot.epoch else { return }
                if systemHint { state.lastObservedEventCount = currentCount }
            }

            if currentCount == snapshot.baseline || currentCount == snapshot.lastProcessedCount {
                if systemHint && snapshot.fifoCount > 0 { scheduleMainWake() }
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

            guard snapshot.fifoCount < Self.maxBufferedEntries, snapshot.fifoBytes < Self.maxBufferedBytes else {
                waitingForSpace = true
                scheduleMainWake()
                return
            }

            switch readOneGeneration(board: board, epoch: snapshot.epoch) {
            case .noChange, .invalidated:
                return
            case .changedDuringRead:
                scheduleMainWake()
                return
            case .deferToMain(let count):
                deferredGeneration = count
                lock.withLock { state in
                    guard state.active, state.epoch == snapshot.epoch else { return }
                    state.lastProcessedCount = count
                    state.emptyRetryCount = nil
                    state.emptyRetryStarted = nil
                }
                scheduleMainWake()
                return
            case .empty(let count):
                scheduleEmptyRetry(for: count, epoch: snapshot.epoch)
                return
            case .entry(let entry):
                let stored = lock.withLock { state -> Bool in
                    guard state.active, state.epoch == snapshot.epoch else { return false }
                    if entry.changeCount == state.baseline || entry.changeCount == state.lastProcessedCount {
                        return true
                    }
                    guard state.fifo.count < Self.maxBufferedEntries,
                          state.fifoBytes + entry.byteCount <= Self.maxBufferedBytes else {
                        return false
                    }
                    state.fifo.append(entry)
                    state.fifoBytes += entry.byteCount
                    state.lastProcessedCount = entry.changeCount
                    state.emptyRetryCount = nil
                    state.emptyRetryStarted = nil
                    return true
                }
                scheduleMainWake()
                guard stored else { waitingForSpace = true; return }
                processedInWave += 1
                if board.changeCount == entry.changeCount { return }
            }
        }
    }

    private func readOneGeneration(board: NSPasteboard, epoch: UUID) -> WorkerReadResult {
        for _ in 0..<3 {
            let control = lock.withLock { state in
                (
                    active: state.active,
                    epoch: state.epoch,
                    policy: state.policy,
                    allowPreRead: state.allowPreRead,
                    baseline: state.baseline,
                    lastProcessedCount: state.lastProcessedCount,
                    ownReceiptCount: state.ownReceiptCount
                )
            }
            let now = clock.now()
            guard control.active,
                  control.epoch == epoch,
                  control.allowPreRead,
                  control.policy.captureEnabled,
                  (control.policy.pauseUntil ?? 0) <= now else {
                return .invalidated
            }

            let before = board.changeCount
            guard before != control.baseline && before != control.lastProcessedCount else {
                return .noChange
            }
            if let ownCount = control.ownReceiptCount, before == ownCount {
                return .deferToMain(before)
            }

            guard let items = board.pasteboardItems else {
                return .deferToMain(before)
            }
            let actualTypes = items.map { $0.types.map(\.rawValue) }
            guard board.changeCount == before else { continue }
            guard !actualTypes.isEmpty else { return .empty(before) }

            // 检测到本应用自写标记时不在后台读正文，交主线程核销收据，避免触发 PNG->TIFF 延迟生成。
            if actualTypes.contains(where: { $0.contains(NativePasteboardAccess.ownType) }) {
                return .deferToMain(before)
            }

            // 1. 先检查隐私标记与暂停策略（零正文读取）。
            if let reason = control.policy.rejection(source: .unknown, types: actualTypes, at: clock.now()) {
                guard board.changeCount == before else { continue }
                if reason == .paused { return .invalidated }
                return .entry(.init(epoch: epoch, changeCount: before, capturedAt: clock.now(),
                                    types: actualTypes, declaredSources: [], body: .skipped(reason)))
            }

            // 2. 项目数量上限与主通路保持一致。
            guard actualTypes.count <= 32 else {
                guard board.changeCount == before else { continue }
                return .entry(.init(epoch: epoch, changeCount: before, capturedAt: clock.now(),
                                    types: actualTypes, declaredSources: [], body: .skipped(.tooLarge)))
            }

            // 3. 仅读取协作来源标记，再执行来源排除判定（仍零正文读取）。
            var sources: [String] = []
            for (index, list) in actualTypes.enumerated() where list.contains("org.nspasteboard.source") {
                guard isStillValid(epoch: epoch, at: clock.now()) else { return .invalidated }
                guard board.changeCount == before else { break }
                if let data = items[index].data(forType: .init("org.nspasteboard.source")),
                   let text = String(data: data, encoding: .utf8) {
                    sources.append(text)
                } else {
                    sources.append("")
                }
            }
            guard board.changeCount == before else { continue }
            let declaredSource = SourceAttribution.declared(sources)
            if let reason = control.policy.rejection(source: declaredSource, types: actualTypes, at: clock.now()) {
                guard board.changeCount == before else { continue }
                if reason == .paused { return .invalidated }
                return .entry(.init(epoch: epoch, changeCount: before, capturedAt: clock.now(),
                                    types: actualTypes, declaredSources: sources, body: .skipped(reason)))
            }

            let app = inferFrontmost && sources.isEmpty ? NSWorkspace.shared.frontmostApplication : nil
            let inferred: SourceAttribution
            if let app, !app.isTerminated, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
               let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier {
                inferred = .init(bundleID: id, name: app.localizedName ?? id, basis: "frontmost")
            } else {
                inferred = .unknown
            }
            // 4. 全部预检通过后复用 readApproved 校验全部类型、世代并读取所有支持表示原字节。
            guard isStillValid(epoch: epoch, at: clock.now()) else { return .invalidated }
            var currentItems = items
            let body = PasteboardBody.readApproved(
                types: actualTypes,
                expectedCount: before,
                currentCount: { board.changeCount },
                currentTypes: {
                    guard let refreshed = board.pasteboardItems else { return nil }
                    currentItems = refreshed
                    return refreshed.map { $0.types.map(\.rawValue) }
                },
                data: { [weak self] index, type in
                    guard let self, self.isStillValid(epoch: epoch, at: self.clock.now()) else { return nil }
                    guard currentItems.indices.contains(index) else { return nil }
                    return currentItems[index].data(forType: .init(type))
                }
            )
            guard isStillValid(epoch: epoch, at: clock.now()) else { return .invalidated }
            switch body {
            case .failure(let reason):
                if reason == .changedDuringRead || board.changeCount != before { continue }
                return .entry(.init(epoch: epoch, changeCount: before, capturedAt: clock.now(),
                                    types: actualTypes, declaredSources: sources, body: .skipped(reason)))
            case .payload(let payload):
                return .entry(.init(epoch: epoch, changeCount: before, capturedAt: clock.now(),
                                    types: actualTypes, declaredSources: sources, inferredSource: inferred, body: .payload(payload)))
            }
        }
        return .changedDuringRead
    }

    private func isStillValid(epoch: UUID, at now: Instant) -> Bool {
        lock.withLock { state in
            state.active
                && state.epoch == epoch
                && state.allowPreRead
                && state.policy.captureEnabled
                && (state.policy.pauseUntil ?? 0) <= now
        }
    }

    private func scheduleEmptyRetry(for count: Int, epoch: UUID) {
        dispatchPrecondition(condition: .onQueue(queue))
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
            if age < .milliseconds(20) { return .milliseconds(4) }
            if age < .milliseconds(100) { return .milliseconds(10) }
            return .milliseconds(24)
        }
        guard let delay else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.handleEventOnWorkerQueue(systemHint: false)
        }
        emptyRetryWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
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
