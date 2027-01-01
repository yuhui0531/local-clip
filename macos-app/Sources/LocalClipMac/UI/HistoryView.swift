// Paste 类横向底部卡片面板，真实数据驱动的原生界面，by AI.Coding。
import AppKit
import Combine
import SwiftUI
@preconcurrency import VisionKit
import LocalClipCore
public struct HistoryView: View {
    @ObservedObject var model: HistoryViewModel
    @State private var categoryContentWidth: CGFloat = 0
    @State private var categoryLabelsWidth: CGFloat?
    @State private var categoryFadeLeading = false
    @State private var categoryFadeTrailing = false
    @State private var categoryPlusFrame: CGRect = .zero
    @State private var categoryNavigationWidth: CGFloat = 0
    @State private var resizingHeight: Double?
    @Environment(\.colorScheme) private var colorScheme
    public init(model: HistoryViewModel) { self.model = model }
    /// 几何常量各只定义一次；卡片区、滚轮、分页和编辑气泡共用，by AI.Coding。
    static let dragHandleHeight: CGFloat = 8
    static let toolbarHeight: CGFloat = 44
    static let cardVerticalPadding: CGFloat = 10
    static let cardInset: CGFloat = 24
    static let cardSpacing: CGFloat = 16
    /// 边长只随面板高度严格单调变化；筛选、队列、多选和状态不改变卡片几何，by AI.Coding。
    static func cardSide(height: CGFloat) -> CGFloat { max(1, height - dragHandleHeight - toolbarHeight - 2 * cardVerticalPadding) }
    public var body: some View {
        // 根布局只接受真实窗口视口；卡片最小内容尺寸不能反过来扩大托管视图。
        GeometryReader { viewport in
            // 正方形宽高一起收缩，完整边界始终留在实际视口内。
            let cardHeight = Self.cardSide(height: viewport.size.height)
            VStack(spacing: 0) {
                Capsule().fill(.secondary.opacity(0.3)).frame(width: 36, height: 3).frame(maxWidth: .infinity).frame(height: Self.dragHandleHeight).contentShape(Rectangle())
                    .help("上下拖动调整高度")
                    .gesture(DragGesture(minimumDistance: 2).onChanged { value in
                        if resizingHeight == nil { resizingHeight = model.actualPanelHeight }
                        model.resizePanel?((resizingHeight ?? 340) - value.translation.height, false)
                    }.onEnded { value in model.resizePanel?((resizingHeight ?? 340) - value.translation.height, true); resizingHeight = nil })
                // 品牌由菜单栏、关于与设置窗口承担，工具栏只放导航与操作，by AI.Coding。
                HistoryToolbar(model: model, width: viewport.size.width, content: toolbar)
                    .padding(.horizontal, Self.cardInset).frame(height: Self.toolbarHeight)
                HistoryStrip(model: model, list: model.listState, cardHeight: cardHeight,
                    categoryID: model.categoryID, categories: model.categories,
                    target: model.target, draggedIDs: model.draggedIDs, hideContents: model.settings.hideContents, focusRequest: model.focusRequest, renamingID: model.renamingID, showingDetail: model.showingDetail && model.detail != nil, detailPending: model.detailSlow, quickBadges: model.quickBadgesVisible)
            // 顶部保留圆角，底边与屏幕贴合，不留可拖动的悬浮窗口边距。
            }.frame(width: viewport.size.width, height: viewport.size.height, alignment: .top)
                // 确认期间底层控件对辅助功能隐藏，VoiceOver只操作确认气泡，by AI.Coding。
                .accessibilityHidden(model.panelConfirmation != nil)
                .background { ZStack { HistoryBackdrop(); Color(nsColor: .windowBackgroundColor).opacity(LCStyle.panelTint) } }
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: LCStyle.Radius.panel, topTrailingRadius: LCStyle.Radius.panel))
                .overlay(UnevenRoundedRectangle(topLeadingRadius: LCStyle.Radius.panel, topTrailingRadius: LCStyle.Radius.panel).strokeBorder(.white.opacity(0.30), lineWidth: 1))
                .clipped()
                .offset(y: model.panelEntrance)
                .onGeometryChange(for: CGSize.self) { CGSize(width: $0.size.width, height: cardHeight) } action: { size in
                    model.configureHistoryViewport(width: size.width, cardWidth: size.height)
                }
                .onChange(of: model.favorites) { _, _ in model.searchChanged(debounce: false) }
                .onChange(of: model.categoryID) { _, _ in model.searchChanged(debounce: false) }
                .onChange(of: model.categoryFilters) { _, _ in model.searchChanged(debounce: false) }
                .onChange(of: model.sourceFilter) { _, _ in model.searchChanged(debounce: false) }
                .onChange(of: model.dateFilterEnabled) { _, _ in model.searchChanged(debounce: false) }
                .onChange(of: model.dateFrom) { _, _ in if model.dateFilterEnabled { model.searchChanged(debounce: false) } }
                .onChange(of: model.dateUntil) { _, _ in if model.dateFilterEnabled { model.searchChanged(debounce: false) } }
                .onChange(of: model.kind) { _, _ in model.searchChanged(debounce: false) }
                .onChange(of: model.showingDetail) { _, _ in model.detailVisibilityChanged() }
                .onChange(of: model.showingCategoryEditor) { _, _ in model.panelInteractionChanged?() }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            // 编辑气泡贴靠目标卡片顶部弹出，独立于滚动卡片存活，不作为Sheet撑高或抬起底栏面板，by AI.Coding。
            .background { ClipContentEditorPopover(model: model) }
            // 变更确认以气泡子窗贴近被操作的分类或卡片弹出，不压暗也不撑高底栏面板，by AI.Coding。
            .background { PanelConfirmationPresenter(model: model) }
    }
    /// 两侧操作和范围入口保持完整，只有中间的类型与分类区参与滚动，by AI.Coding。
    private func toolbar(_ layout: HistoryToolbarLayout) -> some View {
        HStack(spacing: layout.spacing) {
            HStack(spacing: 4) {
                HistorySearchInput(model: model, input: model.queryState, footer: model.listState.footerState, focus: model.searchFocusRequest, placeholder: searchPlaceholder, width: layout.searchWidth)
                HistoryScopeIndicator(model: model, input: model.queryState).frame(width: layout.scopeWidth)
                filterButton.popover(isPresented: $model.showingFilters) { FilterEditor(model: model) }
            }
            HStack(spacing: 2) {
                HStack(spacing: 2) { filter("剪贴板", nil); favoritesTab }.fixedSize()
                Divider().frame(height: 14).padding(.horizontal, 8)
                categoryNavigation(compact: layout.compactKinds)
                    .frame(maxWidth: max(0, layout.navigationWidth))
            }
            HistoryToolbarStatus(model: model, footer: model.listState.footerState, input: model.queryState, status: model.listState.queryStatus, compact: layout.compactStatus)
                .frame(width: layout.statusWidth, alignment: .trailing)
            HStack(spacing: 2) {
                themeButton
                HistoryMoreMenu(model: model, footer: model.listState.footerState, status: model.listState.queryStatus, selectionText: model.listState.footerState.selectionText)
                ToolbarIconButton(symbol: model.pinned ? "pin.fill" : "pin", iconSize: 12, tint: model.pinned ? .accentColor : nil, help: model.pinned ? "取消置顶" : "置顶（失焦不隐藏）", label: model.pinned ? "取消置顶" : "置顶") { model.pinned.toggle(); model.panelInteractionChanged?() }
                ToolbarIconButton(symbol: "xmark", help: "关闭 · Esc") { model.closePanel?(true) }
            }
        }
    }
    /// 占位按当前范围说明搜索对象；不写已加载条数，避免误读为总数，by AI.Coding。
    private var searchPlaceholder: String {
        if model.favorites { return "搜索收藏" }
        let active = model.activeCategories
        if active.count > 1 { return "搜索所选分类" }
        if let id = active.first, let name = model.categories.first(where: { $0.id == id })?.name { return "搜索“\(name)”" }
        if let kind = model.kind { return "搜索" + Self.kindName(kind) }
        return "搜索剪贴板"
    }
    /// 外观快捷切换：按当前实际显示在深浅之间切换，每次点击都有可见变化；图标显示点击后的主题。“跟随系统”只在设置页选择，by AI.Coding。
    private var themeButton: some View {
        let target = Self.toggledAppearance(showingDark: colorScheme == .dark)
        // 太阳光芒视觉上比细线关闭图标大，缩到 12pt 与置顶、关闭的视觉高度对齐，by AI.Coding。
        return ToolbarIconButton(symbol: target == .dark ? "moon" : "sun.max", iconSize: 12, help: target == .dark ? "切换到深色" : "切换到浅色") {
            model.updateSettings { $0.appearance = target }
        }
    }
    static func toggledAppearance(showingDark: Bool) -> AppAppearance { showingDark ? .light : .dark }
    /// 筛选按钮携带生效条件数；单项清除与“清除筛选”仍在FilterEditor中，by AI.Coding。
    @ViewBuilder private var filterButton: some View {
        let count = model.filterCount
        if count == 0 {
            ToolbarIconButton(symbol: "line.3.horizontal.decrease", help: "筛选") { model.showingFilters.toggle() }
        } else {
            Button { model.showingFilters.toggle() } label: {
                HStack(spacing: 4) { HistoryActionSymbol(symbol: "line.3.horizontal.decrease"); Text("筛选 · \(count)") }
                    .foregroundStyle(Color.accentColor)
            }.buttonStyle(ToolbarTabStyle(selected: true)).fixedSize().help("筛选（\(count) 项生效）").accessibilityLabel("筛选，\(count) 项生效")
        }
    }
    nonisolated static let categoryNavigationSpace = "categoryNavigation"
    /// 新建分类弹窗锚点：加号可见时取加号；部分或全部滚出时夹到导航区可见范围内；尚未布局时退回整段导航区，by AI.Coding。
    static func categoryEditorAnchor(plus: CGRect, width: CGFloat) -> CGRect {
        guard plus.width > 0, width > 0 else { return CGRect(x: 0, y: 0, width: max(width, 1), height: 32) }
        let minX = min(max(plus.minX, 0), width - 1), maxX = max(min(plus.maxX, width), minX + 1)
        return CGRect(x: minX, y: plus.minY, width: maxX - minX, height: plus.height)
    }
    /// 类型与分类共享工具栏剩余宽度；溢出只滚动这段，主入口与搜索保持可见，by AI.Coding。
    private func categoryNavigation(compact: Bool) -> some View {
        GeometryReader { geometry in
            let overflow = categoryContentWidth > geometry.size.width + 1
            // 展开类型前先确认分类标签仍能完整容纳，类型也始终可从菜单直达。
            let compactTypes = compact || (categoryLabelsWidth ?? .infinity) + 340 > geometry.size.width
            ScrollViewReader { proxy in
                HStack(spacing: 2) {
                    ScrollView(.horizontal) {
                        HStack(spacing: 2) {
                            // 紧凑布局把类型收进一个菜单，窄屏剩余宽度优先留给自定义分类，by AI.Coding。
                            if compactTypes { kindMenu } else { ForEach(ClipKind.allCases, id: \.self) { kindTab($0) } }
                            HStack(spacing: 2) {
                                if !model.categories.isEmpty { Divider().frame(height: 14).padding(.horizontal, 8) }
                                ForEach(model.categories) { categoryTab($0).id($0.id) }
                                ToolbarIconButton(symbol: "plus", help: "新建分类") { model.editCategory() }
                                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.categoryNavigationSpace)) } action: { categoryPlusFrame = $0 }
                            }.fixedSize(horizontal: true, vertical: false)
                                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { categoryLabelsWidth = $0 }
                        // 标签从收藏右侧依次排列，剩余空间不能把分类推到第二行，by AI.Coding。
                        }.fixedSize(horizontal: true, vertical: false)
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { categoryContentWidth = $0 }
                            .frame(minHeight: 32, alignment: .leading)
                    }.scrollIndicators(.hidden)
                        // 仅在还有被遮挡标签的一侧透明渐隐，滚到端点时完整显示首尾标签，by AI.Coding。
                        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.x > 1 } action: { _, value in categoryFadeLeading = value }
                        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.x < $0.contentSize.width - $0.containerSize.width - 1 } action: { _, value in categoryFadeTrailing = value }
                        .mask {
                            HStack(spacing: 0) {
                                if categoryFadeLeading { LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing).frame(width: 28) }
                                Rectangle()
                                if categoryFadeTrailing { LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 28) }
                            }
                        }
                        .onChange(of: model.categoryID) { _, id in
                            if let id, overflow { proxy.scrollTo(id, anchor: .center) }
                        }
                    // 被截断的标签仍可从全部分类菜单直达。
                    if overflow {
                        Menu {
                            ForEach(model.categories) { category in
                                Button(category.name) { model.selectCategories([category.id]); proxy.scrollTo(category.id, anchor: .center) }
                            }
                            Divider()
                            Button("新建分类…") { model.editCategory() }
                        } label: { Image(systemName: "chevron.down").font(.system(size: LCStyle.FontSize.title, weight: .medium)).foregroundStyle(.secondary) }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                            .help("全部分类").accessibilityLabel("全部分类")
                    }
                }.frame(width: geometry.size.width, alignment: .leading)
            }
        }.coordinateSpace(.named(Self.categoryNavigationSpace)).frame(height: 32)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { categoryNavigationWidth = $0 }
            // 弹窗锚定加号；加号滚出视口时贴到最近的可见边缘，溢出菜单和快捷键仍能打开编辑器，by AI.Coding。
            .popover(isPresented: $model.showingCategoryEditor, attachmentAnchor: .rect(.rect(Self.categoryEditorAnchor(plus: categoryPlusFrame, width: categoryNavigationWidth))), arrowEdge: .top) { PanelCategoryEditor(model: model) }
    }
    /// 类型菜单前置网格图标，与其他导航入口一致；选中时显示类型名并高亮，by AI.Coding。
    private var kindMenu: some View {
        let selected = model.kind != nil && model.activeCategories.isEmpty && !model.favorites
        return Menu {
            ForEach(ClipKind.allCases, id: \.self) { kind in
                Button { model.selectKind(kind) } label: {
                    if selected && model.kind == kind { Label(Self.kindName(kind), systemImage: "checkmark") } else { Text(Self.kindName(kind)) }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Label(selected ? model.kind.map(Self.kindName) ?? "类型" : "类型", systemImage: "square.grid.2x2").labelStyle(.titleAndIcon)
                Image(systemName: "chevron.down").font(.system(size: LCStyle.FontSize.caption, weight: .semibold))
            }
        }.menuStyle(.button).buttonStyle(ToolbarTabStyle(selected: selected)).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(selected ? "类型：\(model.kind.map(Self.kindName) ?? "")" : "类型")
    }
    /// 收藏独立于类型与分类；全部是唯一的完整历史入口，by AI.Coding。
    private var favoritesTab: some View {
        Button { model.categoryID = nil; model.categoryFilters = []; model.kind = nil; model.favorites = true } label: {
            Label("收藏", systemImage: model.favorites ? "star.fill" : "star")
        }.buttonStyle(ToolbarTabStyle(selected: model.favorites)).accessibilityAddTraits(model.favorites ? .isSelected : [])
    }
    /// 剪贴板入口前置历史时钟图标；沿用原有范围切换与选中规则，by AI.Coding。
    private func filter(_ title: String, _ kind: ClipKind?) -> some View {
        let selected = model.kind == kind && model.activeCategories.isEmpty && !model.favorites
        return Button { model.selectKind(kind) } label: {
            Label(title, systemImage: kind.map(Self.kindSymbol) ?? "clock.arrow.circlepath")
                .symbolRenderingMode(.monochrome).labelStyle(.titleAndIcon)
        }.buttonStyle(ToolbarTabStyle(selected: selected)).accessibilityAddTraits(selected ? .isSelected : [])
    }
    /// 类型入口同时显示图标和名称，不要求用户猜测符号含义，by AI.Coding。
    private func kindTab(_ kind: ClipKind) -> some View {
        let selected = model.kind == kind && model.activeCategories.isEmpty && !model.favorites
        return Button { model.selectKind(kind) } label: {
            Label(Self.kindName(kind), systemImage: Self.kindSymbol(kind)).labelStyle(.titleAndIcon)
        }
            .buttonStyle(ToolbarTabStyle(selected: selected)).help(Self.kindName(kind)).accessibilityLabel(Self.kindName(kind))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
    /// 标签直接注册原生拖放目标，接收卡片拖动并保留点击与右键管理。
    private func categoryTab(_ category: ClipCategory) -> some View {
        CategoryDropTarget(category: category, selected: model.activeCategories.contains(category.id), model: model)
    }
    /// 采集状态改用面向用户的说法，内部状态值保持不变。
    static func statusLabel(_ state: String) -> String {
        switch state { case "正常": "正在监控"; case "用户暂停": "已停止监控"; case "定时暂停": "已定时停止监控"; case "正在暂停": "正在停止监控"; case "容量已满": "容量已满，新内容未记录"; default: state }
    }
    /// 类型符号在工具栏与卡片共用。
    /// 列表与队列显示名：自定义名称，否则正文首行，否则类型名，by AI.Coding。
    static func displayTitle(_ item: ClipSummary) -> String { item.title ?? item.preview.split(whereSeparator: \.isNewline).first.map(String.init) ?? kindName(item.kind) }
    /// 来源未知时只说“来源未知”，不再拼出“未知 · 来源未知”，by AI.Coding。
    static func sourceDescription(_ source: SourceAttribution) -> String {
        switch source.basis {
        case "frontmost": "\(source.name) · 复制时前台应用推断"
        case "declared": "\(source.name) · 应用声明"
        default: "来源未知"
        }
    }
    static func sourceName(_ source: SourceAttribution) -> String { ["frontmost", "declared"].contains(source.basis) ? source.name : "来源未知" }
    static func kindSymbol(_ kind: ClipKind) -> String { switch kind { case .text: "text.alignleft"; case .url: "link"; case .image: "photo"; case .file: "doc.on.doc"; case .mixed: "square.stack" } }
    /// 类型色与来源主色在历史卡片和快速切换浮层共用，保持视觉一致，by AI.Coding。
    static func kindTint(_ kind: ClipKind) -> Color {
        switch kind {
        case .text: Color(red: 0.36, green: 0.38, blue: 0.80)
        case .url: Color(red: 0.11, green: 0.55, blue: 0.80)
        case .image: Color(red: 0.24, green: 0.62, blue: 0.55)
        case .file: Color(red: 0.35, green: 0.49, blue: 0.70)
        case .mixed: Color(red: 0.73, green: 0.53, blue: 0.25)
        }
    }
    static func headerColor(for item: ClipSummary) -> NSColor {
        if let id = item.source.bundleID, let color = SourceApplicationObserver.headerColor(for: id) { return color }
        return SourceApplicationObserver.headerColor(fallback: "\(item.kind)", base: NSColor(kindTint(item.kind)))
    }
    /// 类型名称与新增文件筛选保持一致。
    public static func kindName(_ kind: ClipKind) -> String { switch kind { case .text: "文本"; case .url: "链接"; case .image: "图片"; case .file: "文件"; case .mixed: "混合" } }
}

/// 根据固定按钮、搜索和当前选择分配宽度；先收起状态和批量操作，再收起类型，by AI.Coding。
@MainActor struct HistoryToolbarLayout {
    let spacing, scopeWidth, searchWidth, navigationWidth, statusWidth: CGFloat
    let compactStatus, compactKinds: Bool

    /// 搜索框、状态区和导航共享同一预算；状态恢复完整布局之前已经获得所需宽度。
    init(width: CGFloat, expanded: Bool, multi: Bool, filtered: Bool, compact: Bool) {
        spacing = compact ? 12 : 12 + min(6, max(0, (width - 1280) / 12))
        scopeWidth = 76
        // 两侧边距、右侧四个按钮、剪贴板与收藏、筛选和组间距。
        let fixed = 2 * HistoryView.cardInset + 118 + 168 + (filtered ? 95 : 36) + 3 * spacing
        let available = width - fixed - scopeWidth
        let minimumStatus: CGFloat = multi ? 108 : 70
        let fullSearch: CGFloat = expanded ? 320 : 200
        let minimumNavigation: CGFloat = 120
        let narrowSearch: CGFloat = expanded ? 224 : 160
        let desired = compact ? narrowSearch : min(fullSearch, max(narrowSearch, available - minimumStatus - 390))
        searchWidth = max(100, min(desired, available - minimumStatus - minimumNavigation))
        let remaining = available - searchWidth - minimumStatus
        // 增加窗口宽度时，状态区只分走新增空间的一部分，分类视口连续变宽。
        let statusGrowth = max(0, remaining - (multi ? 232 : 390)) * (multi ? 0.85 : 0.5)
        statusWidth = compact ? minimumStatus : min(multi ? 300 : 164, minimumStatus + statusGrowth)
        navigationWidth = available - searchWidth - statusWidth
        compactStatus = compact || statusWidth < (multi ? 276 : 136)
        compactKinds = compact || navigationWidth < (filtered ? 490 : 470)
    }
}

/// 只有搜索开合或选择模式切换才重新分配宽度，输入每个字和元数据回填均不触发，by AI.Coding。
private struct HistoryToolbar<Content: View>: View {
    let model: HistoryViewModel
    let width: CGFloat
    let content: (HistoryToolbarLayout) -> Content
    @State private var hasQuery: Bool?
    @State private var multiple: Bool?
    var body: some View {
        let input = model.queryState, footer = model.listState.footerState
        let expanded = model.historyFocus == .search || (hasQuery ?? !input.literal.isEmpty)
        let layout = HistoryToolbarLayout(width: width, expanded: expanded,
            multi: multiple ?? (footer.snapshot.selectedCount > 1), filtered: model.filterCount > 0, compact: model.settings.compactLayout)
        content(layout)
            .onReceive(input.$literal.map { !$0.isEmpty }.removeDuplicates()) { if hasQuery != $0 { hasQuery = $0 } }
            .onReceive(footer.$snapshot.map { $0.selectedCount > 1 }.removeDuplicates()) { if multiple != $0 { multiple = $0 } }
    }
}
/// 当前实际查询范围始终可见，窄布局省略文字但保留完整辅助说明，by AI.Coding。
private struct HistoryScopeIndicator: View {
    @ObservedObject var model: HistoryViewModel
    @ObservedObject var input: HistoryQueryState
    var body: some View {
        let scope = model.effectiveScope
        return Button { model.resetVisibleHistoryFilters() } label: {
            ViewThatFits(in: .horizontal) {
                Text(scope).fixedSize()
                Label("重置条件", systemImage: "arrow.counterclockwise").fixedSize()
            }.font(.system(size: 11)).lineLimit(1).foregroundStyle(.secondary)
        }.buttonStyle(.plain).help("当前范围：\(scope)；点击重置全部条件")
            .accessibilityLabel("当前范围：\(scope)，重置全部条件")
    }
}
private struct HistorySearchInput: View {
    let model: HistoryViewModel
    @ObservedObject var input: HistoryQueryState
    @ObservedObject var footer: HistoryFooterState
    let focus: UUID
    /// 占位由 HistoryView 按范围传入；本视图不观察 model，不能自行读取范围，by AI.Coding。
    let placeholder: String
    let width: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let value = footer.snapshot
        SearchField(text: $input.literal, focus: focus, onChange: { model.searchChanged() },
            onNavigate: model.navigate, onEnter: { model.focusResults?() }, onEscape: { if model.handleEscape() { model.closePanel?(true) } },
            placeholder: placeholder, onRegister: { model.searchField = $0 })
            .overlay(alignment: .trailing) {
                if value.loading { ProgressView().controlSize(.mini).padding(.trailing, 26).accessibilityLabel("正在读取") }
            }
            .frame(width: width, height: 30)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: width)
    }
}
private struct HistoryStrip: View {
    let model: HistoryViewModel
    @ObservedObject var list: HistoryListState
    let cardHeight: CGFloat
    let categoryID: String?
    let categories: [ClipCategory]
    let target: TargetToken?
    let draggedIDs: Set<ClipID>
    let hideContents: Bool
    let focusRequest: UUID
    let renamingID: ClipID?
    let showingDetail: Bool
    let detailPending: Bool
    let quickBadges: Bool
    var body: some View {
        ZStack {
            if model.items.isEmpty {
                HistoryEmptyState(model: model, input: model.queryState, status: list.queryStatus, loading: list.snapshot.loading)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                // 换筛选整组重建滚动区，新列表首帧就在最左侧，不先按旧偏移绘制再跳回，by AI.Coding。
                // 新结果直接替换，不与退出中的空提示交叉淡入，by AI.Coding。
                HistoryScroller(strip: self, list: list, status: list.queryStatus, selectionText: list.footerState.selectionText, epoch: list.snapshot.scrollEpoch).id(list.snapshot.scrollEpoch)
            }
        }.frame(maxWidth: .infinity).frame(height: cardHeight + 20).clipped()
        // 隐藏状态用明确占位替代整层模糊，避免正文轮廓泄露及持续模糊合成，by AI.Coding。
        .opacity(hideContents ? 0 : 1).allowsHitTesting(!hideContents).accessibilityHidden(hideContents)
        .overlay {
            if hideContents {
                VStack(spacing: 10) {
                    Image(systemName: "eye.slash").font(.system(size: 28, weight: .light)).foregroundStyle(.secondary)
                    Text("历史内容已隐藏").font(.headline)
                    Button("显示内容") { model.updateSettings { $0.hideContents = false } }.buttonStyle(.bordered)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background {
            #if DEBUG
            if GUIAcceptanceProbe.configuration != nil {
                GUIRenderWitness(displayCycle: focusRequest, query: model.query, generation: model.guiQueryGeneration, first: model.items.first?.preview, firstID: model.items.first?.id, firstImage: model.items.first?.kind == .image, ready: model.items.first?.kind != .image || GUIAcceptanceProbe.imageReadyIDs.contains(model.items.first?.id ?? ""), loading: model.historyBusy).frame(width: 1, height: 1)
            }
            #else
            EmptyView()
            #endif
        }

    }
}
/// 滚动位置与滚轮状态随滚动区身份重建；列表就地刷新时身份不变，保持浏览位置，by AI.Coding。
private struct HistoryScroller: View {
    let strip: HistoryStrip
    /// 列表就地刷新必须重算本视图，不能依赖父视图传入的值相等判断。
    @ObservedObject var list: HistoryListState
    @ObservedObject var status: HistoryQueryStatus
    @ObservedObject var selectionText: HistorySelectionText
    let epoch: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrollPosition = ScrollPosition(edge: .leading)
    @State private var scrollWheelState = HistoryScrollWheel.State()
    var body: some View {
        let snapshot = list.snapshot
        let positions = Dictionary(zip(snapshot.selectionOrder, 1...), uniquingKeysWith: { first, _ in first })
        let favorite = list.footerState.snapshot.favoriteState
        let textAllowed = selectionText.allowed
        let hasNonText = snapshot.items.contains { positions[$0.id] != nil && ($0.kind == .image || $0.kind == .mixed) }
        return ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: HistoryView.cardSpacing) {
                    ForEach(Array(snapshot.items.enumerated()), id: \.element.id) { index, item in
                        let position = positions[item.id]
                        ClipCard(item: item, index: index,
                            selected: position != nil || (strip.model.contentEditorPresented && strip.model.contentEditor?.id == item.id),
                            dragging: strip.draggedIDs.contains(item.id), editing: strip.renamingID == item.id,
                            hidden: strip.hideContents, quickModifiers: strip.model.settings.quickModifiers, height: strip.cardHeight,
                            categoryID: strip.categoryID, categories: strip.categories, target: strip.target,
                            selectionCount: position == nil ? 0 : positions.count, selectionHasNonText: hasNonText,
                            queueShortcut: strip.model.settings.queueShortcut, model: strip.model, previewGeneration: strip.focusRequest,
                            detailPending: strip.detailPending && snapshot.selectedID == item.id, showsQuickBadge: strip.quickBadges,
                            pickOrder: positions.count >= 2 ? position : nil, selectedCanCopyText: position != nil && textAllowed,
                            selectionFavorite: position == nil ? .none : favorite, queueActionLabel: strip.model.pasteQueueActionLabel
                        ).equatable().id(item.id)
                            .disabled(status.switching).allowsHitTesting(!status.switching)
                            .transition(.opacity.combined(with: .scale(scale: 0.92)))
                            // 详情贴着所选卡片弹出，而不是远在底栏右侧的按钮，by AI.Coding。
                            // 详情内容备好后才弹出，弹出即最终尺寸，by AI.Coding。
                            .popover(isPresented: Binding(get: { strip.showingDetail && strip.model.selectedID == item.id && strip.model.detail?.summary.id == item.id }, set: { if !$0 { strip.model.showingDetail = false } }), attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                                ClipInspector(model: strip.model)
                            }
                    }
                    if strip.model.hasMore {
                        Button(action: strip.model.loadMore) {
                            // 自动加载时只显示转圈；失败才显示可点的重试，by AI.Coding。
                            VStack(spacing: 10) {
                                if strip.model.loading { ProgressView().accessibilityLabel("正在读取") }
                                else { Image(systemName: strip.model.loadMoreFailed ? "arrow.clockwise" : "arrow.right").font(.title2); Text(strip.model.loadMoreFailed ? "重试" : "更多历史") }
                            }.frame(width: 130, height: strip.cardHeight)
                        }.buttonStyle(.plain)
                    }
                }
                // 只动画化成功拖放的顺序变化，滚轮浏览仍直接跟手；尊重减少动态效果，by AI.Coding。
                .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: list.snapshot.reorderRevision)
                .padding(.horizontal, HistoryView.cardInset).padding(.vertical, HistoryView.cardVerticalPadding)
                    .background(OverlayScrollerStyle())
            }.scrollIndicators(.visible)
                .scrollPosition($scrollPosition)
                .onScrollGeometryChange(for: HistoryScrollMetrics.self) { geometry in
                    HistoryScrollMetrics(offset: max(0, geometry.contentOffset.x), maximum: max(0, geometry.contentSize.width - geometry.containerSize.width), viewport: geometry.containerSize.width)
                } action: { _, metrics in scrollWheelState.update(metrics); strip.model.historyScrolled(offset: metrics.offset, epoch: epoch) }
                .background(HistoryScrollWheel(state: scrollWheelState, presented: { strip.model.panelVisible }) { x in scrollPosition.scrollTo(x: x) })
                .onChange(of: strip.model.selectedID) { _, id in
                    if let id, let index = strip.model.items.firstIndex(where: { $0.id == id }), scrollWheelState.needsReveal(index: index, cardWidth: strip.cardHeight) {
                        proxy.scrollTo(id)
                    }
                }
                .onChange(of: strip.model.contentEditor?.id) { _, id in
                    if let id, let index = strip.model.items.firstIndex(where: { $0.id == id }), scrollWheelState.needsReveal(index: index, cardWidth: strip.cardHeight) {
                        proxy.scrollTo(id)
                    }
                }
                .onChange(of: strip.model.scrollRestoration) { _, restore in
                    if let restore { scrollPosition.scrollTo(x: restore.offset) }
                }
        }
    }
}
/// 搜索词只让空结果提示订阅，避免每个输入字符重建整条卡片列表，by AI.Coding。
private struct HistoryEmptyState: View {
    @ObservedObject var model: HistoryViewModel
    @ObservedObject var input: HistoryQueryState
    @ObservedObject var status: HistoryQueryStatus
    let loading: Bool
    var body: some View {
        let searched = !input.literal.isEmpty
        let filtered = model.sourceFilter != nil || model.dateFilterEnabled || model.kind != nil || model.activeCategories.count > 1 || !model.queryConditions.isEmpty
        // 换范围的结果未到时留空，避免先显示新范围的空提示；慢查询仍按延迟显示转圈，by AI.Coding。
        if status.switching && !loading { Color.clear }
        else if !loading, !status.failed, let problem = model.queryProblems.first {
            VStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.system(size: 28, weight: .light)).foregroundStyle(.secondary)
                Text(problem).font(.system(size: 16, weight: .semibold)).lineLimit(2).multilineTextAlignment(.center)
                Text("请修改搜索条件，或清除搜索后重新选择。").font(.system(size: 12)).foregroundStyle(.secondary)
                Button("清除搜索") { input.literal = ""; model.searchChanged(debounce: false) }
                    .buttonStyle(.bordered).controlSize(.small)
            }.padding(.horizontal, 24)
        }
        else if status.failed && !loading {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 28, weight: .light)).foregroundStyle(.secondary)
                Text("历史读取失败").font(.system(size: 16, weight: .semibold))
                Button("重试") { model.refresh() }.buttonStyle(.bordered).controlSize(.small)
            }.padding(.horizontal, 24)
        } else {
        VStack(spacing: 10) {
            if loading { ProgressView().controlSize(.small) }
            else { Image(systemName: searched || filtered ? "magnifyingglass" : model.favorites ? "star" : "square.on.square")
                .font(.system(size: 28, weight: .light)).foregroundStyle(.secondary) }
            Text(loading ? "正在读取历史…" : searched || filtered ? "没有匹配的记录" : model.favorites ? "收藏常用内容，随时取用" : !model.activeCategories.isEmpty ? "这个分类还没有记录" : "下一次复制，就从这里开始")
                .font(.system(size: 16, weight: .semibold))
            if !loading {
                Text(searched ? "试试其他关键词，或清除搜索。" : filtered ? "可以清除面板筛选后再查看。" : model.favorites ? "选中记录后点按星标，或右键选择“收藏”。" : !model.activeCategories.isEmpty ? "将记录拖到分类标签，即可加入这个分类。" : "复制文字、链接、图片或文件后，会自动显示在这里。")
                    .font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    if searched { Button("清除搜索") { input.literal = ""; model.searchChanged() } }
                    if (searched || filtered) && model.hasPanelHistoryFilters { Button("清除面板筛选") { model.clearHistoryFilters() } }
                    if !searched && !filtered && (model.favorites || !model.activeCategories.isEmpty) {
                        Button("查看剪贴板") { model.selectKind(nil) }
                    }
                    if model.recordingPaused {
                        Button("开始监控") { model.resumeRecording() }
                    }
                }.buttonStyle(.bordered).controlSize(.small)
            }
        }.padding(.horizontal, 24)
        }
    }
}
/// 状态槽与多选操作条交叉淡入，同一位置、固定宽度，工具栏其余控件不位移，by AI.Coding。
private struct HistoryToolbarStatus: View {
    @ObservedObject var model: HistoryViewModel
    @ObservedObject var footer: HistoryFooterState
    @ObservedObject var input: HistoryQueryState
    @ObservedObject var status: HistoryQueryStatus
    let compact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let multi = footer.snapshot.selectedCount > 1
        let entry = model.statusEntry(queryEmpty: input.literal.isEmpty)
        ZStack(alignment: .trailing) {
            if status.collecting {
                Button("取消加载 · Esc", action: model.cancelBulkSelection).buttonStyle(.link)
                    .help("正在读取剩余结果，取消后保留原选择")
            } else if multi {
                HistoryMultiSelectBar(model: model, value: footer.snapshot, failure: entry?.level == .failure, compact: compact)
                    .disabled(status.switching).transition(.opacity)
            }
            else { HistoryStatusSlot(model: model, entry: entry, compact: compact).transition(.opacity) }
        }.frame(maxWidth: .infinity, alignment: .trailing)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.12), value: multi)
            // 优先级1–4的状态变化朗读给VoiceOver；焦点提示不打断朗读，by AI.Coding。
            .onChange(of: entry) { _, entry in
                if let entry, entry.level < .hint { AccessibilityNotification.Announcement(entry.text).post() }
            }
            // 弹窗依托的内容消失时同步复位，免得残留标志拦截结果区按键与下一次点击，by AI.Coding。
            .onChange(of: multi ? entry?.level == .failure : entry != nil || !model.ignoreDescription.isEmpty) { _, available in
                if !available && model.showingStatusDetail { model.showingStatusDetail = false }
            }
    }
}
/// 单行截断显示最高优先级内容，点按弹出全文与就地操作，by AI.Coding。
private struct HistoryStatusSlot: View {
    @ObservedObject var model: HistoryViewModel
    let entry: HistoryViewModel.StatusEntry?
    let compact: Bool
    var body: some View {
        HStack(spacing: 6) {
            Button { if detailAvailable { model.showingStatusDetail.toggle() } } label: {
                HStack(spacing: 5) {
                    // 正常状态仍保留原底栏“最近忽略”的悬停、键盘与VoiceOver入口，by AI.Coding。
                    if entry == nil, detailAvailable { Image(systemName: "info.circle").foregroundStyle(.secondary) }
                    if let entry {
                        if let symbol = Self.symbol(entry.level) { Image(systemName: symbol) }
                        if entry.level == .hint, model.historyFocus == .results, model.settings.defaultAction == .directPaste, let icon = targetIcon {
                            Image(nsImage: icon).resizable().frame(width: 14, height: 14).accessibilityHidden(true)
                        }
                        if !compact || entry.level == .hint {
                            Text(compact && entry.level == .hint ? model.shortReturnHint ?? entry.text : entry.text)
                                .lineLimit(1).truncationMode(.tail).foregroundStyle(entry.level == .hint ? Color.secondary : Color.primary)
                        }
                    }
                }.font(.system(size: LCStyle.FontSize.meta, weight: .medium))
                    .frame(maxWidth: compact && entry?.level != .hint ? 28 : .infinity, minHeight: 28, alignment: compact ? .center : .trailing)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(entry.map { Self.tint($0.level) } ?? Color.secondary).disabled(!detailAvailable)
                .help(model.ignoreDescription.isEmpty ? entry?.text ?? "" : model.ignoreDescription)
                .accessibilityLabel(entry?.text ?? HistoryView.statusLabel(model.status))
                .accessibilityHint(entry == nil ? model.ignoreDescription : "")
                .accessibilityHidden(!detailAvailable)
                .popover(isPresented: Binding(get: { model.showingStatusDetail && detailAvailable }, set: { model.showingStatusDetail = $0 }), arrowEdge: .top) {
                    HistoryStatusDetail(model: model, entry: entry)
                }
            // 原底栏“开始监控”与筛选条“结束”一次点击直达；紧凑时收进弹窗，by AI.Coding。
            if !compact, let entry {
                if entry.level == .monitoring && model.recordingPaused { Button("开始监控") { model.resumeRecording() }.buttonStyle(.link).font(.system(size: LCStyle.FontSize.meta)).fixedSize() }
                if entry.level == .queue { Button("结束") { model.stopPasteQueue() }.buttonStyle(.link).font(.system(size: LCStyle.FontSize.meta)).fixedSize().accessibilityLabel("结束粘贴队列") }
            }
        }
    }
    private var detailAvailable: Bool { entry != nil || !model.ignoreDescription.isEmpty }
    private var targetIcon: NSImage? { model.target.flatMap { NSRunningApplication(processIdentifier: $0.pid)?.icon } }
    static func symbol(_ level: HistoryViewModel.StatusEntry.Level) -> String? {
        switch level { case .failure: "exclamationmark.triangle.fill"; case .monitoring: "pause.circle.fill"; case .queue: "list.number"; case .notice: "checkmark.circle.fill"; case .hint: nil }
    }
    static func tint(_ level: HistoryViewModel.StatusEntry.Level) -> Color {
        switch level { case .failure: .orange; case .monitoring: .orange; default: .accentColor }
    }
}
/// 状态全文与下一步操作；“开始监控”“结束队列”在此就地提供，by AI.Coding。
private struct HistoryStatusDetail: View {
    @ObservedObject var model: HistoryViewModel
    let entry: HistoryViewModel.StatusEntry?
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(entry?.text ?? HistoryView.statusLabel(model.status)).font(.system(size: LCStyle.FontSize.body)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if !model.ignoreDescription.isEmpty { Text(model.ignoreDescription).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                if model.recordingPaused { Button("开始监控") { model.resumeRecording(); model.showingStatusDetail = false } }
                if model.pasteQueueActive { Button("结束粘贴队列") { model.stopPasteQueue(); model.showingStatusDetail = false } }
                if model.detailFailed { Button("重试") { model.retryDetail(); model.showingStatusDetail = false } }
                if model.messageSeverity == .failure && !model.message.isEmpty { Button("关闭") { model.dismissMessage() } }
            }.controlSize(.small)
        }.padding(14).frame(width: 300)
    }
}
/// 多选操作条：按钮直接调用右键菜单同一接口；含图片时合并粘贴禁用并说明原因，by AI.Coding。
private struct HistoryMultiSelectBar: View {
    @ObservedObject var model: HistoryViewModel
    let value: HistoryFooterState.Snapshot
    let failure: Bool
    let compact: Bool
    var body: some View {
        let blocked = model.items.contains { value.selectedIDs.contains($0.id) && ($0.kind == .image || $0.kind == .mixed) }
        let favorite = value.favoriteState == .all
        let action = model.settings.defaultAction
        let title = action.historyJoinTitle
        if compact {
            HStack(spacing: 2) {
                if failure { errorButton }
                Menu {
                    Menu(title) { joinItems(action) }.disabled(blocked)
                    Button("加入粘贴队列") { model.startPasteQueue(model.pickedSelection) }
                    Menu("加入分类") { SelectedCategoryItems(model: model, value: value, divided: true) }.disabled(categoryDisabled)
                    Button(value.favoriteState.favoriteTitle) { model.change(.favorites(model.orderedSelection, !favorite)) }.disabled(!model.canDisplayContents)
                    Divider()
                    Button("删除", role: .destructive) { model.change(.delete(model.orderedSelection)) }.disabled(!model.canDisplayContents)
                    Button("取消选择") { model.select(nil) }
                } label: { Text("已选 \(value.selectedCount)").font(.system(size: 12, weight: .medium)) }
                    .menuStyle(.button).buttonStyle(ToolbarTabStyle(selected: true)).fixedSize().accessibilityLabel("已选 \(value.selectedCount) 项操作")
            }
        } else {
            HStack(spacing: 2) {
                if failure { errorButton }
                Text("已选 \(value.selectedCount) 项").font(.system(size: 12, weight: .medium)).lineLimit(1).padding(.trailing, 4)
                Menu { joinItems(action) } label: { barIcon("text.append") }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .disabled(blocked).help(blocked ? "\(title)：所选内容包含无文本项目" : title).accessibilityLabel(title)
                ToolbarIconButton(symbol: "list.number", help: "加入粘贴队列：每按一次 \(model.pasteQueueShortcutLabel) 依次\(model.pasteQueueActionLabel)", label: "加入粘贴队列") { model.startPasteQueue(model.pickedSelection) }
                Menu { SelectedCategoryItems(model: model, value: value, divided: true) } label: { barIcon("folder") }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().disabled(categoryDisabled).help("加入分类").accessibilityLabel("加入分类")
                ToolbarIconButton(symbol: favorite ? "star.fill" : "star", tint: favorite ? .orange : nil, help: value.favoriteState.favoriteTitle) { model.change(.favorites(model.orderedSelection, !favorite)) }
                    .disabled(!model.canDisplayContents)
                ToolbarIconButton(symbol: "trash", help: "删除所选") { model.change(.delete(model.orderedSelection)) }.disabled(!model.canDisplayContents)
                ToolbarIconButton(symbol: "xmark.square", help: "取消选择") { model.select(nil) }
            }
        }
    }
    /// 整组归属返回前不提供可能误删其他卡片分类的切换操作。
    private var categoryDisabled: Bool { !model.canDisplayContents || value.categoryCounts == nil }
    private var errorButton: some View {
        ToolbarIconButton(symbol: "exclamationmark.triangle.fill", tint: .orange, help: "查看错误") { model.showingStatusDetail.toggle() }
            .popover(isPresented: $model.showingStatusDetail, arrowEdge: .top) { HistoryStatusDetail(model: model, entry: model.statusEntry(queryEmpty: true)) }
    }
    /// 图标菜单直接列出合并方式：一次点击加一次选择，by AI.Coding。
    private func joinItems(_ action: PasteAction) -> some View {
        ForEach(JoinStyle.allCases, id: \.self) { style in
            Button(style.title) { model.perform(style == .newline ? nil : .plainText, action: action, join: style) }
        }
    }
    private func barIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: LCStyle.FontSize.title, weight: .medium)).foregroundStyle(.secondary).frame(width: 28, height: 28).contentShape(Rectangle())
    }
}
/// 勾选所选记录已属分类，点按切换；“更多 › 所选记录”与多选操作条共用，by AI.Coding。
private struct SelectedCategoryItems: View {
    let model: HistoryViewModel
    let value: HistoryFooterState.Snapshot
    var divided = false
    var body: some View {
        ForEach(model.categories) { category in
            if let state = value.membership(category.id) {
                if state == .mixed {
                    Menu("\(category.name)（部分已加入）") {
                        Button("全部加入") { model.setSelectionCategory(category.id, included: true, selection: value) }
                        Button("全部移出") { model.setSelectionCategory(category.id, included: false, selection: value) }
                    }
                } else {
                    Button { model.setSelectionCategory(category.id, included: state != .all, selection: value) } label: {
                        if state == .all { Label(category.name, systemImage: "checkmark") } else { Text(category.name) }
                    }
                }
            }
        }
        if divided { Divider() }
        Button("新建分类…") { model.editCategory() }
    }
}
/// “更多 › 所选记录”各项可用性，逐项沿用原底栏规则；无选中时整组禁用，by AI.Coding。
struct SelectedRecordAvailability: Equatable {
    var any, plainCopy, favorite, category, detail, edit: Bool
    init(_ value: HistoryFooterState.Snapshot, canDisplay: Bool, canCopyText: Bool) {
        any = value.selectedID != nil
        plainCopy = any && canCopyText
        favorite = any && canDisplay
        // 分类归属尚未到达时不能把未知当成未加入。
        category = favorite && value.categoryCounts != nil && value.selectedItem != nil && value.selectedMetadata?.summary.id == value.selectedItem?.id
        detail = favorite
        edit = favorite && value.selectedCount == 1 && [ClipKind.text, .url].contains(value.selectedItem?.kind ?? .mixed)
    }
}
/// “更多”菜单：原有项目不变，新增“所选记录”承接原底栏单条操作，键盘与VoiceOver可达，by AI.Coding。
private struct HistoryMoreMenu: View {
    @ObservedObject var model: HistoryViewModel
    @ObservedObject var footer: HistoryFooterState
    @ObservedObject var status: HistoryQueryStatus
    @ObservedObject var selectionText: HistorySelectionText
    var body: some View {
        let value = footer.snapshot
        let available = SelectedRecordAvailability(value, canDisplay: model.canDisplayContents, canCopyText: selectionText.allowed)
        Menu {
            // 可用性与原底栏一致；无选中时整组禁用。
            Menu("所选记录") {
                Button("直接粘贴") { model.perform(action: .directPaste) }
                Button("原格式复制") { model.perform(.original, action: .copy) }
                Button("纯文本复制") { model.perform(.plainText, action: .copy) }.disabled(!available.plainCopy)
                Divider()
                Button(value.favoriteState.favoriteTitle) {
                    model.change(.favorites(model.orderedSelection, value.favoriteState != .all))
                }.disabled(!available.favorite)
                Menu("加入分类") { SelectedCategoryItems(model: model, value: value, divided: true) }.disabled(!available.category)
                Divider()
                Button("详情") { model.showingDetail.toggle() }.disabled(!available.detail)
                Button("编辑内容") { if let id = value.selectedID { model.beginContentEdit(id) } }.disabled(!available.edit)
            }.disabled(!available.any || status.switching || status.collecting)
            Divider()
            Button(model.recordingPaused ? "开始监控" : "停止监控", action: model.toggleRecording)
            Divider()
            Button(model.settings.hideContents ? "显示内容" : "隐藏内容") { model.updateSettings { $0.hideContents.toggle() } }
            Button("撤销删除 · ⌘Z") { model.undoDeletion() }.disabled(!model.canUndoDeletion)
            Divider()
            Button("历史管理… · ⌥⌘H") { model.openHistoryManager?([]) }
            Button("设置… · ⌘,") { model.openSettings?() }
            Button("清空普通历史…", role: .destructive) { model.change(.clearOrdinary) }
            Divider(); Button("退出 LocalClip") { model.quitApplication?() }.keyboardShortcut("q", modifiers: .command)
        } label: { HistoryToolbarMoreIcon() }
            // borderlessButton 由 AppKit 按自身尺寸绘制图标，改用 SwiftUI 渲染标签以与相邻按钮同尺寸，by AI.Coding。
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().help("更多").accessibilityLabel("更多")
            .background { PanelConfirmationPresenter.Marker() }
            // 只有真实换选/内容变化才重查能力；不能沿用旧组结果，也不因分页或元数据回填闪烁。
            .task(id: value.textCapability) {
                await selectionText.load(value.textCapability) { await model.canCopyAsText($0) }
            }
            .task(id: value.categoryKey) {
                if let key = value.categoryKey { await model.loadSelectionCategories(key) }
            }
    }
}
private struct PanelCategoryEditor: View {
    @ObservedObject var model: HistoryViewModel
    var body: some View {
        CategoryEditor(creating: model.categoryBeingEdited == nil, name: $model.categoryDraft, color: $model.categoryColor, error: model.categoryError,
                       saving: model.savingCategory, cancel: { model.cancelCategoryEditor() }, save: model.saveCategory)
    }
}
/// 分类名称与颜色编辑弹窗；面板与历史管理共用，状态与保存由调用方提供，by AI.Coding。
struct CategoryEditor: View {
    let creating: Bool
    @Binding var name: String
    @Binding var color: String
    let error: String
    let saving: Bool
    let cancel: () -> Void
    let save: () -> Void
    @FocusState private var nameFocused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(creating ? "新建分类" : "重命名分类").font(.system(size: LCStyle.FontSize.heading, weight: .semibold))
            TextField("分类名称", text: $name).textFieldStyle(.roundedBorder)
                .focused($nameFocused).disabled(saving).onSubmit(save)
            HStack(spacing: 10) {
                ForEach(HistoryViewModel.categoryPalette, id: \.hex) { hex, label in
                    Button { color = hex } label: { Circle().fill(Color(nsColor: RichContent.colorValue(hex))).frame(width:20,height:20).overlay(Circle().strokeBorder(color == hex ? Color.primary : .clear, lineWidth:2).padding(-3)) }.buttonStyle(.plain)
                        .help(label).accessibilityLabel(label).accessibilityAddTraits(color == hex ? .isSelected : [])
                }
            }
            .disabled(saving)
            Text(error.isEmpty ? "1–64个字符，名称不能重复" : error)
                .font(.system(size: LCStyle.FontSize.meta)).foregroundStyle(error.isEmpty ? Color.secondary : Color.red)
            HStack {
                Spacer()
                Button("取消", action: cancel).disabled(saving)
                Button(saving ? "正在保存…" : creating ? "创建" : "保存", action: save)
                    .buttonStyle(.borderedProminent).disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(18).frame(width: 300).onAppear { nameFocused = true }
            .onExitCommand { if !saving { cancel() } }
    }
}
// 卡片只比较自身显示值，选择/详情变化不使全部卡片反复读取图标和重建内容，by AI.Coding。
struct ClipCard: View, Equatable {
    let item: ClipSummary
    let index: Int
    let selected: Bool
    let dragging: Bool
    let editing: Bool
    let hidden: Bool
    let quickModifiers: UInt32
    @State private var headerRect: CGRect = .zero
    @State private var infoRect: CGRect = .zero
    @State private var surfaceDraftID = UUID()
    @State private var nameDraft = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    let height: Double
    let categoryID: String?
    let categories: [ClipCategory]
    let target: TargetToken?
    // 菜单结构依赖作为值传入；其他卡片加入多选也会使当前卡菜单更新。
    let selectionCount: Int
    let selectionHasNonText: Bool
    let queueShortcut: Shortcut
    let model: HistoryViewModel
    let previewGeneration: UUID
    /// 详情读取超过100ms时在本卡详情位置显示小转圈，by AI.Coding。
    var detailPending = false
    /// 按住快速粘贴修饰键时才显示⌘N角标，by AI.Coding。
    var showsQuickBadge = false
    var pickOrder: Int? = nil
    /// 已选卡片共用工具栏的整组判定，非选中卡片只查询自身，by AI.Coding。
    var selectedCanCopyText = false
    var selectionFavorite: SelectionMembership = .none
    var queueActionLabel = ""
    private var favoriteState: SelectionMembership { selectionCount > 1 ? selectionFavorite : item.isFavorite ? .all : .none }
    @State private var plainCopyAllowed = false
    @State private var checkedFileGeneration: UUID?
    @State private var fileVersion: FileReferencePreviewVersion?
    @State private var fileAvailabilityStatus: String?
    @State private var characterCount: (fingerprint: String?, count: Int)?
    @State private var fileText: String?
    @State private var thumbnailState: ThumbnailPreviewState = .loading
    /// N-01：仅图片/文件记录取值；文件每次进入视口重新查询，不把旧值当作实时值。
    @State private var contentSize: ClipContentSize = .loading
    /// 离屏会丢弃解码状态；缓存命中时直接显示，不经过加载占位，by AI.Coding。
    private var displayedThumbnail: ThumbnailPreviewState {
        if item.kind == .file, checkedFileGeneration != previewGeneration { return .loading }
        if case .loading = thumbnailState, let image = model.thumbnails.object(forKey: item.id as NSString) { return .ready(image) }
        return thumbnailState
    }
    private var thumbnail: NSImage? { displayedThumbnail.image }
    /// 缓存命中须转存为本卡状态：共享缓存按LRU淘汰，仍可见的卡片不能因此退回加载态且无人重载；离屏时照常释放，by AI.Coding。
    private func adoptCachedThumbnail() -> Bool {
        if case .loading = thumbnailState, let image = model.thumbnails.object(forKey: item.id as NSString) { thumbnailState = .ready(image) }
        return thumbnailState.image != nil
    }
    /// 完整路径来自已验证的原始引用；摘要只在加载前用于标题，不能决定预览格式，by AI.Coding。
    private var filePaths: (first: String, count: Int?)? {
        guard item.kind == .file else { return nil }
        if checkedFileGeneration == previewGeneration, let urls = fileVersion?.references, let first = urls.first {
            return (first.path, urls.count)
        }
        let lines = item.preview.split(separator: "\n").map(String.init)
        guard let first = lines.first else { return nil }
        return (first, item.preview.count >= 180 ? nil : lines.count)
    }
    /// 缓存中的空串表示已确认不是文本，不再重复读取。
    private var cachedFileText: String? { checkedFileGeneration == previewGeneration ? model.fileTexts.object(forKey: item.id as NSString).map(String.init) : nil }
    private var displayedFileText: String? { checkedFileGeneration == previewGeneration ? fileText ?? cachedFileText.flatMap { $0.isEmpty ? nil : $0 } : nil }
    /// 第一个文件名加总数，预览文本截断且尚未读取时写“多个”；Footer 已给出数量（.files）时只写文件名，by AI.Coding。
    private func fileCaption(_ paths: (first: String, count: Int?), unit: String) -> String {
        if case .files = contentSize { return (paths.first as NSString).lastPathComponent }
        let more = (model.fileCounts.object(forKey: item.id as NSString)?.intValue ?? paths.count).map { $0 > 1 ? " 等\($0)\(unit)" : "" } ?? " 等多\(unit)"
        return (paths.first as NSString).lastPathComponent + more
    }
    /// OCR仍沿用图片文件组判断；卡片内容预览独立于此规则，by AI.Coding。
    private var isImageFile: Bool {
        guard item.kind == .file else { return false }
        if checkedFileGeneration == previewGeneration, let urls = fileVersion?.references {
            return !urls.isEmpty && urls.allSatisfy { ClipboardPayload.isImageFile($0.path) }
        }
        let paths = item.preview.split(separator: "\n")
        return !paths.isEmpty && paths.allSatisfy { ClipboardPayload.isImageFile(String($0)) }
    }
    /// 文件已删或无法解码时退回普通文件卡片，不显示图片错误态。
    private var showsFileThumbnail: Bool {
        guard item.kind == .file else { return false }
        // 类型尚未验证时统一占位，避免先闪出普通文件图标/摘要名，再切换成内容预览。
        switch displayedThumbnail { case .ready: return true; case .loading: return displayedFileText == nil; case .failed, .tooLarge: return false }
    }
    // 编辑后可能因搜索条件离开当前列表；缓存键携带内容身份，返回列表也不会显示旧计数，by AI.Coding。
    private var characterCountKey: NSString { "\(item.id):\(item.contentFingerprint ?? "")" as NSString }
    private var displayedCharacterCount: Int? {
        characterCount.flatMap { $0.fingerprint == item.contentFingerprint ? $0.count : nil }
            ?? model.characterCounts.object(forKey: characterCountKey)?.intValue
    }
    @State private var isOnscreen = false
    @State private var detectedLanguage: String?
    @State private var detection: ContentInspector.Detection?
    @State private var hovering = false
    @State private var textHeight: CGFloat = 0
    @State private var fileIcon: NSImage?
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.item == rhs.item && lhs.index == rhs.index && lhs.selected == rhs.selected && lhs.dragging == rhs.dragging && lhs.editing == rhs.editing && lhs.hidden == rhs.hidden && lhs.quickModifiers == rhs.quickModifiers && lhs.height == rhs.height
            && lhs.categoryID == rhs.categoryID && lhs.categories == rhs.categories && lhs.target == rhs.target
            && lhs.selectionCount == rhs.selectionCount && lhs.selectionHasNonText == rhs.selectionHasNonText && lhs.queueShortcut == rhs.queueShortcut
            && (lhs.item.kind != .file || lhs.previewGeneration == rhs.previewGeneration) && lhs.detailPending == rhs.detailPending
            && lhs.showsQuickBadge == rhs.showsQuickBadge && lhs.pickOrder == rhs.pickOrder && lhs.selectedCanCopyText == rhs.selectedCanCopyText
            && lhs.selectionFavorite == rhs.selectionFavorite && lhs.queueActionLabel == rhs.queueActionLabel
    }
    private var code: Bool { item.kind == .text && detectedLanguage != nil }
    /// 代码上限12.5pt，普通文本沿用原字号与紧凑布局，by AI.Coding。
    private var previewFontSize: CGFloat {
        let size: CGFloat = tiny ? 10 : height < 200 ? 12 : height < 260 ? 13 : 15
        return detectedLanguage == nil ? size : min(size, LCStyle.FontSize.codeMax)
    }
    /// 卡片合并辅助功能子元素后仍朗读预览状态；隐藏内容时不泄露状态或正文。
    /// 大小只附加在原有次级信息之后，不替换类型、次数等字段；隐藏内容时不显示。
    private var sizeLabel: String? { [.image, .file].contains(item.kind) && !hidden ? contentSize.label : nil }
    /// 按类型给出度量：文本/链接为字数，图片为大小，文件为项数与大小或“文件夹”；复制次数见详情，by AI.Coding。
    private var footerText: String {
        switch item.kind {
        case .text, .url: return displayedCharacterCount.map { "\($0) 字" } ?? ""
        case .image: return hidden ? "" : contentSize.bytesLabel ?? ""
        case .mixed: return "混合内容"
        case .file: return hidden ? "文件引用" : Self.fileFooter(contentSize)
        }
    }
    /// 宽度不够时依次退回更短的文案，窄卡片不出现截断省略号；只剩最后一项时才允许截断，by AI.Coding。
    private var footerLabel: some View {
        let candidates = Self.footerCandidates(footerText, pixels: hidden ? nil : contentSize.pixels)
        return ViewThatFits(in: .horizontal) {
            ForEach(candidates, id: \.self) { Text($0).fixedSize(horizontal: $0 != candidates.last, vertical: false) }
        }
    }
    /// Footer 候选由长到短：图片优先保留长宽，放不下大小时只显示长宽；多项时去掉“合计”，再只留数量，by AI.Coding。
    nonisolated static func footerCandidates(_ text: String, pixels: PixelSize?) -> [String] {
        if let pixels { return [pixels.label + " · " + text, pixels.label, text] }
        guard let range = text.range(of: " · ") else { return [text] }
        return [text, text.replacingOccurrences(of: "合计 ", with: ""), String(text[..<range.lowerBound])]
            .reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }
    /// 文件卡 Footer：单文件只写大小，数量只在此处出现，文件名行不再重复，by AI.Coding。
    nonisolated static func fileFooter(_ size: ClipContentSize) -> String {
        guard case let .files(known, count, unknown, folders, _) = size else { return size.bytesLabel ?? "文件引用" }
        if folders == count { return count == 1 ? "文件夹" : "\(count) 个文件夹" }
        let bytes = unknown + folders == count ? "大小未知" : HistoryViewModel.bytes(known)
        return count == 1 ? bytes : "\(count) 项 · " + bytes
    }
    /// 仅文本与代码在内容溢出时加底部渐隐，图片与短文本不被遮住，by AI.Coding。
    private var fadesBody: Bool {
        !tiny && (item.kind == .text || displayedFileText != nil) && !showsFileThumbnail && textHeight > max(0, height - headerHeight - footerHeight) + 0.5
    }
    /// 仅为颜色值的文本铺满该颜色；识别结果已要求整段文本恰为一个色值，by AI.Coding。
    private var colorValue: (color: Color, dark: Bool)? {
        guard !hidden, item.kind == .text else { return nil }
        return Self.colorFill(detection, darkAppearance: colorScheme == .dark)
    }
    /// 透明度先与卡片底色合成，再按合成后的明度选黑或白字；填充仍用原色值，by AI.Coding。
    static func colorFill(_ detection: ContentInspector.Detection?, darkAppearance: Bool) -> (color: Color, dark: Bool)? {
        guard case .color(let value)? = detection else { return nil }
        let base = darkAppearance ? cardBackground.dark : cardBackground.light
        func linear(_ channel: Int, _ index: Int) -> Double {
            let c = value.alpha * Double(channel) / 255 + (1 - value.alpha) * base[index]
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(value.red, 0) + 0.7152 * linear(value.green, 1) + 0.0722 * linear(value.blue, 2)
        return (Color(.sRGB, red: Double(value.red) / 255, green: Double(value.green) / 255, blue: Double(value.blue) / 255, opacity: value.alpha), luminance > 0.179)
    }
    /// 卡片正文底色（textBackgroundColor）在浅色与深色外观下的sRGB分量。
    private static let cardBackground: (light: [Double], dark: [Double]) = {
        func components(_ name: NSAppearance.Name) -> [Double] {
            var result = [1.0, 1, 1]
            NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
                if let color = NSColor.textBackgroundColor.usingColorSpace(.sRGB) {
                    result = [color.redComponent, color.greenComponent, color.blueComponent].map(Double.init)
                }
            }
            return result
        }
        return (components(.aqua), components(.darkAqua))
    }()
    private var accessibilityDescription: String {
        let title = "\(item.title ?? HistoryView.kindName(item.kind))，\(item.source.name)"
        if hidden { return title + "，内容已隐藏" }
        if let sizeLabel { return Self.describe(item, thumbnail: displayedThumbnail.label, detection: detection) + "，" + (contentSize.detail.map { $0 + "：" } ?? "") + sizeLabel }
        return Self.describe(item, thumbnail: displayedThumbnail.label, detection: detection)
    }
    private static func describe(_ item: ClipSummary, thumbnail: String, detection: ContentInspector.Detection?) -> String {
        let title = "\(item.title ?? HistoryView.kindName(item.kind))，\(item.source.name)"
        if item.kind == .image || item.kind == .mixed { return title + "，" + item.preview + "，" + thumbnail }
        return title + (detection.map { "，\($0.kindName) \($0.badge)" } ?? "") + "，" + item.preview
    }
    private var tint: Color { HistoryView.kindTint(item.kind) }
    /// 来源图标主色校正后的实色头部；无来源图标回退到校正后的类型色，by AI.Coding。
    private var headerColor: NSColor { HistoryView.headerColor(for: item) }
    private var headerText: NSColor { SourceApplicationObserver.headerText(on: headerColor) }
    private var appIcon: NSImage? {
        guard let id = item.source.bundleID else { return nil }
        return SourceApplicationObserver.icon(for: id)
    }
    private var tiny: Bool { height < 130 }
    // 来源只是辅助信息，缩小标题与图标，把固定方形卡片的高度优先留给正文。
    private var headerHeight: Double { tiny ? 28 : height < 150 ? 32 : 40 }
    private var footerHeight: Double { tiny ? 18 : 24 }
    private var iconSize: Double { tiny ? 18 : 26 }
    // 圆角为原来的一半，卡片更规整，by AI.Coding。
    private var cardRadius: Double { min(LCStyle.Radius.card, height * 0.06) }
    /// 展示身份与依据分开，前台推断不伪装成应用主动声明。
    private var sourceDescription: String {
        switch item.source.basis {
        case "frontmost": "来源：\(item.source.name)（复制时前台应用推断）"
        case "declared": "来源：\(item.source.name)（应用声明）"
        default: "来源未知"
        }
    }
    /// 编辑状态只由本卡片订阅，输入字符不发布整个历史模型，by AI.Coding。
    private var cardTitle: some View {
        Group {
            if editing {
                ClipNameField(text: Binding(get: { nameDraft }, set: {
                    if nameDraft != $0 { nameDraft = $0; model.renameDraftChanged(id: item.id) }
                }), fontSize: tiny ? 10 : height < 150 ? 12 : 14, textColor: headerText,
                    onCommit: { model.saveRename(id: item.id, title: nameDraft) },
                    onCancel: { model.cancelRename(id: item.id) },
                    onFocusLost: { if nameDraft == (item.title ?? "") { model.cancelRename(id: item.id) } })
                    .frame(height: tiny ? 13 : height < 150 ? 15 : 17)
                    .background(Color.white.opacity(0.2), in: RoundedRectangle(cornerRadius: LCStyle.Radius.control))
            } else { Text(item.title ?? languageTitle ?? HistoryView.kindName(item.kind)).help("双击标题重命名 · ⌘R") }
        }
            // 标题整行（含文字右侧空白）都用于改名，时间与图标仍保留原有操作，by AI.Coding。
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(item.id)) } action: { headerRect = $0 }
            .font(.system(size: tiny ? 10 : height < 150 ? 12 : 14, weight: .semibold)).lineLimit(1)
    }
    /// 识别出代码语言时以语言名替换"文本"；隐藏内容时不透露，by AI.Coding。
    private var languageTitle: String? {
        guard !hidden, item.kind == .text else { return nil }
        return detectedLanguage.flatMap { ContentInspector.languageNames[$0] }
    }
    /// 初始化编辑内容，不把种类默认标题误存成自定义名称，by AI.Coding。
    private func startNameEditing() { nameDraft = item.title ?? "" }
    private func numberBadge(_ text: String, background: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: LCStyle.FontSize.caption, weight: .medium, design: .monospaced))
            .padding(.horizontal, LCStyle.Spacing.xs).padding(.vertical, 1)
            .background(background, in: RoundedRectangle(cornerRadius: LCStyle.Radius.control))
            .fixedSize()
            .accessibilityHidden(true)
    }
    private var cardBody: some View {
        VStack(spacing: 0) {
            HStack(spacing: tiny ? 4 : 7) {
                VStack(alignment: .leading, spacing: 2) {
                    cardTitle
                    if height >= 150 {
                        CopyAge(copiedAt: item.lastCopiedAt)
                            .font(.system(size: LCStyle.FontSize.meta)).lineLimit(1)

                    }
                }
                Spacer(minLength: 2)
                if let detection, !hidden, !tiny { DetectionBadge(detection: detection, foreground: Color(nsColor: headerText)) }
                if item.isFavorite && !tiny {
                    // 收藏星跟随头部文字色，不在来源色上叠橙色，by AI.Coding。
                    Image(systemName: "star.fill").font(.system(size: LCStyle.FontSize.meta))
                        .accessibilityLabel("已收藏")
                }
                // 应用图标自带外形，直接显示不再垫白底；系统图标四周留有透明边距，略放大与标题对齐，by AI.Coding。
                Group {
                    // 细暗投影勾出图标轮廓，同色头部上也可辨认，by AI.Coding。
                    if let appIcon { Image(nsImage: appIcon).resizable().interpolation(.high).scaledToFit().scaleEffect(1.12).shadow(color: .black.opacity(0.25), radius: 0.5, y: 0.5) }
                    else { Image(systemName: symbol).font(.system(size: tiny ? 11 : 15, weight: .medium))
                        .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: LCStyle.Radius.control, style: .continuous)) }
                }.frame(width: iconSize, height: iconSize).help(sourceDescription)
                if let pickOrder, !hidden {
                    numberBadge(String(pickOrder), background: Color(nsColor: headerText).opacity(0.15))
                }
            }.foregroundStyle(Color(nsColor: headerText)).padding(.leading, tiny ? 8 : 14).padding(.trailing, tiny ? 6 : 10)
                .frame(height: headerHeight).background(Color(nsColor: headerColor))
            // 正文独占剩余区域；长文件名和多行文字只能在正文内截断，不挤掉标题和底栏。
            GeometryReader { region in
                cardContent.frame(width: region.size.width, height: region.size.height, alignment: .topLeading).clipped()
            }.frame(height: max(0, height - headerHeight - footerHeight))
                .mask {
                    VStack(spacing: 0) {
                        Rectangle()
                        if fadesBody { LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom).frame(height: 16) }
                    }
                }
            HStack(spacing: 4) {
                footerLabel.lineLimit(1).layoutPriority(1)
                Spacer(minLength: 2)
                // 编辑、详情、收藏三个固定槽位始终占位，悬停或选中才显示，度量文字与角标位置不随之移动，by AI.Coding。
                if !tiny {
                    // 常驻三个 24pt 槽位的布局和拖动避让区域，仅为可见操作创建按钮及悬停状态。
                    Color.clear.frame(width: 72, height: 24)
                        .overlay {
                            if slotsVisible {
                                HStack(spacing: 0) {
                                    if [ClipKind.text, .url].contains(item.kind) {
                                        Button {
                                            if !model.selectedIDs.contains(item.id) { model.select(item.id) }
                                            model.beginContentEdit(item.id)
                                        } label: { slotIcon("square.and.pencil") }
                                            .buttonStyle(CardSlotStyle(active: nil)).help("编辑内容 · ⌘E").accessibilityLabel("编辑内容")
                                    } else { Color.clear.frame(width: 24, height: 24) }
                                    Button { model.showDetail(id: item.id) } label: {
                                        if detailPending { ProgressView().controlSize(.mini).frame(width: 24, height: 24) } else { slotIcon("info.circle") }
                                    }.buttonStyle(CardSlotStyle(active: nil)).help("详情 · ⌘I").accessibilityLabel(detailPending ? "正在准备预览" : "详情")
                                    Button { model.change(.favorites(model.selectedIDs.contains(item.id) ? model.orderedSelection : [item.id], favoriteState != .all)) } label: {
                                        slotIcon(favoriteState == .all ? "star.fill" : "star")
                                    }.buttonStyle(CardSlotStyle(active: favoriteState == .all ? .orange : nil)).help(favoriteState.favoriteTitle).accessibilityLabel(favoriteState.favoriteTitle)
                                }.transition(.opacity)
                            }
                        }
                        .allowsHitTesting(slotsVisible).accessibilityHidden(!slotsVisible)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(item.id)) } action: { infoRect = $0 }
                }
                if index < 9 && !tiny {
                    numberBadge(HotKeyService.label(Shortcut(keyCode: [18,19,20,21,23,22,26,28,25][index], modifiers: quickModifiers)),
                                background: Color.primary.opacity(0.05))
                        .opacity(showsQuickBadge ? 1 : 0)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: showsQuickBadge)
                }
            // 度量文字用 meta 等宽数字；tiny 卡片仍用 caption，角标自带字体不受影响，by AI.Coding。
            }.font(.system(size: tiny ? LCStyle.FontSize.caption : LCStyle.FontSize.meta).monospacedDigit()).foregroundStyle(.secondary).padding(.horizontal, tiny ? 8 : 12)
                .frame(height: footerHeight)
        }.frame(width: height, height: height).background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: cardRadius, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7))
            // 选中用卡片外侧的强调色环，与任何类型标题色都可区分；悬停仅轻微抬升，by AI.Coding。
            .overlay {
                if selected { RoundedRectangle(cornerRadius: cardRadius + 4, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 2).padding(-4) }
            }
            // 隐藏期间备首屏时的选中切换不播淡变，紧接着打开的首帧不残留旧选中环，by AI.Coding。
            .animation(reduceMotion || !model.panelVisible ? nil : .easeOut(duration: 0.12), value: selected)
            .shadow(color: .black.opacity(cardShadow.opacity), radius: cardShadow.radius, y: cardShadow.y)
            .onHover { hovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovering)
            .contentShape(RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
            .coordinateSpace(name: item.id)
            // 只识别≤180字符预览；预览达到上限视为被截断，只认JWT头部，by AI.Coding。
            .task(id: item.preview) {
                detection = item.kind == .text ? ContentInspector.inspect(item.preview, truncated: item.preview.count >= 180) : nil
            }
            // 未选中卡片的读屏动作仅作用于该卡；选中后不再单独读取整组。
            .task(id: [String(isOnscreen && selectionCount == 0), item.contentFingerprint ?? ""]) {
                plainCopyAllowed = false
                guard isOnscreen, selectionCount == 0 else { return }
                let allowed = await model.canCopyAsText([item.id])
                if !Task.isCancelled { plainCopyAllowed = allowed }
            }
    }
    private var interactiveCard: some View {
        cardBody
            // 原生桥必须有明确卡片尺寸，否则透明NSView会占满滚动视口并误认其他卡片，by AI.Coding。
            .background(HistoryDragBridge(model: model, id: item.id, headerRect: headerRect, passThroughRect: slotsVisible ? infoRect : .zero).frame(width: height, height: height))
            .background {
                #if DEBUG
                if GUIAcceptanceProbe.configuration != nil, index == 0 {
                    GUIRenderWitness(displayCycle: model.focusRequest, query: model.query, generation: model.guiQueryGeneration, first: item.preview, firstID: item.id, firstImage: item.kind == .image, ready: item.kind != .image || thumbnail != nil, loading: model.historyBusy).frame(width: 1, height: 1)
                }
                #else
                EmptyView()
                #endif
            }
            .scaleEffect(dragging ? 0.96 : 1)
            .opacity(dragging ? 0.55 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.82), value: dragging)
            .help((item.kind == .file ? "双击复制到Finder当前目录或原应用" : "单击选择，双击粘贴到：\(MacApplicationClient.targetName(model.target))") + "，选中后按空格预览" + quickPasteHelp)
            // 隐藏内容时辅助功能也不朗读正文，与界面模糊保持同一隐私承诺，by AI.Coding。
            // 每张卡片只暴露一个可操作元素；重命名时保留原生输入框，by AI.Coding。
            .accessibilityElement(children: editing ? .contain : .ignore)
            .accessibilityLabel(accessibilityDescription).accessibilityAddTraits(selected ? [.isButton, .isSelected] : [.isButton])
            .accessibilityValue(hidden ? "" : pickOrder.map { "第 \($0) 个选中" } ?? "")
            .accessibilityAction { model.select(item.id) }
            .accessibilityAction(named: Text("复制并粘贴")) { model.doubleClick(item.id) }
            .accessibilityAction(named: Text("重命名")) { model.beginRename(item.id) }
            .accessibilityAction(named: Text("编辑内容")) { model.beginContentEdit(item.id) }
            // 原底栏按钮迁为卡片命名动作，可用性与原底栏一致，by AI.Coding。
            .accessibilityActions {
                ForEach(Self.voiceOverActions(plainText: selectionCount > 0 ? selectedCanCopyText : plainCopyAllowed,
                    hidden: hidden, favorite: favoriteState == .all, mixed: favoriteState == .mixed), id: \.self) { name in
                    Button(name) { performVoiceOverAction(name) }
                }
            }
            .onChange(of: editing) { _, active in if active { startNameEditing() } }
            .onAppear { if editing { startNameEditing() } }
    }
    private var cardShadow: LCStyle.Shadow { hovering && !selected ? .hover : .card }
    private var slotsVisible: Bool { (hovering || selected || detailPending) && !hidden }
    private func slotIcon(_ symbol: String) -> some View {
        // 按符号图形居中，不使用不同SF Symbol的文字基线；保留原有24pt点击槽位，by AI.Coding。
        HistoryActionSymbol(symbol: symbol, size: LCStyle.FontSize.body).frame(width: 24, height: 24).contentShape(Rectangle())
    }
    /// 角标只在按住修饰键时出现，悬停说明仍写明快速粘贴键，可发现性不降为零，by AI.Coding。
    private var quickPasteHelp: String {
        index < 9 ? "\n\(HotKeyService.label(Shortcut(keyCode: [18,19,20,21,23,22,26,28,25][index], modifiers: quickModifiers))) 快速粘贴第 \(index + 1) 条" : ""
    }
    /// 图标读取期间离屏、删除或代次变化即作废：不发布图标，也不继续后续解码，by AI.Coding。
    static func fileIcon(_ path: String, id: ClipID, model: HistoryViewModel) async -> NSImage? {
        // 后台只传回可发送的图像数据，兼容未将NSImage标为Sendable的SDK；失效后不再解码。
        let data = await Task.detached(priority: .utility) { NSWorkspace.shared.icon(forFile: path).tiffRepresentation }.value
        guard !Task.isCancelled, model.contains(id), let data else { return nil }
        return NSImage(data: data)
    }
    /// 隐藏内容只留原格式复制；纯文本复制按动作作用的整组是否都有文本表示决定，by AI.Coding。
    static func voiceOverActions(plainText: Bool, hidden: Bool, favorite: Bool, mixed: Bool = false) -> [String] {
        if hidden { return ["原格式复制"] }
        let state: SelectionMembership = mixed ? .mixed : favorite ? .all : .none
        return ["详情", state.favoriteTitle, "原格式复制"] + (plainText ? ["纯文本复制"] : []) + ["直接粘贴"]
    }
    /// 命名动作作用对象：本卡在所选组内时作用整组，否则先选中本卡只作用本卡。
    static func voiceOverTargets(_ id: ClipID, selection: Set<ClipID>) -> Set<ClipID> { selection.contains(id) ? selection : [id] }
    private func performVoiceOverAction(_ name: String) {
        if !model.selectedIDs.contains(item.id) { model.select(item.id) }
        switch name {
        case "详情": model.showDetail(id: item.id)
        case "收藏", "全部收藏", "取消收藏": model.change(.favorites(model.orderedSelection, name != "取消收藏"))
        case "原格式复制": model.perform(.original, action: .copy)
        case "纯文本复制": model.perform(.plainText, action: .copy)
        default: model.perform(action: .directPaste)
        }
    }
    /// 菜单独立展开，避免单个SwiftUI泛型表达式超出编译器推断范围，by AI.Coding。
    private var menuCard: some View {
        interactiveCard.contextMenu {
                let action = model.settings.defaultAction
                // 四组：使用／整理／查看／删除；快捷键由系统在右侧显示，按键仍由键盘监听处理，不另外绑定执行，by AI.Coding。
                Button("直接粘贴") { if !model.selectedIDs.contains(item.id) { model.select(item.id) }; model.perform(action: .directPaste) }.disabled(hidden)
                Button("原格式复制") { if !model.selectedIDs.contains(item.id) { model.select(item.id) }; model.perform(.original, action: .copy) }
                // 与原格式复制共用选择规则和输出管线；无文本项由整组校验拒绝，绝不静默跳过。
                Button("纯文本复制") { if !model.selectedIDs.contains(item.id) { model.select(item.id) }; model.perform(.plainText, action: .copy) }.disabled(hidden)
                Button(action.historyTransformTitle + "…") { if !model.selectedIDs.contains(item.id) { model.select(item.id) }; model.showTransformMenu() }
                    .keyboardShortcut("t", modifiers: .command)
                    .disabled(item.kind == .image || item.kind == .file)
                // 多选时才出现；换行沿用原有合并（含原格式），其余只输出纯文本；含图片时整组置灰，by AI.Coding。
                if selectionCount > 1 && selected {
                    let blocked = selectionHasNonText
                    Menu(action.historyJoinTitle) {
                        ForEach(JoinStyle.allCases, id: \.self) { style in
                            Button(style.title) { model.perform(style == .newline ? nil : .plainText, action: action, join: style) }
                        }
                    }.disabled(blocked).help(blocked ? "所选内容包含无文本项目" : "按所选方式合并后\(action.historyOutputVerb)")
                    Button("加入粘贴队列") { model.startPasteQueue(model.pickedSelection) }
                        .help("每按一次 \(model.pasteQueueShortcutLabel) 依次\(model.pasteQueueActionLabel)")
                }
                Divider()
                Button("编辑内容…") {
                    if !model.selectedIDs.contains(item.id) { model.select(item.id) }
                    model.beginContentEdit(item.id)
                }
                    .keyboardShortcut("e", modifiers: .command)
                    .disabled(hidden || ![ClipKind.text, .url].contains(item.kind))
                Button("重命名") { model.beginRename(item.id) }.keyboardShortcut("r", modifiers: .command)
                Button(favoriteState.favoriteTitle) { model.change(.favorites(model.selectedIDs.contains(item.id) ? model.orderedSelection : [item.id], favoriteState != .all)) }
                Menu("加入分类") {
                    ForEach(model.categories) { category in Button(category.name) { model.setCategory(item.id, categoryID: category.id, included: true) } }
                    Divider(); Button("新建分类…") { model.editCategory() }
                }
                if let categoryID {
                    Button("从当前分类移除") { model.setCategory(item.id, categoryID: categoryID, included: false) }
                    Menu("移动") { Button("向前移动") { model.select(item.id); model.moveSelected(-1) }; Button("向后移动") { model.select(item.id); model.moveSelected(1) } }
                }
                Divider()
                Button("预览") { model.preview(id: item.id) }.keyboardShortcut(.space, modifiers: [])
                // 显式详情入口同步完成选择，再开启目标详情。
                Button("详情") { model.showDetail(id: item.id) }.keyboardShortcut("i", modifiers: .command)
                Button("钉在屏幕上") { model.pinClip(item.id) }.disabled(hidden)
                Button("在历史管理中显示") { model.revealInHistoryManager?(item.id, model.selectedIDs.contains(item.id) ? model.orderedSelection : [item.id]) }
                Menu("定位") {
                    Button("在历史中定位") { model.select(item.id); model.jumpToHistory() }.keyboardShortcut("g", modifiers: .command)
                    if !categories.isEmpty {
                        Divider()
                        ForEach(categories) { category in Button("在“\(category.name)”中定位") { model.select(item.id); model.jumpToHistory(category: category.id) } }
                    }
                }
                Button("打开") { model.select(item.id); model.openSelected() }.keyboardShortcut("o", modifiers: .command)
                if item.kind == .file { Button("在Finder中显示") { model.select(item.id); model.openSelected(reveal: true) }; Button("打开方式…") { model.select(item.id); model.openSelected(withApplication: true) } }
                // 缓存文件的历史副本也可用同一入口另存。
                Button("存储为文件…") { model.select(item.id); model.saveSelectedToFile() }
                if item.kind == .image || item.kind == .mixed || isImageFile {
                    Button("粘贴图中文字") { model.pasteImageText(id: item.id) }.disabled(hidden).help("按住 ⌥ 仅复制")
                    Button("复制图中文字") { model.copyImageText(id: item.id) }.disabled(hidden)
                }
                Divider(); Button("删除", role: .destructive) { model.change(.delete(model.selectedIDs.contains(item.id) ? model.orderedSelection : [item.id])) }
            }
    }
    /// 改名失焦不丢弃已输入文本；窗口切换前走统一保存/放弃确认。
    private func registerNameDraft() {
        model.surfaceEdits.register(surfaceDraftID, surface: .cards, draft: .init(title: "名称修改", dirty: {
            editing && nameDraft != (item.title ?? "")
        }, save: { await model.saveRenameBeforeLeaving(id: item.id, title: nameDraft) }, discard: { model.cancelRename(id: item.id) }))
    }
    var body: some View {
        menuCard
            .onChange(of: editing, initial: true) { _, active in
                if active { registerNameDraft() } else { model.surfaceEdits.remove(surfaceDraftID) }
            }
            .onChange(of: item.title) { _, _ in if editing { registerNameDraft() } }
            .onDisappear { model.surfaceEdits.remove(surfaceDraftID) }
            // LazyHStack可能提前创建邻近卡片；正文/图片任务只在真实可见时运行，离屏释放解码图，by AI.Coding。
            .onScrollVisibilityChange(threshold: 0.01) { visible in
                isOnscreen = visible
                if !visible { if item.kind == .file { checkedFileGeneration = nil; contentSize = .loading; fileIcon = nil }; model.cancelRename(id: item.id); thumbnailState = .loading; Task { await model.derived.cancel(id: item.id) } }
            }
            .task(id: [String(isOnscreen), item.kind == .file ? previewGeneration.uuidString : item.contentFingerprint ?? "immutable"]) {
                guard isOnscreen else { return }
                // 文本内容身份变化重新取计数，不能仅凭截断预览判断是否更新，by AI.Coding。
                if [.text, .url].contains(item.kind) { characterCount = nil }
                // 外部文件每次进入视口/重开面板先验证身份；慢卷期间只显示占位，by AI.Coding。
                if item.kind == .file {
                    checkedFileGeneration = nil
                    let detail = try? await model.previewDetail(id: item.id)
                    let urls = detail?.payload.fileURLs
                    let version = await Task.detached(priority: .utility) { urls.flatMap(FileReferencePreviewVersion.read) }.value
                    guard !Task.isCancelled, model.contains(item.id) else { return }
                    // 大小与预览身份分开：目录或不可读文件没有预览版本，仍可给出“未知/文件夹”而不影响其他功能。
                    let (size, unavailable) = await Task.detached(priority: .utility) {
                        let files = urls ?? []
                        let unavailable = Set(files.indices.filter { !FileManager.default.fileExists(atPath: files[$0].path) })
                        return (urls.map(ClipContentSize.measure) ?? .unknown, unavailable)
                    }.value
                    guard !Task.isCancelled, model.contains(item.id) else { return }
                    contentSize = size
                    let allFolders: Bool
                    if case let .files(_, count, _, folders, _) = size { allFolders = folders == count }
                    else { allFolders = false }
                    fileAvailabilityStatus = FileAvailabilityLabel.card(unavailable: unavailable,
                        savedCopies: detail?.savedFileCopyIndexes ?? [], allFolders: allFolders)
                    // 每次打开面板预览代次都会变，图标只在离屏清空后重取；重复解码多图标 TIFF 会在入场动画期间占主线程，by AI.Coding。
                    if fileIcon == nil, let path = urls?.first?.path {
                        guard let icon = await Self.fileIcon(path, id: item.id, model: model) else { return }
                        fileIcon = icon
                    }
                    if !model.validateFilePreview(id: item.id, version: version) {
                        fileText = nil; thumbnailState = .loading
                    }
                    fileVersion = version; checkedFileGeneration = previewGeneration
                    let applyPreview: (FileCardPreview) -> Void = { result in
                        switch result {
                        case .text(let text):
                            fileText = text
                            model.fileTexts.setObject(text as NSString, forKey: item.id as NSString)
                        case .image(let data):
                            thumbnailState = ThumbnailPreviewState(.image(data))
                            if let image = thumbnailState.image { model.thumbnails.setObject(image, forKey: item.id as NSString, encodedBytes: data.count) }
                        case .unavailable: thumbnailState = .failed
                        }
                    }
                    guard let version, let url = version.references.first else {
                        let fallback = await model.fallbackFileCardPreview(detail)
                        guard !Task.isCancelled, model.contains(item.id) else { return }
                        applyPreview(fallback); return
                    }
                    model.fileCounts.setObject(version.references.count as NSNumber, forKey: item.id as NSString)
                    if displayedFileText != nil || adoptCachedThumbnail() { return }
                    // 图片、文本和常见文档共用内容预览入口，文本解码失败不能提前吞掉图片/文档预览。
                    let result = await FileCardPreview.render(fileAt: url)
                    guard !Task.isCancelled, model.contains(item.id),
                          (try? await model.previewMetadata(id: item.id)) != nil else { return }
                    // 文件读取期间变化时丢弃旧的实时预览，仍可使用采集时持有的内容。
                    let current = await Task.detached(priority: .utility, operation: { version.isCurrent() }).value
                    guard !Task.isCancelled else { return }
                    switch (current, result) {
                    case (false, _), (_, .unavailable):
                        let fallback = await model.fallbackFileCardPreview(detail)
                        guard !Task.isCancelled, model.contains(item.id) else { return }
                        applyPreview(fallback)
                    default:
                        applyPreview(result)
                    }
                    return
                }
                if item.kind == .image, contentSize == .loading {
                    let size = try? await model.previewImageSize(id: item.id)
                    guard !Task.isCancelled, model.contains(item.id) else { return }
                    contentSize = size.map { .stored(bytes: $0.bytes, items: $0.items, pixels: $0.pixels) } ?? .unknown
                }
                // 只为实际出现的文字卡片统计全文，计数缓存不随选中状态重算。
                if [.text, .url].contains(item.kind), displayedCharacterCount == nil {
                    let count = try? await model.previewCharacterCount(id: item.id)
                    guard !Task.isCancelled, model.contains(item.id),
                          (try? await model.previewMetadata(id: item.id)) != nil else { return }
                    guard !Task.isCancelled, model.contains(item.id) else { return }
                    characterCount = count.map { (item.contentFingerprint, $0) }
                    if let count { model.characterCounts.setObject(count as NSNumber, forKey: characterCountKey) }
                }
                guard item.kind == .image || item.kind == .mixed, !adoptCachedThumbnail() else { return }
                // 可见即自动加载；失败必须退出加载态，不把错误伪装成等待用户操作。
                thumbnailState = .loading
                let result = await model.derived.thumbnail(id: item.id)
                guard !Task.isCancelled, model.contains(item.id) else { return }
                do { _ = try await model.previewMetadata(id: item.id) }
                catch {
                    if !Task.isCancelled, model.contains(item.id) { thumbnailState = .failed }
                    return
                }
                guard !Task.isCancelled, model.contains(item.id) else { return }
                thumbnailState = ThumbnailPreviewState(result)
                if let image = thumbnailState.image, case .image(let data) = result {
                    model.thumbnails.setObject(image, forKey: item.id as NSString, encodedBytes: data.count)
                }
                #if DEBUG
                if thumbnail != nil { GUIAcceptanceProbe.imageReadyIDs.insert(item.id) }
                #endif
            }.onDisappear {
                model.cancelRename(id: item.id); thumbnailState = .loading; characterCount = nil
                Task { await model.derived.cancel(id: item.id) }
            }
    }
    @ViewBuilder private var cardContent: some View {
        if showsFileThumbnail {
            VStack(spacing: 0) {
                ThumbnailPreview(state: displayedThumbnail, tint: tint, compact: tiny)
                if !tiny, checkedFileGeneration == previewGeneration, let paths = filePaths {
                    Text(fileCaption(paths, unit: isImageFile ? "张" : "个")).font(.system(size: LCStyle.FontSize.meta, weight: .medium)).foregroundStyle(Color.primary.opacity(0.85)).lineLimit(1).truncationMode(.middle).help(paths.first)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                }
                fileStatusLabel
            }
        } else if let text = displayedFileText, let paths = filePaths {
            VStack(spacing: 0) {
                SyntaxText(text: text, size: previewFontSize, spacing: tiny ? 0 : 3, onLanguage: { detectedLanguage = $0 })
                    .lineSpacing(tiny ? 0 : 3).fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height + 28 } action: { textHeight = $0 }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).clipped()
                    .padding(.horizontal, tiny ? 6 : height < 200 ? 10 : 14).padding(.top, tiny ? 3 : 10).padding(.bottom, tiny ? 0 : 4)
                if !tiny {
                    Text(fileCaption(paths, unit: "个")).font(.system(size: LCStyle.FontSize.meta, weight: .medium)).foregroundStyle(Color.primary.opacity(0.85)).lineLimit(1).truncationMode(.middle).help(paths.first)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                }
                fileStatusLabel
            }
        } else if tiny && item.kind == .file {
            let name = Text(((item.preview.split(separator: "\n").first.map(String.init) ?? "文件引用") as NSString).lastPathComponent)
                .font(.system(size: LCStyle.FontSize.caption)).lineLimit(1).padding(.horizontal, 6).padding(.top, 3)
            if let fileStatus, fileStatus != "文件夹" {
                VStack {
                    name
                    fileStatusLabel
                }
            } else {
                name
            }
        } else if item.kind == .file {
            // 不可预览文件、目录与失效文件居中显示系统图标与文件名，正文不再空白，by AI.Coding。
            VStack(spacing: 6) {
                Spacer(minLength: 0)
                Group {
                    if let fileIcon { Image(nsImage: fileIcon).resizable().interpolation(.high).scaledToFit() }
                    else { Image(systemName: "doc").font(.system(size: 34, weight: .light)).foregroundStyle(tint) }
                }.frame(width: height < 200 ? 40 : 56, height: height < 200 ? 40 : 56).accessibilityHidden(true)
                if let paths = filePaths {
                    Text(fileCaption(paths, unit: "个")).font(.system(size: LCStyle.FontSize.meta, weight: .medium)).foregroundStyle(Color.primary.opacity(0.85)).lineLimit(2).truncationMode(.middle).multilineTextAlignment(.center).help(paths.first)
                }
                fileStatusLabel
                Spacer(minLength: 0)
            }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(.horizontal, 12)
        } else if let colorValue {
            ZStack {
                Rectangle().fill(colorValue.color)
                Text(item.preview.trimmingCharacters(in: .whitespacesAndNewlines)).font(.system(size: LCStyle.FontSize.heading, weight: .semibold, design: .monospaced))
                    .foregroundStyle(colorValue.dark ? Color.black : Color.white)
            }
        } else if item.kind == .image || item.kind == .mixed {
            ThumbnailPreview(state: displayedThumbnail, tint: tint, compact: tiny)
        } else if tiny && item.kind == .url {
            Text(ClipboardPayload.webLink(item.preview)?.host ?? item.context).font(.system(size: LCStyle.FontSize.caption)).lineLimit(1).padding(.horizontal, 6).padding(.top, 3)
        } else if item.kind == .url {
            VStack(alignment: .leading, spacing: 10) { Image(systemName: "link").font(.system(size: 22, weight: .light)).foregroundStyle(tint); Text(ClipboardPayload.webLink(item.preview)?.host ?? "链接").font(.system(size: LCStyle.FontSize.heading, weight: .semibold, design: .rounded)).lineLimit(1); Text(item.context).font(.system(size: LCStyle.FontSize.meta, design: .monospaced)).foregroundStyle(.secondary).lineLimit(4); Spacer(minLength: 0) }.padding(14)
        } else {
            // 卡片正文自动高亮代码，普通内容保持原有排版，by AI.Coding。
            // 摘要被截断时追加省略行；不拼进正文，语言识别与高亮缓存键不变，by AI.Coding。
            VStack(alignment: .leading, spacing: 0) {
                SyntaxText(text: item.context, size: previewFontSize, spacing: tiny ? 0 : 3, onLanguage: { detectedLanguage = $0 })
                if previewTruncated { Text("…").font(.system(size: previewFontSize)).foregroundStyle(.secondary).accessibilityHidden(true) }
            }
                .lineSpacing(tiny ? 0 : 3).frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.horizontal, tiny ? 6 : height < 200 ? 10 : 14).padding(.top, tiny ? 3 : 10).padding(.bottom, tiny ? 0 : 4)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { textHeight = $0 }
        }
    }

    /// 摘要只存前180字符；无搜索片段时达到上限即视为截断，by AI.Coding。
    // ponytail: 恰好180字符的原文也会显示省略行，需精确时改用 displayedCharacterCount > preview.count（异步到达，省略行会晚出现）。
    private var previewTruncated: Bool { item.context == item.preview && item.preview.count >= 180 }
    private var fileStatus: String? {
        checkedFileGeneration == previewGeneration ? fileAvailabilityStatus : nil
    }
    private var fileStatusLabel: some View {
        Group {
            if let fileStatus { Text(fileStatus).font(.system(size: LCStyle.FontSize.caption)).foregroundStyle(.secondary) }
        }
    }
    private var symbol: String { code ? "chevron.left.forwardslash.chevron.right" : HistoryView.kindSymbol(item.kind) }
}
// 复制时间只按分钟更新，紧凑卡片不被秒数长文本挤压，by AI.Coding。
struct CopyAge: View {
    let copiedAt: Instant
    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            Text(Self.label(seconds: max(0, Int(context.date.timeIntervalSince1970) - Int(copiedAt / 1000))))
        }
    }
    /// 相对时间使用单个最大单位，保持标题区域稳定。
    static func label(seconds: Int) -> String {
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(seconds / 60)分钟前" }
        if seconds < 86400 { return "\(seconds / 3600)小时前" }
        return "\(seconds / 86400)天前"
    }
}
// 文本/链接详情与编辑共享固定外框，其他类型保持原有自适应布局，by AI.Coding。
struct ClipInspector: View {
    @ObservedObject var model: HistoryViewModel
    /// 中间信息区最大高度；整窗约为此值加标题与按钮的120pt。
    static let maxInfoHeight: CGFloat = 520
    /// 仅文本和链接使用编辑框尺寸；图片、文件与混合内容不改变展示方式，by AI.Coding。
    private var usesTextLayout: Bool {
        model.detail?.summary.kind == .text || model.detail?.summary.kind == .url
    }
    /// 正文与附加信息在固定气泡内滚动，标题和底部操作始终可见，by AI.Coding。
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let detail = model.detail {
                VStack(alignment: .leading, spacing: 3) {
                    Text(detail.summary.title ?? HistoryView.kindName(detail.summary.kind)).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                    Text(HistoryView.sourceDescription(detail.summary.source))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                // 中间信息区封顶，超出在区内滚动；标题与操作按钮始终可见，弹窗不随识别行数无限增高，by AI.Coding。
                ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                ClipDetailPreview(detail: detail, image: model.image, text: model.richPreview, highlight: model.detailHighlight, interactive: !model.settings.hideContents)
                if let inspection = model.detailInspection, !model.settings.hideContents { InspectionSection(model: model, detail: detail, inspection: inspection) }
                if !model.previewMessage.isEmpty { Text(model.previewMessage).font(.caption).foregroundStyle(.secondary) }
                ClipRecordInfo(detail: detail)
                }.frame(maxWidth: .infinity, alignment: .leading)
                }.scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: usesTextLayout ? .infinity : Self.maxInfoHeight)
                    .fixedSize(horizontal: false, vertical: !usesTextLayout)
                Divider()
                HStack(spacing: 8) {
                    Button(role: .destructive) { model.change(.delete([detail.summary.id])) } label: { Label("删除", systemImage: "trash").font(.system(size: 12)) }
                        .buttonStyle(.plain).foregroundStyle(.red)
                    Spacer()
                    let hasOCR = detail.summary.kind == .image || detail.summary.kind == .mixed || detail.payload.fileURLs?.contains(where: { ClipboardPayload.isImageFile($0.path) }) == true
                    if hasOCR {
                        Menu {
                            Button("复制图中文字") { model.copyImageText(id: detail.summary.id, fromDetail: true) }
                        } label: {
                            Label("粘贴图中文字", systemImage: "text.viewfinder")
                        } primaryAction: {
                            model.pasteImageText(id: detail.summary.id, fromDetail: true)
                        }
                        .buttonStyle(ToolbarTabStyle(selected: true)).fixedSize()
                        .disabled(model.settings.hideContents).help("识别图片中的文字并粘贴，按住 ⌥ 仅复制")
                    }
                    // 详情内可一键切入同卡原位编辑；混合记录仍保留原有文字转换入口，by AI.Coding。
                    if [ClipKind.text, .url].contains(detail.summary.kind), model.detailEditable {
                        Button { model.beginContentEdit(detail.summary.id) } label: { Label("编辑", systemImage: "square.and.pencil") }
                            .buttonStyle(ToolbarTabStyle(selected: true)).disabled(model.settings.hideContents).help("编辑内容 · ⌘E")
                    }
                    if detail.summary.kind != .image && (!hasOCR || detail.payload.plainText != nil) {
                        Button { model.showTransformMenu(ids: [detail.summary.id]) } label: { Label("转换", systemImage: "wand.and.stars") }
                            .buttonStyle(ToolbarTabStyle(selected: true)).disabled(detail.payload.plainText == nil)
                            .help(model.settings.defaultAction.historyTransformTitle + " · ⌘T")
                            .accessibilityLabel(model.settings.defaultAction.historyTransformTitle)
                    }
                    // 默认输出格式为主按钮，放在最右侧，与面板 Return 的默认结果一致，by AI.Coding。
                    if model.settings.defaultFormat == .plainText { copyButton("原格式复制", .original, enabled: true); copyButton("纯文本复制", .plainText, enabled: detail.payload.plainText != nil) }
                    else { copyButton("纯文本复制", .plainText, enabled: detail.payload.plainText != nil); copyButton("原格式复制", .original, enabled: true) }
                }
            } else if model.detailLoading { ProgressView("正在读取完整内容…").frame(maxWidth: .infinity).frame(height: 220) }
            else { ContentUnavailableView("内容已变化", systemImage: "doc.text.magnifyingglass", description: Text("请选择仍存在的历史条目。")).frame(height: 220) }
        }.padding(usesTextLayout ? ClipContentLayout.padding : 20)
            .frame(width: ClipContentLayout.size.width, height: usesTextLayout ? ClipContentLayout.size.height : nil, alignment: .topLeading)
            .presentationBackground(Color(nsColor: .windowBackgroundColor))
    }
    /// 主按钮沿用面板蓝色胶囊，次按钮沿用工具栏标签胶囊，by AI.Coding。
    @ViewBuilder private func copyButton(_ title: String, _ format: OutputFormat, enabled: Bool) -> some View {
        if model.settings.defaultFormat == format {
            Button { model.perform(format, action: .copy) } label: {
                Text(title).font(.system(size: LCStyle.FontSize.body, weight: .semibold)).foregroundStyle(.white).padding(.horizontal, 14).frame(height: 28)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: LCStyle.Radius.control)).contentShape(Capsule())
            }.buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.45)
        } else { Button(title) { model.perform(format, action: .copy) }.buttonStyle(ToolbarTabStyle(selected: true)).disabled(!enabled) }
    }
}
// 使用缺失项目的序号匹配已保存副本，大小未知不参与判定，by AI.Coding。
enum FileAvailabilityLabel {
    static func card(unavailable: Set<Int>, savedCopies: Set<Int>, allFolders: Bool) -> String? {
        guard !unavailable.isEmpty else { return allFolders ? "文件夹" : nil }
        let recoverable = unavailable.intersection(savedCopies)
        if recoverable == unavailable { return "原件不可用 · 可复制历史副本" }
        if !recoverable.isEmpty { return "原件不可用 · 部分文件有副本" }
        return "文件已移动、删除或无法访问"
    }

