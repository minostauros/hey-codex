import AppKit
import HeyCodexKit

/// The setup flow: three pages, in the order a first-time user needs them.
///
/// 1. What this is, and why an always-listening app is safe. This is the page
///    that earns the microphone permission, and a menu could not carry it.
/// 2. Required permissions and optional Screen Recording, with live status.
/// 3. A test of the Voice hotkey read from ChatGPT.
///
/// Reopenable from the menu on purpose. Permissions get revoked and hotkeys get
/// changed, and "open setup and look at the ticks" is a better answer to a
/// broken install than a support thread.
///
/// The welcome and test pages float because Hey Codex has no Dock icon.
/// The permission page uses a normal window so macOS settings and prompts can
/// appear in front of it. The menu bar can always bring setup back.
@MainActor
final class SetupWindowController: NSWindowController, NSWindowDelegate {
    enum Page: Int { case welcome, permissions, test }

    private let controller: AppController
    private let finished: () -> Void
    private var page: Page = .welcome
    private var poll: Timer?
    private var frameBeforePermissionHandoff: NSRect?

    private let heading = NSTextField(labelWithString: "")
    private let body = NSTextField(wrappingLabelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let primary = NSButton(title: "", target: nil, action: nil)
    private let secondary = NSButton(title: "", target: nil, action: nil)
    private let progressLabel = NSTextField(labelWithString: "")

    /// Permission rows, built once and updated in place so the ticks can change
    /// while the user is looking at them.
    private let micRow = PermissionRow(title: "Microphone",
                                       reason: "Detects your wake phrase on this Mac. ChatGPT handles the microphone for the Voice call itself.")
    private let axRow = PermissionRow(title: "Accessibility",
                                      reason: "Sends ChatGPT Voice shortcuts and operates the Voice controls on your behalf.")
    private let screenRow = PermissionRow(title: "Screen Recording (optional)",
                                          reason: "Captures the ChatGPT window in memory to find the Voice button in a forked chat.")
    private let permissionsStack = NSStackView()
    private var isTesting = false
    private let voiceShortcutStatus = NSTextField(wrappingLabelWithString: "")
    /// The escape hatch. Granting Accessibility by adding the app in System
    /// Settings, rather than through the app's own prompt, does not always reach
    /// a process that is already running: `AXIsProcessTrusted` keeps saying no,
    /// so the automatic post-grant relaunch never triggers and setup has no way
    /// forward. A restart the user can press does not depend on macOS
    /// volunteering anything.
    private let restartButton = NSButton(title: "Restart Hey Codex",
                                        target: nil, action: nil)

    private static let screenRecordingResumeKey = "resumeSetupAfterScreenRecordingRequest"

    @discardableResult
    static func consumeScreenRecordingResume() -> Bool {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: screenRecordingResumeKey) else { return false }
        defaults.removeObject(forKey: screenRecordingResumeKey)
        return true
    }

    /// Returning users can review all permissions before testing again.
    static func startingPage(for controller: AppController) -> Page {
        controller.setupState.isComplete ? .permissions : .welcome
    }

    init(controller: AppController, startAt page: Page = .welcome, finished: @escaping () -> Void) {
        self.controller = controller
        self.finished = finished
        self.page = page
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 445),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Hey Codex Setup"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.center()
        super.init(window: window)
        window.delegate = self
        buildView()
        render()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func present() {
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startPolling()
    }

    // MARK: - Layout

