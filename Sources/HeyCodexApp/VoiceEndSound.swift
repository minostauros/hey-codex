import AppKit
import AVFoundation
import HeyCodexKit

@MainActor
final class VoiceEndSound: NSObject, AVAudioPlayerDelegate {
    private var player: AVAudioPlayer?
    private var completion: (() -> Void)?
    var isPlaying: Bool { player != nil }

    private static var customSoundURL: URL {
        SettingsStore.applicationSupportDirectory.appendingPathComponent("Voice End.wav")
    }

    static var hasCustomSound: Bool {
        FileManager.default.fileExists(atPath: customSoundURL.path)
    }

    static func setCustomSound(from url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard url.pathExtension.lowercased() == "wav", ((try? AVAudioPlayer(data: data).duration) ?? 0) > 0 else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "Choose a playable WAV audio file."])
        }
        try FileManager.default.createDirectory(at: SettingsStore.applicationSupportDirectory, withIntermediateDirectories: true)
        try data.write(to: customSoundURL, options: .atomic)
    }

    static func clearCustomSound() throws {
        guard hasCustomSound else { return }
        guard try customSoundURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "The custom sound path contains a folder."])
        }
        try FileManager.default.removeItem(at: customSoundURL)
    }

    func play(onFinish: @escaping () -> Void) {
        guard player == nil else { return }
        do {
            let player: AVAudioPlayer
            let source: String
            if Self.hasCustomSound {
                player = try AVAudioPlayer(contentsOf: Self.customSoundURL)
                source = "custom file"
            } else if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: VoicePanelObserver.chatGPTBundleIdentifier),
                      let data = try Self.chatGPTHangupSound(in: app.appendingPathComponent("Contents/Resources/webview.asar")) {
                player = try AVAudioPlayer(data: data)
                source = "installed ChatGPT"
            } else {
                return
            }
            player.delegate = self
            guard player.play() else {
                Log.audio.error("Could not play the Voice end sound")
                return
            }
            self.player = player
            completion = onFinish
            Log.audio.notice("Playing Voice end sound after confirmed closure; source=\(source, privacy: .public)")
        } catch {
            Log.audio.error("Could not load the Voice end sound: \(error.localizedDescription)")
        }
    }

    static func chatGPTHangupSound(in archive: URL) throws -> Data? {
        let file = try FileHandle(forReadingFrom: archive)
        defer { try? file.close() }
        guard let lengths = try file.read(upToCount: 16), lengths.count == 16 else { return nil }
        // Electron ASAR uses two Pickle headers, followed by JSON and file bytes.
        let containerSize = UInt32(littleEndian: lengths.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self) })
        let jsonSize = Int(UInt32(littleEndian: lengths.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self) }))
        guard (1...16 * 1_024 * 1_024).contains(jsonSize), Int(containerSize) >= jsonSize + 8,
              let json = try file.read(upToCount: jsonSize), json.count == jsonSize else { return nil }

        let header = try JSONDecoder().decode(ArchiveEntry.self, from: json)
        guard let assets = header.files?["webview"]?.files?["assets"]?.files else { return nil }
        let sounds = assets.filter { $0.key.hasPrefix("hangup_") && $0.key.hasSuffix(".ogg") }
        guard sounds.count == 1, let sound = sounds.first?.value,
              let size = sound.size, (1...1_024 * 1_024).contains(size),
              let offsetText = sound.offset, let offset = UInt64(offsetText) else { return nil }

        let (soundOffset, overflow) = offset.addingReportingOverflow(UInt64(containerSize) + 8)
        guard !overflow else { return nil }
        try file.seek(toOffset: soundOffset)
        guard let data = try file.read(upToCount: size), data.count == size,
              data.starts(with: "OggS".utf8) else { return nil }
        return data
    }

    private struct ArchiveEntry: Decodable {
        let files: [String: ArchiveEntry]?
        let size: Int?
        let offset: String?
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        finishPlaying(ObjectIdentifier(player))
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        finishPlaying(ObjectIdentifier(player))
    }

    private nonisolated func finishPlaying(_ id: ObjectIdentifier) {
        Task { @MainActor in
            guard let player, ObjectIdentifier(player) == id else { return }
            self.player = nil
            let callback = completion
            completion = nil
            callback?()
        }
    }
}
