import AppKit
import HeyCodexKit
import ScreenCaptureKit

@MainActor
struct VoiceContextFork {
    private struct Detection {
        let window: CGWindowID
        let point: CGPoint
        let pid: pid_t
    }

    static func parseSource(_ text: String) -> UUID? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = UUID(uuidString: trimmed) { return id }
        guard let url = URLComponents(string: trimmed), url.scheme == "codex", url.host == "threads",
              url.query == nil, url.fragment == nil else { return nil }
        let path = url.path.split(separator: "/")
        guard path.count == 1 else { return nil }
        return UUID(uuidString: String(path[0]))
    }

    static var desktopUnavailableReason: String? {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey as String] as? Bool == true else {
            return "The desktop session is not on the console"
        }
        if session["CGSSessionScreenIsLocked"] as? Bool == true {
            return "The screen is locked"
        }

        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(displayIDs.count), &displayIDs, &count) == .success,
              displayIDs.prefix(Int(count)).contains(where: { CGDisplayIsAsleep($0) == 0 }) else {
            return "No drawable display is available"
        }
        return nil
    }

    func pressVoiceButton(beforeClick: () -> Void) async -> Bool {
        guard Self.desktopUnavailableReason == nil,
              CGPreflightScreenCaptureAccess(), CGPreflightPostEventAccess() else {
            Log.launch.info("Context Voice button search requires an available screen and event posting access")
            return false
        }
        guard let app = NSRunningApplication.runningApplications(
            withBundleIdentifier: VoicePanelObserver.chatGPTBundleIdentifier).first else { return false }
        let pid = app.processIdentifier
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid { _ = app.activate() }
        let deadline = ContinuousClock.now + .milliseconds(2500)
        let focusDeadline = ContinuousClock.now + .milliseconds(750)
        while !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier != pid,
              ContinuousClock.now < focusDeadline {
            guard Self.desktopUnavailableReason == nil else { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard !Task.isCancelled, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            Log.launch.info("ChatGPT did not become frontmost after opening the context fork")
            return false
        }
        var previous: Detection?
        while !Task.isCancelled, ContinuousClock.now < deadline {
            guard Self.desktopUnavailableReason == nil,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                Log.launch.info("Context Voice button search stopped because the desktop or focus changed")
                return false
            }
            let current = await detect(pid: pid)
            if let current, let previous, current.window == previous.window,
               hypot(current.point.x - previous.point.x, current.point.y - previous.point.y) <= 3,
               !Task.isCancelled, !VoiceOutputTap.isChatGPTUsingMicrophone(),
               NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
               windowAt(current.point)?.id == current.window {
                return click(current, beforeClick: beforeClick)
            }
            previous = current
            try? await Task.sleep(for: .milliseconds(175))
        }
        if !Task.isCancelled { Log.launch.info("No single visible waveform button matched in the ChatGPT composer") }
        return false
    }

    private func detect(pid: pid_t) async -> Detection? {
        guard let front = visibleWindows().first(where: { $0.pid == pid && $0.layer == 0 }),
              let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true),
              let window = content.windows.first(where: { $0.windowID == front.id }) else { return nil }
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(window.frame.width.rounded()))
        configuration.height = max(1, Int(window.frame.height.rounded()))
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        guard (100...4096).contains(configuration.width), (100...4096).contains(configuration.height),
              let image = try? await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration)
        else { return nil }
        let match = await Task.detached(priority: .userInitiated) { VoiceStartMatcher.find(in: image) }.value
        guard let match else { return nil }
        let point = CGPoint(x: front.bounds.minX + match.x * front.bounds.width / CGFloat(image.width),
                            y: front.bounds.minY + match.y * front.bounds.height / CGFloat(image.height))
        return Detection(window: front.id, point: point, pid: pid)
    }

    private func click(_ detection: Detection, beforeClick: () -> Void) -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown,
                                 mouseCursorPosition: detection.point, mouseButton: .left),
              let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp,
                               mouseCursorPosition: detection.point, mouseButton: .left) else { return false }
        guard Self.desktopUnavailableReason == nil,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == detection.pid,
              windowAt(detection.point)?.id == detection.window else { return false }
        beforeClick()
        // Let WindowServer route the click to the window verified at this point.
        // A process-local event does not reliably enter Electron's mouse routing.
        for event in [down, up] {
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(detection.window))
            event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent,
                                       value: Int64(detection.window))
            event.post(tap: .cghidEventTap)
        }
        return true
    }

    private struct ScreenWindow {
        let id: CGWindowID
        let pid: pid_t
        let layer: Int
        let bounds: CGRect
    }

    private func windowAt(_ point: CGPoint) -> ScreenWindow? {
        visibleWindows().first { $0.bounds.contains(point) }
    }

    private func visibleWindows() -> [ScreenWindow] {
        let items = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return items.compactMap { item in
            guard let id = item[kCGWindowNumber as String] as? CGWindowID,
                  let pid = item[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = item[kCGWindowLayer as String] as? Int,
                  let dictionary = item[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary),
                  (item[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
            return ScreenWindow(id: id, pid: pid, layer: layer, bounds: bounds)
        }
    }
}
