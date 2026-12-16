import Foundation
import os

/// Settings for the summary model. Kept in one place so model ids, region and
/// token limits are not buried in the request code.
struct SummaryConfig {
    var region = "us-east-1"
    /// Kimi K3 through the global cross-region inference profile.
    var primaryModel = "global.moonshotai.kimi-k3"
    /// Amazon Nova 2 Lite: takes up to 1M input tokens, used when Kimi fails
    /// or the transcript is very long.
    var fallbackModel = "global.amazon.nova-2-lite-v1:0"
    /// Kimi spends part of this on reasoning before it writes the answer, so it
    /// has to be generous or the answer comes back empty.
    var maxTokens = 6000
    /// Used for one retry when the first attempt ran out on reasoning.
    var retryMaxTokens = 12000
    /// Sampling temperature per model. Kimi K3 is a reasoning model and
    /// rejects the field ("doesn't support temperature"), so it gets none.
    var temperatures: [String: Double] = ["global.amazon.nova-2-lite-v1:0": 0.2]
    /// Above this many words the transcript goes straight to Nova.
    var longTranscriptWords = 100_000
    /// Kimi K3 can reason for a minute or more on a long meeting.
    var timeout: TimeInterval = 300
    /// Attempts per model for throttling / unavailable responses.
    var maxAttempts = 4
}

/// Sends HTTP requests. Swapped for a fake in the self-test.
protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

struct URLSessionTransport: HTTPTransport {
    let session: URLSession

    init(timeout: TimeInterval) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 2
        session = URLSession(configuration: config)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw SummaryError.badResponse("inget HTTP-svar")
        }
        return (data, http)
    }
}

struct SummaryResult {
    var text: String
    var model: String
}

/// Meeting summaries through the Amazon Bedrock Converse API, authenticated
/// with a Bedrock API key (bearer token). Converse gives both models the same
/// request and response shape, so the fallback is just another model id.
struct BedrockClient {

