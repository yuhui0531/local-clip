// 四个原生预览入口的有界离屏实验。全部使用临时库、假剪贴板和永不置前的窗口。
#if DEBUG
import AppKit
import Darwin
import Testing
import LocalClipCore
@testable import LocalClipMac

@MainActor struct OffscreenPreviewLifecycleTests {
    enum Entry: String, CaseIterable { case cards, manager, switcher, pinned }

    private struct Memory {
        let rss: UInt64
        let footprint: UInt64
        let peakRSS: UInt64

        static func sample() throws -> Self {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            try #require(result == KERN_SUCCESS)
            return Self(rss: info.resident_size, footprint: info.phys_footprint, peakRSS: info.resident_size_peak)
        }
    }

    private func cpuSeconds() throws -> Double {
        var usage = rusage()
        try #require(getrusage(RUSAGE_SELF, &usage) == 0)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }

    private func wakeups() throws -> (interrupt: UInt64, platformIdle: UInt64) {
        var info = task_power_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_power_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_POWER_INFO), $0, &count)
            }
        }
        try #require(result == KERN_SUCCESS)
        return (info.task_interrupt_wakeups, info.task_platform_idle_wakeups)
    }

    private func milliseconds(_ start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: .now).components
        return Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
    }

    private func wait(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        try #require(ready())
    }

    /// 在内存 CGContext 实际解码并绘制当前页，防止只量到 NSImage 包装或占位。
    private func draw(_ image: NSImage, into context: CGContext) {
        autoreleasepool {
            var bounds = CGRect(origin: .zero, size: image.size)
            if let pixels = image.cgImage(forProposedRect: &bounds, context: nil, hints: nil) {
                context.draw(pixels, in: CGRect(x: 0, y: 0, width: context.width, height: context.height))
            } else {
                Issue.record("预览页没有可绘制像素")
            }
        }
    }

    @Test func hiddenPresentersReleaseImageOnClose() async throws {
        try await run(cycles: 1)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_OFFSCREEN_PREVIEW_BENCHMARK"] == "1"))
    func fourEntriesByImageCount() async throws {
        try await run(cycles: 100)
    }

    private func run(cycles: Int) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var settings = SettingsSnapshot()
        settings.retentionDays = 0
        let store = try HistoryStore(location: root, initialSettings: settings)
        let payloads = try (0..<24).map { index in
            let data = try ImageFixtures.image(width: 1_920 + index, height: 1_080, type: SupportedType.jpeg)
            return PasteboardItemValue([.init(SupportedType.jpeg, data)])
        }
        var ids: [Int: ClipID] = [:]
        for count in [1, 8, 24] {
            let result = try await store.ingest(.init(payload: .init(Array(payloads.prefix(count)))), at: SystemClock().now())
            guard case .inserted(let id) = result else { Issue.record("合成图片组无法入库：\(count)"); return }
            ids[count] = id
        }
        let board = MacPasteboardClient(access: RawBoard())
        let capture = CaptureCoordinator(board: board, store: store, preferChangeEvents: false)
        let cardsPreview = QuickPreview(presentsWindow: false)
        let history = HistoryViewModel(store: store, capture: capture,
            paste: PasteCoordinator(board: board, applications: FakeApplications(), store: store, capture: capture),
            derived: DerivedContentService(store: store), quickPreview: cardsPreview)
        let managerPreview = QuickPreview(presentsWindow: false)
        let manager = HistoryManagerModel(history: history, preview: managerPreview)
        let switcherPreview = QuickPreview(presentsWindow: false)
        let switcher = QuickSwitcherController(store: store, initialSettings: settings, preview: switcherPreview,
            captureTarget: { nil }, mouseLocation: { nil }, screensProvider: {
                let frame = CGRect(x: 0, y: 0, width: 1_440, height: 900)
                return ([.init(frame: frame, visibleFrame: frame)], 0)
            }, modifierFlagsProvider: { [] }, onPaste: { _, _, _ in
                Issue.record("预览实验不得执行粘贴"); return .failed("unexpected")
            })
        switcher.presentsWindows = false
        let pinned = PinnedClipController(store: store, initialSettings: settings,
            onCopy: { _ in Issue.record("预览实验不得复制"); return .failed(.other("unexpected")) },
            onPaste: { _ in Issue.record("预览实验不得粘贴"); return .failed(.other("unexpected")) })
        pinned.presentsWindows = false
        defer {
            pinned.stop(); switcher.stop(); manager.stop(); history.panelVisibilityChanged(false); capture.stop()
        }
        try await history.start(); capture.stop(); history.panelVisibilityChanged(true)
        manager.start()
        try await wait { history.items.count == 3 && manager.rows.count == 3 }
        let canvas = try #require(CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8, bytesPerRow: 320 * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))

        for entry in Entry.allCases {
            if entry == .switcher {
                switcher.invoke()
                try await wait { switcher.isPresented }
            }
            let preview: QuickPreview? = switch entry {
            case .cards: cardsPreview
            case .manager: managerPreview
            case .switcher: switcherPreview
            case .pinned: nil
            }
            for count in [1, 8, 24] {
                let id = try #require(ids[count])
                if entry == .switcher {
                    switcher.selectIndex(try #require(switcher.items.firstIndex(where: { $0.id == id })))
                }
                let start = ContinuousClock.now
                let startingCPU = try cpuSeconds()
                let startingWakeups = try wakeups()
                let before = try Memory.sample()
                var opening: [Double] = [], flipping: [Double] = []
                var openRSS: [UInt64] = [], openFootprints: [UInt64] = []
                var closedRSS: [UInt64] = [], closedFootprints: [UInt64] = []
                var maxHeldImageReferences = 0, maxTrackedPreviewTasks = 0
                var releasedPinnedWindows = 0, closedWithoutContent = 0

                func image() -> NSImage? { preview?.imageForTesting ?? pinned.window(for: id)?.imageForTesting }
                for _ in 0..<cycles {
                    let beginning = ContinuousClock.now
                    switch entry {
                    case .cards: history.preview(id: id)
                    case .manager: manager.preview(id)
                    case .switcher: switcher.togglePreview()
                    case .pinned: try #require(pinned.pin(id) == .pinned)
                    }
                    try await wait { image() != nil }
                    draw(try #require(image()), into: canvas)
                    opening.append(milliseconds(beginning))
                    try #require((preview?.previewWindow ?? pinned.window(for: id))?.isVisible == false)
                    try #require(switcher.window?.isVisible != true)
                    weak var firstImage = image()
                    if count > 1 {
                        for page in 1...2 {
                            let turn = ContinuousClock.now
                            if let preview { preview.nextImageForTesting() }
                            else { pinned.window(for: id)?.showNextItem() }
                            maxTrackedPreviewTasks = max(maxTrackedPreviewTasks, preview?.pendingImageTasksForTesting ?? 0)
                            try await wait {
                                if let preview { return preview.imagePageForTesting == page }
                                return pinned.window(for: id)?.currentItemIndex == page && image() != nil
                            }
                            draw(try #require(image()), into: canvas)
                            flipping.append(milliseconds(turn))
                        }
                    }
                    let presented = try Memory.sample()
                    openRSS.append(presented.rss); openFootprints.append(presented.footprint)
                    maxHeldImageReferences = max(maxHeldImageReferences, preview?.heldImagesForTesting ?? count)
                    maxTrackedPreviewTasks = max(maxTrackedPreviewTasks, preview?.pendingImageTasksForTesting ?? 0)
                    weak var pinnedWindow = pinned.window(for: id)
                    weak var finalImage = image()
                    autoreleasepool {
                        switch entry {
                        case .cards: history.closeQuickLookForTransition()
                        case .manager: manager.closeQuickLook()
                        case .switcher: switcher.togglePreview()
                        case .pinned: pinned.unpin(id)
                        }
                    }
                    try #require(preview?.isVisible != true && preview?.hasContentForTesting != true && pinned.count == 0)
                    closedWithoutContent += 1
                    try await wait { firstImage == nil && finalImage == nil && pinnedWindow == nil }
                    if entry == .pinned { releasedPinnedWindows += 1 }
                    let closed = try Memory.sample()
                    closedRSS.append(closed.rss); closedFootprints.append(closed.footprint)
                }
                if entry == .switcher { #expect(maxHeldImageReferences <= 2 && maxTrackedPreviewTasks <= 1) }
                let runningMs = milliseconds(start)
                let cpu = try cpuSeconds() - startingCPU
                let after = try Memory.sample()
                if cycles > 1 {
                    let endWakeups = try wakeups()
                    let idleStart = ContinuousClock.now
                    let idleCPU = try cpuSeconds()
                    try await Task.sleep(for: .seconds(1))
                    let idleMs = milliseconds(idleStart)
                    let idleCPUPercent = (try cpuSeconds() - idleCPU) * 100_000 / idleMs
                    let idleWakeups = try wakeups()
                    let idleEnd = try Memory.sample()
                    let result: [String: Any] = [
                        "entry": entry.rawValue, "imageCount": count, "cycles": cycles, "openAndFirstDrawMs": opening,
                        "flipAndDrawMs": flipping, "activeCPUSeconds": cpu, "wallMs": runningMs,
                        "interruptWakeups": endWakeups.interrupt - startingWakeups.interrupt,
                        "platformIdleWakeups": endWakeups.platformIdle - startingWakeups.platformIdle,
                        "idleMs": idleMs, "idleSingleCoreCPUPercent": idleCPUPercent,
                        "idleInterruptWakeups": idleWakeups.interrupt - endWakeups.interrupt,
                        "idlePlatformWakeups": idleWakeups.platformIdle - endWakeups.platformIdle,
                        "idleRSS": idleEnd.rss, "idleFootprint": idleEnd.footprint,
                        "baselineRSS": before.rss, "baselineFootprint": before.footprint, "openRSS": openRSS,
                        "openFootprint": openFootprints, "closedRSS": closedRSS, "closedFootprint": closedFootprints,
                        "processPeakRSS": after.peakRSS, "maxHeldImageReferences": maxHeldImageReferences,
                        "maxTrackedQuickPreviewTasks": maxTrackedPreviewTasks, "closedWithoutContent": closedWithoutContent,
                        "releasedPinnedWindows": releasedPinnedWindows
                    ]
                    let bytes = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
                    print("OFFSCREEN_PREVIEW \(String(decoding: bytes, as: UTF8.self))")
                }
            }
            if entry == .switcher { switcher.cancel() }
        }
    }
}
#endif
