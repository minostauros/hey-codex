import AppKit
import CoreAudio
import HeyCodexKit

/// Detects when a ChatGPT audio process is using the microphone.
@MainActor
final class VoiceOutputTap {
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
