// 微信队列在没有可核对控件时，以同一前台窗口和未发生新输入为限，by AI.Coding。
import AppKit
@preconcurrency import ApplicationServices
import Carbon
import LocalClipCore

struct WeChatQueueWindow {
    /// 首次查询的结果决定可用的目标身份，不允许通信失败后补认另一个输入框，by AI.Coding。
    enum FocusPolicy { case element, window, stop }
    static func focusPolicy(_ status: AXError, role: String?, initial: [UInt32], current: [UInt32]?) -> FocusPolicy {
        guard initial == current else { return .stop }
        if status == .success { return hasControlIdentity(role) ? .element : .stop }
        return isUnavailable(status) ? .window : .stop
    }
    /// AX 成功返回窗口或应用时只能证明粗粒度身份，保留本项供用户手动粘贴。
    static func hasControlIdentity(_ role: String?) -> Bool {
        guard let role, !role.isEmpty else { return false }
        return role != kAXWindowRole && role != kAXApplicationRole
    }
    enum Identity: Equatable {
        case accessibility(AXUIElement)
        case windowServer(CGWindowID)
    }
    let target: TargetToken
    let window: Identity
    let input: [UInt32]

    /// 只取事件次数，不监听按键内容；松开快捷键和修饰键不影响本次操作。
    private static func inputCounts() -> [UInt32] {
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        return types.map { CGEventSource.counterForEventType(.combinedSessionState, eventType: $0) }
    }
    /// 仅微信主应用使用专用焦点路径；安全输入时也不改走普通补查。
    static func isWeChat(_ target: TargetToken) -> Bool { target.bundleID == "com.tencent.xinWeChat" }
    /// 普通粘贴不会进入此路径，队列中只允许微信主应用。
    static func allowsWindowCheck(for target: TargetToken, secureInput: Bool) -> Bool {
        isWeChat(target) && !secureInput
    }
    static func inputSnapshot(for target: TargetToken) -> [UInt32]? {
        guard allowsWindowCheck(for: target, secureInput: IsSecureEventInputEnabled()) else { return nil }
        return inputCounts()
    }
    /// 捕获与复查使用相同的窗口来源，不能在有歧义时改用进程身份。
    static func capture(target: TargetToken, input: [UInt32]) -> Self? {
        guard let window = currentWindow(target), inputSnapshot(for: target) == input else { return nil }
        return Self(target: target, window: window, input: input)
    }
    /// 已有新输入时先停止，避免多次无效的跨进程 AX 查询；查询后再复核一次。
    func matches(_ current: TargetToken) -> Bool {
        guard current == target, Self.inputSnapshot(for: current) == input else { return false }
        return matches(current, window: Self.currentWindow(current), input: Self.inputSnapshot(for: current))
    }
    func matches(_ current: TargetToken, window: Identity?, input: [UInt32]?) -> Bool {
        target == current && self.window == window && self.input == input
    }

    /// 只接受明确缺失的控件。超时、跨进程控件、新出现的输入框或安全输入均不能降级。
    private static func currentWindow(_ target: TargetToken) -> Identity? {
        let app = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        var value: CFTypeRef?
        let focus = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value)
        guard isUnavailable(focus) else { return nil }
        let status = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value)
        if isUnavailable(status) {
            // 部分版本连 AX 窗口也不提供。只接受唯一可见且位居最前的普通窗口，不读标题。
            guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                            kCGNullWindowID) as? [[String: Any]],
                  let id = singleFrontWindow(windows, pid: target.pid) else { return nil }
            return .windowServer(id)
        }
        guard status == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let window = value as! AXUIElement
        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success, pid == target.pid else { return nil }
        AXUIElementSetMessagingTimeout(window, 0.1)
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXRoleAttribute as CFString, &role) == .success,
              role as? String == kAXWindowRole else { return nil }
        for (name, expected) in [(kAXEnabledAttribute, true), (kAXModalAttribute, false)] {
            var flag: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(window, name as CFString, &flag)
            guard isUnavailable(result) || (result == .success && flag as? Bool == expected) else { return nil }
        }
        return .accessibility(window)
    }
    /// 只允许应用未实现或未提供该属性，通信错误必须停止。
    static func isUnavailable(_ error: AXError) -> Bool {
        error == .noValue || error == .attributeUnsupported || error == .notImplemented
    }
    /// 窗口列表按前后顺序返回；多个微信窗口或弹层时拒绝猜测目标。
    static func singleFrontWindow(_ windows: [[String: Any]], pid: pid_t) -> CGWindowID? {
        let visible = windows.filter { ($0[kCGWindowAlpha as String] as? Double) != 0 }
        let owned = visible.filter { $0[kCGWindowOwnerPID as String] as? pid_t == pid }
        guard owned.count == 1,
              let front = visible.first(where: { $0[kCGWindowLayer as String] as? Int == 0 }),
              front[kCGWindowOwnerPID as String] as? pid_t == pid,
              let id = front[kCGWindowNumber as String] as? CGWindowID, id != kCGNullWindowID else { return nil }
        return id
    }
}
