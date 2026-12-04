import AppKit
import HeyCodexKit

private final class SettingsScrollContent: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
final class SettingsWindowController: NSWindowController {
    private static let settingsWidth: CGFloat = 540
    private let controller: AppController
    private let contentStack = NSStackView()
    private let shortcutKey = NSTextField(string: "v")
    private let control = NSButton(checkboxWithTitle: "Control", target: nil, action: nil)
    private let option = NSButton(checkboxWithTitle: "Option", target: nil, action: nil)
    private let shift = NSButton(checkboxWithTitle: "Shift", target: nil, action: nil)
    private let command = NSButton(checkboxWithTitle: "Command", target: nil, action: nil)
    private let sensitivity = NSPopUpButton(frame: .zero, pullsDown: false)
    private let voiceAudioKeepAlive = NSButton(checkboxWithTitle: "Keep audio output awake during Voice",
                                               target: nil, action: nil)
    private let autoUpdates = NSButton(checkboxWithTitle: "Check for updates automatically",
                                       target: nil, action: nil)
    private let inputDevice = NSPopUpButton(frame: .zero, pullsDown: false)
    private let inputHint = NSTextField(wrappingLabelWithString: "")
    /// Menu index to device UID. Index 0 is Automatic, which has no UID.
    private var inputDeviceUIDs: [String?] = [nil]
    /// True while the popup is being rebuilt. Rebuilding empties the menu, which
    /// momentarily leaves index 0 (Automatic) selected, and an action delivered in
    /// that window would save nil straight over the user's chosen microphone.
    private var isReloadingDevices = false
    private let notice = NSTextField(labelWithString: "")
    private let phraseValue = NSTextField(labelWithString: "")
    /// Set by AppDelegate so Settings opens the same enrollment window the menu
    /// does, rather than a second competing instance.
    var onChangeWakePhrase: (() -> Void)?