    /// 汇总详情未展开的项目，副本数量只计原件缺失的文件，by AI.Coding。
    static func remaining(total: Int, unavailable: Set<Int>, savedCopies: Set<Int>) -> String {
        let recoverable = unavailable.intersection(savedCopies).count
        return "另有 \(total) 个文件 · \(unavailable.count) 个原件不可用 · 其中 \(recoverable) 个有副本"
    }
}

/// 详情预览放入浅底圆角容器；文件显示图标、名称与所在文件夹，不把路径当代码高亮。面板详情与历史管理检查器共用，by AI.Coding。
struct ClipDetailPreview: View {
    let detail: ClipDetail
    let image: NSImage?
    let text: NSAttributedString?
    let highlight: SyntaxHighlight?
    let interactive: Bool
    /// 历史管理检查器用：占满可用高度，长文在区内滚动、图片按空间放大；面板不传，仍按 LC-F01 测高，by AI.Coding。
    var fills = false
    var onFilesLoaded: ((FileDetailStatus?) -> Void)? = nil
    @State private var files: FileDetailStatus?
    var body: some View {
        let urls = detail.summary.kind == .file ? detail.payload.fileURLs ?? [] : []
        let key = FileDetailStatus.Key(detail.summary, urls: urls)
        let current = files?.key == key ? files : nil
        if image != nil || !urls.isEmpty || text != nil {
            VStack(alignment: .leading, spacing: 10) {
                if let image {
                    LiveTextImage(image: image, interactive: interactive)
                        .aspectRatio(image.size.width > 0 && image.size.height > 0 ? image.size : CGSize(width: 1, height: 1), contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: text == nil ? (fills ? .infinity : 220) : (fills ? 240 : 150)).clipShape(RoundedRectangle(cornerRadius: 6))
                }
                ForEach(Array(urls.prefix(4).enumerated()), id: \.offset) { index, url in
                    HStack(spacing: 10) {
                        if let icon = current?.icons[index] {
                            Image(nsImage: icon).resizable().frame(width: 32, height: 32)
                        } else {
                            Image(systemName: "doc").font(.title2).foregroundStyle(.secondary).frame(width: 32, height: 32)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(url.lastPathComponent).font(.system(size: LCStyle.FontSize.body, weight: .medium)).lineLimit(1).truncationMode(.middle)
                            let missing = detail.savedFileCopyIndexes.contains(index) ? "原文件不存在 · 已保存副本" : "原文件不存在"
                            Text(current.map { $0.unavailable.contains(index) ? missing : url.deletingLastPathComponent().path } ?? "正在检查原文件…")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
                if urls.count > 4 {
                    let remaining = current.map { availability in
                        FileAvailabilityLabel.remaining(total: urls.count - 4,
                            unavailable: availability.unavailable.filter { $0 >= 4 }, savedCopies: detail.savedFileCopyIndexes)
                    }
                    Text(remaining ?? "另有 \(urls.count - 4) 个文件").font(.caption).foregroundStyle(.secondary)
                }
                if let text {
                    // LC-F01：高度计算只测量短文，长文直接使用滚动视口；传入预览的全文保持不变，by AI.Coding。
                    SyntaxDetailPreview(content: text, highlight: highlight, fills: fills)
                }
            }.padding(10).frame(maxWidth: .infinity, maxHeight: fills ? .infinity : nil, alignment: .topLeading)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.06)))
                .task(id: key) {
                    guard !urls.isEmpty else { files = nil; return }
                    let result = await FileDetailStatus.load(key)
                    guard !Task.isCancelled else { return }
                    files = result
                    onFilesLoaded?(result)
                }
        }
    }
}
/// 正文优先：大小/复制/格式默认折叠；影响结果的说明仍在下方就地可见。面板详情与历史管理检查器共用，by AI.Coding。
struct ClipRecordInfo: View {
    let detail: ClipDetail
    var body: some View {
        DisclosureGroup("记录信息") {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                row("大小", "\(detail.payload.items.count) 项 · \(HistoryViewModel.bytes(detail.payload.byteCount))")
                row("复制", "\(detail.summary.copyCount) 次 · 最近 \(Self.time(detail.summary.lastCopiedAt))")
                row("格式", Self.formats(detail))
            }.padding(.top, 4)
        }.font(.caption)
        Self.Notes(detail: detail)
    }
    static func time(_ instant: Instant) -> String { Date(timeIntervalSince1970: Double(instant) / 1000).formatted(date: .abbreviated, time: .shortened) }
    static func formats(_ detail: ClipDetail) -> String { detail.payload.items.flatMap { $0.representations.map(\.type) }.sorted().joined(separator: ", ") }
    /// 历史管理来源行：来源 · 复制次数 · 最近时间 · 大小常显，格式放悬停提示。
    static func line(_ detail: ClipDetail) -> String {
        "\(HistoryView.sourceName(detail.summary.source)) · 复制 \(detail.summary.copyCount) 次 · 最近 \(time(detail.summary.lastCopiedAt)) · \(HistoryViewModel.bytes(detail.payload.byteCount))"
    }
    struct SourceLine: View {
        let detail: ClipDetail
        var body: some View {
            Text(ClipRecordInfo.line(detail)).font(.caption).foregroundStyle(Color(nsColor: .labelColor)).lineLimit(2)
                .help("\(HistoryView.sourceDescription(detail.summary.source))\n\(detail.payload.items.count) 项 · 格式：\(ClipRecordInfo.formats(detail))")
        }
    }
    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
        }
    }
    /// 影响结果的说明：面板在折叠项下方、历史管理在来源行下方直接显示。
    struct Notes: View {
        let detail: ClipDetail
        var body: some View {
            let copies = detail.savedFileCopyIndexes.count
            let recovery = detail.payload.items.count == 1 ? "「原格式复制」、另存或拖到访达" : "「原格式复制」或拖到访达"
            let fileNote = copies == 0 ? "历史保存的是文件引用。原件不可用时，请找到原文件后重新复制。"
                : "历史已保存 \(copies) 个文件副本。原件不可用时，可用\(recovery)取回已保存的文件。"
            let finderNote = "访达中双击会复制副本到当前文件夹，同名冲突会停止，不覆盖已有文件。"
            let notes = (detail.summary.kind == .file ? [fileNote, finderNote] : [])
                + (detail.payload.items.contains(where: { !Set($0.declaredTypes).subtracting(SupportedType.all).isEmpty }) ? ["仅保留支持格式，附加私有格式未保存"] : [])
            if !notes.isEmpty {
                // 恢复说明影响实际交付，用系统正文色保持小字可读性，视觉层级由字号区分。
                Label(notes.joined(separator: "\n"), systemImage: "info.circle").font(.caption)
                    .foregroundStyle(Color(nsColor: .labelColor)).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
// 筛选按来源/日期/分类分组，与设置同一原生分组表单样式，by AI.Coding。
struct FilterEditor: View {
    @ObservedObject var model: HistoryViewModel
    @State private var contentHeight: CGFloat = 320
    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("来源") {
                    Picker("来源", selection: Binding(get: { model.sourceFilter ?? "*" }, set: { model.sourceFilter = $0 == "*" ? nil : $0 })) {
                        Text("全部来源").tag("*")
                        ForEach(Array(model.sourceSuggestions.enumerated()), id: \.offset) { _, source in Text(source.name).tag(source.bundleID ?? "") }
                    }
                }
                Section {
                    Toggle("限定复制日期", isOn: $model.dateFilterEnabled)
                    Group {
                        DatePicker("从", selection: $model.dateFrom, displayedComponents: .date)
                        DatePicker("至", selection: $model.dateUntil, displayedComponents: .date)
                    }.disabled(!model.dateFilterEnabled)
                } header: { Text("日期") } footer: {
                    Text("日期按本机日历；类型与自定义分类互斥，来源和日期作用于当前范围。").settingsFootnote()
                }
                if !model.categories.isEmpty {
                    Section("分类") {
                        ForEach(model.categories) { category in Toggle(category.name, isOn: Binding(get: { model.activeCategories.contains(category.id) }, set: { included in var values = model.activeCategories; if included { values.insert(category.id) } else { values.remove(category.id) }; model.selectCategories(values) })) }
                    }
                }
            }.formStyle(.grouped)
                // 使用真实表单高度；大量分类保留滚动条，不挤压底部按钮，by AI.Coding。
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, height in
                    if height > 0 { contentHeight = height }
                }
                .scrollIndicators(.visible)
                .frame(height: min(460, max(contentHeight, model.categories.isEmpty ? 300 : 320 + CGFloat(model.categories.count) * 36)))
            Divider()
            HStack { Button("清除筛选") { model.clearHistoryFilters() }; Spacer(); Button("完成") { model.showingFilters = false; model.focusResults?() } }
                .padding(.horizontal, 20).padding(.vertical, 12)
        }.frame(width: 360)
    }
}