    var apiKey: String
    var config = SummaryConfig()
    var transport: HTTPTransport
    /// Waits between retries; replaced by a no-op in tests.
    var sleep: @Sendable (TimeInterval) async -> Void = { seconds in
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private static let log = Logger(subsystem: "se.gradientvibe.meetingscribe", category: "summary")

    init(apiKey: String, config: SummaryConfig = SummaryConfig(), transport: HTTPTransport? = nil) {
        self.apiKey = apiKey
        self.config = config
        self.transport = transport ?? URLSessionTransport(timeout: config.timeout)
    }

    static let systemPrompt = """
        You summarize meeting transcripts accurately.
        Use the context document to resolve names, roles, projects and jargon. \
        The transcript comes from speech recognition, so names and terms may be \
        misspelled: correct them against the context when the match is clear.
        Only state what is supported by the transcript. Do not invent decisions, \
        owners, dates or reasons. If something is unclear, list it under open questions.
        Write the summary in the same language as the transcript.
        """

    static func userPrompt(transcript: String, context: String) -> String {
        """
        <context>
        \(context.isEmpty ? "(ingen kontext angiven)" : context)
        </context>

        <transcript>
        \(transcript)
        </transcript>

        Summarize the meeting in Markdown with these sections (translate the \
        headings to the transcript's language):
        ## Overview (2-4 sentences)
        ## Decisions
        ## Action items (one bullet per item: owner, task, deadline if stated)
        ## Open questions / risks
        """
    }

    // MARK: - Public

    /// Summarizes with Kimi K3 and falls back to Nova 2 Lite on errors, on
    /// empty output, or when the transcript is too long for Kimi.
    func summarize(transcript: String, context: String) async throws -> SummaryResult {
        let prompt = Self.userPrompt(transcript: transcript, context: context)
        let words = transcript.split(whereSeparator: \.isWhitespace).count

        if words > config.longTranscriptWords {
            Self.log.info("transcript has \(words) words; using \(config.fallbackModel, privacy: .public) directly")
            return try await callWithRetry(model: config.fallbackModel, prompt: prompt)
        }

        do {
            return try await callWithRetry(model: config.primaryModel, prompt: prompt)
        } catch let error as SummaryError where !error.allowsFallback {
            throw error
        } catch {
            Self.log.warning("Kimi K3 failed (\(error.localizedDescription, privacy: .public)); falling back to Nova 2 Lite")
            do {
                return try await callWithRetry(model: config.fallbackModel, prompt: prompt)
            } catch {
                throw SummaryError.bothFailed(primary: error.localizedDescription)
            }
        }
    }

    /// One short request, for the "test connection" button in Settings.
    func ping() async throws -> String {
        let result = try await call(model: config.primaryModel, prompt: "Say OK", system: nil,
                                    maxTokens: 500)
        return result.text
    }

    // MARK: - Request

    private func callWithRetry(model: String, prompt: String) async throws -> SummaryResult {
        var attempt = 0
        var maxTokens = config.maxTokens
        while true {
            attempt += 1
            do {
                return try await call(model: model, prompt: prompt, system: Self.systemPrompt,
                                      maxTokens: maxTokens)
            } catch SummaryError.emptyOutput(let stopReason, _)
                        where stopReason == "max_tokens" && maxTokens < config.retryMaxTokens {
                // Reasoning used up the budget; one more go with more room.
                maxTokens = config.retryMaxTokens
            } catch let error as SummaryError where error.isRetryable && attempt < config.maxAttempts {
                // Exponential backoff with jitter: ~1, 2, 4 s.
                let delay = pow(2, Double(attempt - 1)) * Double.random(in: 0.8...1.2)
                Self.log.info("\(model, privacy: .public) \(error.localizedDescription, privacy: .public); retry in \(delay, format: .fixed(precision: 1)) s")
                await sleep(delay)
            }
        }
    }

    private func call(model: String, prompt: String, system: String?,
                      maxTokens: Int) async throws -> SummaryResult {
        var request = URLRequest(url: Self.endpoint(region: config.region, model: model))
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = config.timeout

        var inference: [String: Any] = ["maxTokens": maxTokens]
        if let temperature = config.temperatures[model] { inference["temperature"] = temperature }
        var body: [String: Any] = [
            "messages": [["role": "user", "content": [["text": prompt]]]],
            "inferenceConfig": inference,
        ]
        if let system { body["system"] = [["text": system]] }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let started = Date()
        let data: Data
        let http: HTTPURLResponse
        do {
            (data, http) = try await transport.send(request)
        } catch let error as URLError where error.code == .timedOut {
            throw SummaryError.service(model: model, status: 408, type: "Timeout",
                                       message: "inget svar inom \(Int(config.timeout)) s")
        }
        let latency = Date().timeIntervalSince(started)

        guard (200..<300).contains(http.statusCode) else {
            let error = Self.parseError(data: data, response: http, model: model)
            Self.log.error("\(model, privacy: .public) HTTP \(http.statusCode) after \(latency, format: .fixed(precision: 1)) s: \(error.localizedDescription, privacy: .public)")
            throw error
        }

        let decoded = try Self.decode(data)
        Self.log.info("""
            \(model, privacy: .public) \(latency, format: .fixed(precision: 1)) s, \
            in=\(decoded.usage?.inputTokens ?? -1) out=\(decoded.usage?.outputTokens ?? -1) \
            stop=\(decoded.stopReason ?? "?", privacy: .public)
            """)

        let text = Self.extractText(decoded)
        guard !text.isEmpty else {
            throw SummaryError.emptyOutput(stopReason: decoded.stopReason ?? "okänd", model: model)
        }
        return SummaryResult(text: text, model: model)
    }

    static func endpoint(region: String, model: String) -> URL {
        // The model id must be one path segment: "nova-2-lite-v1:0" -> "%3A".
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: ":/")
        let id = model.addingPercentEncoding(withAllowedCharacters: allowed) ?? model
        return URL(string: "https://bedrock-runtime.\(region).amazonaws.com/model/\(id)/converse")!
    }

