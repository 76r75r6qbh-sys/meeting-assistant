import XCTest
@testable import Casablanca

final class WhisperPromptBuilderTests: XCTestCase {
    /// One token per character, so a token count is a character count and the
    /// tokens decode back to the exact string. Whisper's real special tokens
    /// start at 50257, far above any scalar used here.
    private static let specialTokenBegin = 50_257

    private static func encodeByCharacter(_ text: String) -> [Int] {
        text.unicodeScalars.map { Int($0.value) }
    }

    private static func decodeByCharacter(_ tokens: [Int]) -> String {
        String(String.UnicodeScalarView(tokens.compactMap { Unicode.Scalar(UInt32($0)) }))
    }

    // MARK: - Terms

    func testTermsAreCanonicalInListOrder() {
        let raw = "Lorem: lorum, lorrem\nIpS\nZenith"
        XCTAssertEqual(WhisperPromptBuilder.terms(enabled: true, raw: raw), ["Lorem", "IpS", "Zenith"])
    }

    func testTermsDedupedCaseInsensitivelyKeepingFirstSpelling() {
        let raw = "IpS\nZenith\nips: ipee\nZENITH"
        XCTAssertEqual(WhisperPromptBuilder.terms(enabled: true, raw: raw), ["IpS", "Zenith"])
    }

    func testDisabledGivesNoTerms() {
        XCTAssertEqual(WhisperPromptBuilder.terms(enabled: false, raw: "Lorem\nIpS"), [])
        XCTAssertEqual(WhisperPromptBuilder.terms(enabled: true, raw: ""), [])
        XCTAssertEqual(WhisperPromptBuilder.terms(enabled: true, raw: "# only a comment\n   \n"), [])
    }

    // MARK: - Tokens

    func testWindowTokenBudgetMatchesWhisperKitLoop() {
        // WhisperKit's `Constants.maxTokenContext` is 448 / 2 = 224 and its
        // decoder loop runs to `maxTokenContext - 1`.
        XCTAssertEqual(WhisperPromptBuilder.windowTokenBudget, 223)
    }

    func testWhisperKitPromptCeilingMatchesItsTrim() {
        // WhisperKit keeps the last `maxTokenContext / 2 - 1` prompt tokens.
        XCTAssertEqual(WhisperPromptBuilder.whisperKitPromptCeiling, 111)
    }

    func testDefaultPromptTokenLimitIsMeasuredValueUnderTheCeiling() {
        XCTAssertEqual(WhisperPromptBuilder.defaultPromptTokenLimit, 48)
        XCTAssertLessThanOrEqual(
            WhisperPromptBuilder.defaultPromptTokenLimit, WhisperPromptBuilder.whisperKitPromptCeiling
        )
    }

    func testTokensNeverExceedLimit() {
        let terms = (1...300).map { "Term\($0)" }
        let tokens = WhisperPromptBuilder.tokens(
            for: terms,
            encode: Self.encodeByCharacter,
            specialTokenBegin: Self.specialTokenBegin
        )
        XCTAssertFalse(tokens.isEmpty)
        XCTAssertLessThanOrEqual(tokens.count, WhisperPromptBuilder.defaultPromptTokenLimit)
    }

    func testOverlongListKeepsTheFirstTermsThatFitWithinTheLimit() {
        // " Term1, Term2, …" encodes to far more than 32 tokens; the prompt
        // must be the head of the list (the user's highest-priority terms),
        // never its tail, and never longer than the limit.
        let terms = (1...300).map { "Term\($0)" }
        let limit = 32
        let prompt = WhisperPromptBuilder.prompt(
            for: terms,
            encode: Self.encodeByCharacter,
            specialTokenBegin: Self.specialTokenBegin,
            limit: limit
        )
        // " Term1, Term2, Term3, Term4" is 27 characters; adding ", Term5"
        // makes 34.
        XCTAssertEqual(prompt.terms, ["Term1", "Term2", "Term3", "Term4"])
        XCTAssertEqual(Self.decodeByCharacter(prompt.tokens), " Term1, Term2, Term3, Term4")
        XCTAssertLessThanOrEqual(prompt.tokens.count, limit)
    }

    func testWholeTermsOnly() {
        let terms = (1...300).map { "Term\($0)" }
        let tokens = WhisperPromptBuilder.tokens(
            for: terms,
            encode: Self.encodeByCharacter,
            specialTokenBegin: Self.specialTokenBegin
        )
        let decoded = Self.decodeByCharacter(tokens)

        // The decoded prompt is exactly the first k terms, never a cut one —
        // and k is the largest that fits.
        let k = (1...terms.count).last { " " + terms.prefix($0).joined(separator: ", ") == decoded }
        XCTAssertNotNil(k, "decoded prompt does not end at a term boundary: \(decoded)")
        if let k {
            let next = " " + terms.prefix(k + 1).joined(separator: ", ")
            XCTAssertGreaterThan(
                next.unicodeScalars.count,
                WhisperPromptBuilder.defaultPromptTokenLimit,
                "a longer whole-term prompt would have fit"
            )
        }
    }

    func testAllTermsUsedWhenTheyFit() {
        let tokens = WhisperPromptBuilder.tokens(
            for: ["Lorem", "IpS", "Zenith"],
            encode: Self.encodeByCharacter,
            specialTokenBegin: Self.specialTokenBegin
        )
        XCTAssertEqual(Self.decodeByCharacter(tokens), " Lorem, IpS, Zenith")
    }

