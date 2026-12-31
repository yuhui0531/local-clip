// 历史管理三栏：侧栏范围、分页表格、检查器；只复制不直接粘贴，by AI.Coding。
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import LocalClipCore

struct HistoryManagerView: View {
    @ObservedObject var model: HistoryManagerModel
    @ObservedObject var history: HistoryViewModel
    @State private var inspectorShown = true
    var body: some View {
        // 原生分栏会保留上一次的实际宽度。先按可见窗口约束两侧，再交给分栏处理拖动，by AI.Coding。
        GeometryReader { geometry in
            let space = geometry.size.width - HistoryManagerWindow.tableMinWidth - HistoryManagerWindow.dividerAllowance
            let sidebarMax = max(HistoryManagerWindow.sidebarMinWidth, min(280, space - HistoryManagerWindow.inspectorMinWidth))
            let sidebarIdeal = min(sidebarMax, HistoryManagerWindow.sidebarIdealWidth)
            let inspectorMax = max(HistoryManagerWindow.inspectorMinWidth, min(640, space - sidebarIdeal))
            columns(sidebarIdeal: sidebarIdeal, sidebarMax: sidebarMax, inspectorMax: inspectorMax)
        }
    }
    /// 同一窗口缩放时沿用选择、列表和编辑状态。
    private func columns(sidebarIdeal: CGFloat, sidebarMax: CGFloat, inspectorMax: CGFloat) -> some View {
        NavigationSplitView {
            ManagerSidebar(model: model, history: history)
                .navigationSplitViewColumnWidth(min: HistoryManagerWindow.sidebarMinWidth, ideal: sidebarIdeal, max: sidebarMax)
        } detail: {
            VStack(spacing: 0) {
                if model.selectingAll || model.selection.count > 1 || model.allMatching != nil { ManagerBatchBar(model: model, history: history) }
                else { ManagerFilterBar(model: model) }
                Divider()
                // 表格区至少放下全部列（含列间距），窗口变窄时先压侧栏和检查器，by AI.Coding。
                if history.canDisplayContents {
                    ManagerTable(model: model, history: history).frame(minWidth: HistoryManagerWindow.tableMinWidth)
                } else { Spacer() }
                Divider()
                ManagerPager(model: model)
            }
            .inspector(isPresented: $inspectorShown) {
                // 检查器不向窗口报最小尺寸：文件说明纵向固定，测最小尺寸时按极窄宽度排版会高过窗口，整页被居中上移、侧栏钻到标题栏下，by AI.Coding。
                Group {
                    if history.canDisplayContents { ManagerInspector(model: model, history: history) }
                    else { Color.clear }
                }
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
                    .inspectorColumnWidth(min: HistoryManagerWindow.inspectorMinWidth,
                                          ideal: min(HistoryManagerWindow.inspectorIdealWidth, inspectorMax), max: inspectorMax)
            }
        }
        .searchable(text: $model.literal, placement: .toolbar, prompt: "搜索历史")
        .navigationTitle("历史管理")
        .navigationSubtitle("\(model.total) 条记录")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { inspectorShown.toggle() } label: { Label("检查器", systemImage: "sidebar.trailing") }.help("显示或隐藏检查器")
            }
        }
        // 隐藏时移除表格与检查器正文，侧栏保留分类草稿但不接受键盘和辅助功能焦点。
        .disabled(!history.canDisplayContents)
        .accessibilityHidden(!history.canDisplayContents)
        .overlay {
            if !history.canDisplayContents {
                ContentUnavailableView("内容已隐藏", systemImage: "eye.slash", description: Text("在历史面板“更多”中选择“显示内容”后可管理历史。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity).background(.background)
            }
        }
        // 提示条在隐藏遮罩之上，撤销入口始终可见，by AI.Coding。
        .overlay(alignment: .bottom) { ManagerToast(model: model) }
        // 内容隐藏时附页收起而草稿保留；只有内容可见时的关闭才放弃草稿，by AI.Coding。
        .sheet(isPresented: Binding(get: { model.editorPresented }, set: { if !$0, history.canDisplayContents { model.discardEdit() } })) {
            if let editor = model.editor {
                ClipContentEditor(state: editor, save: model.saveEdit, cancel: model.cancelEdit, discard: model.discardEdit)
                    .padding(ClipContentLayout.padding)
                    .frame(width: ClipContentLayout.size.width, height: ClipContentLayout.size.height)
                    .interactiveDismissDisabled()
                    .onExitCommand { if editor.confirmingDiscard { editor.confirmingDiscard = false } else { model.cancelEdit() } }
            }
        }
        .onAppear { model.start() }
    }
}

