import AppKit
import CoreAudio
import HeyCodexKit

/// A private, unmuted tap for ChatGPT output only. Other apps and the keep-alive
/// tone are excluded by process selection.
@MainActor
final class VoiceOutputTap {
    private var tap: AudioObjectID = kAudioObjectUnknown
    private var device: AudioObjectID = kAudioObjectUnknown
    private var callback: AudioDeviceIOProcID?
    private var isRunning = false
    private var failed = false

    func startIfAvailable(monitor: VoiceSilenceMonitor) {
        guard !isRunning, !failed, let pid = VoicePanelObserver.chatGPTProcessIdentifier() else { return }
        let targets = Self.audioProcesses(for: pid)
        guard !targets.isEmpty else { return }
        let description = CATapDescription(stereoMixdownOfProcesses: targets)
        description.name = "Hey Codex Voice activity"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        if #available(macOS 26.0, *) { description.isProcessRestoreEnabled = true }
        description.uuid = UUID()
        let created = AudioHardwareCreateProcessTap(description, &tap)
        guard created == noErr else { fail(created); return }

        var formatAddress = Self.property(kAudioTapPropertyFormat)
        var format = AudioStreamBasicDescription()
        var formatSize = UInt32(MemoryLayout.size(ofValue: format))
        let formatStatus = AudioObjectGetPropertyData(tap, &formatAddress, 0, nil, &formatSize, &format)
        guard formatStatus == noErr, format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 else {
            fail(formatStatus == noErr ? kAudioHardwareUnsupportedOperationError : formatStatus)
            return
        }
        let subTap: [String: Any] = [
            kAudioSubTapUIDKey: description.uuid.uuidString,
            kAudioSubTapDriftCompensationKey: true,
        ]
        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Hey Codex Voice activity",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapListKey: [subTap],
            kAudioAggregateDeviceTapAutoStartKey: true,
        ]
        let aggregateStatus = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device)
        guard aggregateStatus == noErr else { fail(aggregateStatus); return }
        let callbackStatus = AudioDeviceCreateIOProcIDWithBlock(&callback, device, nil) { _, input, _, _, _ in
            monitor.observeOutput(input)
        }
        guard callbackStatus == noErr, let callback else { fail(callbackStatus); return }
        let startStatus = AudioDeviceStart(device, callback)
        guard startStatus == noErr else { fail(startStatus); return }
        isRunning = true
        Log.audio.info("Monitoring ChatGPT output for Voice auto-end; processes: \(targets.count)")
    }

    func stop() {
        if let callback {
            if isRunning { AudioDeviceStop(device, callback) }
            AudioDeviceDestroyIOProcID(device, callback)
        }
        if device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        callback = nil
        device = kAudioObjectUnknown
        tap = kAudioObjectUnknown
        isRunning = false
        failed = false
    }

    private func fail(_ status: OSStatus) {
        stop()
        failed = true
        Log.audio.error("Could not monitor ChatGPT output for Voice auto-end: \(status)")
    }

    static func isChatGPTUsingMicrophone() -> Bool {
        guard let pid = VoicePanelObserver.chatGPTProcessIdentifier() else { return false }
        return audioProcesses(for: pid).contains { process in
            var address = property(kAudioProcessPropertyIsRunningInput)
            var value: UInt32 = 0
            var size = UInt32(MemoryLayout.size(ofValue: value))
            return AudioObjectGetPropertyData(process, &address, 0, nil, &size, &value) == noErr && value != 0
        }
    }

    private static func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func audioProcesses(for mainPID: pid_t) -> [AudioObjectID] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var listAddress = property(kAudioHardwarePropertyProcessObjectList)
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &listAddress, 0, nil, &bytes) == noErr, bytes > 0 else { return [] }
        var processes = [AudioObjectID](repeating: 0, count: Int(bytes) / MemoryLayout<AudioObjectID>.stride)
        let status = processes.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(system, &listAddress, 0, nil, &bytes, $0.baseAddress!)
        }
        guard status == noErr else { return [] }
        let bundleID = VoicePanelObserver.chatGPTBundleIdentifier
        return processes.filter { process in
            var pidAddress = property(kAudioProcessPropertyPID)
            var pid: pid_t = -1
            var pidSize = UInt32(MemoryLayout.size(ofValue: pid))
            if AudioObjectGetPropertyData(process, &pidAddress, 0, nil, &pidSize, &pid) == noErr, pid == mainPID {
                return true
            }
            var bundleAddress = property(kAudioProcessPropertyBundleID)
            var identifier: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout.size(ofValue: identifier))
            guard AudioObjectGetPropertyData(process, &bundleAddress, 0, nil, &size, &identifier) == noErr,
                  let id = identifier?.takeRetainedValue() as String? else { return false }
            return id == bundleID || id.lowercased().hasPrefix(bundleID + ".helper")
        }
    }
}
