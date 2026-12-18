import AVFoundation
import CoreAudio
import Foundation

/// Headless check of everything that does not need a TCC permission prompt:
/// the offline mixer, the ElevenLabs client, segment grouping, speaker naming
/// and the exporters. Run with:
///
///     MeetingScribe.app/Contents/MacOS/MeetingScribe --selftest [audio-file]
///
enum SelfTest {

    static func run(audioPath: String?) async -> Int32 {
        var failures = 0

        func check(_ name: String, _ condition: Bool, _ detail: String = "") {
            print(condition ? "  PASS  \(name)\(detail.isEmpty ? "" : " — \(detail)")"
                            : "  FAIL  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
            if !condition { failures += 1 }
        }

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("meetingscribe-selftest-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 1. Mixer -------------------------------------------------------
        print("\n[1] Offline-mixning")
        do {
            let a = tmp.appendingPathComponent("a.caf")
            let b = tmp.appendingPathComponent("b.caf")
            try writeTone(to: a, frequency: 440, seconds: 3.0)
            try writeTone(to: b, frequency: 880, seconds: 2.0)

            let out = tmp.appendingPathComponent("mixed.m4a")
            // Offset the second track to prove the alignment padding works.
            let duration = try AudioMixer.mix(
                tracks: [.init(url: a, offset: 0), .init(url: b, offset: 0.5)], to: out)

            check("mixad fil skapades", FileManager.default.fileExists(atPath: out.path))
            check("längden är den längsta spåret", abs(duration - 3.0) < 0.05,
                  String(format: "%.2f s", duration))
            let file = try AVAudioFile(forReading: out)
            let seconds = Double(file.length) / file.processingFormat.sampleRate
            check("utdatafilen går att läsa", seconds > 2.5,
                  String(format: "%.2f s, %.0f Hz", seconds, file.processingFormat.sampleRate))
            check("utdata är mono", file.processingFormat.channelCount == 1)
        } catch {
            check("mixern körde utan fel", false, "\(error)")
        }

        // Call track that opens with ringback: 4 s of tone ~30 dB above the far
        // end's speech, then a minute of short phrases around -56 dBFS. The
        // speech level must follow the phrases, not the tone, or the far end
        // ends up under-boosted and gated out of the mix.
        do {
            let call = tmp.appendingPathComponent("call.caf")
            var parts: [(Double, Float)] = [(4.0, -27), (1.0, -130)]
            for _ in 0..<30 { parts += [(1.0, -56), (1.0, -120)] }
            try writeLevels(to: call, parts: parts)
            let level = AudioMixer.speechLevelDB(of: try AVAudioFile(forReading: call))
            check("talnivån följer motparten, inte signaltonen",
                  level.map { abs($0 + 56) < 3 } ?? false,
                  level.map { String(format: "%.1f dB", $0) } ?? "ingen")
            // Brief speech in a long, quiet track must still be found.
            let brief = tmp.appendingPathComponent("brief.caf")
            try writeLevels(to: brief, parts: [(38.0, -80), (2.0, -30)])
            let briefLevel = AudioMixer.speechLevelDB(of: try AVAudioFile(forReading: brief))
            check("kort tal i lång tystnad hittas",
                  briefLevel.map { abs($0 + 30) < 3 } ?? false,
                  briefLevel.map { String(format: "%.1f dB", $0) } ?? "ingen")
        } catch {
            check("talnivåtestet körde utan fel", false, "\(error)")
        }

        // 2. Segment grouping + naming + export ---------------------------
        print("\n[2] Segment, talarnamn och export")
        var meeting = Meeting(title: "Testmöte", createdAt: Date(), duration: 12,
                              audioFileName: "audio.m4a")
        meeting.segments = [
            .init(start: 0, end: 2, speakerID: "speaker_0", text: "Hej och välkommen."),
            .init(start: 2.2, end: 5, speakerID: "speaker_1", text: "Tack, kul att vara här."),
            .init(start: 5.2, end: 9, speakerID: "speaker_0", text: "Ska vi börja?"),
        ]
        check("talare hittas i ordning", meeting.speakerIDs == ["speaker_0", "speaker_1"],
              meeting.speakerIDs.joined(separator: ", "))
        check("standardnamn faller tillbaka", meeting.displayName(for: "speaker_1") == "Talare 2",
              meeting.displayName(for: "speaker_1"))
        meeting.speakerNames["speaker_0"] = "Mattias"
        check("tilldelat namn används", meeting.displayName(for: "speaker_0") == "Mattias")
        check("taltid summeras", abs(meeting.speakingTime(for: "speaker_0") - 5.8) < 0.001,
              String(format: "%.2f s", meeting.speakingTime(for: "speaker_0")))

        let store = await MeetingStore()
        let text = await store.exportText(for: meeting)
        check("textexport innehåller namnet", text.contains("Mattias"))
        check("textexport innehåller repliken", text.contains("Ska vi börja?"))
        let srt = await store.exportSRT(for: meeting)
        check("SRT numrerar repliker", srt.hasPrefix("1\n"))
        check("SRT har tidsstämplar", srt.contains("00:00:02,200 --> 00:00:05,000"),
              srt.split(separator: "\n").dropFirst().first.map(String.init) ?? "")

        // 3. Persistence --------------------------------------------------
        print("\n[3] Lagring")
        await store.save(meeting)
        let folder = await store.directory(for: meeting)
        let json = folder.appendingPathComponent("meeting.json")
        check("meeting.json skrevs", FileManager.default.fileExists(atPath: json.path))
        if let data = try? Data(contentsOf: json),
           let restored = try? JSONDecoder.iso.decode(Meeting.self, from: data) {
            check("segment överlevde tur och retur", restored.segments.count == 3)
            check("talarnamn överlevde", restored.speakerNames["speaker_0"] == "Mattias")
        } else {
            check("meeting.json gick att läsa tillbaka", false)
        }
        await store.delete(meeting)
        check("mötet gick att radera", !FileManager.default.fileExists(atPath: json.path))

        // Call meter: the far end arrives around -55 dBFS and must still move it.
        check("samtalsmätaren rör sig för tyst motpart",
              DeviceCapture.meterLevel(db: -55) > 0.25 && DeviceCapture.meterLevel(db: -85) == 0,
              String(format: "-55 dB → %.2f", DeviceCapture.meterLevel(db: -55)))

        // 4. ElevenLabs ---------------------------------------------------
        print("\n[4] ElevenLabs")
        let key = ProcessInfo.processInfo.environment["ELEVENLABS_API_KEY"] ?? KeychainStore.load()
        if let key, !key.isEmpty, let audioPath {
            let url = URL(fileURLWithPath: audioPath)
            do {
                let client = ElevenLabsClient(apiKey: key)
                let (segments, duration) = try await client.transcribe(
                    fileURL: url, language: "swe", numSpeakers: nil)
                check("transkriberingen returnerade segment", !segments.isEmpty,
                      "\(segments.count) segment")
                check("segment har text", segments.first?.text.isEmpty == false,
                      segments.first.map { String($0.text.prefix(60)) } ?? "")
                check("segment har talar-id", segments.first?.speakerID.hasPrefix("speaker") == true,
                      Set(segments.map(\.speakerID)).sorted().joined(separator: ", "))
                check("tider är stigande",
                      zip(segments, segments.dropFirst()).allSatisfy { $0.start <= $1.start })
                if let duration { print("        ljudlängd enligt API: \(String(format: "%.1f", duration)) s") }
            } catch {
                check("anropet lyckades", false, "\(error.localizedDescription)")
            }
        } else {
            print("  SKIP  ingen API-nyckel eller ljudfil angiven")
        }

        // 6. Summary (Bedrock, mocked) -----------------------------------
        await SummarySelfTest.run(check: check)

        // 5. Existing library --------------------------------------------
        print("\n[5] Befintligt bibliotek")
        let library = FileManager.default.urls(for: .applicationSupportDirectory,
                                               in: .userDomainMask)[0]
            .appendingPathComponent("MeetingScribe/Meetings", isDirectory: true)
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: library, includingPropertiesForKeys: nil)) ?? []
        var decoded = 0, broken: [String] = []
        for folder in folders {
            let file = folder.appendingPathComponent("meeting.json")
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            if let data = try? Data(contentsOf: file),
               let m = try? JSONDecoder.iso.decode(Meeting.self, from: data) {
                decoded += 1
                print("        \"\(m.title)\" — \(m.segments.count) segment, "
                      + "\(m.speakerIDs.count) talare, \(m.durationText)")
                let audio = folder.appendingPathComponent(m.audioFileName)
                check("ljudfilen finns för \"\(m.title)\"",
                      FileManager.default.fileExists(atPath: audio.path))
            } else {
                broken.append(folder.lastPathComponent)
            }
        }
        check("alla möten i biblioteket gick att läsa", broken.isEmpty,
              broken.isEmpty ? "\(decoded) möte(n)" : "trasiga: \(broken.joined(separator: ", "))")

        // 7. Call mode: the call's microphone ---------------------------
        print("\n[7] Samtalsläge – samtalets mikrofon")
        do {
            let blackHole: AudioDeviceID = 90, airPods: AudioDeviceID = 3652, aggregate: AudioDeviceID = 195
            func classify(_ inputs: [AudioDeviceID], _ outputs: [AudioDeviceID]) -> CallReadiness.CallMicrophone {
                CallReadiness.classifyCallMicrophone(inputs: inputs, outputs: outputs, callDevice: blackHole,
                                                     isAggregate: { $0 == aggregate })
            }
            // 2026-12-18: the Phone app read BlackHole as its mic; the other side heard nothing.
            check("BlackHole som samtalsmikrofon är fel", classify([blackHole], [blackHole]) == .loopback(blackHole))
            check("AirPods som samtalsmikrofon är ok", classify([airPods], [blackHole]) == .microphones([airPods]))
            check("AirPods bredvid BlackHole räknas som AirPods",
                  classify([airPods, blackHole], [blackHole]) == .microphones([airPods]))
            check("ingen ingång alls", classify([], [blackHole]) == .none)
            check("en sammanslagen enhet visas med namn", classify([aggregate], [blackHole]) == .microphones([aggregate]))
        }

        print(failures == 0 ? "\nAlla kontroller gick igenom."
                            : "\n\(failures) kontroll(er) misslyckades.")
        return failures == 0 ? 0 : 1
    }

    /// Writes a mono sine wave, used as synthetic capture input.
    /// Writes a 440 Hz tone whose RMS steps through the given (seconds, dBFS) parts.
    private static func writeLevels(to url: URL, parts: [(Double, Float)]) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        var phase = 0
        for (seconds, db) in parts {
            let frames = AVAudioFrameCount(seconds * format.sampleRate)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buffer.frameLength = frames
            let amplitude = Float(pow(10, Double(db) / 20) * 2.squareRoot())
            let data = buffer.floatChannelData![0]
            for i in 0..<Int(frames) {
                data[i] = amplitude * Float(sin(2 * .pi * 440 * Double(phase + i) / format.sampleRate))
            }
            phase += Int(frames)
            try file.write(from: buffer)
        }
    }

    private static func writeTone(to url: URL, frequency: Double, seconds: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(seconds * format.sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let data = buffer.floatChannelData![0]
        for i in 0..<Int(frames) {
            data[i] = 0.25 * Float(sin(2 * .pi * frequency * Double(i) / format.sampleRate))
        }
        try file.write(from: buffer)
    }
}
