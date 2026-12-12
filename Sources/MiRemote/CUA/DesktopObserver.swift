import Foundation
import AppKit
import ApplicationServices
import CoreGraphics

// MARK: - 桌面观察协议（支持离线 mock 注入）

protocol DesktopObserving: AnyObject {
    func observe() -> (observation: DesktopObservation, elementRefs: [String: AXUIElement])
}

// MARK: - 录屏预检辅助（绝不主动触发录屏权限弹窗）

enum ScreenCaptureHelper {
    /// 仅在已获得系统录屏授权时预留截图能力；未授权直接返回 nil，安静降级纯 AX 模式。
    static func captureFrontmostWindowIfAuthorized() -> Data? {
        guard CGPreflightScreenCaptureAccess() else {
            return nil
        }
        return nil
    }
}

// MARK: - 原生 AX 语义树感知（AXorcist 机制：唤醒 Web DOM、穿透空容器、WebArea 优先）

final class DesktopObserver: DesktopObserving {
    static let maxDepth = 20
    static let maxRawDepth = 64
    static let maxElements = 120
    static let maxWebAreaElements = 95
    static let maxPageTextChars = 1800
    static let maxDurationSeconds: TimeInterval = 0.300
    static let maxPromptContextChars = 6000

    /// 布局容器角色：穿透时不消耗有效深度，避免 Chrome/Electron 深层嵌套过早触顶
    static let passthroughContainerRoles: Set<String> = [
        "AXGroup",
        "AXGenericElement",
        "AXSplitGroup",
        "AXScrollArea",
        "AXLayoutArea",
        "AXLayoutItem",
        "AXSection",
        "AXList",
        "AXOutline",
        "AXTable",
        "AXRow",
        "AXCell",
        "AXWebArea",
        "AXUnknown"
    ]

    private static let interactiveRoles: Set<String> = [
        "AXButton",
        "AXTextField",
        "AXTextArea",
        "AXSecureTextField",
        "AXComboBox",
        "AXSearchField",
        "AXPopUpButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXTabButton",
        "AXMenuItem",
        "AXLink",
        "AXHeading",
        "AXStaticText"
    ]

    static func nextEffectiveDepth(current: Int, role: String) -> Int {
        passthroughContainerRoles.contains(role) ? current : current + 1
    }

    func observe() -> (observation: DesktopObservation, elementRefs: [String: AXUIElement]) {
        let now = Date()
        let axAuthorized = AXIsProcessTrusted()

        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontInfo: VisibleAppInfo? = frontApp.map {
            VisibleAppInfo(
                name: $0.localizedName ?? "Unknown",
                bundleId: $0.bundleIdentifier ?? "",
                pid: $0.processIdentifier
            )
        }

        let visibleApps: [VisibleAppInfo] = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
            .prefix(15)
            .map {
                VisibleAppInfo(
                    name: $0.localizedName ?? "Unknown",
                    bundleId: $0.bundleIdentifier ?? "",
                    pid: $0.processIdentifier
                )
            }

        var windowTitle = ""
        var windowFrame: CGRect? = nil
        var elements: [DesktopElement] = []
        var refs: [String: AXUIElement] = [:]
        var pageTexts: [String] = []
        var pageTextSet: Set<String> = []
        var pageTextChars = 0

        if axAuthorized, let pid = frontApp?.processIdentifier {
            let appElement = AXUIElementCreateApplication(pid)
            enableEnhancedAccessibilityIfNeeded(appElement: appElement)
            if let window = focusedOrFirstWindow(of: appElement) {
                windowTitle = stringAttr(window, kAXTitleAttribute) ?? ""
                windowFrame = frameOf(window)

                let deadline = now.addingTimeInterval(Self.maxDurationSeconds)
                // 优先抓取 AXWebArea 内的网页搜索框、链接、按钮与可读正文，避免被浏览器工具栏占满配额
                let webAreas = findWebAreas(in: window, maxRawDepth: 16, deadline: deadline)
                if !webAreas.isEmpty {
                    for webArea in webAreas {
                        if (elements.count >= Self.maxWebAreaElements && pageTextChars >= Self.maxPageTextChars) || Date() >= deadline {
                            break
                        }
                        traverse(
                            element: webArea,
                            effectiveDepth: 0,
                            rawDepth: 0,
                            deadline: deadline,
                            maxCount: Self.maxWebAreaElements,
                            skipWebAreas: false,
                            collectPageText: true,
                            elements: &elements,
                            refs: &refs,
                            pageTexts: &pageTexts,
                            pageTextSet: &pageTextSet,
                            pageTextChars: &pageTextChars
                        )
                    }
                    // 剩余配额补抓地址栏、标签页与窗口工具栏按钮
                    traverse(
                        element: window,
                        effectiveDepth: 0,
                        rawDepth: 0,
                        deadline: deadline,
                        maxCount: Self.maxElements,
                        skipWebAreas: true,
                        collectPageText: false,
                        elements: &elements,
                        refs: &refs,
                        pageTexts: &pageTexts,
                        pageTextSet: &pageTextSet,
                        pageTextChars: &pageTextChars
                    )
                } else {
                    traverse(
                        element: window,
                        effectiveDepth: 0,
                        rawDepth: 0,
                        deadline: deadline,
                        maxCount: Self.maxElements,
                        skipWebAreas: false,
                        collectPageText: false,
                        elements: &elements,
                        refs: &refs,
                        pageTexts: &pageTexts,
                        pageTextSet: &pageTextSet,
                        pageTextChars: &pageTextChars
                    )
                }
            }
        }

        let pageText = pageTexts.joined(separator: " | ")
        let promptContext = Self.buildPromptContext(
            frontmostApp: frontInfo,
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            visibleApps: visibleApps,
            elements: elements,
            axAuthorized: axAuthorized,
            pageText: pageText
        )

        let obs = DesktopObservation(
            timestamp: now,
            frontmostApp: frontInfo,
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            visibleApps: visibleApps,
            elements: elements,
            axAuthorized: axAuthorized,
            promptContext: promptContext
        )
        return (obs, refs)
    }

