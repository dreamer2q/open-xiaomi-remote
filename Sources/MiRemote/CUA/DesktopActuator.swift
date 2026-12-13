import Foundation
import AppKit
import ApplicationServices
import CoreGraphics

// MARK: - 确定性原子执行器协议（支持离线 mock 注入）

protocol DesktopActuating: AnyObject {
    func execute(
        _ action: CUAAction,
        target: ActionTarget?,
        elementRefs: [String: AXUIElement],
        observation: DesktopObservation,
        isCancelled: () -> Bool
    ) -> CUAActionResult
}


// MARK: - 原生桌面原子执行器

final class DesktopActuator: DesktopActuating {
    func execute(
        _ action: CUAAction,
        target: ActionTarget?,
        elementRefs: [String: AXUIElement],
        observation: DesktopObservation,
        isCancelled: () -> Bool
    ) -> CUAActionResult {
        let resolvedTarget = Self.resolveTarget(target, observation: observation)
        let mode = resolvedTarget.mode ?? .foreground
        let targetPid: Int32? = mode == .background ? resolvedTarget.pid : nil

        switch action {
        case .openApp(let name):
            return openApp(name: name)

        case .openURL(let urlStr):
            return openURL(urlStr)

        case .clickElement(let id):
            return clickElement(id: id, elementRefs: elementRefs, observation: observation, targetPid: targetPid, mode: mode)

        case .clickPoint(let x, let y, let clicks, let button):
            let screenPt = Self.resolveScreenPoint(x: x, y: y, observation: observation)
            return clickPoint(x: Double(screenPt.x), y: Double(screenPt.y), clicks: clicks, button: button, targetPid: targetPid)

        case .typeText(let text, let submit, let elementId, let x, let y):
            return typeText(
                text: text,
                submit: submit,
                elementId: elementId,
                x: x,
                y: y,
                elementRefs: elementRefs,
                observation: observation,
                targetPid: targetPid,
                mode: mode
            )

        case .pressHotkey(let keys):
            return pressHotkey(keys: keys, targetPid: targetPid)

        case .scroll(let dx, let dy):
            return scroll(dx: dx, dy: dy, targetPid: targetPid, targetFrame: resolvedTarget.windowFrame)

        case .wait(let ms):
            let clamped = max(0, min(ms, 2500))
            let deadline = Date().addingTimeInterval(Double(clamped) / 1000.0)
            while Date() < deadline {
                if isCancelled() {
                    return .failure("已取消等待")
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return .success("已等待 \(clamped)ms")

        case .askConfirm:
            return .success("已确认")

        case .finish(let summary):
            return .success(summary)

        case .fail(let reason):
            return .failure(reason)
        }
    }

    // MARK: - 坐标映射与别名解析（可单测）

    static func resolveScreenPoint(x: Double, y: Double, observation: DesktopObservation) -> CGPoint {
        if let space = observation.coordinateSpace,
           x >= 0, x <= Double(space.imageWidth),
           y >= 0, y <= Double(space.imageHeight) {
            return space.toScreenPoint(imageX: x, imageY: y)
        }
        return CGPoint(x: x, y: y)
    }

    static func shouldForcePhysicalClickForFocus(role: String) -> Bool {
        DesktopObserver.keyInputRoles.contains(role) || role == "AXWebArea"
    }

    /// 合并请求参数与实时观察：补齐 pid/windowFrame，并按「显式 mode > 窗口绑定 > 后台观察」定档。
    static func resolveTarget(_ target: ActionTarget?, observation: DesktopObservation) -> ActionTarget {
        var resolved = target ?? ActionTarget()
        if resolved.pid == nil {
            resolved.pid = observation.coordinateSpace?.targetPid ?? observation.targetWindow?.pid
        }
        if resolved.windowId == nil {
            resolved.windowId = observation.coordinateSpace?.windowId ?? observation.targetWindow?.windowId
        }
        if resolved.pid == nil, let targetApp = observation.targetApp {
            resolved.pid = targetApp.pid
        }
        if let window = observation.targetWindow {
            resolved.windowFrame = window.frame
        }
        resolved.mode = resolved.resolvedMode(observation: observation)
        return resolved
    }

    private static let appAliasMap: [String: [String]] = [
        "tg": ["Telegram", "Telegram Lite", "ru.keepcoder.Telegram", "org.telegram.desktop"],
        "电报": ["Telegram", "Telegram Lite", "ru.keepcoder.Telegram", "org.telegram.desktop"],
        "telegram": ["Telegram", "Telegram Lite", "ru.keepcoder.Telegram", "org.telegram.desktop"],
        "telegram lite": ["Telegram", "Telegram Lite", "ru.keepcoder.Telegram"],
        "telegram desktop": ["Telegram", "org.telegram.desktop", "ru.keepcoder.Telegram"],
        "微信": ["WeChat", "微信", "com.tencent.xinWeChat"],
        "wechat": ["WeChat", "微信", "com.tencent.xinWeChat"],
        "weixin": ["WeChat", "微信", "com.tencent.xinWeChat"],
        "企业微信": ["WeCom", "企业微信", "com.tencent.WeWorkMac"],
        "wecom": ["WeCom", "企业微信", "com.tencent.WeWorkMac"],
        "wxwork": ["WeCom", "企业微信", "com.tencent.WeWorkMac"],
        "飞书": ["Feishu", "Lark", "飞书", "com.electron.lark"],
        "feishu": ["Feishu", "Lark", "飞书", "com.electron.lark"],
        "lark": ["Lark", "Feishu", "飞书", "com.electron.lark"],
        "浏览器": ["Google Chrome", "Safari", "com.google.Chrome", "com.apple.Safari"],
        "chrome": ["Google Chrome", "com.google.Chrome"],
        "google chrome": ["Google Chrome", "com.google.Chrome"],
        "safari": ["Safari", "com.apple.Safari"],
        "safari浏览器": ["Safari", "com.apple.Safari"],
        "访达": ["Finder", "com.apple.finder"],
        "finder": ["Finder", "com.apple.finder"],
        "终端": ["Terminal", "com.apple.Terminal"],
        "terminal": ["Terminal", "com.apple.Terminal"],
        "iterm": ["iTerm", "iTerm2", "com.googlecode.iterm2"],
        "iterm2": ["iTerm", "iTerm2", "com.googlecode.iterm2"],
        "备忘录": ["Notes", "备忘录", "com.apple.Notes"],
        "notes": ["Notes", "备忘录", "com.apple.Notes"],
        "设置": ["System Settings", "System Preferences", "com.apple.systempreferences"],
        "系统设置": ["System Settings", "System Preferences", "com.apple.systempreferences"],
        "settings": ["System Settings", "System Preferences", "com.apple.systempreferences"],
        "system settings": ["System Settings", "System Preferences", "com.apple.systempreferences"],
        "system preferences": ["System Preferences", "System Settings", "com.apple.systempreferences"],
        "qq": ["QQ", "com.tencent.qq"],
        "钉钉": ["DingTalk", "钉钉", "com.alibaba.DingTalkMac"],
        "dingtalk": ["DingTalk", "钉钉", "com.alibaba.DingTalkMac"]
    ]

    static func resolveAppCandidates(for name: String) -> [String] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var result: [String] = [trimmed]
        var seen: Set<String> = [trimmed.lowercased()]
        if let aliases = appAliasMap[trimmed.lowercased()] {
            for alias in aliases where !seen.contains(alias.lowercased()) {
                seen.insert(alias.lowercased())
                result.append(alias)
            }
        }
        return result
    }

    static func matchesRunningApp(candidateLower: String, localizedName: String?, bundleId: String?) -> Bool {
        let appName = (localizedName ?? "").lowercased()
        let bundle = (bundleId ?? "").lowercased()
        return appName == candidateLower ||
               bundle == candidateLower ||
               (!appName.isEmpty && appName.contains(candidateLower)) ||
               (!bundle.isEmpty && bundle.contains(candidateLower))
    }

    // MARK: - 具体原子动作

    private func openApp(name: String) -> CUAActionResult {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure("应用名为空") }
        let candidates = Self.resolveAppCandidates(for: trimmed)

        // 1. 优先匹配已运行应用（常规前台应用优先，名称或 bundleId 模糊匹配）
        let runningApps = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated && $0.activationPolicy != .prohibited }
        let orderedRunning = runningApps.filter { $0.activationPolicy == .regular } + runningApps.filter { $0.activationPolicy != .regular }
        for cand in candidates {
            let lower = cand.lowercased()
            if let running = orderedRunning.first(where: {
                Self.matchesRunningApp(candidateLower: lower, localizedName: $0.localizedName, bundleId: $0.bundleIdentifier)
            }) {
                if running.activate(options: .activateIgnoringOtherApps) {
                    return .success("已激活 \(running.localizedName ?? trimmed)")
                }
                if let bundleURL = running.bundleURL, launchApplication(at: bundleURL, displayName: running.localizedName ?? trimmed).ok {
                    return .success("已激活 \(running.localizedName ?? trimmed)")
                }
                return .failure("无法激活 \(trimmed)")
            }
        }

