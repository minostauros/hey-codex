import AppKit
import ApplicationServices
import HeyCodexKit

/// Opens a verified local thread and looks for an end-call control after handoff.
/// No sidebar ordering, chat titles, or screen coordinates are used to select it.
@MainActor
struct VoiceChatPresentation {
    private static let endLabels: Set<String> = [
        "Stop voice chat", "End voice chat", "음성 채팅 중지", "음성 채팅 종료",
    ]

    var isVoiceInMainWindow: Bool {
        guard let app = applicationElement(), let window = mainWindow(of: app) else { return false }
        return voiceButton(in: [window], matching: Self.endLabels) != nil
    }

    var isChatGPTFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == VoicePanelObserver.chatGPTBundleIdentifier
    }

    func pressEndVoiceControl() -> Bool {
        guard let app = applicationElement(),
              let button = voiceButton(in: elements(app, kAXWindowsAttribute), matching: Self.endLabels)
        else { return false }
        return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }

    func postConfiguredEndVoiceShortcut() -> Bool {
        guard let pid = VoicePanelObserver.chatGPTProcessIdentifier(),
              let shortcut = ChatGPTVoiceKeybindings.read().end.value
        else { return false }
        return CommandExecutor.postAppVoiceShortcut(shortcut, to: pid)
    }

    var codexExecutable: URL? {
        guard let bundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: VoicePanelObserver.chatGPTBundleIdentifier)
        else { return nil }
        let executable = bundle.appendingPathComponent("Contents/Resources/codex-cli/bin/codex")
        return FileManager.default.isExecutableFile(atPath: executable.path) ? executable : nil
    }

    func showChat(id: String) async -> Bool {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: VoicePanelObserver.chatGPTBundleIdentifier),
              let identifier = UUID(uuidString: id),
              let url = URL(string: "codex://threads/\(identifier.uuidString.lowercased())") else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        do {
            _ = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration)
            return true
        } catch {
            Log.launch.info("Could not open the new Voice thread in ChatGPT")
            return false
        }
    }

    func maximizeMainWindow() -> Bool {
        guard let app = applicationElement(), let window = mainWindow(of: app) else { return false }
        _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        return maximize(window)
    }

    private func applicationElement() -> AXUIElement? {
        guard AXIsProcessTrusted(), let pid = VoicePanelObserver.chatGPTProcessIdentifier() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        return app
    }

    private func mainWindow(of app: AXUIElement) -> AXUIElement? {
        for attribute in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            guard let element = element(app, attribute) else { continue }
            if attributeValue(element, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole { return element }
        }
        return elements(app, kAXWindowsAttribute).first {
            attributeValue($0, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole
        }
    }

    private func voiceButton(in roots: [AXUIElement], matching labels: Set<String>) -> AXUIElement? {
        var pending = roots
        var cursor = 0
        let deadline = ContinuousClock.now + .milliseconds(350)
        while cursor < pending.count, cursor < 900, ContinuousClock.now < deadline {
            let element = pending[cursor]
            cursor += 1
            if attributeValue(element, kAXRoleAttribute) as? String == kAXButtonRole {
                let names = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute]
                if names.contains(where: { attributeValue(element, $0).flatMap { $0 as? String }.map({ title in labels.contains { $0.caseInsensitiveCompare(title) == .orderedSame } }) == true }) {
                    return element
                }
            }
            pending.append(contentsOf: elements(element, kAXChildrenAttribute))
        }
        return nil
    }

    private func maximize(_ window: AXUIElement) -> Bool {
        guard let primary = NSScreen.screens.first,
              let positionValue = axValue(window, kAXPositionAttribute),
              let sizeValue = axValue(window, kAXSizeAttribute) else { return false }
        var position = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue, .cgPoint, &position),
              AXValueGetValue(sizeValue, .cgSize, &size) else { return false }
        let windowFrame = CGRect(x: position.x, y: primary.frame.maxY - position.y - size.height,
                                 width: size.width, height: size.height)
        let screen = NSScreen.screens.max { lhs, rhs in
            overlap(windowFrame, lhs.frame) < overlap(windowFrame, rhs.frame)
        } ?? primary
        let target = screen.visibleFrame
        position = CGPoint(x: target.minX, y: primary.frame.maxY - target.maxY)
        size = target.size
        guard let targetPosition = AXValueCreate(.cgPoint, &position),
              let targetSize = AXValueCreate(.cgSize, &size) else { return false }
        _ = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, targetPosition)
        let sized = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, targetSize)
        let positioned = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, targetPosition)
        return sized == .success && positioned == .success
    }

    private func overlap(_ frame: CGRect, _ screen: CGRect) -> CGFloat {
        let intersection = frame.intersection(screen)
        return intersection.isNull ? 0 : intersection.width * intersection.height
    }

    private func axValue(_ element: AXUIElement, _ attribute: String) -> AXValue? {
        guard let value = attributeValue(element, attribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXValue.self)
    }

    private func element(_ parent: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = attributeValue(parent, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        attributeValue(element, attribute) as? [AXUIElement] ?? []
    }

    private func attributeValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }
}
