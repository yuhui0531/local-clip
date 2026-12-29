// 批量输出在后台生成，原始历史不改写，by AI.Coding。
import AppKit
import LocalClipCore
public enum OutputComposer {
    /// 文字按记录与项目顺序组合；混合内容保留每项，不能丢弃非文本内容。
    public static func combine(_ records: [ClipboardPayload], format: OutputFormat, join: JoinStyle = .newline) throws -> ClipboardPayload {
        guard !records.isEmpty else { throw StoreError.notFound }
        try OutputBudget.validate(records)
        // 换行以外的合并方式只输出纯文本，每条记录为一个元素；任一记录无纯文本即拒绝，不静默丢项，by AI.Coding。
        if join != .newline {
            let values = records.map(\.plainText)
            guard values.allSatisfy({ $0 != nil }) else { throw StoreError.corruptPayload }
            let text = join.join(values.compactMap { $0 })
            let result = ClipboardPayload([.init([Representation(SupportedType.string, Data(text.utf8))], plainText: text)])
            try OutputBudget.validate([result])
            return result
        }
        let items = records.flatMap(\.items)
        guard format != .plainText || items.allSatisfy({ $0.plainText != nil }) else { throw StoreError.corruptPayload }
        if format == .original, records.count == 1 { return records[0] }
        // 富文本拼接只合成文字和样式。原格式包含图片时保留有序原项，避免丢掉内嵌图像。
        let textual = format == .original && items.allSatisfy { item in
            item.plainText != nil && item.fileURL == nil && item.representations.allSatisfy {
                [SupportedType.string, SupportedType.url, SupportedType.rtf, SupportedType.html].contains($0.type)
                    && !HTMLText.containsImage($0)
            }
        }
        if format == .plainText || textual {
            let plain = items.compactMap(\.plainText).joined(separator: "\n")
            var representations = [Representation(SupportedType.string, Data(plain.utf8))]
            if format == .original {
                let attributed = NSMutableAttributedString(string: "")
                for (index, item) in items.enumerated() {
                    try Task.checkCancellation()
                    if index > 0 { attributed.append(NSAttributedString(string: "\n")) }
                    attributed.append(RichContent.attributed(item))
                }
                let range = NSRange(location: 0, length: attributed.length)
                if let data = attributed.rtf(from: range, documentAttributes: [:]) { representations.append(.init(SupportedType.rtf, data)) }
                let html = try attributed.data(from: range, documentAttributes: [.documentType: NSAttributedString.DocumentType.html])
                representations.append(.init(SupportedType.html, html))
            }
            let result = ClipboardPayload([.init(representations, plainText: plain)])
            do { try OutputBudget.validate([result]) }
            catch OutputBudget.exceeded {
                // 纯文字源没有样式可丢；只在附加的合成格式撑爆预算时退回完整正文。
                // 含真实RTF/HTML的来源仍整体报错，不丢其原格式；普通小输出保留既有合并表示。
                guard format == .original, items.allSatisfy({ $0.representations.allSatisfy { [SupportedType.string, SupportedType.url].contains($0.type) } }) else { throw OutputBudget.exceeded }
                let textOnly = ClipboardPayload([.init([representations[0]], plainText: plain)])
                try OutputBudget.validate([textOnly])
                return textOnly
            }
            return result
        }
        // 系统多项消费由目标决定；输出保留完整有序项目。
        return .init(items)
    }
    /// 转换只作用于本次输出：先按纯文本合并，再转换，只写纯文本表示，by AI.Coding。
    public static func transform(_ payload: ClipboardPayload, _ transform: TextTransform, language: String?) throws -> ClipboardPayload {
        guard let text = payload.plainText else { throw StoreError.corruptPayload }
        let output = try transform.apply(text, language: language)
        let result = ClipboardPayload([.init([Representation(SupportedType.string, Data(output.utf8))], plainText: output)])
        try OutputBudget.validate([result])
        return result
    }
}