    static func summarizePageText(from elements: [DesktopElement], maxChars: Int = maxPageTextChars) -> String {
        var snippets: [String] = []
        var seen: Set<String> = []
        var total = 0

        for el in elements {
            guard !el.isSecure, el.role == "AXStaticText" || el.role == "AXHeading" else { continue }
            let raw = !el.value.isEmpty ? el.value : (!el.title.isEmpty ? el.title : el.description)
            let cleaned = raw.replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleaned.count > 1, !seen.contains(cleaned) else { continue }
            let addedCost = cleaned.count + (snippets.isEmpty ? 0 : 3)
            if total + addedCost > maxChars { break }
            seen.insert(cleaned)
            snippets.append(cleaned)
            total += addedCost
        }
        return snippets.joined(separator: " | ")
    }

    static func buildPromptContext(
        frontmostApp: VisibleAppInfo?,
        windowTitle: String,
        windowFrame: CGRect?,
        visibleApps: [VisibleAppInfo],
        elements: [DesktopElement],
        axAuthorized: Bool,
        pageText: String = ""
    ) -> String {
        var lines: [String] = []
        lines.append("AXAuthorized: \(axAuthorized)")
        if let app = frontmostApp {
            lines.append("FrontmostApp: \(app.name) (\(app.bundleId), pid=\(app.pid))")
        } else {
            lines.append("FrontmostApp: none")
        }
        if !windowTitle.isEmpty {
            lines.append("WindowTitle: \(truncate(windowTitle, limit: 120))")
        }
        if let f = windowFrame {
            lines.append("WindowFrame: (\(Int(f.origin.x)),\(Int(f.origin.y)),\(Int(f.width))x\(Int(f.height)))")
        }
        if !visibleApps.isEmpty {
            let appNames = visibleApps.prefix(15).map { $0.name }.joined(separator: ", ")
            lines.append("VisibleApps: \(appNames)")
        }
        let effectivePageText = pageText.isEmpty ? summarizePageText(from: elements) : pageText
        if !effectivePageText.isEmpty {
            lines.append("PageText: \(truncate(effectivePageText, limit: maxPageTextChars))")
        }
        lines.append("Elements (\(elements.count)):")
        for el in elements {
            var parts: [String] = ["[\(el.id)] \(el.role)"]
            if !el.title.isEmpty { parts.append("title=\"\(el.title)\"") }
            if !el.description.isEmpty { parts.append("desc=\"\(el.description)\"") }
            if el.isSecure {
                parts.append("value=\"<REDACTED>\" [SECURE]")
            } else if !el.value.isEmpty {
                parts.append("value=\"\(el.value)\"")
            }
            parts.append("at=(\(Int(el.centerX.rounded())),\(Int(el.centerY.rounded())))")
            if !el.enabled { parts.append("disabled") }
            lines.append(parts.joined(separator: " "))
        }

        let joined = lines.joined(separator: "\n")
        if joined.count <= maxPromptContextChars {
            return joined
        }
        return String(joined.prefix(maxPromptContextChars)) + "\n...(truncated)"
    }

    // MARK: - AX Helpers

