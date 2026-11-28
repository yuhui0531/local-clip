// 目标身份、权限与粘贴事件的唯一系统边界，by AI.Coding。
import AppKit
// C SDK把只读使用的AX提示常量导入为共享变量；限定当前C接口的并发边界，实际调用仍限定主线程。
@preconcurrency import ApplicationServices
import Carbon
import OSLog
import LocalClipCore
@MainActor public final class MacApplicationClient: ApplicationClient {
    private var focusTarget: TargetToken?
    private var rememberedFocus: AXUIElement?
    private var rememberedTerminalContext: Bool?
    /// 打开面板时取不到控件身份（如Electron未开放AX树）时退化为应用级目标，粘贴时按当前焦点核对，by AI.Coding。
    private var focusFollowsTarget = false
    private let logger = Logger(subsystem: "local.localclip.dev", category: "Paste")
    public private(set) var pasteFailureReason: String?
    /// 仅用户开启阶段计时时采集总AX阶段耗时，不记录正文，by AI.Coding。
    public var timingEnabled = false
    public init() {}
    /// 只为智能文件转换分类，不收紧原生粘贴焦点检查；不读取输入框正文，by AI.Coding。
    public func pasteTargetKind(_ target: TargetToken) -> PasteTargetKind {
        pasteTargetKind(target, smartPasteEditorBundleIDs: [])
    }
    /// AXWindow仅由用户明确加入的编辑器应用启用，仍拒绝终端应用和终端祖先，by AI.Coding。
    public func pasteTargetKind(_ target: TargetToken, smartPasteEditorBundleIDs: Set<String>) -> PasteTargetKind {
        guard isAlive(target) else { return .unknown }
        if target.bundleID == "com.apple.finder" { return .files }
        guard permitted, focusTarget == target, let rememberedFocus,
              let focused = focusedElement(in: target), CFEqual(focused, rememberedFocus),
              attribute(kAXEnabledAttribute, of: focused) as? Bool != false else { return .unknown }
        let role = attribute(kAXRoleAttribute, of: focused) as? String ?? ""
        let subrole = attribute(kAXSubroleAttribute, of: focused) as? String ?? ""
        let editable = attribute("AXEditable", of: focused) as? Bool
        var settable: DarwinBoolean = false
        if ["AXGroup", "AXDocument", "AXWebArea"].contains(role), editable == nil {
            _ = AXUIElementIsAttributeSettable(focused, kAXSelectedTextRangeAttribute as CFString, &settable)
        }
        let inTerminal = rememberedTerminalContext ?? terminalContext(focused)
        return Self.classifyTextMetadata(role: role, subrole: subrole, editable: editable, selectedRangeSettable: settable.boolValue,
                                         bundleID: target.bundleID, terminalContext: inTerminal,
                                         smartPasteEditorBundleIDs: smartPasteEditorBundleIDs)
    }
    /// 文本角色与明确编辑能力是转换依据；安全文本、只读及未知画布都保持原文件，by AI.Coding。
    static func classifyTextMetadata(role: String, subrole: String, editable: Bool?, selectedRangeSettable: Bool,
                                     bundleID: String = "", terminalContext: Bool = false,
                                     smartPasteEditorBundleIDs: Set<String> = []) -> PasteTargetKind {
        // 终端的文本角色不能证明是编辑器，未知窗口也不做整文件转换。
        let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "dev.warp.Warp", "net.kovidgoyal.kitty", "com.mitchellh.ghostty", "org.alacritty", "io.alacritty"]
        guard !terminals.contains(bundleID), !terminalContext else { return .unknown }
        guard subrole != "AXSecureTextField", editable != false else { return .unknown }
        if role == "AXWindow" { return smartPasteEditorBundleIDs.contains(bundleID) ? .text : .unknown }
        if ["AXTextArea", "AXTextField", "AXSearchField"].contains(role) { return .text }
        if ["AXGroup", "AXDocument", "AXWebArea"].contains(role), editable == true || selectedRangeSettable { return .text }
        return .unknown
    }
    /// 只查询控件身份/描述及祖先，不读取正文；嵌入式终端保持文件行为。
    private func terminalContext(_ element: AXUIElement) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<8 {
            guard let node = current else { break }
            for name in ["AXIdentifier", "AXDescription", "AXRoleDescription"] {
                if let value = attribute(name, of: node) as? String,
                   Self.isTerminalMetadata(value) { return true }
            }
            if (attribute(kAXRoleAttribute, of: node) as? String) == "AXWindow" { break }
            guard let parent = attribute("AXParent", of: node), CFGetTypeID(parent) == AXUIElementGetTypeID(),
                  !CFEqual(parent, node) else { break }
            current = (parent as! AXUIElement)
        }
        return false
    }
    /// 常见辅助功能标识支持英文及中文终端描述。
    static func isTerminalMetadata(_ value: String) -> Bool {
        value.localizedCaseInsensitiveContains("terminal") || value.contains("终端")
    }
    /// 安全输入启用或聚焦控件为密码框时返回 true，不读取控件正文，by AI.Coding。
    public func isSecureInputFocused(in target: TargetToken?) -> Bool {
        if IsSecureEventInputEnabled() { return true }
        guard let target, permitted, isAlive(target) else { return false }
        let element = (focusTarget == target ? rememberedFocus : nil) ?? focusedElement(in: target)
        guard let element else { return false }
        let role = attribute(kAXRoleAttribute, of: element) as? String ?? ""
        let subrole = attribute(kAXSubroleAttribute, of: element) as? String ?? ""
        return Self.isSecureInputMetadata(role: role, subrole: subrole)
    }
    static func isSecureInputMetadata(role: String, subrole: String) -> Bool {
        subrole == "AXSecureTextField" || role == "AXSecureTextField"
    }
    /// 主线程读取当前焦点光标矩形并转换到 AppKit 坐标；Electron 等未暴露 AX 边界时返回 nil 由调用方降级，by AI.Coding。
    public func focusedCaretRect(in target: TargetToken?) -> NSRect? {
        guard let target, permitted, isAlive(target) else { return nil }
        let element = (focusTarget == target ? rememberedFocus : nil) ?? focusedElement(in: target)
        guard let element else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.1)
        guard let rangeValue = attribute(kAXSelectedTextRangeAttribute, of: element),
              CFGetTypeID(rangeValue) == AXValueGetTypeID() else { return nil }
        var boundsRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeValue,
            &boundsRef
        ) == .success, let boundsRef, CFGetTypeID(boundsRef) == AXValueGetTypeID() else { return nil }
        var axRect = CGRect.zero
        guard AXValueGetValue(unsafeDowncast(boundsRef, to: AXValue.self), .cgRect, &axRect) else { return nil }
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? NSScreen.main?.frame.maxY ?? 0
        return Self.appKitRect(fromAXRect: axRect, primaryScreenMaxY: primaryMaxY)
    }
    /// AX 坐标（主屏左上原点、Y 向下）转换为 AppKit 坐标（主屏左下原点、Y 向上），无效或全零矩形返回 nil，by AI.Coding。
    static func appKitRect(fromAXRect axRect: CGRect, primaryScreenMaxY: CGFloat) -> NSRect? {
        guard primaryScreenMaxY > 0,
              axRect.origin.x.isFinite, axRect.origin.y.isFinite,
              axRect.size.width.isFinite, axRect.size.height.isFinite,
              axRect.size.width >= 0, axRect.size.height >= 0,
              axRect.size.width > 0 || axRect.size.height > 0 else { return nil }
        return NSRect(
            x: axRect.origin.x,
            y: primaryScreenMaxY - axRect.origin.y - axRect.size.height,
            width: axRect.size.width,
            height: axRect.size.height
        )
    }
    public var permitted: Bool { AXIsProcessTrusted() }
    /// 用户点击粘贴但未授权时打开授权向导，不修改系统权限数据库，by AI.Coding。
    public func requestPastePermission() {
        AccessibilityGuide.shared.show(skipIntro: false)
        logger.notice("stage=permission_required")
    }
    /// 显示已记住的目标，便于用户确认恢复对象；过期身份不借用同 PID 的新进程名，by AI.Coding。
    public static func targetName(_ target: TargetToken?) -> String {
        guard let target, let app = NSRunningApplication(processIdentifier: target.pid), !app.isTerminated,
              app.bundleIdentifier == target.bundleID, app.launchDate?.timeIntervalSince1970 == target.launchedAt else { return "未指定有效目标" }
        return app.localizedName ?? target.bundleID
    }
    /// 面板打开前保存 PID + bundle + 启动身份，不依赖 PID 单独匹配。
    public func target() -> TargetToken? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let bundle = app.bundleIdentifier, let date = app.launchDate else { return nil }
        return .init(pid: app.processIdentifier, bundleID: bundle, launchedAt: date.timeIntervalSince1970)
    }
    /// PID 重用和已退出均拒绝。
    public func isAlive(_ target: TargetToken) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: target.pid), !app.isTerminated else { return false }
        return app.bundleIdentifier == target.bundleID && app.launchDate?.timeIntervalSince1970 == target.launchedAt
    }
    /// 发送前必须确认为记住的应用。
    public func isFrontmost(_ target: TargetToken) -> Bool { isAlive(target) && NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid }
    /// 打开面板前只记住目标焦点身份，不读取控件内容；无授权时保留复制回退。
    public func rememberFocus(for target: TargetToken?) {
        let began = ContinuousClock.now
        defer { if timingEnabled { StageTiming.record("ax_remember_focus", since: began, count: 1) } }
        focusTarget = target; rememberedFocus = nil; rememberedTerminalContext = nil; pasteFailureReason = nil; focusFollowsTarget = false
        guard let target, permitted, isFrontmost(target) else {
            reject(permitted ? "未记住目标焦点" : "当前LocalClip尚未获得辅助功能权限")
            return
        }
        // 已暴露焦点时不切换Electron的辅助模式：实际VS Code会重建AX控件身份，
        // 使原焦点检查失效。直接读取当前已暴露的编辑控件元数据，保持目标状态不变。
        rememberedFocus = focusedElement(in: target)
        if let rememberedFocus { rememberedTerminalContext = terminalContext(rememberedFocus) }
        else {
            // Electron默认不暴露AX树：仅在取不到焦点时开启，开启会重建控件身份，因此本次不保存旧身份，
            // 改为粘贴时读取当前焦点；后续打开面板即可正常记住原控件，by AI.Coding。
            focusFollowsTarget = true
            let application = AXUIElementCreateApplication(target.pid)
            // 与焦点查询同样限时，无响应应用不能卡住打开面板。
            AXUIElementSetMessagingTimeout(application, 0.1)
            AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        logger.notice("stage=remember_focus pid=\(target.pid) captured=\(self.rememberedFocus != nil)")
    }
    /// 核对原焦点即可；编辑器、文档、画布等由目标应用处理原生粘贴。
    public func isPasteFocusReady(_ target: TargetToken) -> Bool {
        let began = ContinuousClock.now
        defer { if timingEnabled { StageTiming.record("ax_focus_check", since: began, count: 1) } }
        guard focusTarget == target else { return reject("未记住目标应用") }
        if focusFollowsTarget, rememberedFocus == nil {
            // 应用级目标：前台身份由调用方核对。首次读到的焦点即固定为本次目标，后续复查按严格身份比对，
            // 读取文件期间焦点移到终端面板等也不会把正文发往新控件；一直读不到焦点时仅凭前台应用粘贴。
            rememberedFocus = focusedElement(in: target)
            guard let rememberedFocus else { pasteFailureReason = nil; return true }
            rememberedTerminalContext = terminalContext(rememberedFocus)
        }
        guard let rememberedFocus else { return reject("未记住目标焦点") }
        guard let focused = focusedElement(in: target), CFEqual(rememberedFocus, focused) else { return reject("原目标焦点尚未恢复或已经改变") }
        let enabled = attribute(kAXEnabledAttribute, of: focused) as? Bool
        // 原生粘贴不要求文本角色/AXIsEditable/AXValue setter；这些条件会误拒自绘编辑器及非文本目标。
        // 仍保留原控件身份和明确禁用状态检查，未知可选属性不当作禁用。
        guard enabled != false else { return reject("目标焦点控件已禁用") }
        pasteFailureReason = nil
        return true
    }
    /// 只恢复打开面板前保存的同一控件焦点，不设置正文，不按应用名称分支。
    public func restorePasteFocus(_ target: TargetToken) -> Bool {
        guard permitted, isFrontmost(target), focusTarget == target, let rememberedFocus else { return false }
        if isPasteFocusReady(target) { return true }
        var pid: pid_t = 0
        guard AXUIElementGetPid(rememberedFocus, &pid) == .success, pid == target.pid else { return false }
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(rememberedFocus, kAXFocusedAttribute as CFString, &settable) == .success, settable.boolValue else { return false }
        return AXUIElementSetAttributeValue(rememberedFocus, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }
    /// 日志仅含固定原因与状态，无输入框内容、剪贴板正文、文件路径或URL。
    @discardableResult private func reject(_ reason: String) -> Bool {
        if pasteFailureReason != reason { logger.notice("stage=focus_rejected reason=\(reason, privacy: .public)") }
        pasteFailureReason = reason
        return false
    }
    /// 给无响应应用设置短超时，避免原生查询长时间卡住面板。
    private func focusedElement(in target: TargetToken) -> AXUIElement? {
        let application = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(application, 0.1)
        guard let value = attribute(kAXFocusedUIElementAttribute, of: application),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.1)
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid == target.pid else { return nil }
        return element
    }
    /// 统一读取身份/角色元数据，失败时不给未知目标发送输入。
    private func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
    /// 最多一次激活，后续由协调层观察，不循环抢焦点。
    public func activate(_ target: TargetToken) -> Bool {
        guard isAlive(target), let app = NSRunningApplication(processIdentifier: target.pid) else { return false }
        return app.activate(options: [])
    }
    /// 紧邻发送核对原焦点身份与前台，Command-V由目标应用处理格式和插入行为。
    /// AX检查可能耗时，必须在检查结束之后紧邻事件再次核对剪贴板收据。
    public func sendPaste(_ target: TargetToken, ifClipboardUnchanged stillValid: () -> Bool) -> Bool {
        guard permitted, isFrontmost(target), isPasteFocusReady(target),
              permitted, isFrontmost(target), let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else { return false }
        down.flags = .maskCommand; up.flags = .maskCommand
        guard stillValid(), permitted, isFrontmost(target) else { return false }
        // 向已核对的应用进程投递一次按键，避免全局HID路由仍指向刚关闭的面板。
        down.postToPid(target.pid); up.postToPid(target.pid)
        logger.notice("stage=command_sent pid=\(target.pid)")
        return true
    }
    /// 仅打开权限页面；授权由用户操作。
    public static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(url) }
    }
    #if DEBUG
    /// 隔离验收仅记录角色及能力，不读取第三方正文、路径或剪贴板内容，by AI.Coding。
    public func focusDiagnostic(_ target: TargetToken) -> [String: Any] {
        var result: [String: Any] = ["permitted": permitted, "bundleID": target.bundleID, "frontmost": isFrontmost(target), "remembered": rememberedFocus != nil, "kind": String(describing: pasteTargetKind(target))]
        if let focused = focusedElement(in: target) {
            result["role"] = attribute(kAXRoleAttribute, of: focused) as? String ?? ""
            result["subrole"] = attribute(kAXSubroleAttribute, of: focused) as? String ?? ""
            result["editable"] = attribute("AXEditable", of: focused) as? Bool
            result["sameFocus"] = rememberedFocus.map { CFEqual($0, focused) } ?? false
        }
        return result
    }
    #endif
}
