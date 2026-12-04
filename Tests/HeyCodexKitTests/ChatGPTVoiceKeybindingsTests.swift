import XCTest
@testable import HeyCodexKit

final class ChatGPTVoiceKeybindingsTests: XCTestCase {
    func testReadsStartAndEndShortcuts() {
        let configuration = """
            [
                {"command":"unrelated","key":"Cmd+Alt+L"},
                {"command":"realtimeVoice","key":"Ctrl+Alt+Shift+V"},
                {"command":"realtimeVoice.endCall","key":"Ctrl+Alt+Shift+E"}
            ]
            """
        let bindings = decode(configuration)
        XCTAssertEqual(bindings.start, .assigned(VoiceShortcut(key: "v", shift: true)))
        XCTAssertEqual(bindings.end, .assigned(VoiceShortcut(key: "e", shift: true)))
    }

    func testDistinguishesMissingUnsupportedAndUnavailableSettings() {
        let unbound = decode(#"[{"command":"realtimeVoice.endCall","key":null}]"#)
        XCTAssertEqual(unbound.start, .unassigned)
        XCTAssertEqual(unbound.end, .unassigned)

        let unsupported = decode(#"[{"command":"realtimeVoice","key":"Unknown+E"},{"command":"realtimeVoice.endCall","key":"Cmd+V"}]"#)
        XCTAssertEqual(unsupported.start, .unsupported("Unknown+E"))
        XCTAssertEqual(unsupported.end, .unsupported("Cmd+V"))

        let malformed = decode("invalid JSON")
        XCTAssertEqual(malformed.start, .unavailable)
        XCTAssertEqual(malformed.end, .unavailable)
    }

    func testStopsAnEndShortcutFromRetogglingVoice() {
        let bindings = decode(#"[{"command":"realtimeVoice","key":"Ctrl+Alt+E"},{"command":"realtimeVoice.endCall","key":"Control+Option+E"}]"#)
        XCTAssertNotNil(bindings.start.value)
        XCTAssertNil(bindings.end.value)
    }

    private func decode(_ input: String) -> ChatGPTVoiceKeybindings {
        ChatGPTVoiceKeybindings.decode(Data(input.utf8))
    }
}
