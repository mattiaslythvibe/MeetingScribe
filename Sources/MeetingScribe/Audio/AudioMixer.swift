import AVFoundation

/// Mixes the captured tracks down to a single mono AAC file for upload.
enum AudioMixer {

    static let sampleRate: Double = 48_000

    struct Track {
        var url: URL
        /// Leading silence, in seconds, so this track lines up with the others.
        var offset: Double
        /// Bring this track's speech to `targetSpeechDB` before mixing. Used in
        /// call mode, where the far end arrives some 30 dB below the mic.
        var normalize: Bool = false
    }

    /// Speech level a normalized track is brought to (loud-speech RMS, dBFS).
    static let targetSpeechDB: Float = -20
    /// Gain limits for normalization, in dB. +24 is the EQ unit's maximum.
    static let maxBoostDB: Float = 24
    static let maxCutDB: Float = -12

    /// Gains (dB) applied per input in the last mix, for tests and logging.
    nonisolated(unsafe) static var lastGainsDB: [Float] = []

    /// - Returns: duration of the mixed file in seconds.
    @discardableResult
    static func mix(tracks: [Track], to output: URL) throws -> TimeInterval {
        lastGainsDB = []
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
        let normalizeFlags = tracks.compactMap { track -> Bool? in
            guard let file = try? AVAudioFile(forReading: track.url), file.length > 0 else { return nil }
            return track.normalize
        }
        var anyGain = false

        for (index, (file, _)) in inputs.enumerated() {
            let player = AVAudioPlayerNode()
            engine.attach(player)
            if normalizeFlags[index], let speech = speechLevelDB(of: file) {
                let gainDB = max(maxCutDB, min(maxBoostDB, targetSpeechDB - speech))
                let eq = AVAudioUnitEQ(numberOfBands: 0)
                eq.globalGain = gainDB
                engine.attach(eq)
                engine.connect(player, to: eq, format: file.processingFormat)
                engine.connect(eq, to: engine.mainMixerNode, format: file.processingFormat)
                anyGain = anyGain || gainDB > 0
                lastGainsDB.append(gainDB)
            } else {
                engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
                lastGainsDB.append(0)
            }
            players.append(player)
        }

        // Boosted tracks can push the sum past full scale; a peak limiter on the
        // mix keeps the AAC encoder from clipping.
        if anyGain {
            let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
                componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
                componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0,
                componentFlagsMask: 0))
            engine.attach(limiter)
            let mixFormat = engine.mainMixerNode.outputFormat(forBus: 0)
            engine.disconnectNodeOutput(engine.mainMixerNode)
            engine.connect(engine.mainMixerNode, to: limiter, format: mixFormat)
            engine.connect(limiter, to: engine.outputNode, format: mixFormat)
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

    /// Loud-speech level of a file: the 90th percentile of 100 ms RMS windows,
    /// counting only windows above -65 dBFS so silence does not drag it down.
    /// Returns nil when the file is essentially silent.
    static func speechLevelDB(of file: AVAudioFile) -> Float? {
        let format = file.processingFormat
        let window = AVAudioFrameCount(format.sampleRate / 10)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: window * 50) else {
            return nil
        }
        var levels: [Float] = []
        file.framePosition = 0
        defer { file.framePosition = 0 }
        while file.framePosition < file.length {
            do { try file.read(into: buffer) } catch { break }
            guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { break }
            let channels = Int(format.channelCount)
            var start = 0
            while start + Int(window) <= Int(buffer.frameLength) {
                var sum: Float = 0
                for c in 0..<channels {
                    for i in start..<(start + Int(window)) { sum += data[c][i] * data[c][i] }
                }
                let rms = (sum / Float(Int(window) * channels)).squareRoot()
                let db = 20 * log10(max(rms, 1e-9))
                if db > -65 { levels.append(db) }
                start += Int(window)
            }
        }
        guard levels.count >= 3 else { return nil }
        levels.sort()
        return levels[min(levels.count - 1, Int(Float(levels.count) * 0.9))]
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
