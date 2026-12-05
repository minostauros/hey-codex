import AppKit
import AVFoundation
import CoreAudio
import Foundation
import HeyCodexKit
import IOKit.pwr_mgt

/// Owns the local wake listener and tracks confirmed ChatGPT Voice sessions.
/// A call starts when ChatGPT is using the microphone and local history records
/// an open realtime session. Window signals can help track it after that.
@MainActor
final class AppController {
    enum Status: Equatable {
        case stopped, starting, listening, activating, latched, failed(String)

        var menuText: String {
            switch self {
            case .stopped: return "Not listening right now"
            case .starting: return "Warming up…"
            case .listening: return "Listening"
            case .activating: return "Opening ChatGPT Voice…"
            case .latched: return "Voice is open. Close it in ChatGPT when you are done"
            case .failed(let message): return message
            }
        }
    }

    private(set) var settings: Settings
    private(set) var status: Status = .stopped { didSet { onStatusChange?() } }
    var onStatusChange: (() -> Void)?

    private let activation = VoiceActivationController()
    private let panel = VoicePanelObserver()
    private let keywords = KeywordStore()
    private let trust: VoiceDetectionTrust
    private var panelWatch: Timer?
    private var idleVoiceWatch: Timer?
    private var contextVoiceLaunched = false
    private var voiceSessionConfirmed: Bool { trackedVoiceSession != nil }
    private let voiceSilence = VoiceSilenceMonitor()
    private let voiceReplyHistory = VoiceReplyHistory()
    private var trackedVoiceSession: VoiceReplyHistory.Session?
    private enum VoiceWatchSignal: String {
        case miniPanel, chatGPTMicrophone, mainWindowEndButton, windowTransition, briefSignalLoss, waitingForCloseRecord
    }
    private var voiceWatchSignal: VoiceWatchSignal?
    private var loggedWaitingForReply = false
    private var lastVoiceSilenceReport: (blockers: [VoiceSilenceMonitor.Blocker], at: ContinuousClock.Instant)?
    private let voiceOutputTap = VoiceOutputTap()
    private enum VoiceAutoEndAttempt {
        case ready, waitingForStopButton(until: ContinuousClock.Instant), finished
    }
    private var voiceAutoEndAttempt: VoiceAutoEndAttempt = .ready
    private let voiceAudioKeepAlive = VoiceAudioKeepAlive()
    private let voiceEndSound = VoiceEndSound()
    private var voiceEndSoundDeadline: ContinuousClock.Instant?
    private let wakeSpeech = AVSpeechSynthesizer()
    private var wakeAnnouncementTask: Task<Void, Never>?
    private var wakeVoiceLaunchID: UUID?
    private var wakeOpenedVoice = false
    private let voicePresentation = VoiceChatPresentation()
    private struct VoiceChatSearch {
        let executable: URL
        let baseline: Set<String>
        let launchedAt: Date
    }
    private var voicePresentationTask: Task<Void, Never>?
    private var pendingVoiceChat: VoiceChatSearch?
    private var lastMainWindowVoiceSeen: ContinuousClock.Instant?
    private var voiceWindowHandoffUntil: ContinuousClock.Instant?
    private(set) var availableUpdate: (version: String, url: URL)?
    var onUpdateStatus: ((UpdateStatus) -> Void)?
    private var idleDisplayAssertion: IOPMAssertionID = 0
    private var audio: AudioCapture?
    private var resetWakeListener: (() -> Void)?
    private var koreanWakeStartup: Task<Void, Never>?
    private var wakeGeneration = 0

    private static let voiceConfirmationTimeout = Duration.seconds(12)

    init() {
        let loaded = SettingsStore().load()
        settings = loaded
        trust = VoiceDetectionTrust(isProven: loaded.voicePanelDetectionProven)
        observeDeviceChanges()
        observeDefaultInputChanges()
    }

