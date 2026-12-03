import AudioToolbox
import Foundation
import HeyCodexKit

/// An output-only queue. It generates the same tone as the standalone SoX setup
/// and leaves the wake listener's microphone capture pipeline independent.
@MainActor
final class VoiceAudioKeepAlive {
    private var queue: AudioQueueRef?

    func start() {
        guard queue == nil else { return }
        let sampleRate = 48_000.0
        let frequency = 15.0
        let cyclesPerBuffer = 3
        let frameCount = Int(sampleRate / frequency) * cyclesPerBuffer
        let bytesPerFrame = UInt32(MemoryLayout<Float>.size)
        let byteCount = UInt32(frameCount) * bytesPerFrame
        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame, mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame, mChannelsPerFrame: 1,
            mBitsPerChannel: bytesPerFrame * 8, mReserved: 0)
        var output: AudioQueueRef?
        let createStatus = AudioQueueNewOutput(&format, { _, queue, buffer in
            AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        }, nil, nil, nil, 0, &output)
        guard createStatus == noErr, let output else {
            Log.audio.error("Could not create Voice keep-alive output: \(createStatus)")
            return
        }
        queue = output
        // Whole cycles make every reused buffer join cleanly to the next one.
        for _ in 0..<3 {
            var buffer: AudioQueueBufferRef?
            let allocateStatus = AudioQueueAllocateBuffer(output, byteCount, &buffer)
            guard allocateStatus == noErr, let buffer else {
                fail(allocateStatus)
                return
            }
            let samples = buffer.pointee.mAudioData.assumingMemoryBound(to: Float.self)
            for frame in 0..<frameCount {
                samples[frame] = Float(0.01 * sin(2 * .pi * frequency * Double(frame) / sampleRate))
            }
            buffer.pointee.mAudioDataByteSize = byteCount
            let enqueueStatus = AudioQueueEnqueueBuffer(output, buffer, 0, nil)
            guard enqueueStatus == noErr else {
                fail(enqueueStatus)
                return
            }
        }
        let startStatus = AudioQueueStart(output, nil)
        guard startStatus == noErr else {
            fail(startStatus)
            return
        }
        Log.audio.info("Voice keep-alive started")
    }

    func stop() {
        guard let queue else { return }
        self.queue = nil
        AudioQueueDispose(queue, true)
        Log.audio.info("Voice keep-alive stopped")
    }

    private func fail(_ status: OSStatus) {
        Log.audio.error("Could not start Voice keep-alive output: \(status)")
        stop()
    }
}
