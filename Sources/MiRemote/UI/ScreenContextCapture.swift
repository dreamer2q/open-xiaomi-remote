import AppKit
import Carbon
import ApplicationServices

/// Freeze the front app before presenting the non-activating HUD. Never await AX on the main thread.
enum ScreenContextCapture {
    private static let queue = DispatchQueue(label: "com.openxiaomiremote.voice.snapshot", qos: .userInitiated)
    private static let browsers: Set<String> = [
        "com.google.chrome", "com.apple.safari", "company.thebrowser.browser", "com.microsoft.edgemac"
    ]

    @MainActor static func start(_ completion: @escaping @MainActor (ScreenContext?) -> Void) {
        let deadline = DispatchTime.now() + .milliseconds(145)
        guard !IsSecureEventInputEnabled(), let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let bundle = front.bundleIdentifier, bundle != "com.openxiaomiremote.app" else { return }
        let app = VisibleAppInfo(name: front.localizedName ?? "应用", bundleId: bundle, pid: front.processIdentifier)
        guard !CUASafetyGuard.isProtectedApp(frontmostApp: app, windowTitle: "") else { return }
        queue.async {
            guard DispatchTime.now() < deadline, AXIsProcessTrusted() else { return }
            let snapshot = read(app, deadline: deadline)
            DispatchQueue.main.async {
                guard DispatchTime.now() < deadline, !IsSecureEventInputEnabled(),
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid else { return }
                completion(snapshot)
            }
        }
    }

    private static func read(_ app: VisibleAppInfo, deadline: DispatchTime) -> ScreenContext? {
        let root = AXUIElementCreateApplication(app.pid)
        func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
            guard DispatchTime.now() < deadline,
                  AXUIElementSetMessagingTimeout(element, 0.012) == .success else { return nil }
            var output: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &output) == .success else { return nil }
            return output
        }
        func element(_ key: String) -> AXUIElement? {
            guard let v = value(root, key), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
            return (v as! AXUIElement)
        }
        func string(_ element: AXUIElement, _ key: String) -> String? {
            let v = value(element, key)
            if let url = v as? URL { return url.absoluteString }
            guard let s = v as? String else { return nil }
            let text = String(s.prefix(2400)).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        guard let window = element(kAXFocusedWindowAttribute) else { return nil }
        let title = string(window, kAXTitleAttribute)
        guard !CUASafetyGuard.isProtectedApp(frontmostApp: app, windowTitle: title ?? "") else { return nil }
        let browser = browsers.contains(app.bundleId.lowercased())
        let document = string(window, kAXDocumentAttribute)
        var url = browser ? (document ?? string(window, kAXURLAttribute)) : nil
        var selection: String?, snippet: String?
        if let focus = element(kAXFocusedUIElementAttribute) {
            guard let role = string(focus, kAXRoleAttribute), role != "AXSecureTextField",
                  !IsSecureEventInputEnabled() else { return nil }
            let subrole = string(focus, kAXSubroleAttribute)
            guard subrole != "AXSecureTextField", role != "AXTextField" || subrole != nil else { return nil }
            selection = string(focus, kAXSelectedTextAttribute)
            if selection == nil, ["AXTextField", "AXTextArea", "AXStaticText"].contains(role) {
                snippet = string(focus, kAXValueAttribute)
            }
            if browser, url == nil, role == "AXWebArea" { url = string(focus, kAXURLAttribute) }
        }
        guard let current = element(kAXFocusedWindowAttribute), CFEqual(current, window),
              string(current, kAXTitleAttribute) == title,
              !browser || string(current, kAXDocumentAttribute) == document else { return nil }
        let unknownPage = browser && !(url?.lowercased().hasPrefix("https://") == true || url?.lowercased().hasPrefix("http://") == true)
        return ScreenContext(appName: app.name, bundleId: app.bundleId, windowTitle: title,
                             url: url, selectedText: selection, focusedSnippet: snippet,
                             uncertain: title == nil || unknownPage || ScreenContext.isRestricted(document))
    }
}