    init(controller: AppController) {
        self.controller = controller
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.settingsWidth, height: 540),
                              styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "Hey Codex Settings"
        window.isMovableByWindowBackground = true
        super.init(window: window)
        buildView()
        reload()
        fitWindowToScreen()
        window.center()
    }

    private func fitWindowToScreen() {
        guard let window, let screen = window.screen ?? NSScreen.main else { return }
        window.layoutIfNeeded()
        let titleHeight = window.frame.height - window.contentRect(forFrameRect: window.frame).height
        let availableHeight = screen.visibleFrame.height - titleHeight - 24
        let height = min(ceil(contentStack.fittingSize.height), availableHeight)
        window.setContentSize(NSSize(width: Self.settingsWidth, height: max(1, height)))
        window.setFrame(window.constrainFrameRect(window.frame, to: screen), display: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildView() {
        guard let window else { return }
        let root = contentStack
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 22, left: 26, bottom: 22, right: 26)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.borderType = .noBorder
        let document = SettingsScrollContent()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document
        window.contentView = scroll
        root.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(root)
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            root.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            root.topAnchor.constraint(equalTo: document.topAnchor),
            root.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])

        // Wake phrase ------------------------------------------------------
        root.addArrangedSubview(sectionHeader("Your wake phrase"))
        phraseValue.font = .systemFont(ofSize: 15, weight: .medium)
        let phraseRow = NSStackView(views: [phraseValue,
                                            NSButton(title: "Change…", target: self,
                                                     action: #selector(changeWakePhrase))])
        phraseRow.orientation = .horizontal
        phraseRow.spacing = 12
        root.addArrangedSubview(phraseRow)
        root.addArrangedSubview(hint("Use anything you like: “Hey Jarvis”, “Hey Computer”, or something only you would say. Two or three words works best, since single words go off by accident."))

        root.addArrangedSubview(rule())

        // Microphone -------------------------------------------------------
        root.addArrangedSubview(sectionHeader("Microphone"))
        inputDevice.target = self
        inputDevice.action = #selector(saveInputDevice)
        root.addArrangedSubview(inputDevice)
        inputHint.font = .systemFont(ofSize: 11)
        inputHint.textColor = .secondaryLabelColor
        inputHint.preferredMaxLayoutWidth = 470
        inputHint.maximumNumberOfLines = 0
        root.addArrangedSubview(inputHint)

        root.addArrangedSubview(rule())

        // Shortcut ---------------------------------------------------------
        root.addArrangedSubview(sectionHeader("ChatGPT Voice hotkey"))
        root.addArrangedSubview(body("Hey Codex presses this for you, so it has to match the Voice chat hotkey set in ChatGPT. Change it in both places or neither."))
        // Modifiers and the key live on separate rows. Inline, the "Command"
        // checkbox sat flush against the "Key" field label and the row read as
        // "Command Key" - a misparse this window can least afford.
        let modifiers = NSStackView(views: [control, option, shift, command])
        modifiers.orientation = .horizontal
        modifiers.spacing = 14
        root.addArrangedSubview(modifiers)

        let keyLabel = NSTextField(labelWithString: "Key")
        keyLabel.font = .systemFont(ofSize: 13)
        keyLabel.textColor = .labelColor
        shortcutKey.alignment = .center
        shortcutKey.maximumNumberOfLines = 1
        shortcutKey.widthAnchor.constraint(equalToConstant: 40).isActive = true
        let saveShortcutButton = NSButton(title: "Save", target: self, action: #selector(saveShortcut))
        let keyRow = NSStackView(views: [keyLabel, shortcutKey, saveShortcutButton])
        keyRow.orientation = .horizontal
        keyRow.spacing = 8
        keyRow.setCustomSpacing(18, after: shortcutKey)
        root.addArrangedSubview(keyRow)
        voiceAudioKeepAlive.target = self
        voiceAudioKeepAlive.action = #selector(saveVoiceAudioKeepAlive)
        root.addArrangedSubview(voiceAudioKeepAlive)
        root.addArrangedSubview(hint("Plays a low-level tone through your Mac’s current sound output during a Voice chat started by your wake phrase."))

        root.addArrangedSubview(rule())

        // Sensitivity ------------------------------------------------------
        root.addArrangedSubview(sectionHeader("Wake sensitivity"))
        sensitivity.addItems(withTitles: ["Balanced", "More sensitive", "Maximum sensitivity"])
        sensitivity.target = self
        sensitivity.action = #selector(saveSensitivity)
        root.addArrangedSubview(sensitivity)
        root.addArrangedSubview(hint("Higher sensitivity picks up a quieter voice, at the cost of the occasional false start. Balanced suits most people."))

        root.addArrangedSubview(rule())

        // Updates ----------------------------------------------------------
        root.addArrangedSubview(sectionHeader("Updates"))
        autoUpdates.target = self
        autoUpdates.action = #selector(saveAutoUpdates)
        root.addArrangedSubview(autoUpdates)
        root.addArrangedSubview(hint("Once a day, Hey Codex asks GitHub whether there is a newer version. That is the only network request it ever makes, and switching this off means it makes none at all."))

        root.addArrangedSubview(rule())

        // Privacy ----------------------------------------------------------
        root.addArrangedSubview(sectionHeader("Privacy"))
        root.addArrangedSubview(body("Everything you say is processed here on your Mac. By default, none of it is recorded, stored, or sent anywhere."))
        root.addArrangedSubview(hint("It uses the microphone to hear your phrase and Accessibility to press the hotkey. That is the whole list."))

        notice.font = .systemFont(ofSize: 12, weight: .medium)
        notice.maximumNumberOfLines = 0
        root.addArrangedSubview(notice)
    }

    private func reload() {
        let shortcut = controller.settings.voiceShortcut
        shortcutKey.stringValue = shortcut.key.uppercased()
        control.state = shortcut.control ? .on : .off
        option.state = shortcut.option ? .on : .off
        shift.state = shortcut.shift ? .on : .off
        command.state = shortcut.command ? .on : .off
        sensitivity.selectItem(at: sensitivityIndex(for: controller.settings.wakeKeywordsThreshold))
        phraseValue.stringValue = "“\(controller.settings.wakePhrase)”"
        voiceAudioKeepAlive.state = controller.settings.voiceAudioKeepAliveEnabled ? .on : .off
        autoUpdates.state = controller.settings.automaticUpdateChecks ? .on : .off
        reloadInputDevices()
        notice.stringValue = ""
    }

    @objc private func changeWakePhrase() { onChangeWakePhrase?() }

    /// Rebuilt every time the window opens, because microphones come and go.
    private func reloadInputDevices() {
        isReloadingDevices = true
        defer { isReloadingDevices = false }
        let devices = controller.availableInputDevices
        inputDevice.removeAllItems()
        inputDeviceUIDs = [nil]
        inputDevice.addItem(withTitle: "Automatic (follows your Mac)")
        for device in devices {
            inputDevice.addItem(withTitle: device.name)
            inputDeviceUIDs.append(device.uid)
        }
        let chosen = controller.settings.inputDeviceUID
        if let chosen, let index = inputDeviceUIDs.firstIndex(of: chosen) {
            inputDevice.selectItem(at: index)
        } else if let chosen {
            // Saved but not plugged in. Keep it listed and selected rather than
            // silently rewriting the preference, so reconnecting just works. Name
            // it, because a bare "Not connected" tells the user nothing.
            let name = controller.settings.inputDeviceName ?? "Chosen microphone"
            inputDevice.addItem(withTitle: "\(name) (not connected)")
            inputDeviceUIDs.append(chosen)
            inputDevice.selectItem(at: inputDeviceUIDs.count - 1)
        } else {
            inputDevice.selectItem(at: 0)
        }

        if devices.isEmpty {
            inputHint.stringValue = "No microphone is connected. Hey Codex cannot hear anything until one is."
        } else if controller.chosenInputUnavailable {
            let chosen = controller.settings.inputDeviceName ?? "Your chosen microphone"
            inputHint.stringValue = "\(chosen) is not connected right now, so Hey Codex is listening on \(controller.activeInputName ?? "another microphone") instead. It will switch back on its own when \(chosen) reconnects. Choose “Automatic” if you would rather it stopped waiting."
        } else if controller.settings.inputDeviceUID == nil {
            let active = controller.activeInputName ?? "your current microphone"
            inputHint.stringValue = "Listening on \(active). Hey Codex uses whichever microphone your Mac is set to, so switch input in System Settings, Sound and it follows along. Pick a specific microphone below only if you want to override that."
        } else if let active = controller.activeInputName {
            inputHint.stringValue = "Locked to \(active), so Hey Codex will keep using it even if your Mac switches to something else. Choose “Automatic” at the top of this list to follow your Mac again."
        } else {
            inputHint.stringValue = "Connect earbuds or a USB microphone and they will appear here."
        }
    }

    @objc private func saveInputDevice() {
        guard !isReloadingDevices else { return }
        let index = inputDevice.indexOfSelectedItem
        guard index >= 0, index < inputDeviceUIDs.count else { return }
        let uid = inputDeviceUIDs[index]
        // Nothing to do, and worth checking: a spurious action during a rebuild
        // would otherwise clear a saved choice by "selecting" Automatic.
        guard uid != controller.settings.inputDeviceUID else { return }
        do {
            try controller.selectInputDevice(uid: uid)
            notice.textColor = .systemGreen
            notice.stringValue = "Saved. Listening restarted on \(controller.activeInputName ?? "the new microphone")."
            reloadInputDevices()
        } catch { show(error.localizedDescription) }
    }

    @objc private func saveVoiceAudioKeepAlive() {
        do {
            try controller.setVoiceAudioKeepAlive(voiceAudioKeepAlive.state == .on)
            notice.stringValue = ""
        } catch {
            voiceAudioKeepAlive.state = controller.settings.voiceAudioKeepAliveEnabled ? .on : .off
            show(error.localizedDescription)
        }
    }

    @objc private func saveAutoUpdates() {
        do {
            try controller.setAutomaticUpdateChecks(autoUpdates.state == .on)
            notice.textColor = .systemGreen
            notice.stringValue = autoUpdates.state == .on
                ? "Saved. Hey Codex will check for new versions once a day."
                : "Saved. Update checks are off, so Hey Codex will not touch the network at all."
        } catch { show(error.localizedDescription) }
    }

    private func sensitivityIndex(for threshold: Float) -> Int {
        if threshold <= 0.10 { return 2 }
        if threshold <= 0.18 { return 1 }
        return 0
    }

    @objc private func saveSensitivity() {
        let threshold: Float
        switch sensitivity.indexOfSelectedItem {
        case 0: threshold = 0.25
        case 1: threshold = 0.15
        default: threshold = 0.08
        }
        do {
            try controller.updateWakeSensitivity(threshold: threshold)
            notice.textColor = .systemGreen
            notice.stringValue = "Saved. Listening restarted with the new sensitivity."
        } catch { show(error.localizedDescription) }
    }

    @objc private func saveShortcut() {
        do {
            try controller.updateShortcut(key: shortcutKey.stringValue,
                                          control: control.state == .on,
                                          option: option.state == .on,
                                          command: command.state == .on, shift: shift.state == .on)
            notice.textColor = .systemGreen
            notice.stringValue = "Saved. Remember to set the same combination in ChatGPT under Settings, then Voice."
        } catch { show(error.localizedDescription) }
    }

    private func show(_ text: String) {
        notice.textColor = .systemRed
        notice.stringValue = text
    }

    /// Section heading. Primary colour - headings must never be gray.
    private func sectionHeader(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .systemFont(ofSize: 13, weight: .semibold)
        field.textColor = .labelColor
        return field
    }

    /// Explanatory copy the user is expected to read. Full-contrast primary
    /// colour: anything worth writing is worth making legible.
    private func body(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: 12)
        field.textColor = .labelColor
        field.preferredMaxLayoutWidth = 470
        field.maximumNumberOfLines = 0
        return field
    }

    /// Genuinely secondary asides only - short, skippable, and never carrying
    /// information the user needs to complete a task.
    private func hint(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: 12)
        field.textColor = .secondaryLabelColor
        field.preferredMaxLayoutWidth = 470
        field.maximumNumberOfLines = 0
        return field
    }

    override func showWindow(_ sender: Any?) {
        reload()
        fitWindowToScreen()
        super.showWindow(sender)
    }

    /// A separator in a vertical NSStackView needs BOTH dimensions pinned - with
    /// no height constraint it lays out at zero and never appears.
    private func rule() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.widthAnchor.constraint(equalToConstant: 484).isActive = true
        box.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return box
    }
}
