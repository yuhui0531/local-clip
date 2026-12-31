import CoreGraphics
import Testing
@testable import LocalClipMac

@MainActor struct PasteCommandConstructionTests {
    /// 仅检查生成的事件对象。直接投递和双端转发要分别验证。
    @Test func localCommandVIncludesModifierOnBothEvents() throws {
        let events = try #require(MacApplicationClient.makePasteKeyEvents())
        #expect(events.down.type == .keyDown)
        #expect(events.up.type == .keyUp)
        for event in [events.down, events.up] {
            #expect(event.getIntegerValueField(.keyboardEventKeycode) == 9)
            #expect(event.flags == .maskCommand)
        }
    }
}
