import CoreAudio
import Foundation
import HeyCodexKit

/// Only timestamps are kept. Audio samples are measured in the capture callback
/// and never leave its buffer or get stored in the monitor.
final class VoiceSilenceMonitor: @unchecked Sendable {
    enum Blocker: String {
        case monitorDisabled, noMicrophoneFrames, staleMicrophoneFrames
        case noOutputFrames, staleOutputFrames, noAudibleReply
        case microphoneSilenceTooShort, outputSilenceTooShort
    }

    struct Assessment {
        let blockers: [Blocker]
        let microphoneFrameAge: Duration?
        let outputFrameAge: Duration?
        let microphoneSpeechAge: Duration?
        let outputSpeechAge: Duration?

        var canEnd: Bool { blockers.isEmpty }

        var timingDescription: String {
            "micFrame=\(Self.age(microphoneFrameAge)) outputFrame=\(Self.age(outputFrameAge)) "
                + "micSpeech=\(Self.age(microphoneSpeechAge)) outputSpeech=\(Self.age(outputSpeechAge))"
        }

        private static func age(_ duration: Duration?) -> String {
            guard let duration else { return "never" }
            let (seconds, attoseconds) = duration.components
            return "\(seconds * 1_000 + attoseconds / 1_000_000_000_000_000)ms ago"
        }
    }

    private let lock = NSLock()
    private let microphoneVAD = VoiceActivityDetector()
    private var enabled = false
    private var microphoneFrame: ContinuousClock.Instant?
    private var outputFrame: ContinuousClock.Instant?
    private var microphoneSpeech: ContinuousClock.Instant?
    private var outputSpeech: ContinuousClock.Instant?

    func reset(enabled: Bool) {
        lock.withLock {
            self.enabled = enabled
            microphoneFrame = nil
            outputFrame = nil
            microphoneSpeech = nil
            outputSpeech = nil
        }
    }

    func observeMicrophone(_ samples: [Float]) {
        guard !samples.isEmpty, lock.withLock({ enabled }) else { return }
        let isSpeech = microphoneVAD.containsSpeech(samples)
        lock.withLock {
            guard enabled else { return }
            microphoneFrame = .now
            if isSpeech { microphoneSpeech = microphoneFrame }
        }
    }

    func observeOutput(_ buffers: UnsafePointer<AudioBufferList>) {
        let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffers))
        var level: Float = 0
        var receivedSamples = false
        for buffer in list {
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.stride
            guard count > 0, let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            receivedSamples = true
            var squared: Float = 0
            for index in 0..<count { squared += data[index] * data[index] }
            level = max(level, (squared / Float(count)).squareRoot())
        }
        guard receivedSamples else { return }
        lock.withLock {
            guard enabled else { return }
            outputFrame = .now
            if level >= 0.006 { outputSpeech = outputFrame }
        }
    }

    func assess(after silence: Duration, at now: ContinuousClock.Instant = .now) -> Assessment {
        lock.withLock {
            let microphoneFrameAge = microphoneFrame?.duration(to: now)
            let outputFrameAge = outputFrame?.duration(to: now)
            let microphoneSpeechAge = microphoneSpeech?.duration(to: now)
            let outputSpeechAge = outputSpeech?.duration(to: now)
            let frameTimeout = Duration.milliseconds(1_500)
            var blockers: [Blocker] = []
            if !enabled { blockers.append(.monitorDisabled) }
            if let microphoneFrameAge {
                if microphoneFrameAge >= frameTimeout { blockers.append(.staleMicrophoneFrames) }
            } else {
                blockers.append(.noMicrophoneFrames)
            }
            if let outputFrameAge {
                if outputFrameAge >= frameTimeout { blockers.append(.staleOutputFrames) }
            } else {
                blockers.append(.noOutputFrames)
            }
            // Microphone activity only restarts the silence interval. Reply
            // history determines whether ChatGPT still owes the user an answer.
            if let microphoneSpeechAge, microphoneSpeechAge < silence {
                blockers.append(.microphoneSilenceTooShort)
            }
            if let outputSpeechAge {
                if outputSpeechAge < silence { blockers.append(.outputSilenceTooShort) }
            } else {
                blockers.append(.noAudibleReply)
            }
            return Assessment(blockers: blockers, microphoneFrameAge: microphoneFrameAge,
                              outputFrameAge: outputFrameAge, microphoneSpeechAge: microphoneSpeechAge,
                              outputSpeechAge: outputSpeechAge)
        }
    }
}