/// 工具栏标签统一样式：选中为浅色胶囊，未选中次要色并带悬停反馈，by AI.Coding。
struct ToolbarTabStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View { TabBody(configuration: configuration, selected: selected) }
    struct TabBody: View {
        let configuration: Configuration
        let selected: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        var body: some View {
            configuration.label
                .font(.system(size: LCStyle.FontSize.body, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .padding(.horizontal, 8).frame(height: 28)
                .background(Color.primary.opacity(selected ? 0.09 : configuration.isPressed ? 0.08 : hovering ? 0.05 : 0), in: Capsule())
                .contentShape(Capsule())
                .onHover { hovering = $0 }
                .opacity(isEnabled ? 1 : 0.45)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        }
    }
}
/// 卡片槽位按钮：默认次要灰，单按钮悬停/按下才显示强调色与浅底；已收藏常驻橙色，by AI.Coding。
private struct CardSlotStyle: ButtonStyle {
    let active: Color?
    func makeBody(configuration: Configuration) -> some View { SlotBody(configuration: configuration, active: active) }
    struct SlotBody: View {
        let configuration: Configuration
        let active: Color?
        @State private var hovering = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        var body: some View {
            configuration.label
                .foregroundStyle(active ?? (hovering || configuration.isPressed ? Color.accentColor : Color.secondary))
                .background(Color.primary.opacity(configuration.isPressed ? 0.10 : hovering ? 0.06 : 0), in: RoundedRectangle(cornerRadius: LCStyle.Radius.control, style: .continuous))
                .onHover { hovering = $0 }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        }
    }
}
/// 工具栏图标按钮：无圆圈SF Symbols、14pt次要色、统一28pt命中区与悬停底色，by AI.Coding。
/// 操作图标保留 SF Symbols 的原生光学比例，统一字号、字重与布局框，by AI.Coding。
private struct HistoryActionSymbol: View {
    let symbol: String
    var size: CGFloat = LCStyle.FontSize.title
    /// 不将符号拉伸填满方框，避免关闭图标偏大、更多图标的圆点偏小，by AI.Coding。
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: .medium)).imageScale(.medium)
            .symbolRenderingMode(.monochrome)
            .frame(width: size, height: size)
    }
}
struct HistoryToolbarMoreIcon: View {
    var body: some View {
        HistoryActionSymbol(symbol: "ellipsis").foregroundStyle(.secondary).frame(width: 28, height: 28).contentShape(Circle())
    }
}
struct ToolbarIconButton: View {
    let symbol: String
    /// 细长符号可单独校正视觉尺寸，点击区域仍保持 28pt，by AI.Coding。
    var iconSize: CGFloat = LCStyle.FontSize.title
    var tint: Color? = nil
    let help: String
    /// 朗读名称默认去掉提示中的“ · 快捷键”部分，by AI.Coding。
    var label: String? = nil
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Button(action: action) {
            HistoryActionSymbol(symbol: symbol, size: iconSize)
                .foregroundStyle(tint ?? Color.secondary)
                .frame(width: 28, height: 28)
                // 选中态（置顶等）用强调色底，未选中只在悬停时显示浅底，by AI.Coding。
                .background((tint ?? Color.primary).opacity(tint != nil ? 0.15 : hovering ? 0.07 : 0), in: Circle())
                .contentShape(Circle())
        }.buttonStyle(.plain).help(help).accessibilityLabel(label ?? help.components(separatedBy: " · ")[0])
            .onHover { hovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
    }
}
/// 卡片识别徽标：沿用快捷键标签的小胶囊样式，颜色附色块，by AI.Coding。
private struct DetectionBadge: View {
    let detection: ContentInspector.Detection
    let foreground: Color
    var body: some View {
        HStack(spacing: 3) {
            if case .color(let value) = detection {
                Circle().fill(Color(.sRGB, red: Double(value.red) / 255, green: Double(value.green) / 255, blue: Double(value.blue) / 255, opacity: value.alpha))
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.6), lineWidth: 0.5)).frame(width: 9, height: 9)
            }
            Text(detection.badge).font(.system(size: LCStyle.FontSize.caption, weight: .medium, design: .monospaced)).lineLimit(1)
        }.foregroundStyle(foreground).padding(.horizontal, 4).padding(.vertical, 1).fixedSize()
            .background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: LCStyle.Radius.control))
            .help(detection.kindName + "：" + detection.badge)
    }
}
/// 详情"识别结果"：类型、明细与可直接执行的转换；操作走转换后粘贴管线，by AI.Coding。
private struct InspectionSection: View {
    @ObservedObject var model: HistoryViewModel
    let detail: ClipDetail
    let inspection: ContentInspector.Inspection
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("识别为 " + inspection.kind).font(.caption.weight(.semibold))
                if let note = inspection.note { Text(note).font(.caption2).foregroundStyle(.orange) }
                Spacer(minLength: 4)
                if let color = inspection.color {
                    RoundedRectangle(cornerRadius: 4).fill(Color(.sRGB, red: Double(color.red) / 255, green: Double(color.green) / 255, blue: Double(color.blue) / 255, opacity: color.alpha))
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.2))).frame(width: 44, height: 22).accessibilityHidden(true)
                }
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                ForEach(Array(inspection.rows.enumerated()), id: \.offset) { _, row in
                    // 多行JSON占满两列、标题在上，避免无基线内容把标签挤到下方。
                    if row.block {
                        GridRow {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.label).foregroundStyle(.secondary)
                                // 跨列文字按完整自然高度排版，避免Grid将JSON压成首行，by AI.Coding。
                                Text(row.value).font(.system(size: LCStyle.FontSize.meta, design: .monospaced)).lineLimit(14)
                                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }.gridCellColumns(2)
                        }
                    } else {
                        GridRow {
                            Text(row.label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                            Text(row.value).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                        }
                    }
                }
            }.font(.caption)
            if !inspection.actions.isEmpty {
                HStack(spacing: 6) {
                    ForEach(inspection.actions, id: \.title) { action in
                        Button(action.title) { model.perform(.plainText, transform: action.transform, ids: [detail.summary.id]) }.buttonStyle(ToolbarTabStyle(selected: true))
                    }
                }
            }
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }
}
/// 详情图片支持实况文本：框选文字、⌘C复制与系统数据检测；只在详情显示时分析，移除视图即取消，by AI.Coding。
struct LiveTextImage: NSViewRepresentable {
    let image: NSImage
    let interactive: Bool
    final class Coordinator { var overlay: ImageAnalysisOverlayView?; var task: Task<Void, Never>?; var analyzed: NSImage? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        // 尺寸交给SwiftUI按比例布局，不让原图固有尺寸撑大详情。
        for orientation in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
            view.setContentCompressionResistancePriority(.defaultLow, for: orientation); view.setContentHuggingPriority(.defaultLow, for: orientation)
        }
        if ImageAnalyzer.isSupported {
            let overlay = ImageAnalysisOverlayView()
            overlay.trackingImageView = view; overlay.preferredInteractionTypes = .automatic
            overlay.autoresizingMask = [.width, .height]; overlay.frame = view.bounds
            view.addSubview(overlay); context.coordinator.overlay = overlay
        }
        update(view, context.coordinator)
        return view
    }
    func updateNSView(_ view: NSImageView, context: Context) { update(view, context.coordinator) }
    static func dismantleNSView(_ view: NSImageView, coordinator: Coordinator) {
        coordinator.task?.cancel()
        coordinator.task = nil
        coordinator.analyzed = nil
        coordinator.overlay?.analysis = nil
        coordinator.overlay?.trackingImageView = nil
        coordinator.overlay?.removeFromSuperview()
        coordinator.overlay = nil
        view.image = nil
    }
    private func update(_ view: NSImageView, _ coordinator: Coordinator) {
        if view.image !== image { view.image = image }
        guard let overlay = coordinator.overlay else { return }
        overlay.isHidden = !interactive
        guard interactive, coordinator.analyzed !== image else { return }
        coordinator.task?.cancel(); coordinator.analyzed = image; overlay.analysis = nil
        let image = self.image
        coordinator.task = Task { @MainActor [weak overlay] in
            var configuration = ImageAnalyzer.Configuration([.text, .machineReadableCode])
            configuration.locales = ["zh-Hans", "zh-Hant", "en-US"]
            guard let analysis = try? await ImageAnalyzer().analyze(image, orientation: .up, configuration: configuration), !Task.isCancelled else { return }
            overlay?.analysis = analysis
        }
    }
}