// MARK: 侧栏
private struct ManagerSidebar: View {
    @ObservedObject var model: HistoryManagerModel
    @ObservedObject var history: HistoryViewModel
    @State private var dropTarget: String?
    var body: some View {
        List(selection: Binding(get: { model.scope }, set: { if let value = $0 { model.scope = value } })) {
            Section("资料库") {
                Label("全部历史", systemImage: "tray.full").tag(HistoryManagerModel.Scope.all)
                Label("收藏", systemImage: "star").tag(HistoryManagerModel.Scope.favorites)
            }
            Section("类型") {
                ForEach(ClipKind.allCases, id: \.self) { kind in
                    Label(HistoryView.kindName(kind), systemImage: HistoryView.kindSymbol(kind)).tag(HistoryManagerModel.Scope.kind(kind))
                }
            }
            Section {
                ForEach(history.categories) { category in
                    let tint = Color(nsColor: RichContent.colorValue(category.colorHex))
                    Label { Text(category.name) } icon: { CategoryDot(category: category, size: 9) }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        .help("单击切换分类，双击重命名")
                        .accessibilityAction(named: Text("重命名")) { model.beginCategoryRename(category) }
                        .popover(isPresented: Binding(get: { model.categoryEditorShown && model.categoryBeingEdited?.id == category.id }, set: { if !$0, model.categoryBeingEdited?.id == category.id { model.categoryEditorShown = false } }), arrowEdge: .trailing) {
                            CategoryEditor(creating: false, name: $model.categoryName, color: $model.categoryColor,
                                           error: model.categoryError, saving: model.savingCategory,
                                           cancel: model.cancelCategoryRename, save: { Task { await model.saveCategoryRename() } })
                        }
                        // 拖入只加入分类，不切换浏览范围；悬停时按分类色高亮，与面板分类标签一致，by AI.Coding。
                        .background { if dropTarget == category.id { RoundedRectangle(cornerRadius: 5).fill(tint.opacity(0.18)).strokeBorder(tint, lineWidth: 1.5).padding(-3) } }
                        .dropDestination(for: ManagerDragToken.self) { items, _ in model.drop(items.map(\.value), into: category.id) }
                            isTargeted: { if $0 { dropTarget = category.id } else if dropTarget == category.id { dropTarget = nil } }
                        .tag(HistoryManagerModel.Scope.category(category.id))
                }
            } header: {
                HStack {
                    Text("分类"); Spacer()
                    NewCategoryButton(model: model)
                }
            }
        }
        .listStyle(.sidebar)
        // 行内点按手势会截走List的单击选择；双击与右键改用List原生入口，单击始终切换范围，by AI.Coding。
        .contextMenu(forSelectionType: HistoryManagerModel.Scope.self) { scopes in
            if case .category(let id) = scopes.first, let category = history.categories.first(where: { $0.id == id }) {
                Button("重命名…") { model.beginCategoryRename(category) }
                Button("删除分类…", role: .destructive) { model.deleteCategory(id) }
            }
        } primaryAction: { scopes in
            if case .category(let id) = scopes.first, let category = history.categories.first(where: { $0.id == id }) { model.beginCategoryRename(category) }
        }
        // 分类被删除（本窗口或底栏）后不停留在已不存在的范围，by AI.Coding。
        .onChange(of: history.categories) { _, categories in
            if case .category(let id) = model.scope, !categories.contains(where: { $0.id == id }) { model.scope = .all }
            // 正在改名的分类被删后释放草稿，否则其他分类的改名入口会被卡住。
            if let editing = model.categoryBeingEdited, !categories.contains(where: { $0.id == editing.id }) { model.cancelCategoryRename() }
        }
    }
}
/// 新建分类沿用面板的分类编辑弹窗：弹窗自带焦点与取消，不在侧栏列表里嵌输入框，by AI.Coding。
private struct NewCategoryButton: View {
    @ObservedObject var model: HistoryManagerModel
    var body: some View {
        Button(action: model.beginNewCategory) { Image(systemName: "plus") }
            .buttonStyle(.borderless).help("新建分类").accessibilityLabel("新建分类")
            .popover(isPresented: $model.newCategory.shown, arrowEdge: .trailing) {
                CategoryEditor(creating: true, name: $model.newCategory.name, color: $model.newCategory.color,
                               error: model.newCategory.error, saving: model.newCategory.saving,
                               cancel: model.cancelNewCategory, save: { Task { await model.saveNewCategory() } })
            }
    }
}