    /// 唤醒 Chromium / Electron / 浏览器网页 DOM AX 树
    private func enableEnhancedAccessibilityIfNeeded(appElement: AXUIElement) {
        if boolAttr(appElement, "AXEnhancedUserInterface") != true {
            _ = AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        if boolAttr(appElement, "AXManualAccessibility") != true {
            _ = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
    }

    private func findWebAreas(in element: AXUIElement, maxRawDepth: Int, deadline: Date) -> [AXUIElement] {
        var result: [AXUIElement] = []
        var queue: [(AXUIElement, Int)] = [(element, 0)]
        var head = 0
        while head < queue.count, Date() < deadline, result.count < 4 {
            let (node, depth) = queue[head]
            head += 1
            let role = stringAttr(node, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" {
                result.append(node)
                continue
            }
            guard depth < maxRawDepth else { continue }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children {
                    queue.append((child, depth + 1))
                }
            }
        }
        return result
    }

    private func focusedOrFirstWindow(of app: AXUIElement) -> AXUIElement? {
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let win = focusedRef,
           CFGetTypeID(win) == AXUIElementGetTypeID() {
            return (win as! AXUIElement)
        }
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let list = windowsRef as? [AXUIElement],
           let first = list.first {
            return first
        }
        return nil
    }

    private func traverse(
        element: AXUIElement,
        effectiveDepth: Int,
        rawDepth: Int,
        deadline: Date,
        maxCount: Int,
        skipWebAreas: Bool,
        collectPageText: Bool,
        elements: inout [DesktopElement],
        refs: inout [String: AXUIElement],
        pageTexts: inout [String],
        pageTextSet: inout Set<String>,
        pageTextChars: inout Int
    ) {
        let needElements = elements.count < maxCount
        let needPageText = collectPageText && pageTextChars < Self.maxPageTextChars
        if effectiveDepth > Self.maxDepth || rawDepth > Self.maxRawDepth || (!needElements && !needPageText) || Date() >= deadline {
            return
        }

        let role = stringAttr(element, kAXRoleAttribute) ?? ""
        if skipWebAreas && role == "AXWebArea" {
            return
        }
        let subrole = stringAttr(element, kAXSubroleAttribute) ?? ""
        let isSecure = (role == "AXSecureTextField" || subrole == "AXSecureTextField")

        if Self.interactiveRoles.contains(role) || isSecure {
            let title = Self.truncate(stringAttr(element, kAXTitleAttribute) ?? "", limit: 80)
            let desc = Self.truncate(stringAttr(element, kAXDescriptionAttribute) ?? "", limit: 80)
            // 密码隐私红线：遇到 AXSecureTextField 绝不读取 kAXValueAttribute
            let value: String = isSecure
                ? "<REDACTED>"
                : Self.truncate(stringAttr(element, kAXValueAttribute) ?? "", limit: 120)

            let isTextOnly = (role == "AXStaticText" || role == "AXHeading")
            if needPageText && isTextOnly && !isSecure {
                let candidate = !value.isEmpty ? value : (!title.isEmpty ? title : desc)
                if candidate.count > 1 && !pageTextSet.contains(candidate) {
                    let addedCost = candidate.count + (pageTexts.isEmpty ? 0 : 3)
                    if pageTextChars + addedCost <= Self.maxPageTextChars {
                        pageTextSet.insert(candidate)
                        pageTexts.append(candidate)
                        pageTextChars += addedCost
                    }
                }
            }

            if needElements {
                let frame = frameOf(element)
                let hasContent = !title.isEmpty || !desc.isEmpty || !value.isEmpty

                // 静态文本与标题仅保留有实际内容的节点，避免空标签占满配额
                if (!isTextOnly || hasContent), let frame, frame.width > 0, frame.height > 0 {
                    let idx = elements.count + 1
                    let id = "e\(idx)"
                    let enabled = boolAttr(element, kAXEnabledAttribute) ?? true
                    let item = DesktopElement(
                        id: id,
                        role: role.isEmpty ? "AXUnknown" : role,
                        title: title,
                        description: desc,
                        value: value,
                        centerX: Double(frame.midX),
                        centerY: Double(frame.midY),
                        enabled: enabled,
                        isSecure: isSecure
                    )
                    elements.append(item)
                    refs[id] = element
                }
            }
        }

        let stillNeedElements = elements.count < maxCount
        let stillNeedPageText = collectPageText && pageTextChars < Self.maxPageTextChars
        if (!stillNeedElements && !stillNeedPageText) || Date() >= deadline {
            return
        }

        let childEffectiveDepth = Self.nextEffectiveDepth(current: effectiveDepth, role: role)
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for child in children {
                let canContinue = (elements.count < maxCount) || (collectPageText && pageTextChars < Self.maxPageTextChars)
                if !canContinue || Date() >= deadline { break }
                traverse(
                    element: child,
                    effectiveDepth: childEffectiveDepth,
                    rawDepth: rawDepth + 1,
                    deadline: deadline,
                    maxCount: maxCount,
                    skipWebAreas: skipWebAreas,
                    collectPageText: collectPageText,
                    elements: &elements,
                    refs: &refs,
                    pageTexts: &pageTexts,
                    pageTextSet: &pageTextSet,
                    pageTextChars: &pageTextChars
                )
            }
        }
    }

    private func stringAttr(_ element: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let val = ref else {
            return nil
        }
        if let s = val as? String {
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private func boolAttr(_ element: AXUIElement, _ attr: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let val = ref as? Bool else {
            return nil
        }
        return val
    }

    private func frameOf(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        let singleLine = text.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > limit else { return singleLine }
        return String(singleLine.prefix(limit)) + "…"
    }
}
