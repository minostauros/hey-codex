import XCTest
@testable import HeyCodexKit

final class WakePhraseTests: XCTestCase {
    func test_defaultWakePhraseIsHeyCodex() {
        XCTAssertEqual(Settings.default.wakePhrase, "Hey Codex")
    }

    func test_presetsAreASmallSetOfSuggestions() {
        XCTAssertEqual(WakePhrase.presets, ["Hey Codex", "Hey Jarvis", "Hey Computer"])
        XCTAssertTrue(WakePhrase.presets.allSatisfy(WakePhrase.isRecommended))
    }

    func testKoreanWakePhraseRequiresHangulAndANaturalPrefix() {
        XCTAssertEqual(WakePhrase.normalizeKorean("  짱구야  "), "짱구야")
        XCTAssertNil(WakePhrase.normalizeKorean("짱구"))
        XCTAssertNil(WakePhrase.normalizeKorean("Hey 짱구야"))
        XCTAssertTrue(WakePhrase.matchesKoreanPrefix("헤이 클로바", in: "헤이클로바, 음악 틀어 줘."))
        XCTAssertTrue(WakePhrase.matchesKoreanPrefix("짱구야", in: "짱구야!"))
        XCTAssertFalse(WakePhrase.matchesKoreanPrefix("짱구야", in: "오늘은 짱구야 라고 말했어요"))
        XCTAssertFalse(WakePhrase.matchesKoreanPrefix("짱구야", in: "짱구야말로 대단해"))
    }
}
