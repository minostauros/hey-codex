import Foundation

/// The local overrides for ChatGPT desktop's global Voice toggle and its
/// app-scoped End Active Voice Chat command.
public struct ChatGPTVoiceKeybindings {
    public enum Shortcut: Equatable {
        case assigned(VoiceShortcut)
        case unassigned
        case unsupported(String)
        case unavailable

        public var value: VoiceShortcut? {
            if case .assigned(let shortcut) = self { return shortcut }
            return nil
        }
    }

    private struct Binding: Decodable {
        let command: String
        let key: String?
    }

    public let start: Shortcut
    public let end: Shortcut

    public static var codexHome: URL {
        if let configuredHome = ProcessInfo.processInfo.environment["CODEX_HOME"], configuredHome.hasPrefix("/") {
            return URL(fileURLWithPath: configuredHome, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
    }

    public static func read() -> Self {
        do {
            let data = try Data(contentsOf: codexHome.appendingPathComponent("keybindings.json"))
            return decode(data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return Self(start: .unassigned, end: .unassigned)
        } catch {
            return Self(start: .unavailable, end: .unavailable)
        }
    }

    static func decode(_ data: Data) -> Self {
        guard let bindings = try? JSONDecoder().decode([Binding].self, from: data) else {
            return Self(start: .unavailable, end: .unavailable)
        }
        let start = resolve(bindings.last { $0.command == "realtimeVoice" }?.key)
        let end = resolve(bindings.last { $0.command == "realtimeVoice.endCall" }?.key,
                          excluding: start.value)
        return Self(start: start, end: end)
    }

    private static func resolve(_ key: String?, excluding otherShortcut: VoiceShortcut? = nil) -> Shortcut {
        guard let key, !key.isEmpty else { return .unassigned }
        guard let shortcut = parse(key),
              shortcut != VoiceShortcut(key: "v", control: false, option: false, command: true),
              shortcut != otherShortcut
        else { return .unsupported(key) }
        return .assigned(shortcut)
    }

    private static func parse(_ accelerator: String) -> VoiceShortcut? {
        let parts = accelerator.lowercased().split(separator: "+", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let last = parts.last, let key = VoiceShortcut.normalizedKey(last) else { return nil }
        var shortcut = VoiceShortcut(key: key, control: false, option: false)
        for modifier in parts.dropLast() {
            switch modifier {
            case "ctrl", "control": shortcut.control = true
            case "alt", "option": shortcut.option = true
            case "shift": shortcut.shift = true
            case "cmd", "command", "meta", "super", "cmdorctrl", "commandorcontrol": shortcut.command = true
            default: return nil
            }
        }
        return shortcut.isUsable ? shortcut : nil
    }
}
