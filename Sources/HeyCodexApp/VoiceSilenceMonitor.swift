import CoreAudio
import Foundation
import HeyCodexKit

/// Only timestamps are kept. Audio samples are measured in the capture callback
/// and never leave its buffer or get stored in the monitor.
final class VoiceSilenceMonitor: @unchecked Sendable {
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

    func shouldEnd(after silence: Duration = .seconds(5), at now: ContinuousClock.Instant = .now) -> Bool {
        lock.withLock {
            guard enabled, let microphoneFrame, let outputFrame, let outputSpeech,
                  microphoneFrame.duration(to: now) < .milliseconds(1500),
                  outputFrame.duration(to: now) < .milliseconds(1500) else { return false }
            // Wait for ChatGPT to speak at least once and for a reply after the
            // user's most recent speech. Missing audio never counts as silence.
            if let microphoneSpeech, microphoneSpeech > outputSpeech { return false }
            return outputSpeech.duration(to: now) >= silence
        }
    }
}
