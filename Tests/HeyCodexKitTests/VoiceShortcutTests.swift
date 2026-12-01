import XCTest
@testable import HeyCodexKit

final class VoiceShortcutTests: XCTestCase {
    func test_defaultIsDedicatedControlOptionV() {
        XCTAssertEqual(VoiceShortcut.default.key, "v")
        XCTAssertTrue(VoiceShortcut.default.control)
        XCTAssertTrue(VoiceShortcut.default.option)
        XCTAssertFalse(VoiceShortcut.default.command)
        XCTAssertEqual(VoiceShortcut.default.displayString, "⌃⌥⇧V")
        XCTAssertEqual(VoiceShortcut.default.virtualKeyCode, 9)
    }

    func test_personalShortcutPostsOneVAndReleasesEveryModifier() throws {
        let steps = try XCTUnwrap(VoiceShortcut.default.keySequence)
        XCTAssertEqual(steps.map { $0.code }, [59, 58, 56, 9, 9, 56, 58, 59])
        XCTAssertEqual(steps.map { $0.pressed }, [true, true, true, true, false, false, false, false])
        XCTAssertEqual(steps[3].flags, [.maskControl, .maskAlternate, .maskShift])
        XCTAssertEqual(steps.last?.flags, [])
    }

    func test_oldSettingsKeepOriginalChord() throws {
        let data = Data(#"{"key":"v","control":true,"option":true,"command":false}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(VoiceShortcut.self, from: data).displayString, "⌃⌥V")
    }

    func test_customShortcutRequiresKnownKeyAndModifier() {
        XCTAssertNil(VoiceShortcut.normalizedKey("vv"))
        XCTAssertFalse(VoiceShortcut(key: "v", control: false, option: false, command: false).isUsable)
        XCTAssertTrue(VoiceShortcut(key: ";", control: true, option: false, command: false).isUsable)
    }
}
