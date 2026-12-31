// 同提交、同内容的离屏语义色样本。窗口服务器材质由显式不透明系统色背景代替。
import AppKit
import SwiftUI
import Testing
import LocalClipCore
@testable import LocalClipMac

@MainActor struct OffscreenContrastTests {
    private struct Appearance {
        let dark: Bool
        let increased: Bool
        let active: Bool
        let reducedTransparency: Bool

        var name: String { "\(dark ? "dark" : "light")-\(active ? "active" : "inactive")-\(increased ? "increased" : "standard")-\(reducedTransparency ? "opaque" : "normal")" }
        var appKitName: NSAppearance.Name {
            if increased { return dark ? .accessibilityHighContrastDarkAqua : .accessibilityHighContrastAqua }
            return dark ? .darkAqua : .aqua
        }
    }

    private struct Sample {
        let name: String
        let view: AnyView
        let width: CGFloat
        let threshold: Double
        var isToolbar: Bool { threshold == 3 }
    }

    @Test func semanticColorsAgainstControlledBackgrounds() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try HistoryStore(location: root)
        let url = root.appendingPathComponent("preview-reference.rtf")
        let payload = ClipboardPayload([.init([.init(SupportedType.fileURL, Data(url.absoluteString.utf8))])])
        guard case .inserted(let id) = try await store.ingest(.init(payload: payload), at: SystemClock().now()) else {
            Issue.record("文件记录样本无法入库"); return
        }
        var detail = try await store.detail(id: id, at: SystemClock().now())
        detail.savedFileCopyIndexes = [0]
        let samples = [
            Sample(name: "source", view: AnyView(ClipRecordInfo.SourceLine(detail: detail)), width: 280, threshold: 4.5),
            Sample(name: "file-note", view: AnyView(ClipRecordInfo.Notes(detail: detail)), width: 280, threshold: 4.5),
            Sample(name: "filter", view: AnyView(ToolbarIconButton(symbol: "line.3.horizontal.decrease", help: "筛选") {}), width: 32, threshold: 3),
            Sample(name: "more", view: AnyView(HistoryToolbarMoreIcon()), width: 32, threshold: 3),
            Sample(name: "close", view: AnyView(ToolbarIconButton(symbol: "xmark", help: "关闭") {}), width: 32, threshold: 3)
        ]
        let directory = ProcessInfo.processInfo.environment["LOCALCLIP_OFFSCREEN_CONTRAST_OUTPUT"].map { URL(fileURLWithPath: $0) }
        if let directory { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        for dark in [false, true] {
            for increased in [false, true] {
                for active in [false, true] {
                    for reducedTransparency in [false, true] {
                        let appearance = Appearance(dark: dark, increased: increased, active: active, reducedTransparency: reducedTransparency)
                        try check(samples, under: appearance, directory: directory)
                    }
                }
            }
        }
    }

    private func check(_ samples: [Sample], under appearance: Appearance, directory: URL?) throws {
        let native = try #require(NSAppearance(named: appearance.appKitName))
        var imageResults: [String: CGImage] = [:]
        native.performAsCurrentDrawingAppearance {
            let solid = Color(nsColor: NSColor.windowBackgroundColor.withAlphaComponent(1))
            let fixedBackdrop = Color(nsColor: NSColor.underPageBackgroundColor.withAlphaComponent(1))
            for sample in samples {
                // 常规工具栏采用产品的语义 tint 和固定参考底；系统合成器会随屏幕背后的内容变化。
                let content = sample.view.frame(width: sample.width, alignment: sample.isToolbar ? .center : .leading)
                    .padding(4)
                    .background {
                        if sample.isToolbar && !appearance.reducedTransparency {
                            fixedBackdrop.overlay(solid.opacity(LCStyle.panelTint))
                        } else { solid }
                    }
                    .environment(\.colorScheme, appearance.dark ? .dark : .light)
                    .environment(\._colorSchemeContrast, appearance.increased ? .increased : .standard)
                    .environment(\.appearsActive, appearance.active)
                let renderer = ImageRenderer(content: content)
                renderer.scale = 3
                renderer.isOpaque = true
                imageResults[sample.name] = renderer.cgImage
            }
        }
        var ratios: [String] = []
        for sample in samples {
            let image = try #require(imageResults[sample.name])
            let result = try contrastOfRenderedPixels(image)
            #expect(result.painted > 20, "\(appearance.name)/\(sample.name) 缺少可测量的前景")
            #expect(result.ratio >= sample.threshold, "\(appearance.name)/\(sample.name): \(result.ratio)")
            ratios.append("\(sample.name)=\(String(format: "%.3f", result.ratio))")
            if let directory {
                let data = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
                try data.write(to: directory.appendingPathComponent("\(appearance.name)-\(sample.name).png"))
            }
        }
        print("OFFSCREEN_CONTRAST \(appearance.name) \(ratios.joined(separator: " "))")
    }

    /// 用边角不透明背景测每个已画像素，用第95百分位的笔画对比避免抗锯齿与单个异常亮点支配结论。
    private func contrastOfRenderedPixels(_ image: CGImage) throws -> (ratio: Double, painted: Int) {
        let stride = image.width * 4
        let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: stride, space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        let linear = (0...255).map { byte in
            let value = Double(byte) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        func brightness(_ offset: Int) -> Double {
            0.2126 * linear[Int(pixels[offset])] + 0.7152 * linear[Int(pixels[offset + 1])] + 0.0722 * linear[Int(pixels[offset + 2])]
        }
        try #require(pixels[3] == 255)
        let background = brightness(0)
        var values: [Double] = []
        for offset in Swift.stride(from: 0, to: image.height * stride, by: 4) {
            let foreground = brightness(offset)
            if abs(foreground - background) < 0.001 { continue }
            values.append((max(foreground, background) + 0.05) / (min(foreground, background) + 0.05))
        }
        values.sort()
        guard !values.isEmpty else { return (1, 0) }
        return (values[Int(Double(values.count - 1) * 0.95)], values.count)
    }
}
