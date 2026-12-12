// 临时数据库和假系统客户端验证草稿、保存及输出闭环，by AI.Coding。
import AppKit
import SwiftUI
import Testing
import LocalClipCore
@testable import LocalClipMac

@MainActor struct ClipContentEditorTests {
    #if DEBUG
    /// 代理只回复假客户端，隐藏后修改的正文和设置草稿仍统一进入一次确认。
    @Test(arguments: ["save", "cancel", "conflict", "discard"])
    func terminationResolvesHiddenDraftOnce(_ action: String) async throws {
        let (root, store, history, raw, _) = try await setup(["original"])
        defer { try? FileManager.default.removeItem(at: root) }
        let app = AppDelegate(); app.configureSurfacesForTesting(history)
        let id = try #require(history.items.first?.id)
        #expect(app.decideTermination { _ in Issue.record("同步退出不发异步回执") } == .terminateNow)
        history.beginContentEdit(id)
        try await wait { history.contentEditor != nil }
        let editor = try #require(history.contentEditor)
        editor.text = "edited"
        history.panelVisibilityChanged(false)
        if action == "conflict" { try await store.updateText(id: id, text: "external", expectedFingerprint: editor.fingerprint) }
        var choices = 0, replies: [Bool] = [], discarded = false
        history.surfaceEdits.register(UUID(), surface: .settings, draft: .init(title: "测试设置", dirty: { true }, save: { true }, discard: { discarded = true }))
        app.surfaceChoiceForTesting = { title in
            #expect(title.contains("内容修改") && title.contains("测试设置"))
            choices += 1
            switch action { case "cancel": return .cancel; case "discard": return .discard; default: return .save }
        }
        #expect(app.decideTermination { replies.append($0) } == .terminateLater)
        #expect(app.decideTermination { _ in Issue.record("重复退出产生额外回执") } == .terminateLater)
        try await wait { !replies.isEmpty }
        #expect(replies == [action == "save" || action == "discard"])
        #expect(choices == 1 && discarded == (action == "discard"))
        if action == "cancel" || action == "conflict" {
            #expect(history.contentEditor === editor && editor.text == "edited" && !editor.saving)
            if action == "conflict" { #expect(!editor.error.isEmpty) }
        }
        let expected = action == "save" ? "edited" : action == "conflict" ? "external" : "original"
        #expect(try await store.loadPayload(id: id, at: SystemClock().now()).editableText == expected)
        #expect(raw.reads.isEmpty)
    }
    #endif
    /// 等待模型真正完成异步操作，超时明确失败。
    private func wait(_ predicate: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(15)
        while !predicate(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        #expect(predicate())
    }
    /// 所有系统输出都进入fake，不读取或修改用户剪贴板，也不激活任何应用。
    private func setup(_ texts: [String]) async throws -> (URL, HistoryStore, HistoryViewModel, RawBoard, FakeApplications) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try HistoryStore(location: root, extractor: ContentDecoder.extract)
        for text in texts { _ = try await store.ingest(.init(payload: .init([.init([.init(SupportedType.string, Data(text.utf8))])])), at: SystemClock().now()) }
        let raw = RawBoard(), apps = FakeApplications(), board = MacPasteboardClient(access: raw)
        let capture = CaptureCoordinator(board: board, store: store)
        let model = HistoryViewModel(store: store, capture: capture, paste: PasteCoordinator(board: board, applications: apps, store: store, capture: capture), derived: DerivedContentService(store: store))
        try await model.start(); capture.stop()
        try await wait { model.items.count == texts.count && !model.historyBusy }
        return (root, store, model, raw, apps)
    }
    /// 取消不写库；失焦隐藏、筛选变化和隐私隐藏都不丢弃草稿或改变多选。
    @Test func cancelAndHidePreserveDraftAndOriginal() async throws {
        let (root, store, model, raw, _) = try await setup(["original", "other"])
        defer { try? FileManager.default.removeItem(at: root) }
        model.selectAllResults(); let selection = model.selectedIDs
        model.editSelectedContent()
        #expect(model.contentEditor == nil)
        let id = try #require(model.items.first { $0.preview == "original" }?.id)
        model.beginContentEdit(id)
        try await wait { model.contentEditor != nil }
        model.requestCancelContentEdit()
        #expect(model.contentEditor == nil)
        model.beginContentEdit(id); try await wait { model.contentEditor != nil }
        let editor = try #require(model.contentEditor); editor.text = "unsaved draft"
        model.requestCancelContentEdit()
        #expect(editor.confirmingDiscard && model.contentEditor === editor)
        editor.confirmingDiscard = false
        model.panelVisibilityChanged(false)
        #expect(!model.contentEditorPresented)
        model.panelVisibilityChanged(true)
        #expect(model.contentEditorPresented)
        #expect(model.contentEditor === editor && editor.text == "unsaved draft")
        #expect(model.selectedIDs == selection)
        model.query = "other"; model.searchChanged(debounce: false)
        try await wait { model.items.count == 1 && !model.historyBusy }
        #expect(model.contentEditor === editor && editor.text == "unsaved draft")
        model.updateSettings { $0.hideContents = true }
        try await wait { model.settings.hideContents }
        #expect(!model.contentEditorPresented)
        #expect(model.contentEditor === editor && editor.text == "unsaved draft")
        model.discardContentEdit()
        #expect(try await store.loadPayload(id: id, at: SystemClock().now()).plainText == "original")
        #expect(raw.count == 1 && model.contentEditor == nil)
    }

    /// 完整长文保存后就地刷新；原格式复制和直接粘贴都读取修正内容，使用假目标验证。
    @Test func saveRefreshesPreviewSearchAndOutput() async throws {
        let original = String(repeating: "long original ", count: 20) + "old-tail"
        let revised = String(repeating: "long original ", count: 20) + "修正后的尾部"
        let (root, store, model, raw, apps) = try await setup([original])
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try #require(model.items.first?.id)
        model.select(id); model.editSelectedContent(); try await wait { model.contentEditor != nil }
        let editor = try #require(model.contentEditor)
        #expect(editor.text == original && editor.text.count > 180)
        #expect(!editor.canSave)
        editor.text = " \n "; model.saveContentEdit()
        #expect(!editor.canSave && !editor.saving && model.contentEditor === editor)
        editor.text = revised; model.saveContentEdit()
        try await wait { model.contentEditor == nil && !model.historyBusy && model.items.first?.contentFingerprint != editor.fingerprint }
        #expect(model.items.first?.preview == String(revised.prefix(180)))
        #expect(try await store.textCharacterCount(id: id, at: SystemClock().now()) == revised.count)
        #expect(try await store.loadPayload(id: id, at: SystemClock().now()).plainText == revised)
        model.select(id); model.perform(.original, action: .copy)
        // 剪贴板写入发生在输出收尾之前，等复制完成再发起下一次操作，by AI.Coding。
        try await wait { model.message == "已复制" && raw.items.first?[SupportedType.string] == Data(revised.utf8) }
        model.target = apps.remembered; model.perform(.original, action: .directPaste)
        try await wait { apps.events == 1 }
        #expect(raw.items.first?[SupportedType.string] == Data(revised.utf8))
        model.query = "修正后的尾部"; model.searchChanged(debounce: false)
        try await wait { !model.historyBusy && model.items.map(\.id) == [id] }
        model.query = "old-tail"; model.searchChanged(debounce: false)
        try await wait { !model.historyBusy && model.items.isEmpty }
    }

    /// 详情解码在途或已发布时修改同一ID，最终都展示最新正文。
    @Test func detailReloadsWhenContentChanges() async throws {
        let (root, store, model, _, _) = try await setup(["old detail"])
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try #require(model.items.first?.id)
        model.select(id); model.showingDetail = true; model.detailVisibilityChanged()
        let old = try await store.loadPayload(id: id, at: SystemClock().now())
        try await store.updateText(id: id, text: "current detail", expectedFingerprint: old.fingerprint)
        try await wait { model.detail?.payload.plainText == "current detail" }
        let current = try await store.loadPayload(id: id, at: SystemClock().now())
        try await store.updateText(id: id, text: "latest detail", expectedFingerprint: current.fingerprint)
        try await wait { model.detail?.payload.plainText == "latest detail" }
        #expect(model.richPreview?.string == "latest detail")
    }

    /// 重复、内容冲突与删除导致保存失败时保留草稿；不会静默覆盖其他记录。
    @Test func failedSavesKeepDraft() async throws {
        let (root, store, model, _, _) = try await setup(["one", "two"])
        defer { try? FileManager.default.removeItem(at: root) }
        let id = try #require(model.items.first { $0.preview == "one" }?.id)
        model.beginContentEdit(id); try await wait { model.contentEditor != nil }
        let editor = try #require(model.contentEditor)
        editor.text = "two"; model.saveContentEdit()
        try await wait { !editor.saving && !editor.error.isEmpty }
        #expect(model.contentEditor === editor && editor.text == "two")
        #expect(try await store.loadPayload(id: id, at: SystemClock().now()).plainText == "one")
        try await store.updateText(id: id, text: "external correction", expectedFingerprint: editor.fingerprint)
        editor.text = "my draft"; model.saveContentEdit()
        try await wait { !editor.saving && editor.error == ContentEditError.contentChanged.message }
        #expect(model.contentEditor === editor && editor.text == "my draft")
        let deletion = try await store.preview(.delete([id])); _ = try await store.apply(deletion.token)
        model.saveContentEdit()
        try await wait { !editor.saving && editor.error.contains("记录已删除") }
        #expect(model.contentEditor === editor && editor.text == "my draft")
    }

    /// 富文本有明确转纯文本说明；嵌入图片、文件引用和混合内容整体拒绝。
    @Test func richTextWarningAndAttachmentSafety() async throws {
        let (root, store, model, _, _) = try await setup([])
        defer { try? FileManager.default.removeItem(at: root) }
        let rich = ClipboardPayload([.init([.init(SupportedType.html, Data("<b>Original bold</b>".utf8))])])
        guard case .inserted(let id) = try await store.ingest(.init(payload: rich), at: SystemClock().now()) else { Issue.record("未插入富文本"); return }
        try await wait { model.items.contains { $0.id == id } }
        model.beginContentEdit(id); try await wait { model.contentEditor != nil }
        let editor = try #require(model.contentEditor)
        #expect(editor.text == "Original bold" && editor.warning != nil)
        model.discardContentEdit()
        #expect(try await store.loadPayload(id: id, at: SystemClock().now()).canonicalData == rich.canonicalData)
        for representation in [Representation(SupportedType.html, Data("<p>text<img src='local.png'></p>".utf8)), .init(SupportedType.rtf, Data(#"{\rtf1 text {\pict image}}"#.utf8)), .init(SupportedType.png, Data([1])), .init(SupportedType.fileURL, Data("file:///tmp/file.txt".utf8))] {
            let payload = ClipboardPayload([.init([.init(SupportedType.string, Data("text".utf8)), representation], plainText: "text")])
            #expect(payload.editableText == nil)
        }
        let multiple = ClipboardPayload([.init([.init(SupportedType.string, Data("first".utf8))], plainText: "first"), .init([.init(SupportedType.string, Data("second".utf8))], plainText: "second")])
        #expect(multiple.editableText == "first\nsecond" && multiple.textEditWarning != nil)
    }

    /// 定位贴靠目标卡片而非全屏水平居中；未修改时切换卡片直接就绪，修改后切换或一键还原均安全。
    @Test func cardAnchoredGeometryAndEditorUXState() async throws {
        let hostBounds = NSRect(x: 0, y: 0, width: 1440, height: 340)
        let leftCard = NSRect(x: 24, y: 55, width: 223, height: 223)
        let anchoredLeft = ClipContentEditorPopover.anchorRect(in: hostBounds, cardRect: leftCard, cardHeight: 223, isFlipped: false)
        #expect(anchoredLeft.minX == 24 && anchoredLeft.width == 223 && anchoredLeft.maxY == 278)
        let anchoredFlipped = ClipContentEditorPopover.anchorRect(in: hostBounds, cardRect: leftCard, cardHeight: 223, isFlipped: true)
        #expect(anchoredFlipped.minX == 24 && anchoredFlipped.minY == 55)
        let fallback = ClipContentEditorPopover.anchorRect(in: hostBounds, cardRect: nil, cardHeight: 223, isFlipped: false)
        #expect(fallback.minX == 24 && fallback.width == 223)

        let (root, _, model, _, _) = try await setup(["{\"key\": 1,\n\"other\": 2}", "普通文本"])
        defer { try? FileManager.default.removeItem(at: root) }
        let jsonID = try #require(model.items.first { $0.preview.hasPrefix("{") }?.id)
        let textID = try #require(model.items.first { $0.preview == "普通文本" }?.id)
        model.beginContentEdit(jsonID); try await wait { model.contentEditor?.id == jsonID }
        let jsonEditor = try #require(model.contentEditor)
        #expect(jsonEditor.itemTitle == "JSON" && jsonEditor.monospaced && jsonEditor.lineCount == 2)
        // 未修改时直接点击另一张卡片的编辑，平滑切换到新卡片。
        model.beginContentEdit(textID); try await wait { model.contentEditor?.id == textID }
        let textEditor = try #require(model.contentEditor)
        #expect(!textEditor.monospaced && textEditor.lineCount == 1)
        textEditor.text = "已修改但未保存\n第二行"
        #expect(textEditor.hasChanges && textEditor.lineCount == 2)
        // 有未保存修改时切换其他卡片或打开详情均触发放弃确认，不丢弃草稿。
        model.beginContentEdit(jsonID)
        #expect(model.contentEditor === textEditor && textEditor.confirmingDiscard)
        textEditor.confirmingDiscard = false
        model.showingDetail = true
        #expect(!model.showingDetail && textEditor.confirmingDiscard)
        textEditor.revert()
        #expect(!textEditor.hasChanges && !textEditor.confirmingDiscard && textEditor.text == "普通文本")
    }

    /// 隐藏窗口验证短文、链接与长文的预览/编辑尺寸一致，长文尾部可滚动到达，by AI.Coding。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_NAMED_TEST"] == "1"))
    func hiddenPreviewAndEditorLayout() async throws {
        _ = NSApplication.shared
        let longText = String(repeating: "完整内容保持可读\n", count: 300) + "END-OF-CONTENT"
        let (root, _, model, _, _) = try await setup(["短文本", "https://example.com/path", longText])
        defer { try? FileManager.default.removeItem(at: root) }
        let size = ClipContentEditor.preferredSize
        let window = NSPanel(contentRect: .init(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        // 只渲染生产视图；不装载会弹出气泡的历史根视图，窗口始终隐藏，by AI.Coding。
        func textViews(_ view: NSView) -> [NSTextView] {
            (view as? NSTextView).map { [$0] } ?? view.subviews.flatMap(textViews)
        }
        for item in model.items {
            model.select(item.id); model.showingDetail = true; model.detailVisibilityChanged()
            try await wait { model.detail?.summary.id == item.id && model.richPreview != nil }
            let detail = try #require(model.detail)
            let original = try #require(detail.payload.editableText)
            let state = ClipContentEditorState(detail: detail, text: original)
            let preview = NSHostingView(rootView: ClipInspector(model: model))
            window.contentView = preview; preview.frame = .init(origin: .zero, size: size)
            preview.layoutSubtreeIfNeeded()
            try await wait { textViews(preview).contains { $0.string == original } }
            #expect(preview.fittingSize == size)
            let shownText = try #require(textViews(preview).first { $0.string == original })
            #expect(!shownText.isEditable && shownText.isSelectable)
            // 长文显示完整载荷，滚动在预览内部发生，不撑高外框，by AI.Coding。
            if original == longText {
                let scroll = try #require(shownText.enclosingScrollView)
                let container = try #require(shownText.textContainer)
                shownText.layoutManager?.ensureLayout(for: container)
                shownText.scrollRangeToVisible(NSRange(location: original.utf16.count - 1, length: 1))
                #expect(scroll.contentView.bounds.origin.y > 0)
                #expect(shownText.string.hasSuffix("END-OF-CONTENT"))
                #expect(preview.fittingSize == size)
            }
            let editor = NSHostingView(rootView: ClipContentEditor(state: state, save: {}, cancel: {}, discard: {}))
            window.contentView = editor; editor.frame = .init(origin: .zero, size: size)
            editor.layoutSubtreeIfNeeded()
            #expect(editor.fittingSize == preview.fittingSize && !window.isVisible)
        }
    }

    /// 隐藏窗口内检查原生编辑控件与像素，不展示窗口，不使用真实剪贴板。
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LOCALCLIP_NAMED_TEST"] == "1"))
    func hiddenNativeEditorRendering() async throws {
        _ = NSApplication.shared
        let (root, store, model, _, _) = try await setup(["第一行内容\nSecond line: https://example.com\n可在此修正历史记录。"])
        defer { try? FileManager.default.removeItem(at: root) }
        let detail = try await store.detail(id: model.items[0].id, at: SystemClock().now())
        let state = ClipContentEditorState(detail: detail, text: try #require(detail.payload.editableText))
        let size = ClipContentEditor.preferredSize
        let window = NSPanel(contentRect: .init(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        // 明暗外观都由生产组件实际渲染，输出证据仅用于目视检查。
        for (name, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            let host = NSHostingView(rootView: ClipContentEditor(state: state, save: {}, cancel: {}, discard: {}).environment(\.colorScheme, scheme))
            host.sizingOptions = []; window.contentView = host; host.frame = .init(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            func editors(_ view: NSView) -> [NSTextView] { (view as? NSTextView).map { [$0] } ?? view.subviews.flatMap(editors) }
            try await wait { !editors(host).isEmpty }
            let text = try #require(editors(host).first)
            #expect(text.isEditable && text.string == state.text && !window.isVisible)
            state.text += "\n已修正的内容"
            try await wait { text.string == state.text }
            host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
            if let path = ProcessInfo.processInfo.environment["LOCALCLIP_EDIT_RENDER_DIR"] {
                let directory = URL(fileURLWithPath: path); try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds)); host.cacheDisplay(in: host.bounds, to: rep)
                try #require(rep.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("editor-\(name).png"))
            }
        }
    }
}
