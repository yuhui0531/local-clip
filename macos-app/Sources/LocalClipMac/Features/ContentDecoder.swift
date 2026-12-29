// 原生 RTF 与无网络 HTML 纯文字提取，by AI.Coding。
import AppKit
import LocalClipCore
public enum ContentDecoder {
    /// HTML 不交给 AppKit HTML importer，避免远程资源加载。
    public static func extract(_ representation: Representation) -> String? {
        if representation.type == SupportedType.rtf { return NSAttributedString(rtf: representation.data, documentAttributes: nil)?.string }
        return BasicTextDecoder.extract(representation)
    }
    /// 后台只操作不可变 Data 和局部解码对象，完成后随快照传递解析结果。
    public static func decode(_ snapshot: ClipboardSnapshot) -> ClipboardSnapshot {
        var snapshot = snapshot
        snapshot.prepareText(using: extract)
        return snapshot
    }
}
