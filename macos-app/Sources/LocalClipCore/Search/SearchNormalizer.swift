// 字面 NFC / ASCII 折叠；不解释符号或分词，by AI.Coding。
import Foundation
public enum SearchNormalizer {
    /// 仅英文 ASCII 折叠，避免扩展 Unicode 映射改变偏移。
    public static func normalize(_ value: String) -> String {
        var bytes = Array(value.precomposedStringWithCanonicalMapping.utf8)
        for index in bytes.indices where bytes[index] >= 65 && bytes[index] <= 90 { bytes[index] += 32 }
        return String(decoding: bytes, as: UTF8.self)
    }
    /// 在原文字素上寻找映射后的命中，不拿规范化字节偏移截原文。
    public static func context(_ original: String, literal: String) -> String {
        guard !literal.isEmpty else { return String(original.prefix(180)) }
        return context(original, normalized: normalize(original), literal: literal)
    }
    /// 索引正文已经规范化，命中片段复用它，避免再次规范化长文，by AI.Coding。
    static func context(_ original: String, normalized: String, literal: String) -> String {
        guard !literal.isEmpty else { return String(original.prefix(180)) }
        let needle = normalize(literal)
        // 与排序使用同一 UTF-8 字面语义。仅在原文逐字节相同且首个命中的两端均为字素边界时直取。
        if original.utf8.count >= LongTextMatches.minimumSize, original.utf8.count == normalized.utf8.count,
           let offset = firstByteMatch(original, normalized: normalized, needle: needle),
           let lower = String.Index(original.utf8.index(original.startIndex, offsetBy: offset), within: original),
           let upper = String.Index(original.utf8.index(lower, offsetBy: needle.utf8.count), within: original) {
            let start = original.index(lower, offsetBy: -35, limitedBy: original.startIndex) ?? original.startIndex
            let end = original.index(upper, offsetBy: 79, limitedBy: original.endIndex) ?? original.endIndex
            return (start > original.startIndex ? "…" : "") + String(original[start..<end]) + (end < original.endIndex ? "…" : "")
        }
        guard let range = normalized.range(of: needle, options: .literal) else { return String(original.prefix(180)) }
        // NFC及ASCII折叠保持字素次序；按字素序号映射，避免每个字符单独规范化。
        let position = normalized[..<range.lowerBound].count
        let length = normalized[range].count
        let startOffset = max(0, position - 35)
        let start = original.index(original.startIndex, offsetBy: startOffset, limitedBy: original.endIndex) ?? original.endIndex
        // 从片段起点继续前进，避免尾部命中时再次遍历整篇长文；仍按字素截取。
        let end = original.index(start, offsetBy: position - startOffset + length + 79, limitedBy: original.endIndex) ?? original.endIndex
        return (start > original.startIndex ? "…" : "") + String(original[start..<end]) + (end < original.endIndex ? "…" : "")
    }

