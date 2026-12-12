import Foundation
import AppKit
import ApplicationServices
import CoreGraphics

// MARK: - 确定性原子执行器协议（支持离线 mock 注入）

protocol DesktopActuating: AnyObject {
    func execute(
        _ action: CUAAction,
        elementRefs: [String: AXUIElement],
        observation: DesktopObservation,
        isCancelled: () -> Bool
    ) -> CUAActionResult
}

// MARK: - 原生桌面原子执行器

final class DesktopActuator: DesktopActuating {
    func execute(
        _ action: CUAAction,
        elementRefs: [String: AXUIElement],
        observation: DesktopObservation,
        isCancelled: () -> Bool
    ) -> CUAActionResult {
        switch action {
        case .openApp(let name):
            return openApp(name: name)

        case .openURL(let urlStr):
            return openURL(urlStr)

        case .clickElement(let id):
            return clickElement(id: id, elementRefs: elementRefs, observation: observation)

        case .clickPoint(let x, let y, let clicks):
            return clickPoint(x: x, y: y, clicks: clicks)

        case .typeText(let text, let submit):
            return typeText(text: text, submit: submit)

        case .pressHotkey(let keys):
            return pressHotkey(keys: keys)

        case .scroll(let dx, let dy):
            return scroll(dx: dx, dy: dy)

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

    // MARK: - 具体原子动作

    private func openApp(name: String) -> CUAActionResult {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure("应用名为空") }
        let lower = trimmed.lowercased()

        // 1. 优先匹配已运行应用（名称或 bundleId）
        if let running = NSWorkspace.shared.runningApplications.first(where: { app in
            let appName = (app.localizedName ?? "").lowercased()
            let bundle = (app.bundleIdentifier ?? "").lowercased()
            return appName == lower || bundle == lower || appName.contains(lower)
        }) {
            let activated = running.activate()
            return activated ? .success("已激活 \(running.localizedName ?? trimmed)") : .failure("无法激活 \(trimmed)")
        }

        // 2. 按 Bundle ID 或标准路径查找并启动
        var appURL: URL? = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed)
        if appURL == nil {
            let candidates = [
                "/Applications/\(trimmed).app",
                "/System/Applications/\(trimmed).app",
                "/System/Applications/Utilities/\(trimmed).app"
            ]
            for path in candidates where FileManager.default.fileExists(atPath: path) {
                appURL = URL(fileURLWithPath: path)
                break
            }
        }
        guard let targetURL = appURL else {
            return .failure("未找到应用：\(trimmed)")
        }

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
            return .failure("启动 \(trimmed) 失败：\(launchErr.localizedDescription)")
        }
        return .success("已启动 \(trimmed)")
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
        observation: DesktopObservation
    ) -> CUAActionResult {
        if let ref = elementRefs[id] {
            // 多策略点击：AXPressAction 优先 -> AXConfirmAction / AXPickAction -> 聚焦后 CGEvent 中心坐标兜底
            for axAction in [kAXPressAction, kAXConfirmAction, kAXPickAction] {
                if AXUIElementPerformAction(ref, axAction as CFString) == .success {
                    return .success("已通过 \(axAction) 点击 \(id)")
                }
            }
            _ = AXUIElementSetAttributeValue(ref, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        }
        guard let el = observation.element(byId: id) else {
            return .failure("未找到元素 \(id)")
        }
        return clickPoint(x: el.centerX, y: el.centerY, clicks: 1)
    }

    private func clickPoint(x: Double, y: Double, clicks: Int) -> CUAActionResult {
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

        let clickCount = max(1, min(clicks, 2))
        let src = CGEventSource(stateID: .combinedSessionState)
        for i in 1...clickCount {
            guard let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left),
                  let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) else {
                return .failure("创建鼠标事件失败")
            }
            down.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            if i < clickCount {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        return .success("已点击 (\(Int(x)), \(Int(y)))")
    }

    private func typeText(text: String, submit: Bool) -> CUAActionResult {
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

    private func pressHotkey(keys: String) -> CUAActionResult {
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
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return .success("已触发快捷键 \(keys)")
    }

    private func scroll(dx: Double, dy: Double) -> CUAActionResult {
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
