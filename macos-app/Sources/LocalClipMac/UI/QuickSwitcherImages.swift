import AppKit
import Combine
import LocalClipCore

/// 每次打开快速切换时加载本次会话的缩略图。
@MainActor final class QuickSwitcherImages: ObservableObject {
    @Published private(set) var thumbnails: [ClipID: NSImage] = [:]
    private let derived: DerivedContentService
    private var loadTask: Task<Void, Never>?

    init(derived: DerivedContentService) { self.derived = derived }

    func load(items: [ClipSummary]) {
        reset()
        // 最多并行两项。慢卷不挡住后续所有行，也不让九条大图同时进入内存。
        loadTask = Task { [weak self, derived] in
            let candidates = items.filter { [.image, .file, .mixed].contains($0.kind) }
            await withTaskGroup(of: (ClipID, ThumbnailResult).self) { group in
                var pending = candidates.makeIterator()
                for _ in 0..<2 {
                    guard let item = pending.next() else { break }
                    group.addTask { (item.id, await derived.switcherThumbnail(for: item)) }
                }
                for await (id, result) in group {
                    guard !Task.isCancelled, let self else { group.cancelAll(); return }
                    if case .image(let data) = result, let image = NSImage(data: data) {
                        self.thumbnails[id] = image
                    }
                    if let item = pending.next() {
                        group.addTask { (item.id, await derived.switcherThumbnail(for: item)) }
                    }
                }
            }
        }
    }

    func reset() {
        loadTask?.cancel()
        loadTask = nil
        thumbnails.removeAll()
    }
}