/// 面板确认的呈现器：模型只持有确认状态与答案，子窗位置由当前窗口内的触发元素决定，by AI.Coding。
@MainActor struct PanelConfirmationPresenter: NSViewRepresentable {
    @ObservedObject var model: HistoryViewModel
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> ClipContentEditorPopover.AnchorView { .init() }
    func updateNSView(_ view: ClipContentEditorPopover.AnchorView, context: Context) { context.coordinator.sync(model: model, view: view) }
    static func dismantleNSView(_ view: ClipContentEditorPopover.AnchorView, coordinator: Coordinator) { coordinator.sync(model: nil, view: view) }

    /// “更多”菜单等SwiftUI按钮没有NSView身份，挂此不可点标记供气泡定位，by AI.Coding。
    struct Marker: NSViewRepresentable {
        final class View: NSView { override func hitTest(_ point: NSPoint) -> NSView? { nil } }
        func makeNSView(context: Context) -> View { .init() }
        func updateNSView(_ view: View, context: Context) {}
    }

    /// 分类操作指向分类标签，清空历史指向“更多”按钮；记录操作优先指向鼠标下（右键）的目标卡片，其次所选卡片，找不到可见元素时居中。
    static func anchor(for operation: HistoryChange, selected: ClipID?, in window: NSWindow) -> NSView? {
        func card(_ ids: [ClipID]) -> NSView? {
            let targets = Set(ids), mouse = NSEvent.mouseLocation
            let cards = HistoryDragBridge.DragView.views(in: window).filter { targets.contains($0.id) }
            return cards.first { SurfaceConfirmation.screenRect(of: $0)?.contains(mouse) == true }
                ?? cards.first { $0.id == selected } ?? cards.first { $0.id == ids.first }
        }
        func find(_ view: NSView, _ match: (NSView) -> Bool) -> NSView? {
            if match(view) { return view }
            for child in view.subviews { if let found = find(child, match) { return found } }
            return nil
        }
        switch operation {
        case .deleteCategory(let id): return window.contentView.flatMap { find($0) { ($0 as? CategoryDropTarget.CategoryButton)?.category?.id == id } }
        case .clearOrdinary: return window.contentView.flatMap { find($0) { $0 is Marker.View } }
        case .favorite(let id, _): return card([id])
        case .favorites(let ids, _), .delete(let ids), .category(let ids, _, _): return card(ids)
        case .retention, .quota: return nil
        }
    }

