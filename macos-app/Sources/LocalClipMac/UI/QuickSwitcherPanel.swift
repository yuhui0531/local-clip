// 快速切换浮层窗口、定位降级与紧凑列表视图；复用 LCStyle 与卡片视觉规范，by AI.Coding。
import AppKit
import SwiftUI
import LocalClipCore

/// 屏幕几何信息快照，供纯定位逻辑在无桌面依赖的测试中使用，by AI.Coding。
struct QuickSwitcherScreen: Equatable {
    let frame: NSRect
    let visibleFrame: NSRect
}

/// 定位来源，用于测试验证“光标 → 鼠标 → 屏幕中心”降级链路，by AI.Coding。
enum QuickSwitcherPlacementSource: Equatable {
    case caret
    case mouse
    case screenCenter
}

struct QuickSwitcherPlacement: Equatable {
    let frame: NSRect
    let source: QuickSwitcherPlacementSource
}

/// 纯定位计算：优先光标矩形下方（空间不足翻转上方），失败降级鼠标位置，再降级屏幕中心，by AI.Coding。
enum QuickSwitcherPositioner {
    static let margin: CGFloat = 8
    static let gap: CGFloat = 6
    static let preferredMinimumPreview = NSSize(width: 360, height: 260)

    static func place(panelSize: NSSize,
                      caretRect: NSRect?,
                      mouseLocation: NSPoint?,
                      screens: [QuickSwitcherScreen],
                      mainScreenIndex: Int = 0) -> QuickSwitcherPlacement {
        let size = NSSize(width: max(1, panelSize.width), height: max(1, panelSize.height))

        if let caret = validCaretRect(caretRect), let screen = screen(forRect: caret, in: screens) {
            let visible = screen.visibleFrame
            let belowY = caret.minY - size.height - gap
            let aboveY = caret.maxY + gap
            let rawY = belowY >= visible.minY + margin ? belowY : (aboveY + size.height <= visible.maxY - margin ? aboveY : belowY)
            let frame = clampedFrame(origin: NSPoint(x: caret.minX, y: rawY), size: size, in: visible)
            return QuickSwitcherPlacement(frame: frame, source: .caret)
        }

        if let mouse = validPoint(mouseLocation), let screen = screens.first(where: { $0.frame.contains(mouse) }) {
            let visible = screen.visibleFrame
            let belowY = mouse.y - size.height - margin
            let aboveY = mouse.y + margin
            let rawY = belowY >= visible.minY + margin ? belowY : (aboveY + size.height <= visible.maxY - margin ? aboveY : belowY)
            let rawX = mouse.x + margin
            let frame = clampedFrame(origin: NSPoint(x: rawX, y: rawY), size: size, in: visible)
            return QuickSwitcherPlacement(frame: frame, source: .mouse)
        }

        let fallbackVisible = resolvedMainScreen(screens: screens, mainScreenIndex: mainScreenIndex).visibleFrame
        let centeredOrigin = NSPoint(
            x: fallbackVisible.midX - size.width / 2,
            y: fallbackVisible.midY - size.height / 2
        )
        let frame = clampedFrame(origin: centeredOrigin, size: size, in: fallbackVisible)
        return QuickSwitcherPlacement(frame: frame, source: .screenCenter)
    }

    /// 尽量将大预览放到列表旁，保留鼠标在列表行之间移动的空间。
    static func previewFrame(beside panel: NSRect, in screen: NSRect) -> NSRect {
        let bounds = screen.insetBy(dx: margin, dy: margin)
        guard !bounds.isEmpty else { return .zero }
        let right = bounds.maxX - panel.maxX - gap
        let left = panel.minX - bounds.minX - gap
        let above = bounds.maxY - panel.maxY - gap
        let below = panel.minY - bounds.minY - gap
        let width = min(760, bounds.width)
        let height = min(560, bounds.height)
        let w = max(0, min(width, max(left, right)))
        let h = max(0, min(height, max(above, below)))
        // 首选左右，其次上下。四面都放不下常规尺寸时取面积较大的一侧，不覆盖列表。
        if w >= preferredMinimumPreview.width || (h < preferredMinimumPreview.height && w * height >= width * h) {
            guard w > 0 else { return .zero }
            let x = right >= left ? panel.maxX + gap : panel.minX - gap - w
            let y = min(max(panel.midY - height / 2, bounds.minY), bounds.maxY - height)
            return NSRect(x: x, y: y, width: w, height: height)
        }
        let y = above >= below ? bounds.maxY - h : bounds.minY
        let x = min(max(panel.midX - width / 2, bounds.minX), bounds.maxX - width)
        return NSRect(x: x, y: y, width: width, height: h)
    }

    private static func validCaretRect(_ rect: NSRect?) -> NSRect? {
        guard let rect,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite,
              rect.size.width >= 0, rect.size.height >= 0,
              rect.size.width > 0 || rect.size.height > 0 else { return nil }
        return rect
    }