    private func buildView() {
        guard let window else { return }
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 14
        root.edgeInsets = NSEdgeInsets(top: 28, left: 30, bottom: 26, right: 30)

        progressLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        progressLabel.textColor = .secondaryLabelColor
        root.addArrangedSubview(progressLabel)

        heading.font = .systemFont(ofSize: 22, weight: .bold)
        heading.textColor = .labelColor
        root.addArrangedSubview(heading)

        body.font = .systemFont(ofSize: 13)
        body.textColor = .labelColor
        body.preferredMaxLayoutWidth = 490
        body.maximumNumberOfLines = 0
        root.addArrangedSubview(body)

        permissionsStack.orientation = .vertical
        permissionsStack.alignment = .leading
        permissionsStack.spacing = 12
        permissionsStack.addArrangedSubview(micRow.view)
        permissionsStack.addArrangedSubview(axRow.view)
        permissionsStack.addArrangedSubview(screenRow.view)
        restartButton.bezelStyle = .rounded
        restartButton.target = self
        restartButton.action = #selector(restartToPickUpPermissions)
        permissionsStack.addArrangedSubview(restartButton)
        micRow.onAction = { [weak self] in self?.grantMicrophone() }
        axRow.onAction = { [weak self] in self?.grantAccessibility() }
        screenRow.onAction = { [weak self] in self?.grantScreenRecording() }
        root.addArrangedSubview(permissionsStack)

        voiceShortcutStatus.font = .systemFont(ofSize: 13, weight: .medium)
        voiceShortcutStatus.preferredMaxLayoutWidth = 490
        voiceShortcutStatus.maximumNumberOfLines = 0
        root.addArrangedSubview(voiceShortcutStatus)

        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .labelColor
        detail.preferredMaxLayoutWidth = 490
        detail.maximumNumberOfLines = 0
        root.addArrangedSubview(detail)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .vertical)
        root.addArrangedSubview(spacer)

        let buttons = NSStackView(views: [secondary, primary])
        buttons.orientation = .horizontal
        buttons.spacing = 10
        root.addArrangedSubview(buttons)