    // MARK: - Response

    struct ConverseResponse: Decodable {
        struct Output: Decodable {
            struct Message: Decodable {
                /// Kimi K3 puts a `reasoningContent` block before the `text`
                /// block; only blocks with `text` are part of the answer.
                struct Block: Decodable { var text: String? }
                var content: [Block]
            }
            var message: Message?
        }
        struct Usage: Decodable {
            var inputTokens: Int?
            var outputTokens: Int?
        }
        var output: Output
        var stopReason: String?
        var usage: Usage?
    }

    static func decode(_ data: Data) throws -> ConverseResponse {
        do {
            return try JSONDecoder().decode(ConverseResponse.self, from: data)
        } catch {
            throw SummaryError.badResponse("kunde inte tolka svaret (\(error.localizedDescription))")
        }
    }

    static func extractText(_ response: ConverseResponse) -> String {
        (response.output.message?.content ?? [])
            .compactMap(\.text)
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parseError(data: Data, response: HTTPURLResponse, model: String) -> SummaryError {
        // "x-amzn-ErrorType: ThrottlingException:http://internal.amazon.com/..."
        var type = response.value(forHTTPHeaderField: "x-amzn-ErrorType")?
            .split(separator: ":").first.map(String.init) ?? ""
        var message = ""
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            message = (json["message"] ?? json["Message"]) as? String ?? ""
            if type.isEmpty, let t = json["__type"] as? String {
                type = String(t.split(separator: "#").last ?? "")
            }
        }
        if message.isEmpty { message = String(data: data, encoding: .utf8) ?? "" }
        if type.isEmpty {
            switch response.statusCode {
            case 403: type = "AccessDeniedException"
            case 429: type = "ThrottlingException"
            case 503: type = "ServiceUnavailableException"
            default: break
            }
        }
        return .service(model: model, status: response.statusCode, type: type, message: message)
    }
}

enum SummaryError: LocalizedError, Equatable {
    case missingKey
    case noTranscript
    case badResponse(String)
    case emptyOutput(stopReason: String, model: String)
    case service(model: String, status: Int, type: String, message: String)
    case bothFailed(primary: String)

    /// An access or key problem: retrying or switching model will not help.
    var isAuthProblem: Bool {
        if case .service(_, let status, let type, _) = self {
            return status == 401 || status == 403 || type == "AccessDeniedException"
                || type == "UnrecognizedClientException"
        }
        return false
    }

    var isRetryable: Bool {
        guard case .service(_, let status, let type, _) = self else { return false }
        return status == 429 || status == 503 || status == 500
            || ["ThrottlingException", "ServiceUnavailableException",
                "InternalServerException", "ModelNotReadyException"].contains(type)
    }

    var allowsFallback: Bool {
        switch self {
        case .missingKey, .noTranscript: return false
        default: return !isAuthProblem
        }
    }

    var errorDescription: String? {
        switch self {
        case .missingKey:
            return "Ingen Bedrock-nyckel angiven. Lägg till den under Inställningar → Sammanfattning."
        case .noTranscript:
            return "Mötet har ingen transkribering att sammanfatta."
        case .badResponse(let detail):
            return "Oväntat svar från Bedrock: \(detail)"
        case .emptyOutput(let stop, let model):
            return "\(model) gav ingen text (stopReason=\(stop))."
        case .service(let model, let status, let type, let message):
            if isAuthProblem {
                return "Bedrock nekade åtkomst (\(status) \(type)) för \(model). "
                    + "Kontrollera nyckeln i Inställningar. \(message)"
            }
            return "Bedrock svarade \(status) \(type) för \(model): \(message)"
        case .bothFailed(let detail):
            return "Både Kimi K3 och reservmodellen misslyckades. Senaste fel: \(detail)"
        }
    }
}