    private static func validPoint(_ point: NSPoint?) -> NSPoint? {
        guard let point, point.x.isFinite, point.y.isFinite else { return nil }
        return point
    }

    private static func screen(forRect rect: NSRect, in screens: [QuickSwitcherScreen]) -> QuickSwitcherScreen? {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        if let containing = screens.first(where: { $0.frame.contains(center) }) { return containing }
        let expanded = rect.insetBy(dx: -1, dy: -1)
        let best = screens.max { lhs, rhs in
            let left = lhs.frame.intersection(expanded)
            let right = rhs.frame.intersection(expanded)
            let leftArea = left.isNull ? 0 : left.width * left.height
            let rightArea = right.isNull ? 0 : right.width * right.height
            return leftArea < rightArea
        }
        guard let best else { return nil }
        let overlap = best.frame.intersection(expanded)
        return (!overlap.isNull && overlap.width > 0 && overlap.height > 0) ? best : nil
    }

    private static func resolvedMainScreen(screens: [QuickSwitcherScreen], mainScreenIndex: Int) -> QuickSwitcherScreen {
        if screens.indices.contains(mainScreenIndex) { return screens[mainScreenIndex] }
        if let first = screens.first { return first }
        let fallback = NSRect(x: 0, y: 0, width: 1280, height: 800)
        return QuickSwitcherScreen(frame: fallback, visibleFrame: fallback)
    }

    private static func clampedFrame(origin: NSPoint, size: NSSize, in visible: NSRect) -> NSRect {
        let minX = visible.minX + margin
        let maxX = max(minX, visible.maxX - size.width - margin)
        let minY = visible.minY + margin
        let maxY = max(minY, visible.maxY - size.height - margin)
        let x = min(max(origin.x, minX), maxX)
        let y = min(max(origin.y, minY), maxY)
        return NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }
}

/// 快速切换浮层面板：nonactivatingPanel，可成为 key 接收本地键盘而不激活应用，by AI.Coding。
@MainActor final class QuickSwitcherPanel: NSPanel {
    var onCancel: () -> Void = {}

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect = NSRect(x: 0, y: 0, width: QuickSwitcherView.panelWidth, height: 320)) {
        super.init(contentRect: contentRect,
                   styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered,
                   defer: false)
        title = "LocalClip 快速切换"
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        acceptsMouseMovedEvents = true
        isMovable = false
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        animationBehavior = .none
        level = .statusBar
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    }

    override func cancelOperation(_ sender: Any?) { onCancel() }
    override func performClose(_ sender: Any?) { onCancel() }
}

/// 浮层界面状态：直接复用 HistoryListState 维护最近 9 条与 pickedSelection 点击顺序，by AI.Coding。
@MainActor final class QuickSwitcherState: ObservableObject {
    let listState = HistoryListState()
    @Published var hideContents = false
    @Published var confirmOnModifierRelease = true
    @Published var targetName = ""
    @Published var shortcutLabel = ""
    @Published var previewID: ClipID?

    var items: [ClipSummary] { listState.current.items }
    var selectedID: ClipID? { listState.current.selectedID }
    var selectedIDs: Set<ClipID> { listState.current.selectedIDs }
    var pickedSelection: [ClipID] { listState.current.selectionOrder }
}

/// 最近 9 条记录的紧凑切换列表；复用卡片标题/类型图标/来源色、选中高亮环与 ⌘ 多选序号角标，by AI.Coding。
struct QuickSwitcherView: View {
    static let panelWidth: CGFloat = 368

    @ObservedObject var state: QuickSwitcherState
    @ObservedObject var listState: HistoryListState
    @ObservedObject var images: QuickSwitcherImages
    let onHover: (ClipID, Bool) -> Void
    var onRowClick: (ClipID, NSEvent.ModifierFlags, Int) -> Void = { _, _, _ in }

    init(state: QuickSwitcherState, images: QuickSwitcherImages, onHover: @escaping (ClipID, Bool) -> Void,
         onRowClick: @escaping (ClipID, NSEvent.ModifierFlags, Int) -> Void = { _, _, _ in }) {
        self.images = images
        self.onHover = onHover
        self.state = state
        self.listState = state.listState
        self.onRowClick = onRowClick
    }

