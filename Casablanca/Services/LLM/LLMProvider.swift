import Foundation

/// Classifies why a provider request failed, so callers (notably the retry
/// policy) can decide whether retrying could plausibly help.
enum LLMFailureKind: Equatable {
    /// URLSession-level transport failure; carries the `URLError.Code` when known.
    case network(URLError.Code?)
    /// The backend returned a non-2xx HTTP status.
    case httpStatus(Int)
    /// The response body could not be decoded into the expected shape.
    case malformedResponse
    /// The backend returned a well-formed response carrying an explicit error.
    case backendError
    /// A locally launched process (the `claude` CLI) ran past its deadline and was
    /// stopped. Distinct from `.network(.timedOut)` because rerunning it sends the
    /// identical prompt to a call that already used its whole budget: it would most
    /// likely time out the same way, so it is not retried.
    case processTimedOut
}

enum LLMProviderError: LocalizedError {
    case invalidEndpoint(provider: String)
    case requestFailed(provider: String, kind: LLMFailureKind, message: String)
    case emptyResponse(provider: String)

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let provider):
            return "The \(provider) endpoint is invalid. Update it in Settings."
        case .requestFailed(_, _, let message):
            return message
        case .emptyResponse(let provider):
            return "\(provider) returned an empty response."
        }
    }

    /// HTTP status codes that signal a transient server-side condition worth retrying.
    private static let transientStatusCodes: Set<Int> = [408, 429, 500, 502, 503, 504]

    /// URLError codes that signal a transient transport condition worth retrying.
    private static let transientNetworkCodes: Set<URLError.Code> = [
        .timedOut, .cannotConnectToHost, .networkConnectionLost,
        .cannotFindHost, .notConnectedToInternet, .dnsLookupFailed
    ]

    /// Whether retrying the same request could plausibly succeed. Network blips
    /// and 5xx/408/429 are transient; 4xx (other than 408/429), malformed bodies,
    /// explicit backend errors and a timed-out CLI process are not.
    var isTransient: Bool {
        guard case .requestFailed(_, let kind, _) = self else { return false }
        switch kind {
        case .network(let code):
            // No code means an unclassified transport error — treat as transient
            // (most URLSession failures we can't pin down are connection blips).
            guard let code else { return true }
            return Self.transientNetworkCodes.contains(code)
        case .httpStatus(let code):
            return Self.transientStatusCodes.contains(code)
        case .malformedResponse, .backendError, .processTimedOut:
            return false
        }
    }
}

/// LLM provider. Implementations encapsulate the wire format and URL or CLI
/// construction for one backend. Created fresh per call via
/// `LLMProviderFactory.current()`.
protocol LLMProvider {
    /// Human-readable name used in user-facing error messages and the Settings UI.
    var displayName: String { get }

    /// The endpoint URL the provider is currently configured to talk to.
    /// Used by the Settings view to pre-fill the model lookup and by tests.
    var endpoint: String { get }

    /// The timeout this provider wants for a full generation, when the caller has
    /// no stronger opinion. Defaults to the caller's own value (`nil`).
    ///
    /// The call sites were written against a local model on this Mac, where a
    /// generation starts producing tokens immediately. A provider that pays a
    /// per-call round trip to a frontier model needs a longer budget, and a
    /// timeout there is not free: an over-tight budget turns a slow success into
    /// a failed (and billed) generation.
    var preferredTimeout: TimeInterval? { get }

    /// Whether a whole transcript may be sent to this provider to be echoed back
    /// in full (what `TerminologyService`'s provider pass does).
    ///
    /// True for a local model: the echo is free and finishes in a bounded time.
    /// A provider billed per call and answering over the network fails this on
    /// both counts, so it is asked to do a different kind of work instead — or,
    /// as in terminology correction, not asked at all.
    var supportsFullTranscriptEcho: Bool { get }

    /// How many tokens of *input* a single prompt to this provider may carry,
    /// leaving room for the model's output. Callers size transcripts against it
    /// (estimating with `LLMPromptSupport.budgetTokens`), so a large-context
    /// provider gets the whole transcript while a local model's window is never
    /// overrun.
    var promptTokenBudget: Int { get }

    /// Generate a single response for the given prompt.
    /// - Parameters:
    ///   - prompt: The full prompt text.
    ///   - temperature: Sampling temperature. `nil` means leave the model default.
    ///   - timeout: Request timeout in seconds.
    /// Returns: Trimmed response text, never empty (throws `.emptyResponse` instead).
    /// Sets `truncated` to `true` on the closure when the backend reports the
    /// output hit its length limit, so callers can surface a warning.
    func generate(
        prompt: String,
        temperature: Double?,
        maxTokens: Int?,
        timeout: TimeInterval,
        truncated: ((Bool) -> Void)?
    ) async throws -> String

    /// List models installed on the given endpoint, sorted ascending.
    func fetchAvailableModels(endpoint: String) async throws -> [String]
}

/// Defaults describing a local model, so the two local providers need no
/// declaration and only a provider whose profile actually differs opts out.
extension LLMProvider {
    var preferredTimeout: TimeInterval? { nil }

    var supportsFullTranscriptEcho: Bool { true }

    var promptTokenBudget: Int { LLMPromptSupport.localPromptTokenBudget }

    /// The timeout to hand `generate`: the provider's own preference when it has
    /// one, otherwise `fallback` — the number the call site chose for a local model.
    func timeout(orDefault fallback: TimeInterval) -> TimeInterval {
        preferredTimeout ?? fallback
    }
}

enum LLMProviderFactory {
    /// Returns a fresh provider instance configured from the user's current
    /// preferences. Called per-request; no caching. A `urlSession` may be
    /// injected for tests; production callers omit it.
    static func current(
        defaults: UserDefaults = .standard,
        urlSession: URLSession = .shared
    ) -> LLMProvider {
        // Reasoning models think out loud before answering, which derails the
        // summary. Off (default) → tell the provider to disable thinking.
        let enableThinking = defaults.bool(forKey: AppPreferenceKey.summaryThinkingEnabled)
        switch AppPreferences.llmProvider(in: defaults) {
        case .ollama:
            return OllamaProvider(
                endpoint: defaults.string(forKey: AppPreferenceKey.ollamaEndpoint) ?? "http://localhost:11434",
                model: defaults.string(forKey: AppPreferenceKey.ollamaModel) ?? "llama3.2",
                urlSession: urlSession,
                enableThinking: enableThinking
            )
        case .omlx:
            return OMLXProvider(
                endpoint: defaults.string(forKey: AppPreferenceKey.omlxEndpoint) ?? "http://localhost:8000/v1",
                model: defaults.string(forKey: AppPreferenceKey.omlxModel) ?? "",
                urlSession: urlSession,
                apiKey: defaults.string(forKey: AppPreferenceKey.omlxAPIKey) ?? "",
                enableThinking: enableThinking
            )
        case .claudeCode:
            // A stored-but-empty model is treated as absent: `--model ""` would fail
            // every call. `enableThinking` does not apply — the CLI has no such switch.
            let storedModel = defaults.string(forKey: AppPreferenceKey.claudeCLIModel) ?? ""
            return ClaudeCLIProvider(
                // Empty path means "auto-detect on the next model fetch".
                endpoint: defaults.string(forKey: AppPreferenceKey.claudeCLIPath) ?? "",
                model: storedModel.isEmpty ? "sonnet" : storedModel,
                runner: ProcessCommandRunner(),
                // The same suite, so the detected-path write-back lands where the
                // caller (and the tests) read it.
                defaults: defaults
            )
        }
    }
}