    @MainActor final class Coordinator {
        private var confirmation: SurfaceConfirmation?
        private var shown: UUID?
        /// 确认标识变化时先登记新标识再撤下旧气泡，旧气泡的取消不会回答新确认。
        func sync(model: HistoryViewModel?, view: NSView) {
            let copy = model?.panelConfirmation
            guard copy?.id != shown else { return }
            shown = copy?.id
            let previous = confirmation; confirmation = nil
            previous?.cancelImmediately()
            guard let model, let copy else { return }
            // 无法呈现时立即取消，不让看不见的确认挂起并接收Return。
            guard let window = view.window, window.isVisible else {
                Task { [weak self, weak model] in if self?.shown == copy.id { model?.answerPanelConfirmation(false) } }
                return
            }
            let confirmation = SurfaceConfirmation(change: copy)
            self.confirmation = confirmation
            Task { [weak self, weak model] in
                // 呈现前已被撤销或替换则不再弹出孤立气泡。
                guard self?.shown == copy.id else { return }
                let anchor = PanelConfirmationPresenter.anchor(for: copy.operation, selected: model?.selectedID, in: window)
                let choice = await confirmation.present(for: window, anchor: anchor)
                guard let self, self.shown == copy.id else { return }
                self.confirmation = nil
                model?.answerPanelConfirmation(choice == .save)
            }
        }
    }
}