    private static func firstByteMatch(_ original: String, normalized: String, needle: String) -> Int? {
        var source = original, indexed = normalized, term = needle
        return source.withUTF8 { raw in
            guard let base = raw.baseAddress, indexed.withUTF8({ memcmp(base, $0.baseAddress!, raw.count) == 0 }) else { return nil }
            return term.withUTF8 { bytes in
                guard !bytes.isEmpty, let hit = memmem(base, raw.count, bytes.baseAddress!, bytes.count) else { return nil }
                return UnsafeRawPointer(hit) - UnsafeRawPointer(base)
            }
        }
    }
}
public enum BasicTextDecoder {
    private static let blank = CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "\u{200B}\u{200C}\u{200D}\u{2060}\u{FEFF}"))
    /// 只判断是否存在可见正文，保留原文两端空白和零宽字符。
    static func isBlank(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { blank.contains($0) }
    }
    /// 旧解析器会把带引号属性中 > 与 < 之间的内容写入索引，残片本身未必含有尖括号。
    static func indexedText(_ value: String, containsHTML: Bool = false) -> String? {
        if containsHTML { return nil }
        return isBlank(value) ? nil : value
    }
    /// 采集与存储共用表示优先级，空白表示不遮住同项链接或富文本。
    public static func preferredText(in item: PasteboardItemValue, using extract: (Representation) -> String?) -> String? {
        let hasImage = item.representations.contains { ImageTextJob.imageTypes.contains($0.type) }
            || item.declaredTypes.contains(where: ImageTextJob.imageTypes.contains)
        return preferredText(fallback: item.plainText, hasImage: hasImage, using: extract) { type in
            item.representations.first(where: { $0.type == type })
        }
    }
    /// 导出共用同一优先顺序，仅在前一种表示没有有效内容时继续读盘。
    public static func preferredText(fallback: String?, hasImage: Bool = false, using extract: (Representation) -> String?,
                                     load: (String) throws -> Representation?) rethrows -> String? {
        var whitespace: String?
        var undecodable = false
        for type in [SupportedType.fileURL, SupportedType.string, SupportedType.url, SupportedType.rtf, SupportedType.html] {
            guard let representation = try load(type) else { continue }
            guard let text = extract(representation) else { undecodable = true; continue }
            if !isBlank(text) { return text }
            if whitespace == nil { whitespace = text }
        }
        if let text = fallback, !isBlank(text) { return text }
        // 图片的占位空白不可替代图片。普通文字项的空白仍可作为多项之间的分隔。
        return undecodable || hasImage ? nil : (whitespace ?? fallback)
    }
    /// 基础格式纯文字解码；RTF 由 Mac 层注入无网络解码器。
    public static func extract(_ representation: Representation) -> String? {
        // 文件名和路径参与字面检索，索引仅来自引用，不读取文件内容。
        if representation.type == SupportedType.fileURL {
            return PasteboardItemValue([representation]).fileURL?.path
        }
        if representation.type == SupportedType.string || representation.type == SupportedType.url {
            return String(data: representation.data, encoding: .utf8)
        }
        if representation.type == SupportedType.html, let html = String(data: representation.data, encoding: .utf8) {
            let text = HTMLText.extract(html)
            // 图片外的标签可产生换行。没有可见正文时保留原表示，但不能把这些换行当作可粘贴文字。
            return isBlank(text) && HTMLText.containsImage(representation) ? nil : text
        }
        return nil
    }
}
public enum HTMLText {
    /// 只在引号外结束标签。连续的普通字节一次匹配，避免大图的 Base64 逐字符回溯。
    private static let tagTail = #"(?:[^>"']++|"[^"]*+"|'[^']*+')*+>"#
    package static let tagPattern = "<" + tagTail
    /// 文本与图片标记判定共用非正文过滤，不把脚本、样式或头部声明当作可见内容。
    package static func body(_ html: String) -> String {
        var value = html
        for tag in ["script", "style", "head"] {
            value = value.replacingOccurrences(of: "(?is)<\(tag)\\b" + tagTail + ".*?</\(tag)\\s*>", with: "", options: .regularExpression)
        }
        return value
    }
    /// 采集与原格式合并共用标记判定，不加载图片，不改写 HTML 原始字节。
    package static func containsImage(_ representation: Representation) -> Bool {
        guard representation.type == SupportedType.html,
              let html = String(data: representation.data, encoding: .utf8) else { return false }
        let visible = body(html).replacingOccurrences(of: "(?s)<!--.*?-->", with: "", options: .regularExpression)
        return visible.range(of: "(?i)<(?:img|svg|picture)(?=[\\s/>])", options: .regularExpression) != nil
    }
    /// 本地词法提取，绝不创建浏览器或访问外部图片、脚本、样式。
    public static func extract(_ html: String) -> String {
        var value = body(html)
        value = value.replacingOccurrences(of: "(?i)<br\\s*/?>|</(?:p|div|li|h[1-6])\\s*>", with: "\n", options: .regularExpression)
        value = value.replacingOccurrences(of: "(?s)<!--.*?-->|" + tagPattern, with: "", options: .regularExpression)
        return decodeEntities(value)
    }
    /// 只匹配原输入的一层实体，顺序拼接，避免重复展开及逐实体搬移整段正文。
    public static func decodeEntities(_ value: String) -> String {
        let entities = ["&lt;": "<", "&gt;": ">", "&quot;": "\"", "&apos;": "'", "&nbsp;": " ", "&amp;": "&",
                        "&ZeroWidthSpace;": "\u{200B}", "&zwnj;": "\u{200C}", "&zwj;": "\u{200D}",
                        "&NewLine;": "\n", "&Tab;": "\t", "&NoBreak;": "\u{2060}"]
        guard let regex = try? NSRegularExpression(pattern: "&(?:lt|gt|quot|apos|nbsp|amp|ZeroWidthSpace|zwnj|zwj|NewLine|Tab|NoBreak|#(?:[xX][0-9A-Fa-f]+|[0-9]+));") else { return value }
        let source = value as NSString
        var output = "", offset = 0
        for match in regex.matches(in: value, range: NSRange(location: 0, length: source.length)) {
            output += source.substring(with: NSRange(location: offset, length: match.range.location - offset))
            let token = source.substring(with: match.range)
            if let decoded = entities[token] { output += decoded }
            else {
                let digits = token.dropFirst(2).dropLast()
                let hex = digits.first == "x" || digits.first == "X"
                let number = UInt32(hex ? String(digits.dropFirst()) : String(digits), radix: hex ? 16 : 10)
                output += number.flatMap(UnicodeScalar.init).map(String.init) ?? token
            }
            offset = NSMaxRange(match.range)
        }
        output += source.substring(from: offset)
        return output
    }
}