// MARK: 筛选与批量
private struct ManagerFilterBar: View {
    @ObservedObject var model: HistoryManagerModel
    /// 筛选栏宽度计入表格区最小宽度：来源菜单限宽可压缩，清除筛选用图标，筛选前后布局不跳变，by AI.Coding。
    var body: some View {
        HStack(spacing: 6) {
            PageCheckbox(model: model)
            Picker("时间", selection: $model.time) { ForEach(HistoryManagerModel.TimeRange.allCases) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).controlSize(.small).labelsHidden().fixedSize()
            // 来源名来自用户数据，长应用名不能撑宽窗口。
            Picker("来源", selection: $model.source) {
                Text("全部来源").tag(String?.none)
                ForEach(Array(model.sources.enumerated()), id: \.offset) { _, source in Text(source.name).tag(String?.some(source.bundleID ?? "")) }
            }.labelsHidden().controlSize(.small).frame(minWidth: 90, maxWidth: 140)
            Picker("排序", selection: $model.sort) { ForEach(HistorySortOrder.allCases, id: \.self) { Text($0.title).tag($0) } }
                .labelsHidden().controlSize(.small).fixedSize()
            if model.hasFilters {
                Button(action: model.clearFilters) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless).foregroundStyle(.secondary).help("清除筛选").accessibilityLabel("清除筛选")
            }
            Spacer(minLength: 0)
        }.padding(.horizontal, 12).frame(height: 40)
    }
}
private struct ManagerBatchBar: View {
    @ObservedObject var model: HistoryManagerModel
    @ObservedObject var history: HistoryViewModel
    var body: some View {
        let ids = model.targetIDs, all = model.selectAllID
        HStack(spacing: 10) {
            PageCheckbox(model: model)
            Text("已选择 \(ids.count) 条").font(.system(size: LCStyle.FontSize.body, weight: .semibold))
            if model.selectingAll { ProgressView().controlSize(.small); Text("正在选择全部 \(model.total) 条…").foregroundStyle(.secondary) }
            else if model.allMatching == nil, model.total > ids.count {
                Button("选择全部 \(model.total) 条", action: model.selectAllMatching).buttonStyle(.link).disabled(model.membershipsFailed)
            }
            Spacer()
            // 收集完成前目标集合未定，写入按钮禁用，只保留取消，by AI.Coding。
            Group {
                Button(model.favoriteActionTitle(ids)) { model.setFavorite(ids, !model.allFavorite(ids), selectAll: all) }
                Menu("分类…") { CategoryItems(model: model, history: history, ids: ids, selectAll: all) }.fixedSize().disabled(model.membershipsFailed)
                Button(model.selectionDeleteTitle(ids, selectAll: all), role: .destructive) { model.delete(ids, selectAll: all) }
            }.disabled(model.selectingAll)
            Button("取消", action: model.clearSelection)
        }.padding(.horizontal, 12).frame(height: 40).background(Color.accentColor.opacity(0.08))
    }
}
/// 表头只能放文字，“选择本页全部”放在表格上方条的首位，与行勾选框对齐，by AI.Coding。
private struct PageCheckbox: View {
    @ObservedObject var model: HistoryManagerModel
    var body: some View {
        Toggle("选择本页全部", isOn: Binding(get: { model.pageChecked }, set: { model.setPageChecked($0) }))
            .toggleStyle(.checkbox).labelsHidden().help("选择本页全部").accessibilityLabel("选择本页全部")
            .disabled(model.rows.isEmpty || model.selectingAll)
    }
}
/// 菜单显示全部、部分或未加入，部分已加入时只补齐缺少的记录。
private struct CategoryItems: View {
    @ObservedObject var model: HistoryManagerModel
    @ObservedObject var history: HistoryViewModel
    let ids: [ClipID]
    var selectAll: UUID?
    var body: some View {
        ForEach(history.categories) { category in
            let count = model.categoryMembershipCount(ids, categoryID: category.id)
            let included = !ids.isEmpty && count == ids.count
            Button { model.setCategory(ids, category.id, !included, selectAll: selectAll) } label: {
                if included { Label(category.name, systemImage: "checkmark") }
                else if count > 0 { Label("\(category.name) · 已加入 \(count)/\(ids.count) 条", systemImage: "minus") }
                else { Text(category.name) }
            }.disabled(model.membershipsFailed)
        }
        if history.categories.isEmpty { Text("尚无分类，可在侧栏新建").foregroundStyle(.secondary) }
    }
}

