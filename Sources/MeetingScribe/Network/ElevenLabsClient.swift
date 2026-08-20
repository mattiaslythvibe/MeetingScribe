import Foundation

/// Minimal client for the ElevenLabs speech-to-text endpoint.
struct ElevenLabsClient {

    var apiKey: String
    var model: String = "scribe_v2"

    private static let endpoint = URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!

    /// Word-level response as returned by Scribe.
    private struct Response: Decodable {
        struct Word: Decodable {
            var text: String
            var start: Double?
            var end: Double?
            var type: String
            var speaker_id: String?
        }
        var language_code: String?
        var text: String
        var words: [Word]
        var audio_duration_secs: Double?
    }

    private struct APIError: Decodable {
        struct Detail: Decodable {
            var message: String?
            var status: String?
        }
        var detail: Detail?
    }

    func transcribe(fileURL: URL, language: String, numSpeakers: Int?) async throws
        -> (segments: [TranscriptSegment], duration: Double?) {

        let boundary = "----MeetingScribe-\(UUID().uuidString)"
        let bodyURL = try makeMultipartBody(fileURL: fileURL, boundary: boundary,
                                            language: language, numSpeakers: numSpeakers)
        defer { try? FileManager.default.removeItem(at: bodyURL) }

        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.setValue("multipart/form-data; boundary=\(boundary)",
                         forHTTPHeaderField: "Content-Type")
        // A long meeting takes a couple of minutes to process server-side.
        request.timeoutInterval = 3600

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 3600
        config.timeoutIntervalForResource = 7200
        let session = URLSession(configuration: config)

        let (data, response) = try await session.upload(for: request, fromFile: bodyURL)
        guard let http = response as? HTTPURLResponse else {
            throw TranscriptionError.badResponse("inget HTTP-svar")
        }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONDecoder().decode(APIError.self, from: data))?
                .detail?.message ?? String(data: data, encoding: .utf8) ?? "okänt fel"
            throw TranscriptionError.api(status: http.statusCode, message: message)
        }

        let decoded = try JSONDecoder().decode(Response.self, from: data)
        return (Self.segments(from: decoded), decoded.audio_duration_secs)
    }

    // MARK: - Body

    private func makeMultipartBody(fileURL: URL, boundary: String, language: String,
                                    numSpeakers: Int?) throws -> URL {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("meetingscribe-upload-\(UUID().uuidString).bin")
        FileManager.default.createFile(atPath: tmp.path, contents: nil)
        let handle = try FileHandle(forWritingTo: tmp)
        defer { try? handle.close() }

        func field(_ name: String, _ value: String) throws {
            let part = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
            try handle.write(contentsOf: Data(part.utf8))
        }

        try field("model_id", model)
        try field("diarize", "true")
        try field("timestamps_granularity", "word")
        try field("tag_audio_events", "true")
        if !language.isEmpty { try field("language_code", language) }
        if let numSpeakers { try field("num_speakers", String(numSpeakers)) }

        let header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; "
            + "filename=\"\(fileURL.lastPathComponent)\"\r\n"
            + "Content-Type: application/octet-stream\r\n\r\n"
        try handle.write(contentsOf: Data(header.utf8))

        // Stream the audio in chunks so a long meeting never sits in memory twice.
        let input = try FileHandle(forReadingFrom: fileURL)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            try handle.write(contentsOf: chunk)
        }

        try handle.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        return tmp
    }

    // MARK: - Segmentation

    /// Groups the word stream into readable segments. Breaks on a speaker
    /// change, a pause longer than `gap`, or — so a monologue does not become
    /// one giant block — at a sentence end once the segment passes `maxLength`.
    private static func segments(from response: Response, gap: Double = 1.5,
                                 maxLength: Double = 20) -> [TranscriptSegment] {
        var result: [TranscriptSegment] = []
        for word in response.words where word.type != "spacing" {
            guard let start = word.start, let end = word.end else { continue }
            let speaker = word.speaker_id ?? "speaker_0"
            let text = word.text.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }

            let continues: Bool
            if let last = result.last {
                let sentenceEnded = last.text.hasSuffix(".") || last.text.hasSuffix("?")
                    || last.text.hasSuffix("!")
                let tooLong = (last.end - last.start) >= maxLength && sentenceEnded
                continues = last.speakerID == speaker && start - last.end <= gap && !tooLong
            } else {
                continues = false
            }

            if continues, var last = result.last {
                last.text += " " + text
                last.end = end
                result[result.count - 1] = last
            } else {
                result.append(TranscriptSegment(start: start, end: end,
                                                speakerID: speaker, text: text))
            }
        }
        return result
    }
}

enum TranscriptionError: LocalizedError {
    case missingKey
    case badResponse(String)
    case api(status: Int, message: String)

    var errorDescription: String? {
        switch self {
        case .missingKey:
            return "Ingen API-nyckel angiven. Lägg till den under Inställningar."
        case .badResponse(let detail):
            return "Oväntat svar från ElevenLabs: \(detail)"
        case .api(let status, let message):
            return "ElevenLabs svarade \(status): \(message)"
        }
    }
}
