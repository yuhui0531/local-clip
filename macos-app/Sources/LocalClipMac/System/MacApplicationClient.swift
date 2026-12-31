// 目标身份、权限与粘贴事件的唯一系统边界，by AI.Coding。
import AppKit
// C SDK把只读使用的AX提示常量导入为共享变量；限定当前C接口的并发边界，实际调用仍限定主线程。
@preconcurrency import ApplicationServices
import Carbon
import OSLog
import LocalClipCore
/// 异步恢复焦点期间，新的面板会话不能替换本次请求记住的控件。
@MainActor protocol PasteSessionProviding: ApplicationClient {
    func pasteSession(for target: TargetToken) -> any ApplicationClient
    func queuePasteSession(for target: TargetToken) -> any ApplicationClient
    var terminalFocusFailure: String? { get }
}
extension PasteSessionProviding {
    func queuePasteSession(for target: TargetToken) -> any ApplicationClient { pasteSession(for: target) }
    var terminalFocusFailure: String? { nil }
}
@MainActor public final class MacApplicationClient: ApplicationClient, PasteSessionProviding {
    private var focusTarget: TargetToken?
    private var rememberedFocus: AXUIElement?
    private var queueWindow: WeChatQueueWindow?
    private var queueInput: [UInt32]?
    private(set) var terminalFocusFailure: String?
    private let logger = Logger(subsystem: "local.localclip.dev", category: "Paste")
    public private(set) var pasteFailureReason: String?
    /// 仅用户开启阶段计时时采集总AX阶段耗时，不记录正文，by AI.Coding。
    public var timingEnabled = false
    public init() {}
    func pasteSession(for target: TargetToken) -> any ApplicationClient {
        let session = MacApplicationClient()
        session.timingEnabled = timingEnabled
        session.focusTarget = target
        if focusTarget == target { session.rememberedFocus = rememberedFocus }
        return session
    }
    /// 队列在前台直接触发，独立记录本次按键的目标，不借用或覆盖历史面板的控件。
    func queuePasteSession(for target: TargetToken) -> any ApplicationClient {
        let session = MacApplicationClient()
        session.timingEnabled = timingEnabled
        guard session.permitted, session.isFrontmost(target) else {
            session.terminalFocusFailure = "请先切换到目标应用"
            return session
        }
        if WeChatQueueWindow.isWeChat(target) {
            // 微信队列不可在首次超时后启用辅助模式再认领新控件。仅明确无控件时才降级。
            session.focusTarget = target
            if let input = WeChatQueueWindow.inputSnapshot(for: target) {
                session.queueInput = input
                let focus = session.readFocusedElement(in: target)
                let role = focus.element.flatMap { session.attribute(kAXRoleAttribute, of: $0) as? String }
                switch WeChatQueueWindow.focusPolicy(focus.status, role: role,
                                                     initial: input, current: WeChatQueueWindow.inputSnapshot(for: target)) {
                case .element: session.rememberedFocus = focus.element
                case .window:
                    session.queueWindow = WeChatQueueWindow.capture(target: target, input: input)
                    logger.notice("stage=queue_window pid=\(target.pid) captured=\(session.queueWindow != nil)")
                case .stop: break
                }
            }
        } else {
            session.rememberFocus(for: target)
        }
        guard session.isFrontmost(target) else {
            session.terminalFocusFailure = "请先切换到目标应用"
            return session
        }
        if session.rememberedFocus == nil && session.queueWindow == nil {
            // 没有原始身份时，等待不会恢复它，也不能事后认领另一个输入位置。
            session.terminalFocusFailure = "无法确认输入位置，请在目标处按 ⌘V"
        }
        return session
    }
    /// 只为智能文件转换分类，不收紧原生粘贴焦点检查；不读取输入框正文，by AI.Coding。
    public func pasteTargetKind(_ target: TargetToken) -> PasteTargetKind {
        pasteTargetKind(target, smartPasteEditorBundleIDs: [])
    }
    /// AXWindow仅由用户明确加入的编辑器应用启用，仍拒绝终端应用和终端祖先，by AI.Coding。
    public func pasteTargetKind(_ target: TargetToken, smartPasteEditorBundleIDs: Set<String>) -> PasteTargetKind {
        guard isAlive(target) else { return .unknown }
        if target.bundleID == "com.apple.finder" { return .files }
        guard smartPasteEditorBundleIDs.contains(target.bundleID), !IsSecureEventInputEnabled(),
              permitted, focusTarget == target, let rememberedFocus,
              let focused = focusedElement(in: target), CFEqual(focused, rememberedFocus),
              attribute(kAXEnabledAttribute, of: focused) as? Bool != false else { return .unknown }
        let role = attribute(kAXRoleAttribute, of: focused) as? String ?? ""
        let subrole = attribute(kAXSubroleAttribute, of: focused) as? String ?? ""
        let editable = attribute("AXEditable", of: focused) as? Bool
        var settable: DarwinBoolean = false
        if ["AXGroup", "AXDocument", "AXWebArea"].contains(role), editable == nil {
            _ = AXUIElementIsAttributeSettable(focused, kAXSelectedTextRangeAttribute as CFString, &settable)
        }
        return Self.classifyTextMetadata(role: role, subrole: subrole, editable: editable, selectedRangeSettable: settable.boolValue,
                                         bundleID: target.bundleID, terminalContext: terminalContext(focused),
                                         smartPasteEditorBundleIDs: smartPasteEditorBundleIDs)
    }
    /// 文本角色与明确编辑能力是转换依据；安全文本、只读及未知画布都保持原文件，by AI.Coding。
    static func classifyTextMetadata(role: String, subrole: String, editable: Bool?, selectedRangeSettable: Bool,
                                     bundleID: String = "", terminalContext: Bool = false,
                                     smartPasteEditorBundleIDs: Set<String> = []) -> PasteTargetKind {
        // 终端的文本角色不能证明是编辑器，未知窗口也不做整文件转换。
        let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "dev.warp.Warp", "net.kovidgoyal.kitty", "com.mitchellh.ghostty", "org.alacritty", "io.alacritty"]
        guard !bundleID.isEmpty, smartPasteEditorBundleIDs.contains(bundleID),
              !terminals.contains(bundleID), !terminalContext else { return .unknown }
        guard !isSecureInputMetadata(role: role, subrole: subrole), editable != false else { return .unknown }
        if role == "AXWindow" { return .text }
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
        guard let element = focusedElement(in: target) else { return false }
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
        focusTarget = target; rememberedFocus = nil; pasteFailureReason = nil
        guard let target, permitted, isFrontmost(target) else {
            reject(permitted ? "未记住目标焦点" : "当前LocalClip尚未获得辅助功能权限")
            return
        }
        // 已暴露焦点时不切换Electron的辅助模式：实际VS Code会重建AX控件身份，
        // 使原焦点检查失效。直接读取当前已暴露的编辑控件元数据，保持目标状态不变。
        rememberedFocus = focusedElement(in: target)
        if rememberedFocus == nil {
            // Electron 开启辅助模式后只在原应用仍居前时补取一次，不把粘贴时的新控件当成原目标。
            let application = AXUIElementCreateApplication(target.pid)
            // 与焦点查询同样限时，无响应应用不能卡住打开面板。
            AXUIElementSetMessagingTimeout(application, 0.1)
            AXUIElementSetAttributeValue(application, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            if isFrontmost(target) { rememberedFocus = focusedElement(in: target) }
        }
        logger.notice("stage=remember_focus pid=\(target.pid) captured=\(self.rememberedFocus != nil)")
    }
    /// 核对原焦点即可；编辑器、文档、画布等由目标应用处理原生粘贴。
    public func isPasteFocusReady(_ target: TargetToken) -> Bool {
        let began = ContinuousClock.now
        defer { if timingEnabled { StageTiming.record("ax_focus_check", since: began, count: 1) } }
        guard focusTarget == target else { return reject("未记住目标应用") }
        if let terminalFocusFailure { return reject(terminalFocusFailure) }
        guard checkQueueInput(target) else { return false }
        if let queueWindow {
            // 一旦观察到切窗、用户输入或新控件，本次操作永久失效，即使随后切回也不补发。
            guard permitted, isFrontmost(target), queueWindow.matches(target) else { return rejectQueueFocusChange() }
            return true
        }
        guard let rememberedFocus else { return reject("未记住目标焦点") }
        guard let focused = focusedElement(in: target), CFEqual(rememberedFocus, focused) else { return reject("原目标焦点尚未恢复或已经改变") }
        guard let role = attribute(kAXRoleAttribute, of: focused) as? String, !role.isEmpty else { return reject("无法确认目标控件") }
        if queueInput != nil, !WeChatQueueWindow.hasControlIdentity(role) { return rejectQueueFocusChange() }
        let subrole = attribute(kAXSubroleAttribute, of: focused) as? String ?? ""
        guard !IsSecureEventInputEnabled(), !Self.isSecureInputMetadata(role: role, subrole: subrole) else { return reject("当前处于安全输入状态") }
        let enabled = attribute(kAXEnabledAttribute, of: focused) as? Bool
        // 原生粘贴不要求文本角色/AXIsEditable/AXValue setter；这些条件会误拒自绘编辑器及非文本目标。
        // 仍保留原控件身份和明确禁用状态检查，未知可选属性不当作禁用。
        guard enabled != false else { return reject("目标焦点控件已禁用") }
        guard checkQueueInput(target) else { return false }
        pasteFailureReason = nil
        return true
    }
    /// 只恢复打开面板前保存的同一控件焦点，不设置正文，不按应用名称分支。
    public func restorePasteFocus(_ target: TargetToken) -> Bool {
        guard permitted, isFrontmost(target), focusTarget == target, let rememberedFocus, checkQueueInput(target) else { return false }
        // 已经切到另一个输入框时不抢回原焦点。
        if focusedElement(in: target) != nil { return isPasteFocusReady(target) }
        guard !IsSecureEventInputEnabled() else { return false }
        var pid: pid_t = 0
        guard AXUIElementGetPid(rememberedFocus, &pid) == .success, pid == target.pid else { return false }
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(rememberedFocus, kAXFocusedAttribute as CFString, &settable) == .success, settable.boolValue else { return false }
        guard checkQueueInput(target) else { return false }
        return AXUIElementSetAttributeValue(rememberedFocus, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }
    /// 微信队列从接受快捷键到发送命令保留同一份输入快照，包含返回真实控件的情况。
    private func checkQueueInput(_ target: TargetToken) -> Bool {
        guard let queueInput else { return true }
        guard queueInput == WeChatQueueWindow.inputSnapshot(for: target) else { return rejectQueueFocusChange() }
        return true
    }
    /// 一旦看到无法安全使用的焦点，本次不再重新认领目标。
    private func rejectQueueFocusChange() -> Bool {
        let reason = "微信窗口或输入位置已变化"
        terminalFocusFailure = reason
        return reject(reason)
    }
    /// 日志仅含固定原因与状态，无输入框内容、剪贴板正文、文件路径或URL。
    @discardableResult private func reject(_ reason: String) -> Bool {
        if pasteFailureReason != reason { logger.notice("stage=focus_rejected reason=\(reason, privacy: .public)") }
        pasteFailureReason = reason
        return false
    }
    /// 给无响应应用设置短超时，避免原生查询长时间卡住面板。
    private func focusedElement(in target: TargetToken) -> AXUIElement? {
        readFocusedElement(in: target).element
    }
    /// 保留首次 AX 状态，仅返回身份匹配的控件。成功但数据异常与不支持属性分开处理，by AI.Coding。
    private func readFocusedElement(in target: TargetToken) -> (status: AXError, element: AXUIElement?) {
        let application = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(application, 0.1)
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &value)
        guard status == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return (status, nil) }
        let element = value as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.1)
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid == target.pid else { return (status, nil) }
        return (status, element)
    }
    /// 统一读取身份/角色元数据，失败时不给未知目标发送输入。
    private func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
    /// 最多一次激活，后续由协调层观察，不循环抢焦点。
    public func activate(_ target: TargetToken) -> Bool {
        // 窗口级核对仅适用于一直在前台的微信，不能靠重新激活恢复。
        guard queueWindow == nil, isAlive(target), let app = NSRunningApplication(processIdentifier: target.pid) else { return false }
        return app.activate(options: [])
    }
    /// 紧邻发送核对原焦点身份与前台，Command-V由目标应用处理格式和插入行为。
    /// AX检查可能耗时，必须在检查结束之后紧邻事件再次核对剪贴板收据。
    public func sendPaste(_ target: TargetToken, ifClipboardUnchanged stillValid: () -> Bool) -> Bool {
        guard permitted, isFrontmost(target), isPasteFocusReady(target),
              permitted, isFrontmost(target), let events = Self.makePasteKeyEvents() else { return false }
        guard stillValid(), permitted, isFrontmost(target), !IsSecureEventInputEnabled(), checkQueueInput(target) else { return false }
        // 向已核对的应用进程投递一次按键，避免全局HID路由仍指向刚关闭的面板。
        events.down.postToPid(target.pid); events.up.postToPid(target.pid)
        logger.notice("stage=command_sent pid=\(target.pid)")
        return true
    }
    static func makePasteKeyEvents() -> (down: CGEvent, up: CGEvent)? {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else { return nil }
        down.flags = .maskCommand
        up.flags = .maskCommand
        return (down, up)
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
