import AppKit
import Combine
import LocalClipCore

/// 行内和停留预览共用当前会话的缩略图，避免停留或快速步进时反复解码原图。
@MainActor final class QuickSwitcherImages: ObservableObject {
    @Published private(set) var thumbnails: [ClipID: NSImage] = [:]
    private(set) var panel: NSPanel?
    private(set) var enlargedID: ClipID?

    private let derived: DerivedContentService
    private var loads: [Task<Void, Never>] = []
    private var dwell: Task<Void, Never>?
    private var candidate: ClipID?
    private var delayElapsed = false
    private weak var parent: NSWindow?
    private var presentsWindows = false

    init(derived: DerivedContentService) { self.derived = derived }

    func load(items: [ClipSummary], parent: NSWindow?, presentsWindows: Bool) {
        reset()
        self.parent = parent
        self.presentsWindows = presentsWindows
        for item in items where [.image, .file, .mixed].contains(item.kind) {
            loads.append(Task { [weak self, derived] in
                guard !Task.isCancelled else { return }
                let result = await derived.switcherThumbnail(for: item)
                guard !Task.isCancelled, let self, case .image(let data) = result,
                      let image = NSImage(data: data) else { return }
                thumbnails[item.id] = image
                if candidate == item.id { showIfReady() }
            })
        }
    }

    func focus(_ id: ClipID?) {
        guard candidate != id else { return }
        candidate = id
        dwell?.cancel()
        delayElapsed = false
        enlargedID = nil
        if let panel {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            (panel.contentView as? NSImageView)?.image = nil
        }
        guard id != nil else { return }
        dwell = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            guard !Task.isCancelled, let self, candidate == id else { return }
            delayElapsed = true
            showIfReady()
        }
    }

    private func showIfReady() {
        guard delayElapsed, let id = candidate, let image = thumbnails[id], let parent else { return }
        let window = panel ?? NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered, defer: true)
        let imageView = (window.contentView as? NSImageView) ?? NSImageView()
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.image = image
        window.contentView = imageView
        window.ignoresMouseEvents = true
        window.hasShadow = true
        window.sharingType = parent.sharingType
        window.level = parent.level
        window.collectionBehavior = parent.collectionBehavior
        let screen = parent.screen?.visibleFrame ?? parent.frame.insetBy(dx: -340, dy: -240)
        let right = screen.maxX - parent.frame.maxX
        let left = parent.frame.minX - screen.minX
        let width = min(320, max(left, right) - 12)
        guard width >= 48 else { return }
        let height = min(240, screen.height)
        let x = right >= left ? parent.frame.maxX + 6 : parent.frame.minX - width - 6
        let y = min(max(parent.frame.midY - height / 2, screen.minY), screen.maxY - height)
        window.setFrame(NSRect(x: x, y: y, width: width, height: height), display: false)
        panel = window
        enlargedID = id
        if presentsWindows {
            parent.addChildWindow(window, ordered: .above)
            window.orderFront(nil)
        }
    }

    func reset() {
        loads.forEach { $0.cancel() }
        loads.removeAll()
        focus(nil)
        thumbnails.removeAll()
        parent = nil
        panel = nil
    }
}
