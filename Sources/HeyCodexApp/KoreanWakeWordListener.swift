import AVFoundation
import Foundation
import HeyCodexKit
import Speech

/// Collects short speech segments from the existing 16 kHz microphone stream.
@available(macOS 26.0, *)
final class KoreanWakeWordListener: @unchecked Sendable {
    private static let sampleRate = 16_000
    private static let preRollSamples = sampleRate / 4
    private static let silenceSamples = sampleRate * 45 / 100
    private static let maximumSamples = sampleRate * 4
    private static let minimumSpeechSamples = sampleRate / 10

    private enum RecognitionError: LocalizedError {
        case koreanUnavailable, audioFormat

        var errorDescription: String? {
            switch self {
            case .koreanUnavailable: "Apple SpeechTranscriber does not support Korean on this Mac."
            case .audioFormat: "Could not prepare audio for the Korean wake word."
            }
        }
    }

    private let locale: Locale
    private let phrase: String
    private let onWake: @Sendable () -> Void
    private let onError: @Sendable (String) -> Void
    private let lock = NSLock()
    private let vad = VoiceActivityDetector(energyThreshold: 0.008)
    private var leading: [Float] = []
    private var utterance: [Float] = []
    private var trailingSilence = 0
    private var speechSamples = 0
    private var waitingForPause = false
    private var generation = 0
    private var recognition: Task<Void, Never>?

    init(locale: Locale, phrase: String, onWake: @escaping @Sendable () -> Void,
         onError: @escaping @Sendable (String) -> Void) {
        self.locale = locale
        self.phrase = phrase
        self.onWake = onWake
        self.onError = onError
    }

    static func prepare() async throws -> Locale {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "ko-KR"))
        else { throw RecognitionError.koreanUnavailable }
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        return locale
    }

    func feed(_ frame: [Float]) {
        guard !frame.isEmpty else { return }
        let hasSpeech = vad.containsSpeech(frame)
        lock.withLock {
            if waitingForPause {
                trailingSilence = hasSpeech ? 0 : trailingSilence + frame.count
                if trailingSilence >= Self.silenceSamples {
                    waitingForPause = false
                    trailingSilence = 0
                }
                return
            }
            if utterance.isEmpty {
                if !hasSpeech {
                    leading.append(contentsOf: frame)
                    if leading.count > Self.preRollSamples {
                        leading.removeFirst(leading.count - Self.preRollSamples)
                    }
                    return
                }
                utterance = leading
                leading.removeAll(keepingCapacity: true)
            }
            utterance.append(contentsOf: frame)
            if hasSpeech {
                speechSamples += frame.count
                trailingSilence = 0
            } else {
                trailingSilence += frame.count
            }
            guard trailingSilence >= Self.silenceSamples || utterance.count >= Self.maximumSamples else { return }
            waitingForPause = trailingSilence < Self.silenceSamples
            let clip = utterance
            let usable = speechSamples >= Self.minimumSpeechSamples
            clearUtterance()
            guard usable, recognition == nil else { return }
            let generation = self.generation
            recognition = Task.detached(priority: .userInitiated) { [weak self, locale, phrase] in
                do {
                    let text = try await Self.transcribe(clip, locale: locale)
                    let matched = WakePhrase.matchesKoreanPrefix(phrase, in: text)
                    self?.complete(generation: generation, matched: matched, error: nil)
                } catch {
                    self?.complete(generation: generation, matched: false, error: error.localizedDescription)
                }
            }
        }
    }

    func reset() {
        lock.withLock {
            generation += 1
            recognition?.cancel()
            recognition = nil
            leading.removeAll(keepingCapacity: true)
            waitingForPause = false
            clearUtterance()
        }
    }

    private func clearUtterance() {
        utterance.removeAll(keepingCapacity: true)
        trailingSilence = 0
        speechSamples = 0
    }

    private func complete(generation: Int, matched: Bool, error: String?) {
        lock.withLock {
            guard self.generation == generation, !Task.isCancelled else { return }
            recognition = nil
            if let error { onError(error) }
            if matched { onWake() }
        }
    }

    static func transcribe(_ samples: [Float], locale: Locale) async throws -> String {
        let rate = Double(sampleRate)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate,
                                         channels: 1, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.int16ChannelData?[0] else {
            throw RecognitionError.audioFormat
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for (index, value) in samples.enumerated() {
            channel[index] = Int16(max(-1, min(1, value)) * Float(Int16.max))
        }
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let input = AsyncStream<AnalyzerInput> { continuation in
            continuation.yield(AnalyzerInput(buffer: buffer))
            continuation.finish()
        }
        return try await withTaskCancellationHandler {
            async let results: String = {
                var text = ""
                for try await result in transcriber.results where result.isFinal {
                    text += String(result.text.characters)
                }
                return text
            }()
            do {
                _ = try await analyzer.analyzeSequence(input)
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                return try await results
            } catch {
                await analyzer.cancelAndFinishNow()
                throw error
            }
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
}
