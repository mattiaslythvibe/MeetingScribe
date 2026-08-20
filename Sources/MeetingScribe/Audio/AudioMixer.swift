import AVFoundation

/// Mixes the captured tracks down to a single mono AAC file for upload.
enum AudioMixer {

    static let sampleRate: Double = 48_000

    struct Track {
        var url: URL
        /// Leading silence, in seconds, so this track lines up with the others.
        var offset: Double
    }

    /// - Returns: duration of the mixed file in seconds.
    @discardableResult
    static func mix(tracks: [Track], to output: URL) throws -> TimeInterval {
        let inputs = tracks.compactMap { track -> (AVAudioFile, Double)? in
            guard let file = try? AVAudioFile(forReading: track.url) else { return nil }
            guard file.length > 0 else { return nil }
            return (file, max(0, track.offset))
        }
        guard !inputs.isEmpty else { throw RecordingError.nothingRecorded }

        guard let renderFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate,
                                               channels: 1) else {
            throw RecordingError.mixFailed("kunde inte skapa utdataformat")
        }

        let engine = AVAudioEngine()
        var players: [AVAudioPlayerNode] = []

        for (file, _) in inputs {
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
            players.append(player)
        }

        try engine.enableManualRenderingMode(.offline, format: renderFormat,
                                             maximumFrameCount: 4096)
        try engine.start()

        var totalSeconds: Double = 0
        for (index, (file, offset)) in inputs.enumerated() {
            let player = players[index]
            if offset > 0.0005 {
                let frames = AVAudioFrameCount(offset * file.processingFormat.sampleRate)
                if frames > 0, let silence = AVAudioPCMBuffer(
                    pcmFormat: file.processingFormat, frameCapacity: frames) {
                    silence.frameLength = frames
                    zero(silence)
                    player.scheduleBuffer(silence, completionHandler: nil)
                }
            }
            player.scheduleFile(file, at: nil, completionHandler: nil)
            player.play()

            let seconds = Double(file.length) / file.processingFormat.sampleRate + offset
            totalSeconds = max(totalSeconds, seconds)
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 96_000,
        ]
        try? FileManager.default.removeItem(at: output)
        let outFile = try AVAudioFile(forWriting: output, settings: settings)

        guard let renderBuffer = AVAudioPCMBuffer(
            pcmFormat: engine.manualRenderingFormat,
            frameCapacity: AVAudioFrameCount(engine.manualRenderingMaximumFrameCount))
        else {
            throw RecordingError.mixFailed("kunde inte allokera renderingsbuffert")
        }

        let totalFrames = AVAudioFramePosition(totalSeconds * sampleRate)
        while engine.manualRenderingSampleTime < totalFrames {
            let remaining = totalFrames - engine.manualRenderingSampleTime
            let toRender = min(AVAudioFrameCount(remaining), renderBuffer.frameCapacity)
            let status = try engine.renderOffline(toRender, to: renderBuffer)
            switch status {
            case .success:
                try outFile.write(from: renderBuffer)
            case .insufficientDataFromInputNode:
                continue
            case .cannotDoInCurrentContext, .error:
                throw RecordingError.mixFailed("rendering avbröts (\(status.rawValue))")
            @unknown default:
                throw RecordingError.mixFailed("okänd renderingsstatus")
            }
        }

        players.forEach { $0.stop() }
        engine.stop()
        engine.disableManualRenderingMode()
        return totalSeconds
    }

    private static func zero(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData else { return }
        let channels = Int(buffer.format.channelCount)
        let frames = Int(buffer.frameLength)
        for c in 0..<channels {
            data[c].update(repeating: 0, count: frames)
        }
    }
}
