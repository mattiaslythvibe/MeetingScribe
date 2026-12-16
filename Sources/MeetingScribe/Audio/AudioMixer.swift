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
    /// Gain limits for normalization, in dB (two chained EQ units allow 48).
    static let maxBoostDB: Float = 48
    static let maxCutDB: Float = -12
    /// A track counts as holding speech only if its loud end rises this far
    /// above its own noise floor.
    static let minSpeechAboveFloorDB: Float = 15
    /// Signal this far below the target speech level counts as background and
    /// is expanded downwards.
    static let noiseGateBelowSpeechDB: Float = 15

    private static func makeNoiseExpander(thresholdDB: Float) -> AVAudioUnitEffect {
        let unit = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_DynamicsProcessor,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0,
            componentFlagsMask: 0))
        let au = unit.audioUnit
        func set(_ id: AudioUnitParameterID, _ value: Float) {
            AudioUnitSetParameter(au, id, kAudioUnitScope_Global, 0, value, 0)
        }
        // Compression effectively off: threshold at the top with wide headroom.
        set(kDynamicsProcessorParam_Threshold, 20)
        set(kDynamicsProcessorParam_HeadRoom, 40)
        set(kDynamicsProcessorParam_ExpansionThreshold, thresholdDB)
        set(kDynamicsProcessorParam_ExpansionRatio, 4)
        set(kDynamicsProcessorParam_AttackTime, 0.005)
        set(kDynamicsProcessorParam_ReleaseTime, 0.25)
        set(kDynamicsProcessorParam_OverallGain, 0)
        return unit
    }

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
            // speechLevelDB returns nil for a track with no speech above its own
            // noise floor (e.g. a headset mic lying on the desk); boosting that
            // would only add noise.
            if normalizeFlags[index], let speech = speechLevelDB(of: file) {
                let gainDB = max(maxCutDB, min(maxBoostDB, targetSpeechDB - speech))
                // One EQ unit can boost at most 24 dB; the call track can need
                // twice that (a call reaches BlackHole around -50 dBFS).
                let eq = AVAudioUnitEQ(numberOfBands: 0)
                eq.globalGain = max(-96, min(24, gainDB))
                engine.attach(eq)
                let eq2 = AVAudioUnitEQ(numberOfBands: 0)
                eq2.globalGain = max(0, min(24, gainDB - 24))
                engine.attach(eq2)
                // Boosting the far end also boosts the line hiss between its
                // lines; a downward expander pulls everything well below the
                // speech level back down.
                let gate = makeNoiseExpander(thresholdDB: targetSpeechDB - noiseGateBelowSpeechDB)
                engine.attach(gate)
                engine.connect(player, to: eq, format: file.processingFormat)
                engine.connect(eq, to: eq2, format: file.processingFormat)
                engine.connect(eq2, to: gate, format: file.processingFormat)
                engine.connect(gate, to: engine.mainMixerNode, format: file.processingFormat)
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

    /// Speech level of a file from 100 ms RMS windows: the median of the
    /// densest 15 dB band of windows above the noise floor. Nil when the
    /// loud end is not clearly above the track's noise floor — no speech.
    /// Returns nil when the file is essentially silent.
    static func speechLevelDB(of file: AVAudioFile) -> Float? {
        let format = file.processingFormat
        let window = AVAudioFrameCount(format.sampleRate / 10)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: window * 50) else {
            return nil
        }
        var levels: [Float] = []
        var all: [Float] = []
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
                all.append(db)
                if db > -90 { levels.append(db) }
                start += Int(window)
            }
        }
        guard levels.count >= 3 else { return nil }
        levels.sort()
        all.sort()
        let floor = all[all.count / 5]  // 20th percentile: the track's noise floor
        // A fixed percentile fails when someone speaks only briefly: in a 40 s
        // track with 2 s of speech the 90th percentile is background noise, and
        // the voice gets boosted into the limiter. Instead anchor on the loud
        // end (99th percentile, robust to a single click) and take the median
        // of the windows within 15 dB of it — that is the speech, however short.
        //
        // Not the loudest end, though: a call track often opens with a few
        // seconds of ringback or connect tones some 30 dB above the far end's
        // speech. Anchored on the loud end, that tone became the "speech"
        // level, the far end got 12 dB instead of ~40, and the noise expander
        // then pulled it out of the mix entirely. So take the windows clearly
        // above the noise floor and find the 15 dB band that holds the most of
        // them — the speech, which runs through the whole track, outweighs a
        // tone of a few seconds; a voice that speaks only briefly in silence
        // is still all there is above the floor. Ties go to the louder band.
        let active = levels.filter { $0 >= floor + minSpeechAboveFloorDB }
        guard !active.isEmpty else { return nil }
        let band: Float = 15
        var bestTop = 0, bestCount = 0, low = 0
        for high in active.indices {
            while active[low] < active[high] - band { low += 1 }
            if high - low + 1 >= bestCount { bestCount = high - low + 1; bestTop = high }
        }
        let speech = active.filter { $0 <= active[bestTop] && $0 >= active[bestTop] - band }
        return speech[speech.count / 2]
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
