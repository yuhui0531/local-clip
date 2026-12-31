// 文件卡片真实内容回归，仅操作临时文件和临时数据库，不打开窗口或系统剪贴板，by AI.Coding。
import Foundation
import CoreGraphics
import ImageIO
import Testing
import LocalClipCore
@testable import LocalClipMac

struct FileCardPreviewTests {
    /// 按缺失原件索引匹配副本，存在的原件即使有副本也不计入，by AI.Coding。
    @Test func fileAvailabilityLabelsMatchMissingIndexes() {
        #expect(FileAvailabilityLabel.card(unavailable: [], savedCopies: [0], allFolders: false) == nil)
        #expect(FileAvailabilityLabel.card(unavailable: [], savedCopies: [], allFolders: true) == "文件夹")
        #expect(FileAvailabilityLabel.card(unavailable: [1], savedCopies: [0, 1], allFolders: false) == "原件不可用 · 可复制历史副本")
        #expect(FileAvailabilityLabel.card(unavailable: [1, 2], savedCopies: [0, 2], allFolders: false) == "原件不可用 · 部分文件有副本")
        #expect(FileAvailabilityLabel.card(unavailable: [0, 1], savedCopies: [0, 1], allFolders: false) == "原件不可用 · 可复制历史副本")
        #expect(FileAvailabilityLabel.card(unavailable: [0, 1], savedCopies: [], allFolders: false) == "文件已移动、删除或无法访问")
        #expect(FileAvailabilityLabel.card(unavailable: [1], savedCopies: [0], allFolders: false) == "文件已移动、删除或无法访问")
        #expect(FileAvailabilityLabel.remaining(total: 3, unavailable: [4, 6], savedCopies: [0, 5, 6]) == "另有 3 个文件 · 2 个原件不可用 · 其中 1 个有副本")
    }