    var isListening: Bool { audio != nil }
    var isArmed: Bool { activation.isArmed }
    private var listeningStatus: Status {
        if voiceSessionConfirmed { return .latched }
        return activation.isArmed ? .listening : .activating
    }
    /// Whether Hey Codex can actually see ChatGPT's Voice panel on this Mac.
    /// The menu uses this to avoid offering a manual recovery that only makes
    /// sense when the helper is flying blind.
    var isVoiceStateVerified: Bool { trust.isProven }
    var isMicrophoneAuthorized: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    var needsMicrophoneSettings: Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .denied, .restricted: return true
        case .authorized, .notDetermined: return false
        @unknown default: return true
        }
    }
    /// Where the user is in setup, as one value the menu renders directly.
    var setupState: SetupState {
        SetupStateResolver.state(microphone: microphoneAuthorization,
                                 accessibilityTrusted: AXIsProcessTrusted(),
                                 canPostEvents: CGPreflightPostEventAccess())
    }

    /// Setup is finished when both permissions exist AND a launch has actually
    /// been seen to work. Permissions alone is not enough: they survive a
    /// reinstall, so an upgrade would look configured while never having proved
    /// the hotkey matches.
    var needsFirstRunSetup: Bool { !setupState.isComplete || !isVoiceStateVerified }

    private var microphoneAuthorization: MicrophoneAuthorization {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .authorized
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }

    /// ChatGPT registers its Voice hotkey with Carbon when it launches, so a
    /// hotkey press does nothing at all while the app is not running. Nothing to
    /// post to, no error, no clue.
    var availableInputDevices: [AudioInputDevice] { AudioCapture.availableInputDevices() }

    /// The microphone actually in use, which is not always the one chosen: a
    /// headset that has been unplugged falls back to another device.
    private(set) var activeInputName: String?
    private var defaultInputListener: AudioObjectPropertyListenerBlock?
    private var inputLogAliases: [String: String] = [:]

    private func inputLogAlias(for uid: String?) -> String {
        guard let uid else { return "none" }
        if let alias = inputLogAliases[uid] { return alias }
        let alias = "mic-\(inputLogAliases.count + 1)"
        inputLogAliases[uid] = alias
        return alias
    }

    var chosenInputUnavailable: Bool {
        AudioInputSelection.isPreferenceUnavailable(preferredUID: settings.inputDeviceUID,
                                                    available: availableInputDevices)
    }

    func selectInputDevice(uid: String?) throws {
        var updated = settings
        updated.inputDeviceUID = uid
        updated.inputDeviceName = uid.flatMap { chosen in
            availableInputDevices.first(where: { $0.uid == chosen })?.name
        }
        try SettingsStore().save(updated)
        settings = updated
        if isListening { stopPipeline(maintainingVoiceSession: true); startListening() }
    }

    /// Follow the system input device while set to Automatic.
    ///
    /// Connect and disconnect notifications alone are not enough: with two
    /// microphones already attached, changing the input in Sound settings fires
    /// neither, so the app would carry on listening to the old one. Nobody should
    /// have to come into this app and re-pick a microphone after plugging in
    /// earbuds, so watch the default device itself.
    private func observeDefaultInputChanges() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                let wanted = AudioCapture.systemDefaultInputUID
                let current = self.audio?.deviceUID
                let systemAlias = self.inputLogAlias(for: wanted)
                let currentAlias = self.inputLogAlias(for: current)
                let pinnedAlias = self.inputLogAlias(for: self.settings.inputDeviceUID)
                Log.audio.info("default input changed: system=\(systemAlias, privacy: .public) current=\(currentAlias, privacy: .public) listening=\(self.isListening, privacy: .public) pinned=\(pinnedAlias, privacy: .public)")
                guard self.isListening else { return }
                // Only meaningful when following the system default. An explicit
                // choice should not be overridden by a system change.
                guard self.settings.inputDeviceUID == nil else { return }
                guard wanted != current else { return }
                Log.audio.info("switching capture to \(systemAlias, privacy: .public)")
                self.stopPipeline(maintainingVoiceSession: true)
                self.startListening()
            }
        }
        defaultInputListener = block
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                           &address, DispatchQueue.main, block)
    }

    /// Microphones appear and disappear while the app runs. Without this a
    /// headset plugged in later is ignored, and a headset unplugged leaves the
    /// app silently deaf while still reporting that it is listening.
    private func observeDeviceChanges() {
        let names: [Notification.Name] = [
            AVCaptureDevice.wasConnectedNotification,
            AVCaptureDevice.wasDisconnectedNotification,
        ]
        for name in names {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                Task { @MainActor in
                    guard let self else { return }
                    Log.audio.info("device \(name.rawValue, privacy: .public)")
                    guard self.isListening else { return }
                    self.stopPipeline(maintainingVoiceSession: true)
                    self.startListening()
                }
            }
        }
    }

    var isChatGPTRunning: Bool {
        !NSRunningApplication.runningApplications(
            withBundleIdentifier: VoicePanelObserver.chatGPTBundleIdentifier).isEmpty
    }

    /// Launch ChatGPT if needed and wait until it can actually receive a hotkey.
    /// Completion carries false when it could not be started at all.
    func ensureChatGPTRunning(completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        if isChatGPTRunning { completion(true); return }
        guard let url = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: VoicePanelObserver.chatGPTBundleIdentifier) else {
            completion(false)
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        // Bring it up quietly. The user asked for Voice, not for a window.
        configuration.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                // Registering the Carbon hot key happens during startup, so a
                // press sent too early lands nowhere. Wait for the app to say it
                // finished launching, then give it a beat.
                for _ in 0..<40 {
                    if NSRunningApplication.runningApplications(
                        withBundleIdentifier: VoicePanelObserver.chatGPTBundleIdentifier)
                        .contains(where: { $0.isFinishedLaunching }) { break }
                    try? await Task.sleep(for: .milliseconds(250))
                }
                try? await Task.sleep(for: .milliseconds(1200))
                completion(self.isChatGPTRunning)
            }
        }
    }

    /// Hey Codex presses a hotkey in another app, so that app has to exist.
    /// Without this check a user finishes setup, says the phrase, and nothing
    /// happens forever with nothing to explain why.
    var isChatGPTInstalled: Bool {
        NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: VoicePanelObserver.chatGPTBundleIdentifier) != nil
    }

    /// Relaunch so a freshly granted Accessibility permission takes effect. The
    /// replacement is started before this instance exits so the menu bar icon
    /// does not disappear on the user mid-setup.
    /// What macOS reports to THIS process about the two permission gates. The
    /// setup page can only ever reflect these two values, so when it appears
    /// stuck this is the ground truth to read first.
    func logPermissionState(_ note: String) {
        // Also to a file: the unified log was silent for this process, and a
        // permissions page that appears stuck needs the two API values on paper.
        let line = "\(Date()) [\(note)] AXIsProcessTrusted=\(AXIsProcessTrusted())"
            + " CGPreflightPostEventAccess=\(CGPreflightPostEventAccess())"
            + " mic=\(self.microphoneAuthorization) state=\(self.setupState)"
            + " relaunchedArg=\(self.didRelaunchAfterAccessibilityGrant)"
            + " loginItem=\(LoginItem.isEnabled)\n"
        let url = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("HeyCodex-Mino/permissions-debug.txt")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile(); handle.write(Data(line.utf8)); try? handle.close()
        } else {
            try? line.data(using: .utf8)?.write(to: url)
        }
        Log.launch.error("""
            perm[\(note, privacy: .public)]             AXIsProcessTrusted=\(AXIsProcessTrusted(), privacy: .public)             CGPreflightPostEventAccess=\(CGPreflightPostEventAccess(), privacy: .public)             mic=\(String(describing: self.microphoneAuthorization), privacy: .public)             state=\(String(describing: self.setupState), privacy: .public)             relaunchedArg=\(self.didRelaunchAfterAccessibilityGrant, privacy: .public)
            """)
    }

    /// True in the instance an automatic post-grant relaunch started. If the
    /// Accessibility state has still not cleared in that instance, relaunching
    /// again cannot help.
    var didRelaunchAfterAccessibilityGrant: Bool {
        CommandLine.arguments.contains("--relaunched-after-accessibility-grant")
    }

    /// The grant is recorded but does not apply to this build, or a relaunch
    /// already happened and the process is still stuck either way. See
    /// AccessibilityGrant.isStuck.
    var accessibilityGrantIsStale: Bool {
        AccessibilityGrant.isStuck(state: setupState,
                                  alreadyRelaunched: didRelaunchAfterAccessibilityGrant)
    }

    func relaunch(reason: String? = nil) {
        // Release the microphone BEFORE the replacement launches. Starting the
        // new instance first left two processes holding the same input device at
        // once, and on hardware that does input and output through one device
        // (USB monitors, docks, interfaces) that contention can wedge CoreAudio
        // and take the machine's sound out with it.
        stopPipeline()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        if let reason { configuration.arguments = [reason] }
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL,
                                           configuration: configuration) { _, _ in
            Task { @MainActor in NSApp.terminate(nil) }
        }
    }

    /// Ask macOS for permission to post the shortcut. Returns false when the
    /// user has to finish the job in System Settings.
    @discardableResult
    func requestAccessibility() -> Bool {
        if CGPreflightPostEventAccess() {
            markVoiceShortcutSetupCompleted()
            return true
        }
        CGRequestPostEventAccess()
        return CGPreflightPostEventAccess()
    }

    func requestMicrophoneAccess(completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in completion(granted) }
            }
        default: completion(false)
        }
    }

    var modelsDirectory: URL? {
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("Models"),
           FileManager.default.fileExists(atPath: bundled.path) { return bundled }
        let checkout = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Models")
        return FileManager.default.fileExists(atPath: checkout.path) ? checkout : nil
    }

    func startListening() {
        guard audio == nil, koreanWakeStartup == nil else { return }
        status = .starting
        if settings.useKoreanWakePhrase {
            guard #available(macOS 26.0, *) else {
                status = .failed("Korean wake phrases require macOS 26 or newer.")
                return
            }
            let onWake = wakeAction()
            koreanWakeStartup = Task { @MainActor [weak self] in
                do {
                    let locale = try await KoreanWakeWordListener.prepare()
                    guard let self, !Task.isCancelled else { return }
                    self.koreanWakeStartup = nil
                    let listener = KoreanWakeWordListener(locale: locale, phrase: self.settings.koreanWakePhrase,
                        onWake: onWake, onError: { message in
                            Log.audio.error("Korean wake recognition failed: \(message)")
                        })
                    self.resetWakeListener = { listener.reset() }
                    try self.startMicrophone { listener.feed($0) }
                    Log.audio.info("Korean wake listener ready (Apple SpeechTranscriber)")
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    self.failToStartListening(error)
                }
            }
            return
        }

        guard let modelsDirectory else {
            stopVoiceSessionTracking()
            status = .failed("The speech model is missing from this build. Reinstalling Hey Codex should fix it.")
            return
        }
        let wakeModel = modelsDirectory.appendingPathComponent("sherpa-onnx-kws-zipformer-gigaspeech-3.3M-2024-01-01")
        do {
            let listener = WakeWordEngineHolder(try WakeWordEngine(
                modelDir: wakeModel,
                keywordsFile: keywords.urlIfPresent ?? modelsDirectory.appendingPathComponent("keywords.txt"),
                keywordsThreshold: settings.wakeKeywordsThreshold,
                keywordsScore: settings.wakeKeywordsScore))
            let onWake = wakeAction()
            resetWakeListener = { listener.reset() }
            try startMicrophone { frame in
                if listener.feed(frame) { onWake() }
            }
        } catch {
            failToStartListening(error)
        }
    }

    private func startMicrophone(feed: @escaping @Sendable ([Float]) -> Void) throws {
        let activation = activation
        let silence = voiceSilence
        let mic = try AudioCapture(preferredUID: settings.inputDeviceUID) { frame in
            silence.observeMicrophone(frame)
            if activation.isArmed { feed(frame) }
        }
        audio = mic
        activeInputName = mic.deviceName
        try mic.start()
        let alias = inputLogAlias(for: mic.deviceUID)
        Log.audio.info("capture started on \(alias, privacy: .public)")
        syncIdleVoiceWatch()
        status = listeningStatus
    }

    private func wakeAction() -> @Sendable () -> Void {
        let generation = wakeGeneration
        return { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isListening, generation == self.wakeGeneration,
                      self.activation.beginLaunch() else { return }
                self.sendLaunchShortcut()
            }
        }
    }

    private func failToStartListening(_ error: Error) {
        stopPipeline()
        status = .failed("Could not start listening: \(error.localizedDescription)")
    }

    func stopListening() { stopPipeline(); status = .stopped }

    func rearmVoice() {
        stopVoiceSessionTracking()
        activation.rearm()
        rearmWakeEngine()
        status = isListening ? .listening : .stopped
    }

    /// The wake engine is not fed while latched, so its streaming decoder holds
    /// state from just before Voice opened - often the tail of the very "Hey
    /// Codex" that opened it. Clear it on every re-arm so a stale buffer cannot
    /// fire the moment listening resumes.
    private func rearmWakeEngine() { resetWakeListener?() }

    @discardableResult
    func requestVoiceShortcutPermission() -> Bool {
        if refreshVoiceShortcutPermission() { return true }
        let granted = CGRequestPostEventAccess()
        if granted || refreshVoiceShortcutPermission() { return true }
        status = .failed("Allow Hey Codex under Accessibility, then run the test again.")
        return false
    }

    @discardableResult
    func refreshVoiceShortcutPermission() -> Bool {
        guard CGPreflightPostEventAccess() else { return false }
        markVoiceShortcutSetupCompleted()
        status = isListening ? listeningStatus : .stopped
        return true
    }

    func openMicrophoneSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }

    func openVoiceShortcutSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    var hasScreenRecordingPermission: Bool { CGPreflightScreenCaptureAccess() }

    func requestScreenRecordingPermission() {
        guard !hasScreenRecordingPermission, !CGRequestScreenCaptureAccess() else { return }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    func testVoiceShortcut(completion: @escaping @MainActor @Sendable (Result<Void, LaunchFailure>) -> Void = { _ in }) {
        if voiceSessionConfirmed {
            completion(.success(()))
            return
        }
        // A test is an explicit user action, so it starts from a clean slate. It
        // used to refuse with "Voice is already active" whenever an earlier failed
        // attempt had left the latch consumed, which is precisely when someone
        // needs to run a test.
        if wakeVoiceLaunchID != nil { stopVoiceSessionTracking() }
        activation.rearm()
        rearmWakeEngine()
        guard activation.beginLaunch() else {
            completion(.failure(.shellFailed("Could not start a test just now. Give it a second and try again.")))
            return
        }
        guard isChatGPTRunning else {
            activation.completeLaunch(success: false)
            rearmWakeEngine()
            ensureChatGPTRunning { [weak self] started in
                guard let self else { return }
                guard started else {
                    self.status = .failed("ChatGPT would not start. Try opening it yourself, then test again.")
                    completion(.failure(.shellFailed("ChatGPT is not running, and Hey Codex could not start it. Open it yourself and try again.")))
                    return
                }
                self.testVoiceShortcut(completion: completion)
            }
            return
        }
        // Avoid toggling off a call already opened in ChatGPT.
        if let session = confirmedOpenVoice(observedAt: .now) {
            beginVoiceSession(session)
            completion(.success(()))
            return
        }
        let launchedAt = Date.now
        postVoiceShortcut { [weak self] result in
            guard let self else { return }
            guard result.isSuccess else {
                self.activation.completeLaunch(success: false)
                self.status = .failed(result.failureDescription)
                completion(result)
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let session = await self.waitForVoiceConfirmation(launchedAt: launchedAt)
                guard !self.activation.isArmed else { return }
                self.resolveLaunch(session)
                if session != nil {
                    completion(.success(()))
                } else {
                    completion(.failure(.shellFailed("Hotkey sent. ChatGPT microphone use and an active Voice session could not both be confirmed.")))
                }
            }
        }
    }

    /// The menu-bar escape hatch. Voice normally ends in ChatGPT's own panel,
    /// but this stays as the manual way out - it is the only recovery when panel
    /// detection is unproven and the helper is holding a latch it cannot verify.
    func endVoiceSession() {
        guard let sessionID = trackedVoiceSession?.id, activation.beginClose() else { return }
        if contextVoiceLaunched {
            if !panel.isPanelVisible(), !VoiceOutputTap.isChatGPTUsingMicrophone(),
               !voicePresentation.isVoiceInMainWindow {
                activation.completeClose(success: true)
                finishVoiceSession()
            } else {
                let pressed = voicePresentation.pressEndVoiceControl()
                    || voicePresentation.postConfiguredEndVoiceShortcut()
                activation.completeClose(success: false)
                if pressed {
                    expectVoiceEndSound()
                } else {
                    status = .failed("Use Stop Voice in the ChatGPT chat to close this session.")
                }
            }
            return
        }
        // The shortcut is a toggle, so closing a session that already ended
        // would *open* Voice instead. Re-arm without posting anything.
        if (trust.isProven || lastMainWindowVoiceSeen != nil),
           !panel.isPanelVisible(), !voicePresentation.isVoiceInMainWindow,
           !VoiceOutputTap.isChatGPTUsingMicrophone() {
            activation.completeClose(success: true)
            finishVoiceSession()
            return
        }
        postVoiceShortcut { [weak self] result in
            guard let self, self.trackedVoiceSession?.id == sessionID else { return }
            self.activation.completeClose(success: false)
            if result.isSuccess {
                self.expectVoiceEndSound()
                self.status = .latched
            } else {
                self.status = .failed(result.failureDescription)
            }
        }
    }

    /// Applies a bounded wake sensitivity immediately. Lower KWS thresholds are
    /// more eager, but are deliberately capped to avoid turning ordinary speech
    /// into a wake phrase.
    func updateWakeSensitivity(threshold: Float) throws {
        guard (0.08...0.30).contains(threshold) else {
            throw ValidationError("That sensitivity is outside the supported range.")
        }
        var updated = settings
        updated.wakeKeywordsThreshold = threshold
        try SettingsStore().save(updated)
        settings = updated
        if isListening { stopPipeline(maintainingVoiceSession: true); startListening() }
    }

    var activeWakePhrase: String {
        settings.useKoreanWakePhrase ? settings.koreanWakePhrase : settings.wakePhrase
    }

    func setKoreanWakePhrase(enabled: Bool, phrase: String) throws {
        if enabled {
            guard #available(macOS 26.0, *) else {
                throw ValidationError("Korean wake phrases require macOS 26 or newer.")
            }
        }
        guard let normalized = WakePhrase.normalizeKorean(phrase) else {
            throw ValidationError("Enter a Korean wake phrase with at least three Hangul syllables.")
        }
        var updated = settings
        updated.useKoreanWakePhrase = enabled
        updated.koreanWakePhrase = normalized
        guard updated != settings else { return }
        try SettingsStore().save(updated)
        settings = updated
        if isListening || koreanWakeStartup != nil {
            stopPipeline(maintainingVoiceSession: true)
            startListening()
        } else if isMicrophoneAuthorized {
            startListening()
        }
    }

    /// Whether the user has enrolled their own wake phrase on this Mac.
    var hasEnrolledWakePhrase: Bool { keywords.exists }

    /// Persist a completed enrollment and restart listening on it.
    ///
    /// The keyword lines and threshold come from `WakeEnrollment`, which tuned
    /// them until every one of the user's own recordings fired. Saving the
    /// threshold alongside the lines matters: a keyword derived from one voice
    /// is not necessarily detectable at the default threshold.
    func completeEnrollment(phrase: String, keywordLines: [String], threshold: Float) throws {
        guard let normalized = WakePhrase.normalize(phrase) else {
            throw ValidationError("Type a wake phrase of a few plain words.")
        }
        guard !keywordLines.isEmpty else {
            throw ValidationError("Those recordings did not produce anything usable. Try recording again.")
        }
        try keywords.save(lines: keywordLines)
        var updated = settings
        updated.wakePhrase = normalized
        updated.useKoreanWakePhrase = false
        updated.wakeKeywordsThreshold = threshold
        try SettingsStore().save(updated)
        settings = updated
        restartListeningAfterPhraseChange()
    }

    /// Discard an enrollment and return to the bundled "Hey Codex" phrase.
    func resetWakePhraseToDefault() throws {
        try keywords.removeIfPresent()
        var updated = settings
        updated.wakePhrase = "Hey Codex"
        updated.useKoreanWakePhrase = false
        updated.wakeKeywordsThreshold = Settings.default.wakeKeywordsThreshold
        try SettingsStore().save(updated)
        settings = updated
        restartListeningAfterPhraseChange()
    }

    /// Bring the listener up on the new phrase, whether or not it was running.
    ///
    /// Unlike the other settings paths, this one is reached *from enrollment*,
    /// which deliberately stopped the listener to take the microphone. A plain
    /// `if isListening` check is therefore always false here, so the listener
    /// would stay down until the enrollment window finished closing - leaving
    /// the app deaf across the confirmation dialog and for the engine's warmup
    /// after it. Starting here instead means the new engine builds while the
    /// user is still reading the confirmation.
    private func restartListeningAfterPhraseChange() {
        stopPipeline()
        guard isMicrophoneAuthorized else { return }
        startListening()
    }

    var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "development build"
    }

    /// Ask GitHub for the latest release tag. Turning off automatic checks
    /// skips scheduled requests while leaving manual checks available.
    func checkForUpdates(userInitiated: Bool) {
        if !userInitiated {
            guard settings.automaticUpdateChecks,
                  UpdateCheck.isDue(lastCheck: settings.lastUpdateCheck, now: Date())
            else { return }
        }
        var stamped = settings
        stamped.lastUpdateCheck = Date()
        try? SettingsStore().save(stamped)
        settings = stamped

        let current = appVersion
        var request = URLRequest(url: UpdateCheck.releasesAPI)
        request.timeoutInterval = 10
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            let status: UpdateStatus
            if let error {
                status = .failed(error.localizedDescription)
            } else if let data {
                let parsed = UpdateCheck.parse(data)
                status = UpdateCheck.status(currentVersion: current,
                                            latestTag: parsed.tag,
                                            releaseURL: parsed.url)
            } else {
                status = .failed("No response from GitHub.")
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .available(let version, let url) = status {
                    self.availableUpdate = (version, url)
                } else {
                    self.availableUpdate = nil
                }
                self.onStatusChange?()
                self.onUpdateStatus?(status)
            }
        }.resume()
    }

    func setAutomaticUpdateChecks(_ enabled: Bool) throws {
        var updated = settings
        updated.automaticUpdateChecks = enabled
        try SettingsStore().save(updated)
        settings = updated
    }

    private(set) var wakeTestCount: Int?
    func toggleWakeTest() {
        wakeTestCount = wakeTestCount == nil ? 0 : nil
        onStatusChange?()
    }

    private func sendLaunchShortcut() {
        if let count = wakeTestCount {
            wakeTestCount = count + 1
            rearmVoice()
            return
        }
        let launchID = UUID()
        wakeVoiceLaunchID = launchID
        scheduleWakeAnnouncement(for: launchID)
        syncVoiceAudioKeepAlive()
        status = .activating
        // No running ChatGPT means no registered hot key, so the press would go
        // nowhere. Start it, then send.
        guard isChatGPTRunning else {
            ensureChatGPTRunning { [weak self] started in
                guard let self, self.wakeVoiceLaunchID == launchID else { return }
                guard started else {
                    self.stopVoiceSessionTracking()
                    self.activation.completeLaunch(success: false)
                    self.rearmWakeEngine()
                    self.status = .failed("ChatGPT would not start. Try opening it yourself, then test again.")
                    return
                }
                self.startWakeVoiceChat()
            }
            return
        }
        // A start shortcut is a toggle. Reuse a verified call already running.
        if let session = confirmedOpenVoice(observedAt: .now) {
            beginVoiceSession(session)
            return
        }
        startWakeVoiceChat()
    }

    private func scheduleWakeAnnouncement(for launchID: UUID) {
        let deadline = ContinuousClock.now + .seconds(2)
        wakeAnnouncementTask = Task { @MainActor [weak self] in
            try? await ContinuousClock().sleep(until: deadline)
            guard let self, !Task.isCancelled, self.wakeVoiceLaunchID == launchID else { return }
            self.wakeAnnouncementTask = nil
            guard !VoiceOutputTap.isChatGPTUsingMicrophone() else { return }
            guard let voice = AVSpeechSynthesisVoice(language: "ko-KR") else {
                Log.audio.error("Korean speech voice is unavailable for the wake announcement")
                return
            }
            let prompt = AVSpeechUtterance(string: "잠시만요, 음성 대화를 준비하고 있어요")
            prompt.voice = voice
            self.wakeSpeech.speak(prompt)
            Log.launch.notice("Requested the delayed wake announcement")
        }
    }

    private func stopWakeAnnouncement() {
        wakeAnnouncementTask?.cancel()
        wakeAnnouncementTask = nil
        wakeSpeech.stopSpeaking(at: .immediate)
    }

    private func startWakeVoiceChat() {
        guard wakeVoiceLaunchID != nil, !activation.isArmed else { return }
        voicePresentationTask?.cancel()
        voicePresentationTask = nil
        wakeOpenedVoice = true
        if settings.startVoiceFromContextFork {
            startWakeVoiceFromContext()
            return
        }
        guard settings.showVoiceChatWindow, let executable = voicePresentation.codexExecutable else {
            postAndConfirmLaunch()
            return
        }
        status = .activating
        voicePresentationTask = Task { @MainActor [weak self] in
            let before = await VoiceChatLookup.snapshot(executable: executable)
            guard let self, !Task.isCancelled else { return }
            self.voicePresentationTask = nil
            let baseline = before.map { Set($0.map(\.id)) }
            if baseline == nil { Log.launch.info("Local chat lookup unavailable; starting Voice normally") }
            self.postAndConfirmLaunch(baseline: baseline, executable: executable)
        }
    }

    private func startWakeVoiceFromContext() {
        if let reason = VoiceContextFork.desktopUnavailableReason {
            startVoiceWithFallbackHotkey(reason: reason)
            return
        }
        guard hasScreenRecordingPermission else {
            startVoiceWithFallbackHotkey(reason: "Screen Recording access is unavailable")
            return
        }
        guard let source = settings.voiceContextSourceID, let executable = voicePresentation.codexExecutable else {
            failContextVoice("Choose a local Codex source chat in Hey Codex Settings.")
            return
        }
        guard !VoiceOutputTap.isChatGPTUsingMicrophone() else {
            failContextVoice("ChatGPT’s microphone is already in use. Finish that session before starting a new one.")
            return
        }
        status = .activating
        voicePresentationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let child = await VoiceChatLookup.fork(executable: executable, source: source) else {
                if !Task.isCancelled { self.failContextVoice("Could not fork the local source chat.") }
                return
            }
            guard !Task.isCancelled, self.settings.startVoiceFromContextFork,
                  self.settings.voiceContextSourceID == source else { return }
            if let reason = VoiceContextFork.desktopUnavailableReason {
                self.startVoiceWithFallbackHotkey(reason: reason)
                return
            }
            guard await self.voicePresentation.showChat(id: child), !Task.isCancelled else {
                if !Task.isCancelled { self.failContextVoice("The fork was created. Open it in ChatGPT to start Voice.") }
                return
            }
            Log.launch.info("Opened the context fork in ChatGPT")
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled else { return }
            guard !Task.isCancelled, self.settings.startVoiceFromContextFork else { return }
            let launchedAt = Date.now
            guard await VoiceContextFork().pressVoiceButton(beforeClick: self.stopWakeAnnouncement),
                  !Task.isCancelled else {
                if !Task.isCancelled {
                    self.startVoiceWithFallbackHotkey(reason: VoiceContextFork.desktopUnavailableReason
                                                     ?? "The Voice button was not found or could not be pressed")
                }
                return
            }
            Log.launch.info("Pressed the waveform Voice button in the context fork")
            let session = await self.waitForVoiceConfirmation(launchedAt: launchedAt, threadID: child)
            guard !Task.isCancelled else { return }
            guard let session else {
                self.failContextVoice("The Voice button was pressed, but microphone use and an active Voice session could not both be confirmed.")
                return
            }
            self.voicePresentationTask = nil
            self.contextVoiceLaunched = true
            self.beginVoiceSession(session)
            if self.settings.showVoiceChatWindow, VoiceContextFork.desktopUnavailableReason == nil {
                _ = self.voicePresentation.maximizeMainWindow()
            }
        }
    }

    private func startVoiceWithFallbackHotkey(reason: String) {
        guard wakeVoiceLaunchID != nil, !activation.isArmed else { return }
        voicePresentationTask = nil
        // The start hotkey is a toggle. A call that appeared while the fork
        // loaded or while the button search ran must be left alone.
        if let session = confirmedOpenVoice(observedAt: .now) {
            wakeOpenedVoice = false
            beginVoiceSession(session)
            return
        }
        guard !VoiceOutputTap.isChatGPTUsingMicrophone() else {
            failContextVoice("ChatGPT’s microphone is already in use. Finish that session before starting a new one.")
            return
        }
        Log.launch.info("Starting Voice with the ChatGPT hotkey: \(reason, privacy: .public)")
        postAndConfirmLaunch()
    }

    private func failContextVoice(_ message: String) {
        stopVoiceSessionTracking()
        activation.completeLaunch(success: false)
        rearmWakeEngine()
        status = .failed(message)
        Log.launch.info("Context fork Voice did not start: \(message)")
    }

    private func postAndConfirmLaunch(baseline: Set<String>? = nil, executable: URL? = nil) {
        guard let launchID = wakeVoiceLaunchID, !activation.isArmed else { return }
        let launchedAt = Date()
        if let session = confirmedOpenVoice(observedAt: launchedAt) {
            wakeOpenedVoice = false
            beginVoiceSession(session)
            return
        }
        stopWakeAnnouncement()
        postVoiceShortcut { [weak self] result in
            guard let self, self.wakeVoiceLaunchID == launchID else { return }
            guard result.isSuccess else {
                self.stopVoiceSessionTracking()
                self.activation.completeLaunch(success: false)
                self.rearmWakeEngine()
                self.status = .failed(result.failureDescription)
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let session = await self.waitForVoiceConfirmation(launchedAt: launchedAt)
                guard self.wakeVoiceLaunchID == launchID, !self.activation.isArmed else { return }
                self.resolveLaunch(session)
                if session != nil, self.wakeOpenedVoice, self.settings.showVoiceChatWindow,
                   let baseline, let executable {
                    let search = VoiceChatSearch(executable: executable, baseline: baseline, launchedAt: launchedAt)
                    self.pendingVoiceChat = search
                    self.followNewVoiceChat(search, duringVoice: true)
                }
            }
        }
    }

    private func resolveLaunch(_ session: VoiceReplyHistory.Session?) {
        if let session {
            beginVoiceSession(session)
            return
        }
        stopVoiceSessionTracking()
        activation.completeLaunch(success: false)
        rearmWakeEngine()
        status = .failed("Voice could not be confirmed. Check the Voice chat hotkey and microphone in ChatGPT.")
    }

    private func confirmedOpenVoice(observedAt: Date, threadID: String? = nil) -> VoiceReplyHistory.Session? {
        guard VoiceOutputTap.isChatGPTUsingMicrophone() else { return nil }
        return voiceReplyHistory.session(observedAt: observedAt, threadID: threadID, openOnly: true)
    }

    private func waitForVoiceConfirmation(launchedAt: Date, threadID: String? = nil) async -> VoiceReplyHistory.Session? {
        let deadline = ContinuousClock.now + Self.voiceConfirmationTimeout
        while !Task.isCancelled, !activation.isArmed, ContinuousClock.now < deadline {
            if let session = confirmedOpenVoice(observedAt: launchedAt, threadID: threadID) { return session }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return nil
    }

    private func beginVoiceSession(_ session: VoiceReplyHistory.Session) {
        stopWakeAnnouncement()
        trackedVoiceSession = session
        wakeVoiceLaunchID = nil
        let panelVisible = panel.isPanelVisible()
        if panelVisible, trust.observedPanel() { persistDetectionProven(true) }
        if !panelVisible { lastMainWindowVoiceSeen = .now }
        activation.completeLaunch(success: true)
        status = .latched
        Log.launch.notice("Voice confirmed: ChatGPT is using the microphone and local history has an open session")
        syncVoiceAudioKeepAlive()
        syncVoiceAutoEnd()
        panelWatch?.invalidate()
        panelWatch = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.panelWatchTick() }
        }
    }

    private func panelWatchTick() {
        guard !activation.isArmed, let trackedVoiceSession else {
            stopVoiceSessionTracking()
            return
        }
        if voiceReplyHistory.session(observedAt: trackedVoiceSession.startedAt, matching: trackedVoiceSession)?.isClosed == true {
            let lastSignal = voiceWatchSignal?.rawValue ?? "none"
            Log.launch.notice("Voice watch ended: session closed in history; previousSignal=\(lastSignal, privacy: .public)")
            if isAwaitingVoiceEndSound {
                voiceEndSound.play { [weak self] in self?.syncVoiceAudioKeepAlive() }
            }
            finishVoiceSession()
            return
        }
        if let handoff = voiceWindowHandoffUntil, ContinuousClock.now < handoff {
            recordVoiceWatchSignal(.windowTransition)
            return
        }
        if panel.isPanelVisible() {
            recordVoiceWatchSignal(.miniPanel)
            checkVoiceAutoEnd(panelVisible: true)
            return
        }
        if VoiceOutputTap.isChatGPTUsingMicrophone() {
            recordVoiceWatchSignal(.chatGPTMicrophone)
            lastMainWindowVoiceSeen = .now
            checkVoiceAutoEnd(panelVisible: false)
            return
        }
        if voiceWindowHandoffUntil != nil || lastMainWindowVoiceSeen != nil {
            if voicePresentation.isVoiceInMainWindow {
                recordVoiceWatchSignal(.mainWindowEndButton)
                lastMainWindowVoiceSeen = .now
                checkVoiceAutoEnd(panelVisible: false)
                return
            }
            // The composer can be rebuilt briefly while the window changes.
            if let lastSeen = lastMainWindowVoiceSeen, lastSeen.duration(to: .now) < .seconds(2) {
                recordVoiceWatchSignal(.briefSignalLoss)
                return
            }
        }
        if isAwaitingVoiceEndSound {
            recordVoiceWatchSignal(.waitingForCloseRecord)
            return
        }
        let lastSignal = voiceWatchSignal?.rawValue ?? "none"
        Log.launch.notice("Voice watch ended: open signal disappeared; previousSignal=\(lastSignal, privacy: .public)")
        finishVoiceSession()
    }

    private func recordVoiceWatchSignal(_ signal: VoiceWatchSignal) {
        guard voiceWatchSignal != signal else { return }
        voiceWatchSignal = signal
        Log.launch.notice("Voice watch signal: \(signal.rawValue, privacy: .public)")
    }

    private func syncIdleVoiceWatch() {
        guard isListening else {
            idleVoiceWatch?.invalidate()
            idleVoiceWatch = nil
            return
        }
        guard idleVoiceWatch == nil else { return }
        idleVoiceWatch = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkForManualVoiceSession() }
        }
    }

    private func checkForManualVoiceSession() {
        if wakeSpeech.isSpeaking, VoiceOutputTap.isChatGPTUsingMicrophone() { stopWakeAnnouncement() }
        guard isListening, activation.isArmed, wakeTestCount == nil,
              let session = confirmedOpenVoice(observedAt: .now), activation.beginLaunch() else { return }
        voicePresentationTask?.cancel()
        voicePresentationTask = nil
        Log.launch.notice("Detected a Voice chat opened outside Hey Codex")
        beginVoiceSession(session)
    }

    private func syncVoiceAutoEnd() {
        let enabled = settings.voiceAutoEndEnabled && voiceSessionConfirmed
        voiceSilence.reset(enabled: enabled)
        voiceAutoEndAttempt = .ready
        loggedWaitingForReply = false
        lastVoiceSilenceReport = nil
        if enabled {
            voiceOutputTap.startIfAvailable(monitor: voiceSilence)
        } else {
            voiceOutputTap.stop()
        }
    }

    private func checkVoiceAutoEnd(panelVisible: Bool) {
        guard settings.voiceAutoEndEnabled, let trackedVoiceSession else { return }
        let retryingAfterButton: Bool
        switch voiceAutoEndAttempt {
        case .finished:
            return
        case .ready:
            retryingAfterButton = false
        case .waitingForStopButton(let deadline):
            guard ContinuousClock.now >= deadline else { return }
            retryingAfterButton = true
        }
        voiceOutputTap.startIfAvailable(monitor: voiceSilence)
        let seconds = settings.voiceAutoEndSilenceSeconds
        let voiceSessionObservedAt = trackedVoiceSession.startedAt
        let assessment = voiceSilence.assess(after: .seconds(seconds))
        guard assessment.canEnd else {
            logVoiceSilenceBlockers(assessment, sessionObservedAt: voiceSessionObservedAt, silenceSeconds: seconds)
            return
        }
        guard voiceReplyHistory.hasFinishedReply(threadID: trackedVoiceSession.threadID,
                                                 sessionObservedAt: voiceSessionObservedAt,
                                                 silenceSeconds: seconds) else {
            if !loggedWaitingForReply {
                Log.launch.info("Voice remained open while waiting for a confirmed completed reply")
                loggedWaitingForReply = true
            }
            return
        }
        // A new utterance may have arrived while reading the history snapshot.
        let latest = voiceSilence.assess(after: .seconds(seconds))
        guard latest.canEnd else {
            logVoiceSilenceBlockers(latest, sessionObservedAt: voiceSessionObservedAt, silenceSeconds: seconds)
            return
        }
        if !retryingAfterButton, voicePresentation.pressEndVoiceControl() {
            expectVoiceEndSound()
            voiceAutoEndAttempt = .waitingForStopButton(until: .now + .seconds(2))
            Log.launch.notice("Requested Stop Voice after \(seconds) seconds of measured silence; waiting for session closure")
            return
        }
        if retryingAfterButton {
            // The accessibility action can succeed without ending the call.
            // Only send the fallback if the exact session is still open.
            guard voiceReplyHistory.session(observedAt: trackedVoiceSession.startedAt,
                                            matching: trackedVoiceSession)?.isClosed == false else { return }
        }
        voiceAutoEndAttempt = .finished
        if voicePresentation.postConfiguredEndVoiceShortcut() {
            expectVoiceEndSound()
            if retryingAfterButton {
                Log.launch.notice("Stop Voice left the session open; sent the configured End Active Voice Chat shortcut")
            } else {
                Log.launch.notice("Sent ChatGPT End Active Voice Chat shortcut after \(seconds) seconds of measured silence")
            }
        } else if retryingAfterButton {
            Log.launch.notice("Stop Voice left the session open; the configured End Active Voice Chat shortcut could not be sent")
        } else if panelVisible, wakeOpenedVoice, !contextVoiceLaunched, trust.isProven, panel.isPanelVisible() {
            // This is the same confirmed panel we opened with the toggle. Do
            // not reuse the toggle for externally opened or inline sessions.
            postVoiceShortcut { [weak self] result in
                guard let self, self.trackedVoiceSession?.id == trackedVoiceSession.id else { return }
                self.status = .latched
                if result.isSuccess {
                    self.expectVoiceEndSound()
                    Log.launch.info("Sent Voice close after \(seconds) seconds of measured silence")
                }
            }
        } else {
            Log.launch.info("\(seconds) seconds of silence detected; no Stop Voice control or usable End Active Voice Chat shortcut was available")
        }
    }

    private var isAwaitingVoiceEndSound: Bool {
        guard let voiceEndSoundDeadline else { return false }
        return ContinuousClock.now < voiceEndSoundDeadline
    }

    private func expectVoiceEndSound() {
        voiceEndSoundDeadline = .now + .seconds(8)
    }

    private func logVoiceSilenceBlockers(_ assessment: VoiceSilenceMonitor.Assessment,
                                         sessionObservedAt: Date, silenceSeconds: Int) {
        guard Date.now.timeIntervalSince(sessionObservedAt) >= Double(silenceSeconds) else { return }
        let now = ContinuousClock.now
        if let previous = lastVoiceSilenceReport {
            let interval = previous.blockers == assessment.blockers ? 30 : 5
            guard previous.at.duration(to: now) >= .seconds(interval) else { return }
        }
        lastVoiceSilenceReport = (assessment.blockers, now)
        let replyConfirmed = voiceReplyHistory.hasFinishedReply(threadID: trackedVoiceSession?.threadID,
                                                                sessionObservedAt: sessionObservedAt,
                                                                silenceSeconds: silenceSeconds)
        let reasons = assessment.blockers.map(\.rawValue).joined(separator: ", ")
        Log.launch.notice("Voice auto-end waiting for \(silenceSeconds)s of silence: \(reasons, privacy: .public); \(assessment.timingDescription, privacy: .public); completedReplyConfirmed=\(replyConfirmed)")
    }

    private func finishVoiceSession() {
        let finishedChat = pendingVoiceChat
        stopVoiceSessionTracking()
        activation.rearm()
        rearmWakeEngine()
        status = isListening ? .listening : .stopped
        if let finishedChat, settings.showVoiceChatWindow { followNewVoiceChat(finishedChat, duringVoice: false) }
    }

    private func followNewVoiceChat(_ search: VoiceChatSearch, duringVoice: Bool) {
        voicePresentationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.voicePresentationTask = nil } }
            let deadline = ContinuousClock.now + .seconds(duringVoice ? 18 : 6)
            var previousCandidate: String?
            while !Task.isCancelled, self.settings.showVoiceChatWindow, ContinuousClock.now < deadline {
                guard let threads = await VoiceChatLookup.snapshot(executable: search.executable),
                      !Task.isCancelled, self.settings.showVoiceChatWindow,
                      duringVoice ? self.panel.isPanelVisible() : self.activation.isArmed else { return }
                let candidates = VoiceChatLookup.newDesktopChats(in: threads, excluding: search.baseline,
                                                                 launchedAt: search.launchedAt)
                if candidates.count > 1 {
                    self.pendingVoiceChat = nil
                    Log.launch.info("Multiple new chats after Voice started; keeping the current window")
                    return
                }
                let candidate = candidates.first?.id
                if let candidate, candidate == previousCandidate {
                    self.pendingVoiceChat = nil
                    await self.showVoiceChat(id: candidate, duringVoice: duringVoice)
                    return
                }
                previousCandidate = candidate
                try? await Task.sleep(for: .milliseconds(600))
            }
            if !Task.isCancelled, !duringVoice { Log.launch.info("No unique new chat appeared after Voice ended") }
        }
    }

    private func showVoiceChat(id: String, duringVoice: Bool) async {
        if duringVoice { voiceWindowHandoffUntil = .now + .seconds(3) }
        guard await voicePresentation.showChat(id: id), !Task.isCancelled else {
            voiceWindowHandoffUntil = nil
            return
        }
        Log.launch.info("Opened detected Voice thread in the main window; during Voice: \(duringVoice)")
        try? await Task.sleep(for: .milliseconds(200))
        let deadline = ContinuousClock.now + .seconds(2)
        while !Task.isCancelled, settings.showVoiceChatWindow, ContinuousClock.now < deadline {
            if voicePresentation.maximizeMainWindow() {
                Log.launch.info("Maximized the window for the detected Voice thread")
                return
            }
            try? await Task.sleep(for: .milliseconds(180))
        }
    }

    private func stopVoiceSessionTracking() {
        stopWakeAnnouncement()
        wakeVoiceLaunchID = nil
        voicePresentationTask?.cancel()
        voicePresentationTask = nil
        pendingVoiceChat = nil
        lastMainWindowVoiceSeen = nil
        voiceWindowHandoffUntil = nil
        panelWatch?.invalidate()
        panelWatch = nil
        wakeOpenedVoice = false
        trackedVoiceSession = nil
        voiceEndSoundDeadline = nil
        voiceWatchSignal = nil
        contextVoiceLaunched = false
        syncVoiceAutoEnd()
        syncVoiceAudioKeepAlive()
    }

    func setKeepDisplayAwake(_ enabled: Bool) throws {
        var updated = settings
        updated.keepDisplayAwake = enabled
        try SettingsStore().save(updated)
        settings = updated
        syncIdleDisplayAssertion()
        if enabled, idleDisplayAssertion == 0 {
            throw ValidationError("macOS could not apply the keep-awake request.")
        }
    }

    func syncIdleDisplayAssertion() {
        guard settings.keepDisplayAwake else {
            releaseIdleDisplayAssertion()
            return
        }
        guard idleDisplayAssertion == 0 else { return }
        var assertion: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Hey Codex keep display awake" as CFString,
            &assertion
        )
        if result == kIOReturnSuccess {
            idleDisplayAssertion = assertion
        } else {
            Log.launch.error("Could not keep the display awake: \(result)")
        }
    }

    func releaseIdleDisplayAssertion() {
        guard idleDisplayAssertion != 0 else { return }
        IOPMAssertionRelease(idleDisplayAssertion)
        idleDisplayAssertion = 0
    }

    func setShowVoiceChatWindow(_ enabled: Bool) throws {
        var updated = settings
        updated.showVoiceChatWindow = enabled
        try SettingsStore().save(updated)
        settings = updated
    }

    func setVoiceContextFork(enabled: Bool, source: String) throws {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = VoiceContextFork.parseSource(trimmed)
        if id == nil, enabled || !trimmed.isEmpty {
            throw ValidationError("Enter a local Codex chat link or its chat ID.")
        }
        let cancelPendingFork = settings.startVoiceFromContextFork && (!enabled || settings.voiceContextSourceID != id)
            && !voiceSessionConfirmed && wakeOpenedVoice && voicePresentationTask != nil
        var updated = settings
        updated.startVoiceFromContextFork = enabled
        updated.voiceContextSourceID = id
        try SettingsStore().save(updated)
        settings = updated
        if cancelPendingFork { rearmVoice() }
    }

    func setVoiceAudioKeepAlive(_ enabled: Bool) throws {
        var updated = settings
        updated.voiceAudioKeepAliveEnabled = enabled
        try SettingsStore().save(updated)
        settings = updated
        syncVoiceAudioKeepAlive()
    }

    func setVoiceAutoEnd(_ enabled: Bool, seconds: String) throws {
        guard let duration = Int(seconds.trimmingCharacters(in: .whitespacesAndNewlines)), duration > 0 else {
            throw ValidationError("Enter a whole number of seconds greater than zero.")
        }
        var updated = settings
        let changedEnabled = settings.voiceAutoEndEnabled != enabled
        updated.voiceAutoEndEnabled = enabled
        updated.voiceAutoEndSilenceSeconds = duration
        try SettingsStore().save(updated)
        settings = updated
        if changedEnabled { syncVoiceAutoEnd() }
    }

    private func syncVoiceAudioKeepAlive() {
        guard settings.voiceAudioKeepAliveEnabled,
              wakeVoiceLaunchID != nil || voiceSessionConfirmed || voiceEndSound.isPlaying else {
            voiceAudioKeepAlive.stop()
            return
        }
        voiceAudioKeepAlive.start()
    }

    private func persistDetectionProven(_ proven: Bool) {
        guard settings.voicePanelDetectionProven != proven else { return }
        var updated = settings
        updated.voicePanelDetectionProven = proven
        try? SettingsStore().save(updated)
        settings = updated
    }

    private func postVoiceShortcut(completion: @escaping @MainActor (Result<Void, LaunchFailure>) -> Void) {
        let binding = ChatGPTVoiceKeybindings.read().start
        guard let shortcut = binding.value else {
            completion(.failure(.shellFailed(binding.setupMessage)))
            return
        }
        status = .activating
        var launchSettings = settings
        launchSettings.voiceShortcut = shortcut
        let executor = CommandExecutor(settings: launchSettings)
        executor.execute(Command.seededDefaults[0], prompt: nil) { result in
            Task { @MainActor in completion(result) }
        }
    }

    private func stopPipeline(maintainingVoiceSession: Bool = false) {
        if !maintainingVoiceSession { stopVoiceSessionTracking() }
        wakeGeneration += 1
        koreanWakeStartup?.cancel()
        koreanWakeStartup = nil
        audio?.stop()
        audio = nil
        resetWakeListener?()
        resetWakeListener = nil
        syncIdleVoiceWatch()
    }

    private func markVoiceShortcutSetupCompleted() {
        guard !settings.voiceShortcutSetupCompleted else { return }
        var updated = settings
        updated.voiceShortcutSetupCompleted = true
        try? SettingsStore().save(updated)
        settings = updated
    }

    /// Turn on start-at-login once, for anyone whose setup is finished.
    ///
    /// An app that listens for a wake phrase does nothing while it is not
    /// running, and nothing restarts it after a reboot, so without this it
    /// quietly disappears the first time the Mac restarts. Hooking this to launch
    /// rather than to the end of setup also covers everyone who finished setup
    /// before the feature existed. It runs once: macOS lists the app under Login
    /// Items where it can be switched off, and the menu carries the same toggle,
    /// so this is a default rather than a decision taken away.
    func configureLoginItemOnce() {
        guard setupState.isComplete, !settings.loginItemConfigured else { return }
        LoginItem.setEnabled(true)
        var updated = settings
        updated.loginItemConfigured = true
        try? SettingsStore().save(updated)
        settings = updated
    }

    struct ValidationError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}

private extension Result where Success == Void, Failure == LaunchFailure {
    var isSuccess: Bool { if case .success = self { return true }; return false }
    var failureDescription: String {
        if case .failure(let error) = self { return error.localizedDescription }
        return ""
    }
}