    var body: some View {
        let snapshot = listState.snapshot
        let positions = Dictionary(uniqueKeysWithValues: snapshot.selectionOrder.enumerated().map { ($0.element, $0.offset + 1) })
        let pickedCount = snapshot.selectionOrder.count

        VStack(alignment: .leading, spacing: LCStyle.Spacing.xs) {
            HStack(spacing: LCStyle.Spacing.xs) {
                Image(systemName: "square.on.square")
                    .font(.system(size: LCStyle.FontSize.meta, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text("快速切换")
                    .font(.system(size: LCStyle.FontSize.meta, weight: .semibold))
                Spacer(minLength: LCStyle.Spacing.s)
                if !state.targetName.isEmpty {
                    Text("粘贴到 \(state.targetName)")
                        .font(.system(size: LCStyle.FontSize.meta))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .padding(.horizontal, LCStyle.Spacing.xs)
            .padding(.top, 2)

            VStack(spacing: 3) {
                ForEach(Array(snapshot.items.enumerated()), id: \.element.id) { index, item in
                    let isHighlighted = snapshot.selectedID == item.id
                    // 序号角标只显示在点选项上（≥1 个点选即显示），与高亮光标分离，by AI.Coding。
                    let pickOrder = positions[item.id]
                    QuickSwitcherRow(
                        item: item,
                        index: index,
                        highlighted: isHighlighted,
                        pickOrder: pickOrder,
                        thumbnail: state.hideContents ? nil : images.thumbnails[item.id],
                        onHoverChange: { onHover(item.id, $0) },
                        hidden: state.hideContents
                    ) {
                        let event = NSApp.currentEvent
                        let flags = event?.modifierFlags ?? NSEvent.modifierFlags
                        let clickCount = event?.clickCount ?? 1
                        onRowClick(item.id, flags, clickCount)
                    }
                }
            }

            HStack(spacing: LCStyle.Spacing.xs) {
                Text(Self.footerHint(pickedCount: pickedCount, snapshot: snapshot.items, selected: snapshot.selectedID,
                                     confirmOnRelease: state.confirmOnModifierRelease, hidden: state.hideContents, previewID: state.previewID))
                    .font(.system(size: LCStyle.FontSize.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, LCStyle.Spacing.xs)
            .padding(.top, 2)
        }
        .padding(LCStyle.Spacing.s)
        .frame(width: Self.panelWidth, alignment: .leading)
        .floatingSurface()
        .padding(1)
    }

    /// 提示与切换器当前可执行的确认和预览操作一致。
    static func footerHint(pickedCount: Int, snapshot: [ClipSummary], selected: ClipID?, confirmOnRelease: Bool,
                           hidden: Bool, previewID: ClipID?) -> String {
        if pickedCount >= 2 {
            return confirmOnRelease
                ? "松开修饰键合并粘贴 \(pickedCount) 项 · 点选调整 · Esc 取消"
                : "↩ 合并粘贴 \(pickedCount) 项 · ⌘点选调整 · Esc 取消"
        }
        if pickedCount == 1 {
            return confirmOnRelease
                ? "松开修饰键粘贴已选 1 项 · 点选追加 · Esc 取消"
                : "↩ 粘贴已选 1 项 · ⌘点选追加 · Esc 取消"
        }
        let action = confirmOnRelease ? "松开粘贴" : "↩ 粘贴"
        guard let index = snapshot.firstIndex(where: { $0.id == selected }) else { return "请选择一项 · Esc 取消" }
        let prefix = "\(action)第 \(index + 1) 项"
        if hidden { return "\(prefix) · 1–9 直选 · Esc 取消" }
        if let preview = previewID, preview != selected,
           let page = snapshot.firstIndex(where: { $0.id == preview }) {
            return "\(prefix) · 正在预览第 \(page + 1) 项 · Esc 取消"
        }
        return "\(prefix) · 1–9 直选 · 空格预览 · Esc 取消"
    }

    /// 用两个独立的值描述浏览位置与点选顺序，两者都不含正文。
    static func rowAccessibilityValue(highlighted: Bool, pickOrder: Int?) -> String {
        [highlighted ? "当前浏览" : nil, pickOrder.map { "输出第 \($0) 项" }].compactMap { $0 }.joined(separator: "，")
    }
}

/// 单行紧凑卡片：左侧数字直选角标 + 来源色条与图标 + 标题/元信息 + 点选序号角标，by AI.Coding。
private struct QuickSwitcherRow: View {
    let item: ClipSummary
    let index: Int
    let highlighted: Bool
    let pickOrder: Int?
    let thumbnail: NSImage?
    let onHoverChange: (Bool) -> Void
    let hidden: Bool
    let onAction: () -> Void

    @State private var hovering = false

    private var headerColor: NSColor { HistoryView.headerColor(for: item) }
    private var headerText: NSColor { SourceApplicationObserver.headerText(on: headerColor) }
    private var appIcon: NSImage? {
        guard let id = item.source.bundleID else { return nil }
        return SourceApplicationObserver.icon(for: id)
    }

    private var primaryTitle: String {
        if hidden { return item.title ?? HistoryView.kindName(item.kind) }
        if let title = item.title { return title }
        if item.kind == .file, let first = item.preview.split(whereSeparator: \.isNewline).first {
            return (String(first) as NSString).lastPathComponent
        }
        if item.kind == .image || thumbnail != nil { return "图片" }
        return HistoryView.displayTitle(item)
    }

    private var secondaryLine: String {
        let source = HistoryView.sourceName(item.source)
        if hidden { return "内容已隐藏 · \(source)" }
        if item.kind == .image || thumbnail != nil { return source }
        if item.title != nil, item.kind != .file {
            let firstLine = item.preview.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            if !firstLine.isEmpty { return "\(firstLine) · \(source)" }
        }
        return "\(HistoryView.kindName(item.kind)) · \(source)"
    }

    private var accessibilityText: String {
        if hidden { return "第 \(index + 1) 项，\(item.title ?? HistoryView.kindName(item.kind))，内容已隐藏" }
        return "第 \(index + 1) 项，\(primaryTitle)，\(HistoryView.sourceName(item.source))"
    }

    var body: some View {
        Button(action: onAction) {
            HStack(spacing: LCStyle.Spacing.s) {
                Text(verbatim: "\(index + 1)")
                    .font(.system(size: LCStyle.FontSize.caption, weight: .medium, design: .monospaced))
                    .foregroundStyle(highlighted ? Color.accentColor : Color.secondary)
                    .frame(width: 18, height: 18)
                    .background(
                        (highlighted ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.06)),
                        in: RoundedRectangle(cornerRadius: LCStyle.Radius.control - 1, style: .continuous)
                    )

                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color(nsColor: headerColor))
                    .frame(width: 3, height: 22)

                Group {
                    if let thumbnail {
                        Image(nsImage: thumbnail).resizable().scaledToFit()
                    } else if item.kind == .image && !hidden {
                        Image(systemName: "photo").foregroundStyle(.secondary)
                    } else if let appIcon {
                        Image(nsImage: appIcon)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                    } else {
                        Image(systemName: HistoryView.kindSymbol(item.kind))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color(nsColor: headerText))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color(nsColor: headerColor), in: RoundedRectangle(cornerRadius: LCStyle.Radius.control - 1, style: .continuous))
                    }
                }
                .frame(width: thumbnail != nil || (item.kind == .image && !hidden) ? 48 : 20, height: 26)

                VStack(alignment: .leading, spacing: 1) {
                    Text(primaryTitle)
                        .font(.system(size: LCStyle.FontSize.body, weight: highlighted ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: 4) {
                        Text(secondaryLine)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if !hidden {
                            Text("·")
                            CopyAge(copiedAt: item.lastCopiedAt)
                                .lineLimit(1)
                        }
                    }
                    .font(.system(size: LCStyle.FontSize.meta))
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if item.isFavorite {
                    Image(systemName: "star.fill")
                        .font(.system(size: LCStyle.FontSize.caption))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("已收藏")
                }

                // 与底部卡片 pickOrder 角标沿用同一套字号、内边距与圆角规范，by AI.Coding。
                if let pickOrder {
                    Text(verbatim: "\(pickOrder)")
                        .font(.system(size: LCStyle.FontSize.caption, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, LCStyle.Spacing.xs)
                        .padding(.vertical, 1)
                        .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: LCStyle.Radius.control))
                        .fixedSize()
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, LCStyle.Spacing.s)
            .padding(.vertical, 5)
            .background(rowBackground, in: RoundedRectangle(cornerRadius: LCStyle.Radius.control + 2, style: .continuous))
            .overlay {
                if highlighted {
                    RoundedRectangle(cornerRadius: LCStyle.Radius.control + 2, style: .continuous)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: LCStyle.Radius.control + 2, style: .continuous))
        }
        .buttonStyle(.plain)
        .background {
            SwitcherRowTracking { entered in
                hovering = entered
                onHoverChange(entered)
            }
        }
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(pickOrder != nil ? [.isSelected] : [])
        .accessibilityValue(QuickSwitcherView.rowAccessibilityValue(highlighted: highlighted, pickOrder: pickOrder))
    }

    private var rowBackground: Color {
        if highlighted { return Color.accentColor.opacity(0.12) }
        return hovering ? Color.primary.opacity(0.05) : Color.clear
    }
}


/// 非激活面板中也监听整行的进出事件；透明跟踪视图不拦截点击。
struct SwitcherRowTracking: NSViewRepresentable {
    var changed: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView { TrackingView() }
    func updateNSView(_ view: TrackingView, context: Context) { view.changed = changed }

    final class TrackingView: NSView {
        var changed: ((Bool) -> Void)?
        private var area: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if area == nil {
                let tracking = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
                                              owner: self, userInfo: nil)
                addTrackingArea(tracking)
                area = tracking
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func mouseEntered(with event: NSEvent) { changed?(true) }
        override func mouseExited(with event: NSEvent) { changed?(false) }
    }
}