// MARK: 表格
private struct ManagerTable: View {
    @ObservedObject var model: HistoryManagerModel
    @ObservedObject var history: HistoryViewModel
    @State private var hovered: ClipID?
    var body: some View {
        VStack(spacing: 0) {
            // 有内容时的刷新失败不能静默：保留旧内容并给出重试，by AI.Coding。
            if model.failed, !model.rows.isEmpty {
                HStack {
                    Label(model.membershipsFailed ? "分类读取失败，显示的是上次结果" : "刷新失败，显示的是上次结果",
                          systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    Spacer()
                    Button("重试", action: model.retry)
                }.padding(.horizontal, 12).padding(.vertical, 6).background(Color.red.opacity(0.08))
            }
            table
        }
    }
    private var table: some View {
        Table(of: ClipSummary.self, selection: Binding(get: { model.selection }, set: { model.tableSelected($0, checkboxClick: Self.checkboxDoubleClick()) }), sortOrder: $model.tableSortOrder) {
            TableColumn("") { row in
                Toggle("", isOn: Binding(get: { model.isChecked(row.id) }, set: { model.setChecked(row.id, $0) }))
                    .toggleStyle(.checkbox).labelsHidden().accessibilityLabel("选择\(HistoryView.displayTitle(row))")
            }.width(min: 22, ideal: 22, max: 22)
            // 名称是唯一伸缩列；类型图标并入名称，其余列窄而锁定。理想宽度之和不超过默认窗口（1180，检查器400）下的表格宽度，首次打开不溢出，by AI.Coding。
            TableColumn("名称") { row in
                NameCell(row: row, showsContent: history.canDisplayContents, history: history,
                         onTable: model.revealAnchor == nil ? nil : model.scrollToRevealAnchor)
            }
                .width(min: 180, ideal: 180)
            TableColumn("分类") { row in CategoryCell(categories: history.categories.filter { (model.memberships[row.id] ?? []).contains($0.id) }) }
                .width(min: 88, ideal: 88, max: 88)
            // 来源只显示应用图标，名称放悬停提示和读屏标签；图标走 SourceApplicationObserver 缓存，与历史卡片头部一致，by AI.Coding。
            TableColumn("来源") { row in
                Group {
                    if let icon = row.source.bundleID.flatMap(SourceApplicationObserver.icon(for:)) {
                        Image(nsImage: icon).resizable().interpolation(.high).frame(width: 20, height: 20)
                    } else {
                        Image(systemName: "questionmark.app.dashed").foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity).help(row.source.name).accessibilityLabel(row.source.name)
            }.width(min: 40, ideal: 40, max: 40)
            TableColumn("最近复制", value: \.lastCopiedAt) { row in
                CopyAge(copiedAt: row.lastCopiedAt).foregroundStyle(.secondary)
                    .help(Date(timeIntervalSince1970: Double(row.lastCopiedAt) / 1000).formatted(date: .abbreviated, time: .standard))
            }.width(min: 84, ideal: 84, max: 84)
            TableColumn("") { row in
                let visible = hovered == row.id || model.selection.contains(row.id)
                HStack(spacing: 6) {
                    Button { model.beginEdit(row.id) } label: { Image(systemName: "pencil") }.help("编辑 · ⌘E").accessibilityLabel("编辑")
                        .disabled(![ClipKind.text, .url].contains(row.kind))
                    Button { model.deleteRow(row.id) } label: { Image(systemName: "trash") }
                        .help(HistoryManagerModel.deleteRowTitle).accessibilityLabel(HistoryManagerModel.deleteRowTitle)
                }.buttonStyle(.borderless).opacity(visible ? 1 : 0)
                    .onHover { if $0 { hovered = row.id } else if hovered == row.id { hovered = nil } }
            }.width(min: 48, ideal: 48, max: 48)
        } rows: {
            // 行可拖到侧栏分类；载荷只是本窗口令牌，目标在拖动开始时按选择解析，by AI.Coding。
            ForEach(model.rows) { row in TableRow(row).draggable(ManagerDragToken(value: model.dragToken(for: row.id))) }
        }
        // SwiftUI 选择更新与单元格滚动重建必须共用同一行高，否则会在默认 24pt 和标记设置的 56pt 之间切换。
        .environment(\.defaultMinListRowHeight, HistoryManagerRowLayout.rowHeight)
        // 不设双击动作：双击会让间隔内连点两行勾选框被表格当成双击，改选该行并弹出编辑；编辑走 ⌘E、铅笔与右键，by AI.Coding。
        .contextMenu(forSelectionType: ClipID.self) { ids in
            // 右键已选记录时作用于完整目标（含跨页全选），不静默降级为本页，by AI.Coding。
            let clicked = model.rows.map(\.id).filter(ids.contains)
            let selected = !clicked.isEmpty && Set(clicked).isSubset(of: model.selection)
            ManagerRowMenu(model: model, history: history, ids: selected ? model.targetIDs : clicked,
                           selectAll: selected ? model.selectAllID : nil, usesSelection: selected)
        }
        .overlay {
            if model.rows.isEmpty {
                if model.loading { ProgressView() }
                else if !model.queryProblems.isEmpty {
                    ContentUnavailableView("条件未生效", systemImage: "exclamationmark.magnifyingglass", description: Text(model.queryProblems.joined(separator: "\n")))
                }
                else if model.failed {
                    ContentUnavailableView {
                        Label(model.membershipsFailed ? "分类读取失败" : "读取失败", systemImage: "exclamationmark.triangle")
                    } actions: { Button("重试", action: model.retry) }
                }
                else if !model.literal.isEmpty || model.hasFilters || model.scope != .all { ContentUnavailableView.search }
                else { ContentUnavailableView("暂无历史", systemImage: "tray") }
            }
        }
    }
}
extension ManagerTable {
    /// 当前事件是落在勾选列（第0列）上的连击：表格据此改选整行，勾选框收不到这次点击，by AI.Coding。
    static func checkboxDoubleClick() -> Bool {
        guard let event = NSApp.currentEvent, [.leftMouseDown, .leftMouseUp].contains(event.type), event.clickCount > 1,
              let frame = event.window?.contentView?.superview, let hit = frame.hitTest(event.locationInWindow) else { return false }
        var view: NSView? = hit
        while let current = view, !(current is NSTableView) { view = current.superview }
        guard let table = view as? NSTableView else { return false }
        return table.column(at: table.convert(event.locationInWindow, from: nil)) == 0
    }
}
private struct NameCell: View {
    let row: ClipSummary
    let showsContent: Bool
    let history: HistoryViewModel
    let onTable: (@MainActor (NSTableView) -> Void)?
    @State private var loaded: (key: FileDetailStatus.Key, preview: RowPreview)?
    /// 单元格重用时立即隐藏上一条预览；同路径重采或副本更新都会改变版本。
    private var previewKey: FileDetailStatus.Key? {
        guard showsContent, [.file, .image, .mixed].contains(row.kind) else { return nil }
        return .init(row)
    }
    private var preview: RowPreview? { loaded?.key == previewKey ? loaded?.preview : nil }
    var body: some View {
        HStack(spacing: 8) {
            RowPreviewTile(row: row, preview: showsContent ? preview : nil)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if row.isFavorite { Image(systemName: "star.fill").foregroundStyle(.yellow).font(.caption) }
                    Text(title).lineLimit(1)
                }
                if showsContent, let snippet {
                    Text(snippet).font(preview?.text != nil ? .system(size: 11, design: .monospaced) : .system(size: 11))
                        .foregroundStyle(.secondary).lineLimit(2).truncationMode(.tail)
                }
            }
        }
        // 悬停显示较长的摘要预览，不读正文；内容隐藏时不提示，by AI.Coding。
        .help(showsContent ? (row.preview.isEmpty ? HistoryView.displayTitle(row) : row.preview) : "")
        // 单元格固定尺寸还不足以稳定滚动条，原生表格也必须停止对离屏行估高，by AI.Coding。
        .background(HistoryManagerFixedRowHeight(onTable: onTable).accessibilityHidden(true))
        .task(id: previewKey) {
            guard let key = previewKey else { loaded = nil; return }
            loaded = nil
            guard let value = await RowPreview.load(row, history: history), !Task.isCancelled else { return }
            loaded = (key, value)
        }
    }
    private var title: String { Self.title(row) }
    /// 文件只显示文件名，完整路径留在悬停提示里；检查器名称占位同用，by AI.Coding。
    static func title(_ row: ClipSummary) -> String {
        guard row.kind == .file, row.title == nil, let first = row.preview.split(whereSeparator: \.isNewline).first else { return HistoryView.displayTitle(row) }
        return (String(first) as NSString).lastPathComponent
    }
    /// 文本/代码文件取开头几行；文字记录取首行之后的摘要；有标题时摘要是正文开头。
    private var snippet: String? {
        if let text = preview?.text { return Self.lines(text, dropFirst: false) }
        guard [.text, .url].contains(row.kind) else { return nil }
        return Self.lines(row.preview, dropFirst: row.title == nil)
    }
    private static func lines(_ text: String, dropFirst: Bool) -> String? {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let value = (dropFirst ? Array(lines.dropFirst()) : lines).prefix(2).joined(separator: "\n")
        return value.isEmpty ? nil : value
    }
}
/// 名称列预览数据：图片与卡片共用缩略图服务和缓存；文件与卡片同用 FileCardPreview 按内容决定显示图像还是开头文字，by AI.Coding。
private struct RowPreview {
    var image: NSImage?
    var text: String?
    var icon: NSImage?
    @MainActor static func load(_ row: ClipSummary, history: HistoryViewModel) async -> RowPreview? {
        switch row.kind {
        case .image, .mixed:
            if let cached = history.thumbnails.object(forKey: row.id as NSString) { return .init(image: cached) }
            let result = await history.derived.thumbnail(id: row.id)
            guard !Task.isCancelled, let image = ThumbnailPreviewState(result).image else { return nil }
            if case .image(let data) = result { history.thumbnails.setObject(image, forKey: row.id as NSString, encodedBytes: data.count) }
            return .init(image: image)
        case .file:
            guard let detail = try? await history.previewDetail(id: row.id),
                  FileDetailStatus.Key(detail.summary) == FileDetailStatus.Key(row),
                  let url = detail.payload.fileURLs?.first, !Task.isCancelled else { return nil }
            var result = await FileDetailStatus.verifiedPreview(url)
            guard !Task.isCancelled else { return nil }
            // 原件丢失或读取期间被替换时，沿用卡片的已保存副本与同项图片回退。
            if case .unavailable = result {
                result = await history.fallbackFileCardPreview(detail)
            }
            guard !Task.isCancelled else { return nil }
            switch result {
            case .image(let data): return .init(image: NSImage(data: data))
            case .text(let text): return .init(text: text)
            case .unavailable:
                // 仅在没有可展示内容时读取图标，避免逐行解码多尺寸 TIFF。
                let data = await Task.detached(priority: .utility) { FileDetailStatus.iconData(url) }.value
                guard !Task.isCancelled, let data else { return nil }
                return .init(icon: NSImage(data: data))
            }
        default: return nil
        }
    }
}
/// 固定 72×48，行高一致又看得清；图片按比例完整显示，加载前和不能预览时显示类型图标，by AI.Coding。
private struct RowPreviewTile: View {
    let row: ClipSummary
    let preview: RowPreview?
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.primary.opacity(0.05))
            if let image = preview?.image {
                Image(nsImage: image).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                    .padding(3)
            } else if let icon = preview?.icon {
                Image(nsImage: icon).resizable().scaledToFit().padding(8)
            } else {
                Image(systemName: HistoryView.kindSymbol(row.kind)).font(.system(size: 20, weight: .light)).foregroundStyle(.secondary)
            }
        }
        .frame(width: HistoryManagerRowLayout.previewWidth, height: HistoryManagerRowLayout.contentHeight)
        .help(HistoryView.kindName(row.kind))
    }
}
private struct ManagerRowMenu: View {
    @ObservedObject var model: HistoryManagerModel
    @ObservedObject var history: HistoryViewModel
    let ids: [ClipID]
    let selectAll: UUID?
    let usesSelection: Bool
    var body: some View {
        let rows = model.rows.filter { ids.contains($0.id) }
        let single = ids.count == 1 ? rows.first : nil
        if !ids.isEmpty {
            Button("复制") { model.copy(ids, selectAll: selectAll) }.keyboardShortcut("c")
            Button("纯文本复制") { model.copy(ids, plain: true, selectAll: selectAll) }
            // 与卡片一致提供显式入口，Space处理仍由窗口级键盘路由负责。
            if let single, single.kind == .image || single.kind == .file {
                Button("预览") { model.preview(single.id) }
            }
            Divider()
            Button("编辑…") { if let single { model.beginEdit(single.id) } }.keyboardShortcut("e")
                .disabled(single.map { ![ClipKind.text, .url].contains($0.kind) } ?? true)
            let favorite = model.allFavorite(ids)
            Button(model.favoriteActionTitle(ids)) { model.setFavorite(ids, !favorite, selectAll: selectAll) }.keyboardShortcut("d")
            Menu("分类") { CategoryItems(model: model, history: history, ids: ids, selectAll: selectAll) }.disabled(model.membershipsFailed)
            Divider()
            Button("在历史面板中定位") { if let single { model.locate?(single.id) } }.keyboardShortcut("g").disabled(single == nil)
            Divider()
            if usesSelection {
                Button(model.selectionDeleteTitle(ids, selectAll: selectAll), role: .destructive) { model.delete(ids, selectAll: selectAll) }
            } else if let single {
                Button(HistoryManagerModel.deleteRowTitle, role: .destructive) { model.deleteRow(single.id) }
            } else {
                Button("删除这 \(ids.count) 条", role: .destructive) { model.delete(ids) }
            }
        }
    }
}