    /// 每例独立临时目录，复现微信哈希文件名及超过摘要上限的完整路径。
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// 无后缀、误导后缀及长路径图片都必须按内容识别，不能落回只有文件名的卡片。
    @Test(arguments: ["0d66eb1fd32155e1c5fcd58f6306c", "photo.bin", "photo.txt", "photo.png"])
    func imageContentIgnoresExtension(name: String) async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent(String(repeating: "long-path-", count: 16))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name), original = try ImageFixtures.image(width: 1200, height: 600)
        try original.write(to: url)
        #expect(url.path.count > 180)
        guard case .image(let data) = await FileCardPreview.render(fileAt: url) else { Issue.record("图片内容必须能预览：\(name)"); return }
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 800 && image.height == 400)
        #expect(try Data(contentsOf: url) == original)
        guard case .image(let saved) = await FileCardPreview.render(savedData: original, originalURL: url, document: { _ in
            Issue.record("图片副本应在内存中预览"); return .unavailable
        }) else { Issue.record("图片副本没有生成缩略图"); return }
        #expect(saved == data)
    }

    /// 文本和代码仍读有界开头，不能因新增文档缩略图丢失语法预览所需正文。
    @Test(arguments: ["main.swift", "notes.txt", "README", "view.vue"])
    func textContentIsPreserved(name: String) async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent(name), text = "// 中文预览\nlet value = 42\n"
        try Data(text.utf8).write(to: url)
        guard case .text(let actual) = await FileCardPreview.render(fileAt: url) else { Issue.record("文本预览丢失"); return }
        #expect(actual == text)
    }

    /// PDF首页包含真实绘制内容，含无后缀PDF；不能当UTF-8正文显示或只显示文件图标。
    @Test(arguments: ["report.pdf", "document-without-extension"])
    func pdfPageThumbnail(name: String) async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent(name), data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var bounds = CGRect(x: 0, y: 0, width: 1200, height: 600)
        let context = try #require(CGContext(consumer: consumer, mediaBox: &bounds, nil))
        context.beginPDFPage(nil); context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(bounds); context.endPDFPage(); context.closePDF()
        try (data as Data).write(to: url)
        guard case .image(let thumbnail) = await FileCardPreview.render(fileAt: url) else { Issue.record("PDF必须生成页面预览"); return }
        let source = try #require(CGImageSourceCreateWithData(thumbnail as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 800 && image.height == 400)
        let pixels = try #require(image.dataProvider?.data) as Data
        #expect(pixels.contains(0)) // 绘制内容不应变成纯白占位页。
        #expect(try Data(contentsOf: url) == data as Data)
        guard case .image(let saved) = await FileCardPreview.render(savedData: data as Data, originalURL: url, document: { _ in
            Issue.record("PDF 副本应在内存中预览"); return .unavailable
        }) else { Issue.record("PDF 副本没有显示首页"); return }
        #expect(saved == thumbnail)
    }

    /// 系统Quick Look处理富文本文档，仅生成缩略图，不展示系统预览窗口。
    @Test func richTextDocumentThumbnail() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("report.rtf")
        let original = Data("{\\rtf1\\ansi\\deff0{\\fonttbl{\\f0 Helvetica;}}\\f0\\fs36 LocalClip document preview\\par Second paragraph}".utf8)
        try original.write(to: url)
        guard case .image(let thumbnail) = await FileCardPreview.render(fileAt: url) else { Issue.record("RTF必须通过系统生成内容缩略图"); return }
        #expect(CGImageSourceCreateWithData(thumbnail as CFData, nil) != nil)
        #expect(try Data(contentsOf: url) == original)
    }

    /// URL 文档租约独占且只在生成缩略图期间存在；成功、失败及取消都回收目录。
    @Test(arguments: ["image", "unavailable", "cancel"])
    func documentPreviewOwnsAndRemovesItsTemporaryURL(_ outcome: String) async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let data = Data([0, 13, 128, 0])
        let source = URL(fileURLWithPath: "/fixture/report.rtf")
        let urls = PreviewURLs()
        let task = Task {
            await FileCardPreview.render(savedData: data, originalURL: source, previewRoot: root.appendingPathComponent("leases"), document: { url in
                #expect(url.lastPathComponent == source.lastPathComponent)
                #expect((try? Data(contentsOf: url)) == data)
                await urls.store(url)
                if outcome == "cancel" {
                    do { try await Task.sleep(for: .seconds(10)) } catch { }
                }
                return outcome == "image" ? .image(Data([1])) : .unavailable
            })
        }
        let deadline = ContinuousClock.now + .seconds(4)
        while await urls.url == nil && ContinuousClock.now < deadline { await Task.yield() }
        if outcome == "cancel" { task.cancel() }
        let preview = await task.value
        let stored = await urls.url
        let url = try #require(stored)
        #expect(!FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
        if case .image = preview { #expect(outcome == "image") }
        else { #expect(outcome != "image") }
    }

    @Test func leaseAliasesCannotReleaseReusedDescriptors() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let location = root.appendingPathComponent("leases")
        let first = try #require(PreviewDocumentLease.create(Data([1]), name: "preview.rtf", at: location))
        let alias = first
        first.release()
        let second = try #require(PreviewDocumentLease.create(Data([2]), name: "preview.rtf", at: location))
        defer { second.release() }
        alias.release()
        #expect(try Data(contentsOf: second.url) == Data([2]))
        #expect(!FileManager.default.fileExists(atPath: first.url.deletingLastPathComponent().path))

        func leaveScope() throws -> URL {
            let lease = try #require(PreviewDocumentLease.create(Data([3]), name: "preview.rtf", at: location))
            return lease.url.deletingLastPathComponent()
        }
        let closed = try leaveScope()
        #expect(!FileManager.default.fileExists(atPath: closed.path))
    }

    #if DEBUG
    /// 模拟崩溃后的重启，只回收确认归属、没有活跃锁也没有意外文件的租约。
    @Test func interruptedDocumentRecoveryRequiresOwnershipAndUnlockedLease() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let location = root.appendingPathComponent("leases"), fm = FileManager.default
        let active = try #require(PreviewDocumentLease.create(Data([1]), name: "same.rtf", at: location))
        defer { active.release() }
        let abandoned = try #require(PreviewDocumentLease.create(Data([2]), name: "same.rtf", at: location))
        abandoned.abandonForTesting()
        let rootLink = root.appendingPathComponent("linked-leases")
        try fm.createSymbolicLink(at: rootLink, withDestinationURL: location)
        PreviewDocumentLease.recoverInterrupted(at: rootLink)
        #expect(fm.fileExists(atPath: abandoned.url.path))

        let unknown = location.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: unknown, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let unowned = unknown.appendingPathComponent("keep.rtf")
        try Data([3]).write(to: unowned)
        let directoryLink = location.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createSymbolicLink(at: directoryLink, withDestinationURL: unknown)

        let replaced = try #require(PreviewDocumentLease.create(Data([4]), name: "link.rtf", at: location))
        try fm.removeItem(at: replaced.url)
        try fm.createSymbolicLink(at: replaced.url, withDestinationURL: unowned)
        replaced.abandonForTesting()
        let mixed = try #require(PreviewDocumentLease.create(Data([5]), name: "mixed.rtf", at: location))
        let extra = mixed.url.deletingLastPathComponent().appendingPathComponent("keep.txt")
        try Data([6]).write(to: extra)
        mixed.abandonForTesting()

        PreviewDocumentLease.recoverInterrupted(at: location)
        PreviewDocumentLease.recoverInterrupted(at: location)
        #expect(!fm.fileExists(atPath: abandoned.url.deletingLastPathComponent().path))
        #expect(try Data(contentsOf: active.url) == Data([1]))
        #expect(try Data(contentsOf: unowned) == Data([3]))
        #expect(try fm.destinationOfSymbolicLink(atPath: directoryLink.path) == unknown.path)
        #expect(try fm.destinationOfSymbolicLink(atPath: replaced.url.path) == unowned.path)
        #expect(try Data(contentsOf: mixed.url) == Data([5]))
        #expect(try Data(contentsOf: extra) == Data([6]))
    }
    #endif

    /// 卡片和管理行共用的失效原件回退不写长期输出目录；主动拖出仍可从副本恢复字节。
    @MainActor @Test func passiveSavedCopyPreviewNeverCreatesDragFiles() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let location = root.appendingPathComponent("Store"), store = try HistoryStore(location: location)
        let board = MacPasteboardClient(access: RawBoard()), capture = CaptureCoordinator(board: board, store: store)
        let model = HistoryViewModel(store: store, capture: capture,
            paste: PasteCoordinator(board: board, applications: FakeApplications(), store: store, capture: capture),
            derived: DerivedContentService(store: store))
        var ids: [ClipID] = []
        for index in 0..<10 {
            let source = root.appendingPathComponent("sample-\(index).txt")
            let expected = "saved preview \(index)\n"
            var bytes = Data(expected.utf8)
            bytes.append(Data(repeating: 0x61, count: 5 * 1024 * 1024 - bytes.count))
            try bytes.write(to: source)
            let payload = ClipboardPayload([.init([.init(SupportedType.fileURL, Data(source.absoluteString.utf8))])])
            guard case .inserted(let id) = try await store.ingest(.init(payload: payload), at: SystemClock().now()) else {
                Issue.record("未写入文件夹具"); return
            }
            ids.append(id)
            let detail = try await model.previewDetail(id: id)
            #expect(detail.savedFileCopyIndexes == [0])
            try FileManager.default.removeItem(at: source)
            for _ in 0..<2 {
                guard case .text(let text) = await model.fallbackFileCardPreview(detail) else {
                    Issue.record("已保存文本副本未产生预览"); return
                }
                #expect(text.hasPrefix(expected) && text.utf8.count == 4096)
            }
        }
        #expect(try await store.dragFilesBytes() == 0)
        let reference = try await store.exportAccess(id: try #require(ids.first))
        let bytes = try reference.itemData(index: 0, type: SupportedType.fileURL)
        let restored = try #require(PasteboardItemValue([.init(SupportedType.fileURL, bytes)]).fileURL)
        #expect(try Data(contentsOf: restored).count == 5 * 1024 * 1024)
        #expect(try await store.dragFilesBytes() >= 5 * 1024 * 1024)
    }

    /// 缺失文件和目录明确回退，不生成伪缩略图，也不创建原件。
    @Test func missingAndDirectoryAreUnavailable() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        for url in [root, root.appendingPathComponent("missing.png")] {
            guard case .unavailable = await FileCardPreview.render(fileAt: url) else { Issue.record("失效引用不能生成预览"); continue }
        }
    }

    /// 现有文件历史可直接恢复预览，无需重新复制、改分类、改修订或迁移数据库。
    @Test func existingHistoryReferenceRemainsUnchanged() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("wechat-image"), original = try ImageFixtures.image(width: 100, height: 80)
        try original.write(to: url)
        let store = try HistoryStore(location: root.appendingPathComponent("store")), now = SystemClock().now()
        let payload = ClipboardPayload([.init([.init(SupportedType.fileURL, Data(url.absoluteString.utf8))])])
        guard case .inserted(let id) = try await store.ingest(.init(payload: payload), at: now) else { Issue.record("历史记录fixture写入失败"); return }
        let before = try await store.detail(id: id, at: now)
        let first = try #require(before.payload.fileURLs?.first)
        guard case .image = await FileCardPreview.render(fileAt: first) else { Issue.record("已有记录未恢复预览"); return }
        let after = try await store.detail(id: id, at: now)
        #expect(after.summary.kind == .file)
        #expect(after.payload == before.payload)
        #expect(after.revision == before.revision)
        #expect(try await store.thumbnail(id: id, at: now) == nil) // 外部文件缩略图不写入持久缓存。
        #expect(try Data(contentsOf: url) == original)
    }

    /// 图形不可用时保留 SVG 源码，图形成功时优先显示，原件始终不改写。
    @Test(arguments: [false, true]) func svgKeepsTextFallback(_ succeeds: Bool) async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("drawing.svg")
        let text = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\"><rect width=\"10\" height=\"10\"/></svg>"
        try Data(text.utf8).write(to: url)
        let rendered = await FileCardPreview.render(fileAt: url, document: { _ in succeeds ? .image(Data([1])) : .unavailable })
        switch rendered {
        case .image: #expect(succeeds)
        case .text(let actual): #expect(!succeeds && actual == text)
        case .unavailable: Issue.record("SVG fallback lost")
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == text)
    }
    /// 取消先于安装、晚于安装和成功之后都只能完成一次，迟到回调不能复活内容。
    @Test func previewCancellationCompletesExactlyOnce() async {
        for early in [true, false] {
            let completion = PreviewCompletion()
            if early { completion.cancel() }
            let result: FileCardPreview = await withCheckedContinuation { continuation in
                if completion.install(continuation) {
                    completion.cancel(); completion.finish(.image(Data([1])))
                }
            }
            guard case .unavailable = result else { Issue.record("cancelled preview published"); continue }
            #expect(completion.isCancelled)
        }
        let completion = PreviewCompletion()
        let result: FileCardPreview = await withCheckedContinuation { continuation in
            _ = completion.install(continuation); completion.finish(.image(Data([2]))); completion.cancel()
        }
        guard case .image(let data) = result else { Issue.record("completed preview lost"); return }
        #expect(data == Data([2]))
    }
}

/// 传递假 Quick Look 读取的临时地址，by AI.Coding。
private actor PreviewURLs {
    private(set) var url: URL?
    func store(_ url: URL) { self.url = url }
}
