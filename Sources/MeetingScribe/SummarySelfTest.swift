import Foundation

/// Fake Bedrock endpoint: answers each request from a queue of canned
/// responses and records what was asked.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    struct Canned {
        var status: Int
        var body: String
        var errorType: String? = nil
    }
    private let lock = NSLock()
    private var queue: [Canned]
    private(set) var requests: [URLRequest] = []

    init(_ queue: [Canned]) { self.queue = queue }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let next: Canned = lock.withLock {
            requests.append(request)
            return queue.isEmpty ? Canned(status: 500, body: "{\"message\":\"queue empty\"}") : queue.removeFirst()
        }
        var headers = ["Content-Type": "application/json"]
        if let type = next.errorType { headers["x-amzn-ErrorType"] = "\(type):http://internal.amazon.com/coral/" }
        let response = HTTPURLResponse(url: request.url!, statusCode: next.status,
                                       httpVersion: "HTTP/1.1", headerFields: headers)!
        return (Data(next.body.utf8), response)
    }

    var models: [String] {
        lock.withLock { requests.compactMap { $0.url?.pathComponents.dropLast().last } }
    }

    func inferenceConfig(at index: Int) -> [String: Any]? {
        lock.withLock {
            guard index < requests.count, let body = requests[index].httpBody,
                  let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            else { return nil }
            return json["inferenceConfig"] as? [String: Any]
        }
    }

    func maxTokens(at index: Int) -> Int? {
        inferenceConfig(at: index)?["maxTokens"] as? Int
    }
}

enum SummarySelfTest {

    /// Kimi K3 answers with a reasoning block before the text block.
    static let kimiFixture = """
        {"output":{"message":{"role":"assistant","content":[
          {"reasoningContent":{"reasoningText":{"text":"The user wants a summary...","signature":"x"}}},
          {"text":"## Översikt\\nMötet gällde Projekt X.\\n"},
          {"text":"## Beslut\\n- Lansera i januari"}
        ]}},"stopReason":"end_turn","usage":{"inputTokens":1200,"outputTokens":340,"totalTokens":1540}}
        """
    static let novaFixture = """
        {"output":{"message":{"role":"assistant","content":[{"text":"## Översikt\\nFrån Nova."}]}},
         "stopReason":"end_turn","usage":{"inputTokens":10,"outputTokens":5}}
        """
    static let reasoningOnly = """
        {"output":{"message":{"role":"assistant","content":[
          {"reasoningContent":{"reasoningText":{"text":"thinking for a long time"}}}
        ]}},"stopReason":"max_tokens","usage":{"inputTokens":10,"outputTokens":6000}}
        """

    static func client(_ transport: FakeTransport) -> BedrockClient {
        var client = BedrockClient(apiKey: "test-key", transport: transport)
        client.sleep = { _ in }
        return client
    }