// MARK: 分页
private struct ManagerPager: View {
    @ObservedObject var model: HistoryManagerModel
    @State private var input = "1"
    var body: some View {
        HStack(spacing: 8) {
            Text(model.rangeText).foregroundStyle(.secondary).monospacedDigit()
            if model.refreshing { ProgressView().controlSize(.mini) }
            Spacer()
            Picker("每页", selection: $model.pageSize) { ForEach(HistoryManagerModel.pageSizes, id: \.self) { Text("\($0)").tag($0) } }.fixedSize()
            Button { model.go(toPage: model.page - 1) } label: { Image(systemName: "chevron.left") }.disabled(model.page == 0).help("上一页 · Page Up").accessibilityLabel("上一页")
            TextField("页码", text: $input).frame(width: 40).multilineTextAlignment(.center)
                .onSubmit { if let index = HistoryManagerModel.pageIndex(input) { model.go(toPage: index) }; input = "\(model.page + 1)" }
            Text("/ \(model.pageCount)").foregroundStyle(.secondary).monospacedDigit()
            Button { model.go(toPage: model.page + 1) } label: { Image(systemName: "chevron.right") }.disabled(model.page + 1 >= model.pageCount).help("下一页 · Page Down").accessibilityLabel("下一页")
        }
        .buttonStyle(.borderless).controlSize(.small).padding(.horizontal, 12).frame(height: 32)
        .disabled(model.loading)
        .onChange(of: model.page) { _, page in input = "\(page + 1)" }
    }
}

