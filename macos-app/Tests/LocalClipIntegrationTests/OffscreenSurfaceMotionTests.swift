// 记录隐藏窗口的透明度赋值与取消回调，同显示器提交帧分开统计。
import AppKit
import Testing
@testable import LocalClipMac

@MainActor struct OffscreenSurfaceMotionTests {
    enum Mode: String, CaseIterable {
        case regular, compact, reducedMotion
        var width: CGFloat { self == .compact ? 690 : 1_440 }
        var reducesMotion: Bool { self == .reducedMotion }
    }

    private final class SampleWindow: NSPanel {
        var onAlpha: ((CGFloat) -> Void)?
        override var alphaValue: CGFloat {
            didSet { onAlpha?(alphaValue) }
        }
    }

    private func milliseconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant = .now) -> Double {
        let elapsed = start.duration(to: end).components
        return Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
    }

    private func wait(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
        try #require(ready())
    }

    @Test func replacementUsesCurrentAlphaAndCancelsStaleCompletion() async throws {
        try await run(cycles: 1)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_OFFSCREEN_MOTION_BENCHMARK"] == "1"))
    func animationTimingAndInterruptions() async throws {
        try await run(cycles: 100)
    }

    private func run(cycles: Int) async throws {
        _ = NSApplication.shared
        for mode in Mode.allCases {
            let frame = CGRect(x: 0, y: 0, width: mode.width, height: 340)
            let window = SampleWindow(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let animator = SurfaceAnimator()
            defer { window.onAlpha = nil; animator.cancel(); window.close() }
            var samples: [(time: ContinuousClock.Instant, alpha: CGFloat)] = []
            window.onAlpha = { samples.append((.now, $0)) }
            var firstAlpha: [Double] = [], intervals: [Double] = [], closingTime: [Double] = []
            var oldCompletions = 0, completedCloses = 0
            for index in 0..<cycles {
                samples.removeAll(keepingCapacity: true)
                window.alphaValue = 0
                let began = ContinuousClock.now
                animator.animate([(window, 1)], reduceMotion: mode.reducesMotion, cardsEntrance: window) { oldCompletions += 1 }
                try await wait { window.alphaValue >= 0.12 }
                let first = try #require(samples.first(where: { $0.alpha > 0 }))
                firstAlpha.append(milliseconds(from: began, to: first.time))
                let interruptedAt = window.alphaValue, replacementIndex = samples.count
                try #require(oldCompletions == 0 && interruptedAt < 1)
                let closing = ContinuousClock.now
                animator.animate([(window, 0)], reduceMotion: mode.reducesMotion) { completedCloses += 1 }
                try await wait { completedCloses == index + 1 }
                closingTime.append(milliseconds(from: closing))
                let fade = samples[replacementIndex...]
                let firstReplacement = try #require(fade.first)
                #expect(abs(firstReplacement.alpha - interruptedAt) <= 0.0001)
                #expect(zip(fade, fade.dropFirst()).allSatisfy { $0.alpha >= $1.alpha })
                #expect(window.alphaValue == 0 && !window.isVisible && !window.isKeyWindow)
                intervals.append(contentsOf: zip(fade, fade.dropFirst()).map { milliseconds(from: $0.time, to: $1.time) })
            }
            #expect(oldCompletions == 0 && completedCloses == cycles)
            if cycles > 1 {
                let result: [String: Any] = [
                    "mode": mode.rawValue, "windowWidth": mode.width, "cycles": cycles, "requestToFirstAlphaMs": firstAlpha,
                    "closingMs": closingTime, "alphaUpdateIntervalsMs": intervals, "staleCompletions": oldCompletions,
                    "completedCloses": completedCloses
                ]
                let bytes = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
                print("OFFSCREEN_MOTION \(String(decoding: bytes, as: UTF8.self))")
            }
        }
    }
}