    static func run(check: (String, Bool, String) -> Void) async {
        print("\n[6] Sammanfattning (Bedrock, fejkad)")
        let config = SummaryConfig()
        let transcript = "Testmöte\n\n[00:00:00] Mattias:\nVi lanserar Projekt X i januari."

        // Endpoint: the Nova id's colon must be escaped into one path segment.
        let nova = BedrockClient.endpoint(region: "us-east-1", model: config.fallbackModel)
        check("Nova-id kodas i URL:en",
              nova.absoluteString.hasSuffix("/model/global.amazon.nova-2-lite-v1%3A0/converse"),
              nova.absoluteString)

        // 1. Kimi answers: reasoning skipped, text blocks joined.
        do {
            let fake = FakeTransport([.init(status: 200, body: kimiFixture)])
            let result = try await client(fake).summarize(transcript: transcript, context: "Projekt X: internt system")
            check("reasoning-blocket hoppas över", !result.text.contains("The user wants"), "")
            check("textblocken slås ihop",
                  result.text.contains("Mötet gällde Projekt X.") && result.text.contains("Lansera i januari"), "")
            check("Kimi K3 används först", result.model == config.primaryModel, result.model)
            let request = fake.requests.first
            check("bearer-token skickas",
                  request?.value(forHTTPHeaderField: "Authorization") == "Bearer test-key", "")
            let body = request?.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            check("kontext och transkript skickas",
                  body.contains("Projekt X: internt system") && body.contains("<transcript>"), "")
            check("ingen temperature till Kimi K3",
                  fake.inferenceConfig(at: 0)?["temperature"] == nil, "")
            check("maxTokens är generöst", (fake.maxTokens(at: 0) ?? 0) >= 4000,
                  "\(fake.maxTokens(at: 0) ?? 0)")
        } catch {
            check("Kimi-anropet lyckades", false, error.localizedDescription)
        }

        // 2. Throttled every time: retries, then Nova.
        do {
            let throttled = FakeTransport.Canned(status: 429, body: "{\"message\":\"Too many requests\"}",
                                                 errorType: "ThrottlingException")
            let fake = FakeTransport(Array(repeating: throttled, count: config.maxAttempts)
                                     + [.init(status: 200, body: novaFixture)])
            let result = try await client(fake).summarize(transcript: transcript, context: "")
            check("strypning ger omförsök och sedan Nova", result.model == config.fallbackModel,
                  "\(fake.requests.count) anrop: \(Set(fake.models).sorted().joined(separator: ", "))")
            check("Nova får temperature",
                  fake.inferenceConfig(at: config.maxAttempts)?["temperature"] != nil, "")
            check("antal försök mot Kimi", fake.models.filter { $0.contains("kimi") }.count == config.maxAttempts, "")
        } catch {
            check("reservmodellen användes", false, error.localizedDescription)
        }

        // 3. AccessDenied: surfaced at once, no retry, no fallback.
        do {
            let fake = FakeTransport([.init(status: 403, body: "{\"message\":\"not authorized\"}",
                                            errorType: "AccessDeniedException")])
            _ = try await client(fake).summarize(transcript: transcript, context: "")
            check("AccessDenied ger fel", false, "inget fel kastades")
        } catch let error as SummaryError {
            check("AccessDenied visas utan reserv eller omförsök",
                  error.isAuthProblem, "\(error.localizedDescription)")
        } catch {
            check("AccessDenied ger SummaryError", false, "\(error)")
        }

        // 4. Reasoning used the whole budget: retry with a larger limit.
        do {
            let fake = FakeTransport([.init(status: 200, body: reasoningOnly),
                                      .init(status: 200, body: kimiFixture)])
            let result = try await client(fake).summarize(transcript: transcript, context: "")
            check("tom text vid max_tokens ger nytt försök med högre gräns",
                  result.model == config.primaryModel && fake.maxTokens(at: 1) == config.retryMaxTokens,
                  "\(fake.maxTokens(at: 0) ?? 0) → \(fake.maxTokens(at: 1) ?? 0)")
        } catch {
            check("max_tokens-omförsöket lyckades", false, error.localizedDescription)
        }

        // 5. Still empty after the larger limit: fall back to Nova.
        do {
            let fake = FakeTransport([.init(status: 200, body: reasoningOnly),
                                      .init(status: 200, body: reasoningOnly),
                                      .init(status: 200, body: novaFixture)])
            let result = try await client(fake).summarize(transcript: transcript, context: "")
            check("fortsatt tom text ger Nova", result.model == config.fallbackModel, result.model)
        } catch {
            check("Nova efter tom text", false, error.localizedDescription)
        }

        // 6. Very long transcript goes straight to Nova.
        do {
            let fake = FakeTransport([.init(status: 200, body: novaFixture)])
            let long = String(repeating: "ord ", count: config.longTranscriptWords + 1)
            let result = try await client(fake).summarize(transcript: long, context: "")
            check("långt transkript går direkt till Nova",
                  result.model == config.fallbackModel && fake.requests.count == 1, "")
        } catch {
            check("långt transkript", false, error.localizedDescription)
        }

        // 7. Old meeting.json without summary fields still decodes.
        let old = """
            {"id":"\(UUID().uuidString)","title":"Gammalt","createdAt":"2026-01-01T10:00:00Z",
             "duration":60,"audioFileName":"audio.m4a","segments":[],"speakerNames":{},
             "state":"done","language":"swe"}
            """
        let decoded = try? JSONDecoder.iso.decode(Meeting.self, from: Data(old.utf8))
        check("äldre meeting.json utan sammanfattning läses", decoded != nil && decoded?.summary == nil, "")

        // 8. Markdown blocks for the summary view.
        let blocks = MarkdownText.blocks("## Beslut\n- Lansera\n  - i januari\n1. Första\nText **fet**")
        check("Markdown delas i block", blocks == [
            .heading(2, "Beslut"), .bullet(0, "Lansera"), .bullet(1, "i januari"),
            .bullet(0, "1. Första"), .paragraph("Text **fet**"),
        ], "\(blocks.count) block")

        // 9. Live (optional): only when a Bedrock key is in the environment or keychain.
        let liveKey = ProcessInfo.processInfo.environment["AWS_BEARER_TOKEN_BEDROCK"]
            ?? KeychainStore.load(.bedrock)
        if let key = liveKey, !key.isEmpty {
            do {
                let answer = try await BedrockClient(apiKey: key).ping()
                check("Kimi K3 svarar live", !answer.isEmpty, answer)
                let live = try await BedrockClient(apiKey: key).summarize(
                    transcript: transcript, context: DefaultContext.text)
                check("live-sammanfattning", !live.text.isEmpty,
                      "\(live.model): \(live.text.prefix(80).replacingOccurrences(of: "\n", with: " "))")
            } catch {
                check("live-anrop mot Bedrock", false, error.localizedDescription)
            }
        } else {
            print("  SKIP  live-test: ingen Bedrock-nyckel (miljövariabel eller nyckelring)")
        }
    }
}