        // 2. 按 Bundle ID 或标准路径（含 ~/Applications 与大小写不敏感扫描）查找并启动
        if let targetURL = findAppURL(candidates: candidates) {
            return launchApplication(at: targetURL, displayName: trimmed)
        }
        return .failure("未找到应用：\(trimmed)")
    }

    private func findAppURL(candidates: [String]) -> URL? {
        let fm = FileManager.default
        let userApps = fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        let searchDirs = [
            "/Applications",
            userApps,
            "/System/Applications",
            "/System/Applications/Utilities"
        ]

        for cand in candidates {
            if let byBundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: cand) {
                return byBundle
            }
            for dir in searchDirs {
                let exact = "\(dir)/\(cand).app"
                if fm.fileExists(atPath: exact) {
                    return URL(fileURLWithPath: exact)
                }
            }
        }

        // 大小写不敏感目录兜底匹配
        for dir in searchDirs {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for cand in candidates {
                let targetFile = "\(cand.lowercased()).app"
                if let matched = items.first(where: { $0.lowercased() == targetFile }) {
                    return URL(fileURLWithPath: "\(dir)/\(matched)")
                }
            }
        }
        return nil
    }

    private func launchApplication(at targetURL: URL, displayName: String) -> CUAActionResult {
        let sem = DispatchSemaphore(value: 0)
        var launchErr: Error?
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: targetURL, configuration: cfg) { _, error in
            launchErr = error
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5.0)
        if let launchErr {
            return .failure("启动 \(displayName) 失败：\(launchErr.localizedDescription)")
        }
        return .success("已启动 \(displayName)")
    }

    private func openURL(_ urlStr: String) -> CUAActionResult {
        let trimmed = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return .failure("非法 URL：\(trimmed)")
        }
        let ok = NSWorkspace.shared.open(url)
        return ok ? .success("已打开 \(trimmed)") : .failure("无法打开 \(trimmed)")
    }

    private func clickElement(
        id: String,
        elementRefs: [String: AXUIElement],
        observation: DesktopObservation,
        targetPid: Int32? = nil,
        mode: ActionMode = .foreground
    ) -> CUAActionResult {
        let obsElement = observation.element(byId: id)
        var role = obsElement?.role ?? ""
        if role.isEmpty, let ref = elementRefs[id] {
            var roleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(ref, kAXRoleAttribute as CFString, &roleRef) == .success,
               let r = roleRef as? String {
                role = r
            }
        }

        // 后台模式：输入类控件只聚焦，不投入物理鼠标事件；普通控件优先 AXPressAction。
        if mode == .background, let pid = targetPid {
            if Self.shouldForcePhysicalClickForFocus(role: role) {
                if let ref = elementRefs[id] {
                    _ = AXUIElementSetAttributeValue(ref, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                }
                guard let el = obsElement else {
                    return elementRefs[id] != nil ? .success("已在后台聚焦输入控件 \(id)") : .failure("未找到元素 \(id)")
                }
                let clickRes = clickPoint(x: el.centerX, y: el.centerY, clicks: 1, targetPid: pid)
                Thread.sleep(forTimeInterval: 0.06)
                return clickRes
            }
            if let ref = elementRefs[id] {
                for axAction in [kAXPressAction, kAXConfirmAction, kAXPickAction] {
                    if AXUIElementPerformAction(ref, axAction as CFString) == .success {
                        return .success("已在后台通过 \(axAction) 点击 \(id)")
                    }
                }
                _ = AXUIElementSetAttributeValue(ref, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            guard let el = obsElement else {
                return .failure("未找到元素 \(id)")
            }
            return clickPoint(x: el.centerX, y: el.centerY, clicks: 1, targetPid: pid)
        }

        // 输入类控件禁止在 AXPressAction 后早退：很多 Electron/Qt/SwiftUI 输入框 AXPress 返回成功但不落光标
        if Self.shouldForcePhysicalClickForFocus(role: role) {
            if let ref = elementRefs[id] {
                _ = AXUIElementSetAttributeValue(ref, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
            if let el = obsElement {
                let clickRes = clickPoint(x: el.centerX, y: el.centerY, clicks: 1)
                if clickRes.ok {
                    Thread.sleep(forTimeInterval: 0.06)
                    return .success("已聚焦并点击输入控件 \(id)")
                }
                return clickRes
            }
            if elementRefs[id] != nil {
                Thread.sleep(forTimeInterval: 0.06)
                return .success("已尝试聚焦输入控件 \(id)")
            }
            return .failure("未找到元素 \(id)")
        }

        if let ref = elementRefs[id] {
            // 非输入控件多策略点击：AXPressAction 优先 -> AXConfirmAction / AXPickAction -> 聚焦后 CGEvent 中心坐标兜底
            for axAction in [kAXPressAction, kAXConfirmAction, kAXPickAction] {
                if AXUIElementPerformAction(ref, axAction as CFString) == .success {
                    return .success("已通过 \(axAction) 点击 \(id)")
                }
            }
            _ = AXUIElementSetAttributeValue(ref, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
        guard let el = obsElement else {
            return .failure("未找到元素 \(id)")
        }
        return clickPoint(x: el.centerX, y: el.centerY, clicks: 1)
    }

    private func clickPoint(x: Double, y: Double, clicks: Int, button: String = "left", targetPid: Int32? = nil) -> CUAActionResult {
        let pt = CGPoint(x: x, y: y)
        let inBounds = NSScreen.screens.contains { screen in
            // NSScreen frame 原点在左下，CGEvent 坐标原点在主屏左上；统一校验主屏/多屏总包围盒或用 CGDisplayBounds
            CGDisplayBounds(CGMainDisplayID()).contains(pt) ||
            screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")].flatMap { num -> CGRect? in
                guard let id = num as? CGDirectDisplayID else { return nil }
                return CGDisplayBounds(id)
            }?.contains(pt) == true
        }
        guard inBounds else {
            return .failure("点击坐标超出屏幕范围：(\(Int(x)), \(Int(y)))")
        }

        let isRight = button.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "right"
        let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
        let mouseBtn: CGMouseButton = isRight ? .right : .left

        let clickCount = max(1, min(clicks, 2))
        let src = CGEventSource(stateID: .combinedSessionState)
        for i in 1...clickCount {
            guard let down = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: pt, mouseButton: mouseBtn),
                  let up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: pt, mouseButton: mouseBtn) else {
                return .failure("创建鼠标事件失败")
            }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            if let pid = targetPid {
                // 定向投递：不移动物理鼠标、不激活目标窗口。
                down.postToPid(pid)
                up.postToPid(pid)
            } else {
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
            if i < clickCount {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        let prefix = targetPid == nil ? "" : "后台"
        return .success(isRight ? "\(prefix)已右键点击 (\(Int(x)), \(Int(y)))" : "\(prefix)已点击 (\(Int(x)), \(Int(y)))")
    }

    private func typeText(
        text: String,
        submit: Bool,
        elementId: String?,
        x: Double?,
        y: Double?,
        elementRefs: [String: AXUIElement],
        observation: DesktopObservation,
        targetPid: Int32? = nil,
        mode: ActionMode = .foreground
    ) -> CUAActionResult {
        if let elementId {
            if let el = observation.element(byId: elementId), el.isSecure {
                return .failure("安全护栏拦截：禁止向密码/安全输入框（\(elementId)）输入内容")
            }
            let focusRes = clickElement(
                id: elementId,
                elementRefs: elementRefs,
                observation: observation,
                targetPid: targetPid,
                mode: mode
            )
            guard focusRes.ok else { return focusRes }
            Thread.sleep(forTimeInterval: 0.10)
        } else if let x, let y {
            let screenPt = Self.resolveScreenPoint(x: x, y: y, observation: observation)
            let clickRes = clickPoint(x: Double(screenPt.x), y: Double(screenPt.y), clicks: 1, targetPid: targetPid)
            guard clickRes.ok else { return clickRes }
            Thread.sleep(forTimeInterval: 0.10)
        }

        if mode == .background, let pid = targetPid {
            // 后台严禁触碰系统剪贴板：优先 AX 直写，其次 postToPid 定向 Unicode 输入。
            let inserted = writeTextViaAX(elementId: elementId, text: text, elementRefs: elementRefs,
                                          observation: observation, pid: pid)
            guard inserted else { return .failure("后台输入失败：目标控件不接受 AX 写入或定向键盘事件") }
            if submit {
                Thread.sleep(forTimeInterval: 0.08)
                Self.postKeyToPid(36, flags: [], pid: pid) // kVK_Return
            }
            return .success("已通过后台通道输入文本")
        }

        // 前台降级：TextInjector 内部已对 NSPasteboard 做多类型快照并在 ⌘V 后校验 changeCount 还原。
        let ok: Bool
        if Thread.isMainThread {
            ok = MainActor.assumeIsolated { TextInjector.inject(text) }
        } else {
            ok = DispatchQueue.main.sync {
                MainActor.assumeIsolated { TextInjector.inject(text) }
            }
        }
        guard ok else { return .failure("输入文本为空") }
        if submit {
            Thread.sleep(forTimeInterval: 0.08)
            TextInjector.postReturn()
        }
        return .success("已输入文本")
    }

    /// 后台写入：AXSelectedText 插入光标处；空控件退化为 AXValue；均失败则 postToPid 发送 Unicode。
    private func writeTextViaAX(
        elementId: String?,
        text: String,
        elementRefs: [String: AXUIElement],
        observation: DesktopObservation,
        pid: Int32
    ) -> Bool {
        if let elementId, let ref = elementRefs[elementId] {
            let selected = AXUIElementSetAttributeValue(ref, kAXSelectedTextAttribute as CFString, text as CFString)
            if selected == .success { return true }
            let value = AXUIElementSetAttributeValue(ref, kAXValueAttribute as CFString, text as CFString)
            if value == .success { return true }
            _ = AXUIElementSetAttributeValue(ref, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
        // 未拿到可写 AX 节点时，向目标进程定向发送 Unicode 键盘事件（兼容中文与 ASCII）。
        return Self.postUnicodeToPid(text, pid: pid)
    }

    static func postUnicodeToPid(_ text: String, pid: Int32) -> Bool {
        let utf16 = Array(text.utf16)
        guard !utf16.isEmpty else { return true }
        let src = CGEventSource(stateID: .combinedSessionState)
        let chunkSize = 20
        var i = 0
        while i < utf16.count {
            let chunk = Array(utf16[i..<min(i + chunkSize, utf16.count)])
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else { return false }
            chunk.withUnsafeBufferPointer { buf in
                down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: buf.baseAddress)
                up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: buf.baseAddress)
            }
            down.postToPid(pid)
            up.postToPid(pid)
            i += chunkSize
            if i < utf16.count { usleep(8_000) }
        }
        return true
    }

    static func postKeyToPid(_ keyCode: CGKeyCode, flags: CGEventFlags, pid: Int32) {
        let src = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else { return }
        down.flags = flags
        up.flags = flags
        down.postToPid(pid)
        up.postToPid(pid)
    }

    private func pressHotkey(keys: String, targetPid: Int32? = nil) -> CUAActionResult {
        guard let (keyCode, flags) = Self.parseHotkey(keys) else {
            return .failure("无法解析快捷键：\(keys)")
        }
        let src = CGEventSource(stateID: .combinedSessionState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else {
            return .failure("创建键盘事件失败")
        }
        down.flags = flags
        up.flags = flags
        if let pid = targetPid {
            down.postToPid(pid)
            up.postToPid(pid)
            return .success("已在后台触发快捷键 \(keys)")
        }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return .success("已触发快捷键 \(keys)")
    }

    private func scroll(dx: Double, dy: Double, targetPid: Int32? = nil, targetFrame: CGRect? = nil) -> CUAActionResult {
        let src = CGEventSource(stateID: .combinedSessionState)
        guard let ev = CGEvent(
            scrollWheelEvent2Source: src,
            units: .pixel,
            wheelCount: 2,
            wheel1: Int32(dy),
            wheel2: Int32(dx),
            wheel3: 0
        ) else {
            return .failure("创建滚动事件失败")
        }
        if let pid = targetPid {
            if let frame = targetFrame, frame.width > 0, frame.height > 0 {
                ev.location = CGPoint(x: frame.midX, y: frame.midY)
            }
            ev.postToPid(pid)
            return .success("已在后台滚动")
        }
        ev.post(tap: .cghidEventTap)
        return .success("已滚动")
    }

    // MARK: - Hotkey Parser

    static func parseHotkey(_ raw: String) -> (CGKeyCode, CGEventFlags)? {
        let parts = raw.lowercased()
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let keyName = parts.last else { return nil }

        var flags: CGEventFlags = []
        for mod in parts.dropLast() {
            switch mod {
            case "cmd", "command", "meta":   flags.insert(.maskCommand)
            case "shift":                    flags.insert(.maskShift)
            case "alt", "opt", "option":     flags.insert(.maskAlternate)
            case "ctrl", "control":          flags.insert(.maskControl)
            default: return nil
            }
        }

        let keyMap: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
            "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
            "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
            "enter": 36, "return": 36,
            "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
            "tab": 48,
            "space": 49,
            "backspace": 51, "delete": 51,
            "esc": 53, "escape": 53,
            "left": 123, "right": 124, "down": 125, "up": 126
        ]

        guard let code = keyMap[keyName] else { return nil }
        return (code, flags)
    }
}
