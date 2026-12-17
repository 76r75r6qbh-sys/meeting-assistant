import XCTest
@testable import Casablanca

/// `containsNonWhitespace` replaces `trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false`
/// in the meeting view, so it must agree with that check without copying the string.
final class StringContentTests: XCTestCase {
    func testEmptyAndWhitespaceOnlyHaveNoContent() {
        XCTAssertFalse("".containsNonWhitespace)
        XCTAssertFalse("   ".containsNonWhitespace)
        XCTAssertFalse("\n\t \r\n".containsNonWhitespace)
        // No-break space, ideographic space, line and paragraph separators.
        XCTAssertFalse("\u{00A0}\u{3000}\u{2028}\u{2029}\u{0085}".containsNonWhitespace)
        XCTAssertFalse("\u{200B}".containsNonWhitespace, "Zero-width space: the trim drops it too")
    }

    func testAnyOtherCharacterIsContent() {
        XCTAssertTrue("a".containsNonWhitespace)
        XCTAssertTrue("  \n x \n".containsNonWhitespace)
        XCTAssertTrue("\n\n## Summary".containsNonWhitespace)
    }

    func testAgreesWithTheTrimCheck() {
        let samples = [
            "", " ", "\n", "\t\t", "\r\n", "a", " a ", "\u{00A0}", "\u{2003}x", "\u{200B}", "e\u{0301}", " \u{0301}",
            "\u{3000}\u{3000}", "\u{000B}\u{000C}", "\u{1680}", "\u{FEFF}",
        ]
        for sample in samples {
            XCTAssertEqual(
                sample.containsNonWhitespace,
                !sample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "Disagrees with the trim for \(sample.unicodeScalars.map { String($0.value, radix: 16) })"
            )
        }
    }

    func testOptionalHelper() {
        let none: String? = nil
        XCTAssertFalse(none.containsNonWhitespace)
        XCTAssertFalse(Optional(" \n").containsNonWhitespace)
        XCTAssertTrue(Optional("x").containsNonWhitespace)
    }
}