// MARK: 检查器
private struct ManagerInspector: View {
    @ObservedObject var model: HistoryManagerModel
    @ObservedObject var history: HistoryViewModel
    var body: some View {
        if model.selectingAll {
            VStack(spacing: 8) { ProgressView(); Text("正在选择全部…").foregroundStyle(.secondary) }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.selection.count > 1 || model.allMatching != nil {
            ManagerSelectionSummary(summary: model.selectionSummary, categories: history.categories)
        } else if let row = model.selectedRow {
            if let content = model.detail, content.detail.summary.id == row.id,
               row.kind != .file || FileDetailStatus.Key(content.detail.summary) == FileDetailStatus.Key(row) {
                ManagerDetail(model: model, history: history, row: row, content: content).id(row.id)
            }
            else if model.detailFailed { ContentUnavailableView("内容读取失败", systemImage: "exclamationmark.triangle", description: Text("记录可能已删除或过期。")) }
            else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        } else {
            ContentUnavailableView("未选择记录", systemImage: "sidebar.trailing", description: Text("选择一条记录查看详情。"))
        }
    }
}
private struct ManagerDetail: View {
    @ObservedObject var model: HistoryManagerModel
    @ObservedObject var history: HistoryViewModel
    let row: ClipSummary
    let content: ClipDetailContent
    @State private var files: FileDetailStatus?
    /// 自动生成的名称同样是可读标题，占位提示与已保存名称均使用正文颜色，by AI.Coding。
    var body: some View {
        let detail = content.detail
        let urls = row.kind == .file ? detail.payload.fileURLs ?? [] : []
        let hasOCR = row.kind == .image || row.kind == .mixed || urls.contains { ClipboardPayload.isImageFile($0.path) }
        let link = urls.isEmpty ? HistoryViewModel.openTargets(detail.payload).first : nil
        // 复用预览的后台结果，空数组表示文件不可用或尚在检查，nil 表示非文件。
        let existing = files?.key == FileDetailStatus.Key(row, urls: urls) ? files?.existingURLs ?? [] : []
        let filesForFinder = urls.isEmpty ? nil : existing
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                ManagerNameField(row: row, model: model, names: model.names)
                Button { model.setFavorite([row.id], !row.isFavorite) } label: { Image(systemName: row.isFavorite ? "star.fill" : "star").foregroundStyle(row.isFavorite ? .yellow : .secondary) }
                    .buttonStyle(.borderless).help(row.isFavorite ? "取消收藏 · ⌘D" : "收藏 · ⌘D").accessibilityLabel(row.isFavorite ? "取消收藏" : "收藏").accessibilityAddTraits(row.isFavorite ? .isSelected : [])
            }
            // 记录信息常显，窄检查器折为两行，避免中间截断吞掉“次 · 最近”；格式与来源依据放悬停提示；说明文字直接显示，by AI.Coding。
            ClipRecordInfo.SourceLine(detail: detail)
            ClipRecordInfo.Notes(detail: detail)
            // 预览占满名称、来源行与底部分类、按钮之外的高度，长文在区内滚动，by AI.Coding。
            ClipDetailPreview(detail: detail, image: content.image, text: content.richPreview, highlight: content.highlight,
                              interactive: history.canDisplayContents, fills: true, onFilesLoaded: { files = $0 })
                .frame(maxHeight: .infinity, alignment: .top)
            ManagerCategoryChips(model: model, history: history, row: row, included: detail.categoryIDs)
            // 窄检查器中的图片文件可能同时有四个动作，优先保留预览和复制。
            ViewThatFits(in: .horizontal) {
                actions(filesForFinder, link: link, hasOCR: hasOCR, compact: false)
                actions(filesForFinder, link: link, hasOCR: hasOCR, compact: true)
            }
        }
        .padding(12)
    }
    /// 次要操作收进菜单时仍保留原有的可用性与标题。
    private func actions(_ files: [URL]?, link: URL?, hasOCR: Bool, compact: Bool) -> some View {
        HStack {
            if row.kind == .image || row.kind == .file {
                Button("预览") { model.preview(row.id) }.help("空格预览，再按空格或Esc关闭")
            }
            if compact { Menu("更多") { secondaryActions(files, link: link, hasOCR: hasOCR) }.fixedSize() }
            else { secondaryActions(files, link: link, hasOCR: hasOCR) }
            Spacer()
            Button("复制") { model.copy([row.id]) }.buttonStyle(.borderedProminent).help("复制 · ↩")
        }
    }
    /// 访达动作复用预览的后台检查，只对仍匹配当前记录和副本版本的结果生效。
    @ViewBuilder private func secondaryActions(_ files: [URL]?, link: URL?, hasOCR: Bool) -> some View {
        if hasOCR { Button("复制图中文字") { history.copyImageTextFromManager(id: row.id) } }
        if let files {
            Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting(files) }
                .disabled(files.isEmpty)
        } else if let link {
            Button("打开链接") { NSWorkspace.shared.open(link) }
        }
    }
}
/// 只有输入框订阅草稿变化，切换记录时按 ID 恢复，by AI.Coding。
private struct ManagerNameField: View {
    let row: ClipSummary
    let model: HistoryManagerModel
    @ObservedObject var names: HistoryManagerModel.NameEdits
    var body: some View {
        let binding = Binding(get: { names.text(for: row) }, set: { model.changeName(row, to: $0) })
        TextField(NameCell.title(row), text: binding, prompt: Text(NameCell.title(row)).foregroundStyle(.primary))
            .textFieldStyle(.plain).font(.system(size: LCStyle.FontSize.heading, weight: .semibold))
            .foregroundStyle(.primary)
            .onSubmit { Task { await model.saveName(row.id) } }
    }
}
/// 多选只显示汇总；数量在批量栏，不在此重复，逐条名称见表格勾选行，by AI.Coding。
struct ManagerSelectionSummary: View {
    let summary: HistoryManagerModel.SelectionSummary
    let categories: [ClipCategory]
    var body: some View {
        let used = categories.filter { summary.categories[$0.id] != nil }
        Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 10) {
            GridRow {
                label("类型")
                Text(ClipKind.allCases.compactMap { kind in summary.kinds[kind].map { "\(HistoryView.kindName(kind)) \($0)" } }.joined(separator: " · "))
                    .fixedSize(horizontal: false, vertical: true)
            }
            GridRow { label("已收藏"); Text("\(summary.favorites) 条") }
            // 起止各占一行，分类滚动时仍能对照完整时间。
            if let earliest = summary.earliest, let latest = summary.latest {
                GridRow {
                    label("复制时间")
                    VStack(alignment: .leading, spacing: 3) {
                        Text(ClipRecordInfo.time(earliest))
                        if earliest != latest { Text("至 \(ClipRecordInfo.time(latest))") }
                    }.fixedSize(horizontal: false, vertical: true)
                }
            }
            if !used.isEmpty {
                GridRow {
                    label("分类")
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(used) { category in
                                HStack(spacing: 6) {
                                    CategoryDot(category: category)
                                    Text(category.name).lineLimit(1).help(category.name)
                                    Text("\(summary.categories[category.id] ?? 0) 条").foregroundStyle(.secondary).fixedSize()
                                }
                            }
                        }.padding(.trailing, 8)
                    }.scrollBounceBehavior(.basedOnSize)
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
    private func label(_ text: String) -> some View { Text(text).foregroundStyle(.secondary).fixedSize().gridColumnAlignment(.trailing) }
}
/// 优先展示两个可读标签，空间不足时缩为一个，其余分类仍可通过菜单逐项移除，by AI.Coding。
struct ManagerCategoryChips: View {
    @ObservedObject var model: HistoryManagerModel
    @ObservedObject var history: HistoryViewModel
    let row: ClipSummary
    let included: Set<String>
    var body: some View {
        let used = history.categories.filter { included.contains($0.id) }
        let others = history.categories.filter { !included.contains($0.id) }
        ViewThatFits(in: .horizontal) {
            if used.count > 1 { chips(used, others: others, limit: 2) }
            chips(used, others: others, limit: 1)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    /// 移出与加入沿用不同入口，菜单和移除按钮始终保留完整宽度。
    private func chips(_ used: [ClipCategory], others: [ClipCategory], limit: Int) -> some View {
        HStack(spacing: 6) {
            ForEach(used.prefix(limit)) { category in
                HStack(spacing: 4) {
                    CategoryDot(category: category)
                    Text(category.name).lineLimit(1).help(category.name)
                    Button { model.setCategory([row.id], category.id, false) } label: { Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                        .buttonStyle(.borderless).fixedSize().help("移出\(category.name)").accessibilityLabel("移出\(category.name)")
                }.font(.caption).padding(.horizontal, 7).padding(.vertical, 3).background(Color.primary.opacity(0.06), in: Capsule())
            }
            if used.count > limit {
                Menu("另有 \(used.count - limit) 个分类") {
                    Section("移出分类") {
                        ForEach(used.dropFirst(limit)) { category in
                            Button(category.name) { model.setCategory([row.id], category.id, false) }
                        }
                    }
                }.menuStyle(.borderlessButton).fixedSize().font(.caption)
            }
            if !others.isEmpty {
                Menu("＋ 分类") { ForEach(others) { category in Button(category.name) { model.setCategory([row.id], category.id, true) } } }
                    .menuStyle(.borderlessButton).fixedSize().font(.caption)
            }
        }.disabled(model.membershipsFailed)
    }
}
private struct ManagerToast: View {
    @ObservedObject var model: HistoryManagerModel
    var body: some View {
        if let toast = model.toast {
            HStack(spacing: 10) {
                Text(toast.text).foregroundStyle(toast.failed ? Color.red : Color.primary)
                if toast.undo { Button("撤销") { model.undoDelete() }.buttonStyle(.link) }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule()).shadow(radius: 6, y: 2)
            .padding(.bottom, 44).transition(.opacity).id(toast.id)
        }
    }
}
/// 管理窗口内部拖动载荷：沿用已声明的内部历史类型，只带令牌；其他应用与 Finder 不认该类型，by AI.Coding。
struct ManagerDragToken: Transferable {
    let value: String
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(contentType: UTType(exportedAs: HistoryViewModel.categoryDragType)) { Data($0.value.utf8) }
            importing: { ManagerDragToken(value: String(decoding: $0, as: UTF8.self)) }
    }
}
/// 分类列：每个分类一行色点加名称，最多两行，其余折成“+N”，悬停列出全部，by AI.Coding。
private struct CategoryCell: View {
    let categories: [ClipCategory]
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(categories.prefix(2)) { category in
                HStack(spacing: 5) { CategoryDot(category: category); Text(category.name).lineLimit(1) }
            }
            if categories.count > 2 { Text("+\(categories.count - 2)").foregroundStyle(.secondary) }
        }.font(.system(size: 11)).help(categories.map(\.name).joined(separator: "、"))
    }
}
private struct CategoryDot: View {
    let category: ClipCategory
    var size: CGFloat = 7
    var body: some View { Circle().fill(Color(nsColor: RichContent.colorValue(category.colorHex))).frame(width: size, height: size) }
}