    func testSpecialTokensFilteredBeforeCounting() {
        // An encoder that wraps every encoding in two special tokens, as some
        // tokenizers add BOS/EOS. With a limit equal to the text length the
        // prompt only fits if the special tokens are not counted.
        let encode: (String) -> [Int] = { text in
            [Self.specialTokenBegin + 5] + Self.encodeByCharacter(text) + [Self.specialTokenBegin]
        }
        let text = " Lorem, IpS"
        let tokens = WhisperPromptBuilder.tokens(
            for: ["Lorem", "IpS"],
            encode: encode,
            specialTokenBegin: Self.specialTokenBegin,
            limit: text.unicodeScalars.count
        )
        XCTAssertEqual(Self.decodeByCharacter(tokens), text)
        XCTAssertTrue(tokens.allSatisfy { $0 < Self.specialTokenBegin })
    }

    func testNoTermsOrFirstTermTooLongGivesNoPrompt() {
        XCTAssertEqual(
            WhisperPromptBuilder.tokens(for: [], encode: Self.encodeByCharacter, specialTokenBegin: Self.specialTokenBegin),
            []
        )
        XCTAssertEqual(
            WhisperPromptBuilder.tokens(
                for: ["Averyverylongterm", "B"],
                encode: Self.encodeByCharacter,
                specialTokenBegin: Self.specialTokenBegin,
                limit: 5
            ),
            []
        )
    }

    func testPromptReturnsOnlyTheTermsThatFit() {
        let prompt = WhisperPromptBuilder.prompt(
            for: ["Lorem", "IpS", "Zenith"],
            encode: Self.encodeByCharacter,
            specialTokenBegin: Self.specialTokenBegin,
            limit: " Lorem, IpS".unicodeScalars.count
        )
        XCTAssertEqual(prompt.terms, ["Lorem", "IpS"])
        XCTAssertEqual(Self.decodeByCharacter(prompt.tokens), " Lorem, IpS")

        let none = WhisperPromptBuilder.prompt(
            for: ["Zenith"], encode: Self.encodeByCharacter, specialTokenBegin: Self.specialTokenBegin, limit: 3
        )
        XCTAssertEqual(none, WhisperPromptBuilder.Prompt(terms: [], tokens: []))
    }

    // MARK: - Prompt echo

    func testPromptEchoDetected() {
        let terms = ["Lorem", "IpS", "Zenith", "Nimbus", "Topdesk"]
        // The whole prompt, in Whisper's own punctuation and casing.
        XCTAssertTrue(WhisperPromptBuilder.isPromptEcho(" Lorem, IpS, Zenith, Nimbus, Topdesk.", terms: terms))
        XCTAssertTrue(WhisperPromptBuilder.isPromptEcho("lorem ips zenith nimbus topdesk", terms: terms))
        // A long enough leading part of it.
        XCTAssertTrue(WhisperPromptBuilder.isPromptEcho("Lorem, IpS, Zenith, Nimbus", terms: terms))
    }

    func testTermRunInAnyOrderIsEcho() {
        let terms = ["Lorem", "IpS", "Zenith", "Nimbus", "Topdesk", "Zenith AMT"]
        // Shuffled.
        XCTAssertTrue(WhisperPromptBuilder.isPromptEcho("Topdesk, Lorem, IpS.", terms: terms))
        // A suffix of the prompt (no prefix match).
        XCTAssertTrue(WhisperPromptBuilder.isPromptEcho(" Nimbus, Topdesk, Zenith AMT", terms: terms))
        // Repeated terms with one filler word: 4 of 5 words are terms (80 %).
        XCTAssertTrue(WhisperPromptBuilder.isPromptEcho("IpS IpS Lorem Topdesk en", terms: terms))
    }

    func testTermRunNeedsThreeTermsAndMostOfTheSegment() {
        let terms = ["Lorem", "IpS", "Zenith", "Nimbus", "Topdesk"]
        // Two terms only.
        XCTAssertFalse(WhisperPromptBuilder.isPromptEcho("Topdesk, Lorem.", terms: terms))
        // Three terms inside a real sentence.
        XCTAssertFalse(WhisperPromptBuilder.isPromptEcho(
            "Ik heb het Topdesk ticket over Lorem en IpS doorgezet naar het team.", terms: terms
        ))
    }

    func testEchoOnlyMatchesTermsActuallySent() {
        // Only the first two terms fitted in the prompt; a list of the others
        // is something the speaker said, not something Whisper was shown.
        let sent = ["Lorem", "IpS"]
        XCTAssertFalse(WhisperPromptBuilder.isPromptEcho("Zenith, Nimbus, Topdesk", terms: sent))
    }

    func testNormalSegmentNotEcho() {
        let terms = ["Lorem", "IpS", "Zenith", "Nimbus", "Topdesk"]
        XCTAssertFalse(WhisperPromptBuilder.isPromptEcho("We moeten de Lorem IpS koppeling testen.", terms: terms))
        XCTAssertFalse(WhisperPromptBuilder.isPromptEcho("Zenith heeft de release uitgesteld.", terms: terms))
        XCTAssertFalse(WhisperPromptBuilder.isPromptEcho("Lorem.", terms: terms))
        // A short prefix is a legitimate utterance ("Lorem, IpS."), not an echo.
        XCTAssertFalse(WhisperPromptBuilder.isPromptEcho("Lorem, IpS.", terms: terms))
        XCTAssertFalse(WhisperPromptBuilder.isPromptEcho("", terms: terms))
        XCTAssertFalse(WhisperPromptBuilder.isPromptEcho("Lorem, IpS, Zenith, Nimbus, Topdesk", terms: []))
    }
}
