import HeyCodexKit

extension ChatGPTVoiceKeybindings.Shortcut {
    var displayName: String {
        switch self {
        case .assigned(let shortcut): shortcut.displayString
        case .unassigned: "Unassigned"
        case .unsupported(let key): "\(key) (unsupported)"
        case .unavailable: "Unable to read ChatGPT settings"
        }
    }

    var setupMessage: String {
        switch self {
        case .assigned(let shortcut):
            "Hey Codex reads \(shortcut.displayString) from ChatGPT and presses it to open Voice."
        case .unassigned:
            "Assign a Voice chat hotkey in ChatGPT Settings → Voice. Hey Codex reads it automatically."
        case .unsupported:
            "Choose a Voice chat hotkey with a modifier and a supported printable key in ChatGPT Settings → Voice."
        case .unavailable:
            "Hey Codex could not read ChatGPT’s keyboard settings. Check the Voice chat hotkey in ChatGPT and try again."
        }
    }
}