        window.contentView = root
    }

    // MARK: - Pages

    private func render() {
        window?.level = page == .permissions ? .normal : .floating
        if page != .permissions, let window, let frame = frameBeforePermissionHandoff {
            frameBeforePermissionHandoff = nil
            let restoredFrame = window.constrainFrameRect(frame, to: window.screen ?? NSScreen.main)
            window.setFrame(restoredFrame, display: false)
        }
        switch page {
        case .welcome:     renderWelcome()
        case .permissions: renderPermissions()
        case .test:        renderTest()
        }
        window?.layoutIfNeeded()
    }


    /// Body copy with room to breathe. A plain wrapping label packs lines flush
    /// together, which turns a short list into a wall.
    private func setBody(_ text: String) {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 5
        style.paragraphSpacing = 9
        body.attributedStringValue = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ])
    }

    private func renderWelcome() {
        progressLabel.stringValue = "STEP 1 OF 3"
        heading.stringValue = "Welcome to Hey Codex"
        // Name the default phrase, not the enrolled one. This page also offers
        // "Hey Jarvis" as the example of a custom phrase, so interpolating a
        // user's own phrase here reads as a contradiction.
        setBody("""
            Say your wake phrase to start ChatGPT Voice.

            🎙  Listens for “Hey Codex” on this Mac
            🔒  Wake recognition stays on this Mac. ChatGPT handles the Voice call separately
            ⌨️  Activates the same Voice hotkey you would press yourself
            ✨  Want a custom phrase like “Hey Jarvis” instead? Do it in Settings

            Next, review the macOS permissions and test your Voice hotkey.
            """)
        permissionsStack.isHidden = true
        voiceShortcutStatus.isHidden = true
        detail.stringValue = ""
        primary.title = "Let's Go"
        primary.target = self
        primary.action = #selector(goToPermissions)
        primary.keyEquivalent = "\r"
        primary.isHidden = false
        secondary.title = "Later"
        secondary.target = self
        secondary.action = #selector(closeSetup)
        secondary.isHidden = false
    }

    private func renderPermissions() {
        progressLabel.stringValue = "STEP 2 OF 3"
        heading.stringValue = "macOS permissions"
        setBody("""
            Allow Microphone and Accessibility to continue. Screen Recording is needed when \
            you start Voice inside a forked chat.
            """)
        permissionsStack.isHidden = false
        voiceShortcutStatus.isHidden = true
        refreshPermissionRows()
        primary.title = "Continue"
        primary.target = self
        primary.action = #selector(goToTest)
        primary.keyEquivalent = "\r"
        primary.isHidden = false
        secondary.title = "Not Now"
        secondary.target = self
        secondary.action = #selector(closeSetup)
        secondary.isHidden = false
    }

    private func renderTest() {
        progressLabel.stringValue = "STEP 3 OF 3"
        heading.stringValue = "Test your Voice hotkey"
        permissionsStack.isHidden = true
        if !controller.isChatGPTInstalled {
            setBody("""
                Hey Codex works by pressing a hotkey inside the ChatGPT desktop app, and it \
                is not installed on this Mac yet. Grab it first and then come back here.
                """)
            voiceShortcutStatus.isHidden = true
            detail.stringValue = ""
            primary.title = "Get ChatGPT for Mac"
            primary.target = self
            primary.action = #selector(openChatGPTDownload)
            primary.isEnabled = true
            secondary.title = "Done"
            secondary.target = self
            secondary.action = #selector(closeSetup)
            secondary.isHidden = false
            return
        }
        setBody("Set your Voice chat hotkey in ChatGPT Settings → Voice. Hey Codex checks for changes automatically.")
        voiceShortcutStatus.isHidden = false
        detail.stringValue = "To record a custom wake phrase, choose Use My Own Wake Phrase from the Hey Codex menu."
        primary.title = "Test Voice Hotkey"
        primary.target = self
        primary.action = #selector(runTest)
        primary.keyEquivalent = "\r"
        refreshVoiceShortcutStatus()
        primary.isHidden = false
        secondary.title = "Done"
        secondary.target = self
        secondary.action = #selector(closeSetup)
        secondary.isHidden = false
    }

    /// Restart so a fresh process reads the permissions macOS has recorded.
    @objc private func restartToPickUpPermissions() {
        controller.relaunch(reason: controller.setupState.isComplete
                             ? AppDelegate.setupRelaunchArgument : AppDelegate.accessibilityRelaunchArgument)
    }

    private func refreshPermissionRows() {
        micRow.setGranted(controller.isMicrophoneAuthorized,
                          actionTitle: controller.needsMicrophoneSettings ? "Open Settings" : "Allow")
        switch controller.setupState {
        case .ready:
            axRow.setGranted(true, actionTitle: "Allow")
        default:
            // Mid-grant, or not granted. Either way this is not done yet, and
            // showing a tick next to a disabled Continue button reads as a bug.
            // Once a relaunch has already been spent and it is still stuck -
            // whether the row is stale for this build or the grant never
            // landed at all - "Allow" cannot do anything further, so the
            // button sends them to the pane instead of pretending otherwise.
            axRow.setGranted(false, actionTitle: controller.accessibilityGrantIsStale ? "Open Settings" : "Allow")
        }
        let screenGranted = controller.hasScreenRecordingPermission
        screenRow.setGranted(screenGranted)
        primary.isEnabled = controller.setupState.isComplete
        restartButton.isHidden = controller.setupState.isComplete && screenGranted
        // Runs on every poll tick, not just when the page first renders, so the
        // guidance updates the moment the state does - e.g. the instant a
        // relaunch reveals the grant is stuck rather than only telling the
        // user that after they come back and look again.
        detail.stringValue = permissionsGuidance()
    }

    /// Names the permission actually blocking Continue and says why, in words
    /// that match what is on screen. A disabled Continue button with no
    /// explanation is how a first-time user ends up fighting the wrong
    /// permission for an hour.
    /// Short lines, and the reason. A paragraph of explanation on a page where
    /// someone is stuck reads as noise; they need to know which permission, what
    /// to click, and why macOS is behaving oddly.
    private func permissionsGuidance() -> String {
        switch controller.setupState {
        case .needsMicrophone:
            return """
                Microphone is blocking Continue.
                • Click Allow next to Microphone.
                • Accessibility comes after.
                """
        case .microphoneBlocked:
            return """
                Microphone is switched off, which blocks Continue.
                • Click Open Settings next to Microphone.
                • Turn Microphone on, then come back.
                """
        case .needsAccessibility, .accessibilityPendingRelaunch:
            if controller.accessibilityGrantIsStale {
                return """
                    If macOS is ignoring the Accessibility switch after an update, remove the old \
                    Hey Codex entry in Privacy & Security → Accessibility. Then come back and click Allow.
                    """
            }
            return """
                Click Allow next to Accessibility, then turn on Hey Codex in Privacy & Security → Accessibility. \
                Hey Codex restarts when macOS applies the permission.
                """
        case .ready:
            return controller.hasScreenRecordingPermission ? ""
                : "If macOS asks you to quit and reopen after allowing Screen Recording, setup returns here."
        }
    }

    // MARK: - Polling

    private func startPolling() {
        poll?.invalidate()
        // The user is in System Settings, where the app is told nothing. Notice
        // the grant landing rather than making them find a re-check button.
        poll = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if self.page == .permissions {
                    self.refreshPermissionRows()
                } else if self.page == .test, !self.voiceShortcutStatus.isHidden {
                    self.refreshVoiceShortcutStatus()
                }
            }
        }
    }

    // MARK: - Actions

    @objc private func goToPermissions() {
        page = .permissions
        render()
    }

    @objc private func goToTest() {
        Self.consumeScreenRecordingResume()
        page = .test
        render()
    }

    private func yieldToPermissionUI() {
        guard let window else { return }
        // Keep the tutorial below the system UI even if macOS moves its dialog.
        window.level = .normal
        if let screen = window.screen ?? NSScreen.main,
           let frame = Self.permissionWindowSideFrame(window.frame, in: screen.visibleFrame) {
            if frameBeforePermissionHandoff == nil { frameBeforePermissionHandoff = window.frame }
            window.setFrame(frame, display: true)
        } else {
            window.orderBack(nil)
        }
    }

    static func permissionWindowSideFrame(_ window: NSRect, in visibleScreen: NSRect) -> NSRect? {
        let margin: CGFloat = 24
        let settingsWidth: CGFloat = 820
        guard visibleScreen.width >= window.width + settingsWidth + 2 * margin,
              visibleScreen.height >= window.height else { return nil }
        var frame = window
        frame.origin.x = window.midX <= visibleScreen.midX
            ? visibleScreen.minX + margin : visibleScreen.maxX - window.width - margin
        frame.origin.y = min(max(window.minY, visibleScreen.minY), visibleScreen.maxY - window.height)
        return frame
    }

    @objc private func grantMicrophone() {
        yieldToPermissionUI()
        // Once refused, macOS never prompts again. Sending the user to the
        // Settings pane is the only route left.
        if controller.needsMicrophoneSettings {
            controller.openMicrophoneSettings()
            return
        }
        controller.requestMicrophoneAccess { [weak self] granted in
            guard let self else { return }
            if granted { self.controller.startListening() }
            self.refreshPermissionRows()
        }
    }

    @objc private func grantAccessibility() {
        yieldToPermissionUI()
        if controller.accessibilityGrantIsStale || !controller.requestAccessibility() {
            controller.openVoiceShortcutSettings()
        }
        refreshPermissionRows()
    }

    private func grantScreenRecording() {
        guard !controller.hasScreenRecordingPermission else { return }
        // System Settings can quit and reopen the app without our launch arguments.
        UserDefaults.standard.set(true, forKey: Self.screenRecordingResumeKey)
        yieldToPermissionUI()
        controller.requestScreenRecordingPermission()
        refreshPermissionRows()
    }

    @objc private func openChatGPTDownload() {
        NSWorkspace.shared.open(URL(string: "https://openai.com/chatgpt/download/")!)
    }

    private func refreshVoiceShortcutStatus() {
        let shortcut = ChatGPTVoiceKeybindings.read().start
        if voiceShortcutStatus.stringValue != shortcut.setupMessage {
            voiceShortcutStatus.stringValue = shortcut.setupMessage
        }
        primary.isEnabled = shortcut.value != nil && !isTesting
    }

    @objc private func runTest() {
        isTesting = true
        primary.isEnabled = false
        primary.title = controller.isChatGPTRunning ? "Testing…" : "Starting ChatGPT…"
        controller.testVoiceShortcut { [weak self] result in
            guard let self else { return }
            self.isTesting = false
            self.refreshVoiceShortcutStatus()
            NSApp.activate(ignoringOtherApps: true)
            self.window?.makeKeyAndOrderFront(nil)
            switch result {
            case .success:
                self.heading.stringValue = "You're all set 🎉"
                self.setBody("""
                    ChatGPT Voice should have just opened. Now try it for real: say \
                    “\(self.controller.activeWakePhrase)” out loud from any app.

                    🔍  Look for the small icon in your menu bar. That is home now.
                    ✨  Change your phrase, tune sensitivity, or re-test from there.
                    🙌  That is everything. Go talk to it.
                    """)
                self.detail.stringValue = "You can test again after changing the shortcut in ChatGPT."
                self.primary.title = "Test Again"
                self.secondary.title = "Done"
                self.secondary.keyEquivalent = "\r"
            case .failure(let error):
                self.heading.stringValue = "That did not go through"
                self.body.stringValue = error.localizedDescription
                self.primary.title = "Try Again"
            }
        }
    }

    @objc private func closeSetup() {
        Self.consumeScreenRecordingResume()
        close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        Self.consumeScreenRecordingResume()
        return true
    }

    func windowWillClose(_ notification: Notification) {
        poll?.invalidate()
        poll = nil
        finished()
    }

    /// A permission with a visible state, so a granted one reads as done and a
    /// revoked one is obvious when the window is reopened later.
    @MainActor
    final class PermissionRow {
        let view = NSStackView()
        var onAction: (() -> Void)?
        private let mark = NSTextField(labelWithString: "")
        private let button = NSButton(title: "Allow", target: nil, action: nil)
        private let titleLabel: NSTextField

        init(title: String, reason: String) {
            titleLabel = NSTextField(labelWithString: title)
            titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
            let reasonLabel = NSTextField(wrappingLabelWithString: reason)
            reasonLabel.font = .systemFont(ofSize: 11)
            reasonLabel.textColor = .secondaryLabelColor
            reasonLabel.preferredMaxLayoutWidth = 330
            reasonLabel.maximumNumberOfLines = 0

            mark.font = .systemFont(ofSize: 17, weight: .bold)
            mark.widthAnchor.constraint(equalToConstant: 22).isActive = true

            let text = NSStackView(views: [titleLabel, reasonLabel])
            text.orientation = .vertical
            text.alignment = .leading
            text.spacing = 2
            text.widthAnchor.constraint(equalToConstant: 340).isActive = true

            button.target = self
            button.action = #selector(tapped)

            view.orientation = .horizontal
            view.alignment = .centerY
            view.spacing = 12
            view.addArrangedSubview(mark)
            view.addArrangedSubview(text)
            view.addArrangedSubview(button)
        }

        @objc private func tapped() { onAction?() }

        func setGranted(_ granted: Bool, actionTitle: String = "Allow") {
            button.title = actionTitle
            mark.stringValue = granted ? "✓" : "○"
            mark.textColor = granted ? .systemGreen : .secondaryLabelColor
            button.isHidden = granted
            button.isEnabled = !granted
        }
    }
}
