import CoreML
import WhisperKit
import XCTest
@testable import Casablanca

final class TranscriptionOptionsBuilderTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "TranscriptionOptionsBuilderTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - Defaults equal today's behaviour

    func testDefaultsForDutch() {
        let resolved = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)
        let decoding = resolved.decoding

        XCTAssertEqual(decoding.language, "nl")
        XCTAssertEqual(decoding.temperature, 0)
        XCTAssertEqual(decoding.task, .transcribe)
        XCTAssertTrue(decoding.skipSpecialTokens)
        XCTAssertTrue(decoding.wordTimestamps)
        XCTAssertFalse(decoding.withoutTimestamps)
        XCTAssertEqual(decoding.temperatureFallbackCount, 5)
        XCTAssertEqual(decoding.concurrentWorkerCount, 16)
        XCTAssertEqual(decoding.compressionRatioThreshold, 2.4)
        XCTAssertEqual(decoding.logProbThreshold, -1.0)
        XCTAssertEqual(decoding.firstTokenLogProbThreshold, -1.5)
        XCTAssertEqual(decoding.noSpeechThreshold, 0.6)
        XCTAssertEqual(decoding.chunkingStrategy, .vad)
        XCTAssertFalse(resolved.dropSilentChunks)
        XCTAssertEqual(resolved.silentChunkEnergyThreshold, 0.02)
    }

    func testComputeDefaults() {
        let compute = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).compute

        XCTAssertEqual(compute.melCompute, .cpuAndGPU)
        XCTAssertEqual(compute.audioEncoderCompute, .cpuAndNeuralEngine)
        XCTAssertEqual(compute.textDecoderCompute, .cpuAndNeuralEngine)
        XCTAssertEqual(compute.prefillCompute, .cpuOnly)
    }

    // MARK: - Overrides

    func testComputeOverrideFromDefaults() {
        defaults.set("gpu", forKey: "whisperDecoderCompute")
        XCTAssertEqual(
            TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).compute.textDecoderCompute,
            .cpuAndGPU
        )

        defaults.set("cpu", forKey: "whisperEncoderCompute")
        XCTAssertEqual(
            TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).compute.audioEncoderCompute,
            .cpuOnly
        )

        defaults.set("bogus", forKey: "whisperDecoderCompute")
        defaults.set("bogus", forKey: "whisperEncoderCompute")
        let fallenBack = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).compute
        XCTAssertEqual(fallenBack.textDecoderCompute, .cpuAndNeuralEngine)
        XCTAssertEqual(fallenBack.audioEncoderCompute, .cpuAndNeuralEngine)
    }

    func testFallbackCountOverrideClampedToZeroOrMore() {
        defaults.set(2, forKey: "whisperFallbackCount")
        XCTAssertEqual(
            TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).decoding.temperatureFallbackCount,
            2
        )

        defaults.set(0, forKey: "whisperFallbackCount")
        XCTAssertEqual(
            TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).decoding.temperatureFallbackCount,
            0
        )

        defaults.set(-3, forKey: "whisperFallbackCount")
        XCTAssertEqual(
            TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).decoding.temperatureFallbackCount,
            0
        )
    }

    func testWorkersOverrideIgnoresZeroAndNegative() {
        defaults.set(4, forKey: "whisperWorkers")
        XCTAssertEqual(
            TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).decoding.concurrentWorkerCount,
            4
        )

        defaults.set(0, forKey: "whisperWorkers")
        XCTAssertEqual(
            TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).decoding.concurrentWorkerCount,
            16
        )

        defaults.set(-1, forKey: "whisperWorkers")
        XCTAssertEqual(
            TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).decoding.concurrentWorkerCount,
            16
        )
    }

    func testLogProbAndCompressionThresholdOverrides() {
        defaults.set(-0.5, forKey: "whisperLogProbThreshold")
        defaults.set(1.8, forKey: "whisperCompressionRatioThreshold")

        let decoding = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).decoding
        XCTAssertEqual(decoding.logProbThreshold, -0.5)
        XCTAssertEqual(decoding.compressionRatioThreshold, 1.8)
        // Not tunable in this task, so it must keep WhisperKit's default.
        XCTAssertEqual(decoding.firstTokenLogProbThreshold, -1.5)
    }

    /// The silent-chunk filter chunks by VAD and then throws chunks away, so it
    /// needs the chunking strategy to stay `.vad` — the flag is orthogonal to
    /// `whisperChunking` rather than a second way to spell it.
    func testDroppingSilenceKeepsVADChunking() {
        defaults.set(true, forKey: "whisperDropSilentChunks")
        defaults.set(0.05, forKey: "whisperSilentChunkEnergy")

        let resolved = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)
        XCTAssertTrue(resolved.dropSilentChunks)
        XCTAssertEqual(resolved.silentChunkEnergyThreshold, 0.05)
        XCTAssertEqual(resolved.decoding.chunkingStrategy, .vad)
    }

    // MARK: - whisperChunking

    func testChunkingDefaultsToVAD() {
        let resolved = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)
        XCTAssertEqual(resolved.decoding.chunkingStrategy, .vad)
    }

    func testChunkingNoneSelectsWhisperKitsSequentialSeekLoop() {
        defaults.set("none", forKey: "whisperChunking")

        let resolved = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)
        XCTAssertEqual(resolved.decoding.chunkingStrategy, ChunkingStrategy.none)
        XCTAssertNotNil(resolved.decoding.chunkingStrategy)
    }

    func testChunkingAcceptsMixedCaseAndPadding() {
        defaults.set(" NONE ", forKey: "whisperChunking")
        XCTAssertEqual(
            TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).decoding.chunkingStrategy,
            ChunkingStrategy.none
        )

        defaults.set("VAD", forKey: "whisperChunking")
        XCTAssertEqual(
            TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).decoding.chunkingStrategy,
            .vad
        )
    }

    func testBogusChunkingFallsBackToVAD() {
        defaults.set("sequential", forKey: "whisperChunking")
        XCTAssertEqual(
            TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).decoding.chunkingStrategy,
            .vad
        )
    }

    func testChunkingNoneWithDropSilentChunksStillDecodesSequentially() {
        defaults.set("none", forKey: "whisperChunking")
        defaults.set(true, forKey: "whisperDropSilentChunks")

        let resolved = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)
        XCTAssertEqual(resolved.decoding.chunkingStrategy, ChunkingStrategy.none)
        XCTAssertTrue(resolved.dropSilentChunks)
    }

    // MARK: - whisperSilentChunkEnergy

    /// A threshold of zero marks every frame voiced and a negative one is
    /// nonsense, so both mean "not set" rather than "filter nothing".
    func testSilentChunkEnergyRejectsZeroAndNegative() {
        defaults.set(0, forKey: "whisperSilentChunkEnergy")
        XCTAssertEqual(
            TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).silentChunkEnergyThreshold,
            0.02
        )

        defaults.set(-0.5, forKey: "whisperSilentChunkEnergy")
        XCTAssertEqual(
            TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).silentChunkEnergyThreshold,
            0.02
        )
    }

    // MARK: - String-shaped overrides (the argument domain)

    /// Command-line overrides (`-whisperWorkers 8`) land in the argument domain
    /// as strings, so that is the shape production actually sees.
    func testNumericOverridesGivenAsStringsAreParsed() {
        defaults.set("3", forKey: "whisperFallbackCount")
        defaults.set("8", forKey: "whisperWorkers")
        defaults.set("-1.2", forKey: "whisperLogProbThreshold")
        defaults.set(" 1.9 ", forKey: "whisperCompressionRatioThreshold")
        defaults.set("0.04", forKey: "whisperSilentChunkEnergy")

        let resolved = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)
        XCTAssertEqual(resolved.decoding.temperatureFallbackCount, 3)
        XCTAssertEqual(resolved.decoding.concurrentWorkerCount, 8)
        XCTAssertEqual(resolved.decoding.logProbThreshold, -1.2)
        XCTAssertEqual(resolved.decoding.compressionRatioThreshold, 1.9)
        XCTAssertEqual(resolved.silentChunkEnergyThreshold, 0.04)
    }

    func testUnparseableNumericOverridesFallBackToDefaults() {
        defaults.set("abc", forKey: "whisperFallbackCount")
        defaults.set("", forKey: "whisperWorkers")
        defaults.set("abc", forKey: "whisperLogProbThreshold")
        // A decimal comma is the realistic typo, and `float(forKey:)` would read
        // it as 2.0 — a silently different benchmark, not a rejected argument.
        defaults.set("2,4", forKey: "whisperCompressionRatioThreshold")
        defaults.set("lots", forKey: "whisperSilentChunkEnergy")

        let resolved = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)
        XCTAssertEqual(resolved.decoding.temperatureFallbackCount, 5)
        XCTAssertEqual(resolved.decoding.concurrentWorkerCount, 16)
        XCTAssertEqual(resolved.decoding.logProbThreshold, -1.0)
        XCTAssertEqual(resolved.decoding.compressionRatioThreshold, 2.4)
        XCTAssertEqual(resolved.silentChunkEnergyThreshold, 0.02)
    }

    func testDropSilentChunksAcceptsBooleanStringsAndRejectsGarbage() {
        for accepted in ["YES", "yes", "true", "True", "1"] {
            defaults.set(accepted, forKey: "whisperDropSilentChunks")
            XCTAssertTrue(
                TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).dropSilentChunks,
                "expected \(accepted) to read as true"
            )
        }

        for accepted in ["NO", "no", "false", "0"] {
            defaults.set(accepted, forKey: "whisperDropSilentChunks")
            XCTAssertFalse(
                TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).dropSilentChunks,
                "expected \(accepted) to read as false"
            )
        }

        defaults.set("maybe", forKey: "whisperDropSilentChunks")
        XCTAssertFalse(
            TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).dropSilentChunks
        )
    }

    // MARK: - Word timestamps

    // R12: the app registers `wordTimestampsEnabled = true` for every suite in
    // the test host, so "nothing set" here means the registered default — which
    // is the same `true` the builder falls back to.
    func testWordTimestampsDefaultOn() {
        let resolved = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)

        XCTAssertTrue(resolved.decoding.wordTimestamps)
        XCTAssertTrue(resolved.summaryLine.contains("wordTimestamps=true"), resolved.summaryLine)
    }

    func testWordTimestampsOffViaSetting() {
        defaults.set(false, forKey: AppPreferenceKey.wordTimestampsEnabled)

        let resolved = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)

        XCTAssertFalse(resolved.decoding.wordTimestamps)
        XCTAssertTrue(resolved.summaryLine.contains("wordTimestamps=false"), resolved.summaryLine)
    }

    /// `-wordTimestampsEnabled NO` on the command line lands in the argument
    /// domain as a string, which is how the benchmark A/B flips it.
    func testWordTimestampsStringArgumentNO() {
        defaults.set("NO", forKey: AppPreferenceKey.wordTimestampsEnabled)
        XCTAssertFalse(TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).decoding.wordTimestamps)

        defaults.set("YES", forKey: AppPreferenceKey.wordTimestampsEnabled)
        XCTAssertTrue(TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).decoding.wordTimestamps)
    }

    // MARK: - Prompt terms

    func testPromptTermsKeyDefaultFalseAndOverridable() {
        XCTAssertEqual(TranscriptionOptionsBuilder.Key.promptTerms, "whisperPromptTerms")

        // Off by default: the prompt shares the window with the transcript and
        // was measured to remove words.
        let byDefault = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)
        XCTAssertFalse(byDefault.promptTermsEnabled)
        XCTAssertNil(byDefault.decoding.promptTokens)
        XCTAssertTrue(byDefault.summaryLine.contains("promptTerms=false"), byDefault.summaryLine)
        XCTAssertTrue(byDefault.summaryLine.contains("promptTokens=0"), byDefault.summaryLine)

        // `-whisperPromptTerms YES` on the command line arrives as a string.
        defaults.set("YES", forKey: TranscriptionOptionsBuilder.Key.promptTerms)
        let on = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)
        XCTAssertTrue(on.promptTermsEnabled)
        XCTAssertTrue(on.summaryLine.contains("promptTerms=true"), on.summaryLine)

        defaults.set("NO", forKey: TranscriptionOptionsBuilder.Key.promptTerms)
        let off = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)
        XCTAssertFalse(off.promptTermsEnabled)
        XCTAssertTrue(off.summaryLine.contains("promptTerms=false"), off.summaryLine)

        defaults.set(true, forKey: TranscriptionOptionsBuilder.Key.promptTerms)
        XCTAssertTrue(TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).promptTermsEnabled)
    }

    func testWithPromptTokensSetsDecodingAndSummary() {
        let base = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)
        let prompted = base.withPromptTokens([10, 20, 30])
        XCTAssertEqual(prompted.decoding.promptTokens, [10, 20, 30])
        XCTAssertTrue(prompted.summaryLine.contains("promptTokens=3"), prompted.summaryLine)
        XCTAssertFalse(prompted.summaryLine.contains("promptTokens=0"), prompted.summaryLine)
        XCTAssertNotEqual(base, prompted)

        // An empty list means no prompt at all, not an empty one.
        let empty = base.withPromptTokens([])
        XCTAssertNil(empty.decoding.promptTokens)
        XCTAssertEqual(empty, base)
    }

    // MARK: - Prompt token limit

    func testPromptTokenLimitKeyName() {
        XCTAssertEqual(TranscriptionOptionsBuilder.Key.promptTokenLimit, "whisperPromptTokenLimit")
    }

    func testPromptTokenLimitAbsentIsDefault() {
        XCTAssertEqual(
            TranscriptionOptionsBuilder.promptTokenLimit(defaults),
            WhisperPromptBuilder.defaultPromptTokenLimit
        )
    }

    func testPromptTokenLimitOverride() {
        // As a command-line argument it arrives as a string.
        defaults.set("32", forKey: TranscriptionOptionsBuilder.Key.promptTokenLimit)
        XCTAssertEqual(TranscriptionOptionsBuilder.promptTokenLimit(defaults), 32)

        defaults.set(64, forKey: TranscriptionOptionsBuilder.Key.promptTokenLimit)
        XCTAssertEqual(TranscriptionOptionsBuilder.promptTokenLimit(defaults), 64)
    }

    func testPromptTokenLimitClampedToWhisperKitCeiling() {
        defaults.set("500", forKey: TranscriptionOptionsBuilder.Key.promptTokenLimit)
        XCTAssertEqual(TranscriptionOptionsBuilder.promptTokenLimit(defaults), 111)
        XCTAssertEqual(
            TranscriptionOptionsBuilder.promptTokenLimit(defaults), WhisperPromptBuilder.whisperKitPromptCeiling
        )
    }

    func testPromptTokenLimitZeroNegativeOrGarbageIsDefault() {
        // Zero is not "off": `-whisperPromptTerms NO` is.
        for value in ["0", "-5", "abc", "32.5", ""] {
            defaults.set(value, forKey: TranscriptionOptionsBuilder.Key.promptTokenLimit)
            XCTAssertEqual(
                TranscriptionOptionsBuilder.promptTokenLimit(defaults),
                WhisperPromptBuilder.defaultPromptTokenLimit,
                "value \(value)"
            )
        }
        defaults.set(0, forKey: TranscriptionOptionsBuilder.Key.promptTokenLimit)
        XCTAssertEqual(TranscriptionOptionsBuilder.promptTokenLimit(defaults), WhisperPromptBuilder.defaultPromptTokenLimit)
        defaults.set(-5, forKey: TranscriptionOptionsBuilder.Key.promptTokenLimit)
        XCTAssertEqual(TranscriptionOptionsBuilder.promptTokenLimit(defaults), WhisperPromptBuilder.defaultPromptTokenLimit)
    }

    func testResolvedCarriesPromptTokenLimitAndSummaryShowsIt() {
        let byDefault = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)
        XCTAssertEqual(byDefault.promptTokenLimit, WhisperPromptBuilder.defaultPromptTokenLimit)
        XCTAssertTrue(byDefault.summaryLine.contains("promptLimit=48"), byDefault.summaryLine)

        defaults.set("32", forKey: TranscriptionOptionsBuilder.Key.promptTokenLimit)
        let overridden = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)
        XCTAssertEqual(overridden.promptTokenLimit, 32)
        XCTAssertTrue(overridden.summaryLine.contains("promptLimit=32"), overridden.summaryLine)
        XCTAssertNotEqual(byDefault, overridden)

        // The token count still reports what was actually sent.
        let prompted = overridden.withPromptTokens([1, 2, 3])
        XCTAssertTrue(prompted.summaryLine.contains("promptTokens=3 promptLimit=32"), prompted.summaryLine)
    }

    // MARK: - Summary line

    func testSummaryLineContainsEveryTunable() {
        let summary = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).summaryLine

        for expected in [
            "lang=nl",
            "temp=0",
            "fallbacks=5",
            "workers=16",
            "logProb=-1",
            "compression=2.4",
            "chunking=vad",
            "mel=gpu",
            "enc=ane",
            "dec=ane",
            "prefill=cpu",
            "dropSilent=false",
            "silentEnergy=0.02",
            "skipSpecialTokens=true",
        ] {
            XCTAssertTrue(summary.contains(expected), "summary line is missing \(expected): \(summary)")
        }
    }

    func testSummaryLineReflectsOverrides() {
        defaults.set("gpu", forKey: "whisperDecoderCompute")
        defaults.set(3, forKey: "whisperWorkers")
        defaults.set(true, forKey: "whisperDropSilentChunks")

        let summary = TranscriptionOptionsBuilder.resolve(language: "en", defaults: defaults).summaryLine

        XCTAssertTrue(summary.contains("lang=en"), summary)
        XCTAssertTrue(summary.contains("dec=gpu"), summary)
        XCTAssertTrue(summary.contains("workers=3"), summary)
        XCTAssertTrue(summary.contains("dropSilent=true"), summary)
        // Dropping silence no longer implies unchunked decoding, and the summary
        // has to say what the run actually did.
        XCTAssertTrue(summary.contains("chunking=vad"), summary)
    }

    func testSummaryLineReportsChunkingNoneTruthfully() {
        defaults.set("none", forKey: "whisperChunking")

        let summary = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).summaryLine
        XCTAssertTrue(summary.contains("chunking=none"), summary)
    }

    // MARK: - Resolved equality and the pipeline cache key

    func testResolvedIsEquatableAcrossIdenticalResolutions() {
        let first = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)
        let second = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)
        XCTAssertEqual(first, second)

        defaults.set("cpu", forKey: "whisperDecoderCompute")
        let changed = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults)
        XCTAssertNotEqual(first, changed)
    }

    func testPipelineKeyDistinguishesModelAndCompute() {
        let compute = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).compute
        defaults.set("cpu", forKey: "whisperEncoderCompute")
        let cpuCompute = TranscriptionOptionsBuilder.resolve(language: "nl", defaults: defaults).compute

        let base = WhisperPipelineKey(model: "openai_whisper-small", compute: compute)
        XCTAssertEqual(base, WhisperPipelineKey(model: "openai_whisper-small", compute: compute))
        XCTAssertNotEqual(base, WhisperPipelineKey(model: "openai_whisper-base", compute: compute))
        XCTAssertNotEqual(base, WhisperPipelineKey(model: "openai_whisper-small", compute: cpuCompute))
    }
}
