import Foundation
import os

// MARK: - 原子桌面动作执行器（观察 -> 三档安全护栏 -> 执行 -> 脱敏步级审计）

final class CUAExecutor: @unchecked Sendable {
    typealias ConfirmHandler = @Sendable (_ reason: String, _ respond: @escaping @Sendable (Bool) -> Void) -> Void

    enum ParseError: LocalizedError {
        case invalidAction(String)

        var errorDescription: String? {
            switch self {
            case .invalidAction(let msg): return msg
            }
        }
    }

    static func defaultLogPath() -> String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/MiRemote/cua.jsonl").path
    }

    private let observer: DesktopObserving
    private let actuator: DesktopActuating
    private let logPath: String
    private let confirmTimeoutSeconds: TimeInterval
    private let workerQueue = DispatchQueue(label: "com.miremote.cua.executor", qos: .userInitiated)
    private let logLock = OSAllocatedUnfairLock()

    init(
        observer: DesktopObserving = DesktopObserver(),
        actuator: DesktopActuating = DesktopActuator(),
        logPath: String = CUAExecutor.defaultLogPath(),
        confirmTimeoutSeconds: TimeInterval = 30.0
    ) {
        self.observer = observer
        self.actuator = actuator
        self.logPath = logPath
        self.confirmTimeoutSeconds = confirmTimeoutSeconds
    }

    /// 原子执行单条桌面动作：必经实时观察、三档安全护栏校验与步级脱敏审计。
    func executeSingleAction(
        actionName: String,
        args: [String: Any],
        onConfirm: ConfirmHandler? = nil,
        completion: @escaping @Sendable ([String: Any]) -> Void
    ) {
        let trimmedAction = actionName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAction.isEmpty else {
            completion(["ok": false, "error": "缺少 action"])
            return
        }
        let action: CUAAction
        do {
            action = try Self.parseAction(name: trimmedAction, args: args)
        } catch {
            completion(["ok": false, "error": error.localizedDescription])
            return
        }

        let requestedTarget = Self.parseTarget(args: args)

        workerQueue.async { [weak self] in
            guard let self else {
                completion(["ok": false, "error": "服务不可用"])
                return
            }
            let startedAt = Date()
            let (obs, refs) = self.observer.observe(
                app: requestedTarget.app,
                windowId: requestedTarget.windowId,
                includeScreenshot: true
            )
            let observedPid = obs.coordinateSpace?.targetPid ?? obs.targetWindow?.pid ?? obs.targetApp?.pid
            if requestedTarget.hasWindowBinding && observedPid == nil {
                let ms = max(0, Int(Date().timeIntervalSince(startedAt) * 1000))
                self.writeStepAuditLog(action: action, tier: .green, ok: false, durationMs: ms, note: "未找到目标窗口")
                completion([
                    "ok": false,
                    "action": action.name,
                    "error": "未找到目标窗口（app=\(requestedTarget.app ?? "-"), window_id=\(requestedTarget.windowId.map(String.init) ?? "-")）"
                ])
                return
            }
            let target = DesktopActuator.resolveTarget(requestedTarget, observation: obs)
            let verdict = CUASafetyGuard.evaluate(action: action, observation: obs)

            switch verdict {
            case .deny(let reason):
                let ms = max(0, Int(Date().timeIntervalSince(startedAt) * 1000))
                self.writeStepAuditLog(action: action, tier: .red, ok: false, durationMs: ms, note: reason)
                completion([
                    "ok": false,
                    "tier": SafetyTier.red.rawValue,
                    "action": action.name,
                    "error": reason
                ])
                return

            case .confirm(let reason):
                let approved = self.waitForConfirm(reason: reason, onConfirm: onConfirm)
                if !approved {
                    let ms = max(0, Int(Date().timeIntervalSince(startedAt) * 1000))
                    self.writeStepAuditLog(action: action, tier: .yellow, ok: false, durationMs: ms, note: "未获确认")
                    completion([
                        "ok": false,
                        "tier": SafetyTier.yellow.rawValue,
                        "action": action.name,
                        "error": "未获确认，已取消操作"
                    ])
                    return
                }

            case .allow:
                break
            }

            let actRes = self.actuator.execute(action, target: target, elementRefs: refs, observation: obs) { false }
            let ms = max(0, Int(Date().timeIntervalSince(startedAt) * 1000))
            self.writeStepAuditLog(
                action: action,
                tier: verdict.tier,
                ok: actRes.ok,
                durationMs: ms,
                note: actRes.ok ? nil : actRes.message
            )

            var payload: [String: Any] = [
                "ok": actRes.ok,
                "tier": verdict.tier.rawValue,
                "action": action.name,
                "message": actRes.message
            ]
            if !actRes.ok {
                payload["error"] = actRes.message
            } else if !action.isTerminal {
                let (afterObs, _) = self.observer.observe(
                    app: requestedTarget.app,
                    windowId: requestedTarget.windowId,
                    includeScreenshot: false
                )
                payload["state"] = [
                    "frontmostApp": afterObs.frontmostApp?.name ?? "",
                    "windowTitle": afterObs.windowTitle,
                    "elementsCount": afterObs.elements.count,
                    "mode": target.mode?.rawValue ?? "foreground",
                    "targetPid": target.pid.map { NSNumber(value: $0) } ?? NSNull(),
                    "windowId": target.windowId.map { NSNumber(value: $0) } ?? NSNull()
                ]
            }
            completion(payload)
        }
    }

    // MARK: - 动作参数解析

    static func parseAction(name: String, args: [String: Any]) throws -> CUAAction {
        switch name.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "list_windows", "desktop_list_windows":
            // 观察类动作不执行原子操作，窗口列表由 socket 命令层直接返回。
            return .wait(ms: 0)

        case "open_app", "desktop_open_app":
            let app = stringArg(args["name"]) ?? ""
            guard !app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ParseError.invalidAction("open_app 缺少 name")
            }
            return .openApp(name: app)

        case "open_url":
            let url = stringArg(args["url"]) ?? ""
            guard !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ParseError.invalidAction("open_url 缺少 url")
            }
            return .openURL(url: url)

        case "click_element":
            let id = stringArg(args["id"]) ?? stringArg(args["element_id"]) ?? ""
            guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ParseError.invalidAction("click_element 缺少 id")
            }
            return .clickElement(id: id)

        case "click_point":
            let x = numberArg(args["x"])
            let y = numberArg(args["y"])
            guard let x, let y else {
                throw ParseError.invalidAction("click_point 缺少 x/y")
            }
            let clicks = max(1, min(Int(numberArg(args["clicks"]) ?? 1), 2))
            let button = normalizedButton(stringArg(args["button"]))
            return .clickPoint(x: x, y: y, clicks: clicks, button: button)

        case "click", "desktop_click":
            let clicks = max(1, min(Int(numberArg(args["clicks"]) ?? 1), 2))
            let button = normalizedButton(stringArg(args["button"]))
            if let elId = (stringArg(args["element_id"]) ?? stringArg(args["id"]))?.trimmingCharacters(in: .whitespacesAndNewlines),
               !elId.isEmpty,
               button == "left",
               clicks == 1 {
                return .clickElement(id: elId)
            }
            if let x = numberArg(args["x"]), let y = numberArg(args["y"]) {
                return .clickPoint(x: x, y: y, clicks: clicks, button: button)
            }
            if let elId = (stringArg(args["element_id"]) ?? stringArg(args["id"]))?.trimmingCharacters(in: .whitespacesAndNewlines),
               !elId.isEmpty {
                return .clickElement(id: elId)
            }
            throw ParseError.invalidAction("click 需要提供 element_id 或 (x, y)")

        case "type_text", "desktop_type":
            let text = stringArg(args["text"]) ?? ""
            let submit = boolArg(args["submit"]) ?? false
            let rawElId = (stringArg(args["element_id"]) ?? stringArg(args["id"]))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let elementId = (rawElId?.isEmpty == false) ? rawElId : nil
            let x = numberArg(args["x"])
            let y = numberArg(args["y"])
            let resolvedX = (x != nil && y != nil) ? x : nil
            let resolvedY = (x != nil && y != nil) ? y : nil
            return .typeText(text: text, submit: submit, elementId: elementId, x: resolvedX, y: resolvedY)

        case "press_hotkey", "hotkey", "desktop_hotkey":
            let keys = stringArg(args["keys"]) ?? ""
            guard !keys.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ParseError.invalidAction("press_hotkey 缺少 keys")
            }
            return .pressHotkey(keys: keys)

        case "scroll", "desktop_scroll":
            if let dir = stringArg(args["direction"])?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !dir.isEmpty {
                let amount = max(1.0, abs(numberArg(args["amount"]) ?? 5.0))
                switch dir {
                case "up":    return .scroll(dx: 0, dy: amount)
                case "down":  return .scroll(dx: 0, dy: -amount)
                case "left":  return .scroll(dx: amount, dy: 0)
                case "right": return .scroll(dx: -amount, dy: 0)
                default:
                    throw ParseError.invalidAction("未知滚动方向：\(dir)")
                }
            }
            let dx = numberArg(args["dx"]) ?? 0
            let dy = numberArg(args["dy"]) ?? 0
            return .scroll(dx: dx, dy: dy)

        case "wait", "desktop_wait":
            let ms = max(100, min(Int(numberArg(args["ms"]) ?? 500), 3000))
            return .wait(ms: ms)

        case "ask_confirm":
            let reason = stringArg(args["reason"]) ?? "需要确认"
            return .askConfirm(reason: reason)

        case "finish":
            let summary = stringArg(args["summary"]) ?? "已完成"
            return .finish(summary: summary)

        case "fail":
            let reason = stringArg(args["reason"]) ?? "无法完成"
            return .fail(reason: reason)

        default:
            throw ParseError.invalidAction("未知动作：\(name)")
        }
    }

    /// 解析 MCP 可选的目标绑定参数（app / window_id / mode），与具体动作无关。
    static func parseTarget(args: [String: Any]) -> ActionTarget {
        var target = ActionTarget()
        let app = stringArg(args["app"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        target.app = app.isEmpty ? nil : app
        if let rawWindow = args["window_id"] ?? args["windowId"] {
            target.windowId = UInt32(numberArg(rawWindow) ?? -1)
        }
        if let rawMode = stringArg(args["mode"])?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            target.mode = rawMode == "foreground" ? .foreground : (rawMode == "background" ? .background : nil)
        }
        return target
    }

    private static func normalizedButton(_ raw: String?) -> String {
        let lower = (raw ?? "left").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "right" ? "right" : "left"
    }

    private static func stringArg(_ raw: Any?) -> String? {
        if let s = raw as? String { return s }
        if let i = raw as? Int { return String(i) }
        if let d = raw as? Double { return String(d) }
        if let n = raw as? NSNumber { return n.stringValue }
        return nil
    }

    private static func numberArg(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber { return n.doubleValue }
        if let s = raw as? String {
            return Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func boolArg(_ raw: Any?) -> Bool? {
        if let b = raw as? Bool { return b }
        if let i = raw as? Int { return i != 0 }
        if let n = raw as? NSNumber { return n.boolValue }
        if let s = raw as? String {
            switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return nil
            }
        }
        return nil
    }

    // MARK: - 黄灯确认（Fail-Closed）

    private func waitForConfirm(reason: String, onConfirm: ConfirmHandler?) -> Bool {
        guard let onConfirm else { return false }
        final class Box: @unchecked Sendable {
            var resolved = false
            var approved = false
        }
        let state = OSAllocatedUnfairLock(initialState: Box())
        let sem = DispatchSemaphore(value: 0)
        onConfirm(reason) { approved in
            let shouldSignal = state.withLock { box -> Bool in
                guard !box.resolved else { return false }
                box.resolved = true
                box.approved = approved
                return true
            }
            if shouldSignal {
                sem.signal()
            }
        }
        let waitRes = sem.wait(timeout: .now() + confirmTimeoutSeconds)
        if waitRes == .timedOut {
            return false
        }
        return state.withLock { $0.approved }
    }

    // MARK: - 脱敏审计日志（0600 权限）

    static func sanitizeLogText(_ raw: String, limit: Int = 200) -> String {
        var text = raw.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let secretPatterns = [
            "(?i)bearer\\s+[A-Za-z0-9._\\-]+",
            "(?i)(api[_-]?key|token|password|passwd|secret)\\s*[:=]\\s*\\S+",
            "sk-[A-Za-z0-9_\\-]{12,}"
        ]
        for pattern in secretPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "<REDACTED>")
            }
        }
        guard text.count > limit else { return text }
        return String(text.prefix(limit)) + "…"
    }

    static func appendAuditJSONL(_ entry: [String: Any], to logPath: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: []),
              var line = String(data: data, encoding: .utf8) else { return }
        line += "\n"

        let dir = (logPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil, attributes: [.posixPermissions: 0o600])
        } else {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logPath)
        }
        guard let handle = FileHandle(forWritingAtPath: logPath) else { return }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            if let lineData = line.data(using: .utf8) {
                try handle.write(contentsOf: lineData)
            }
        } catch {
            // 审计日志写入失败不影响主动作返回
        }
    }

    private func writeStepAuditLog(
        action: CUAAction,
        tier: SafetyTier,
        ok: Bool,
        durationMs: Int,
        note: String?
    ) {
        var entry: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "kind": "step",
            "action": action.name,
            "tier": tier.rawValue,
            "ok": ok,
            "durationMs": durationMs
        ]
        if let target = action.sanitizedTarget {
            entry["target"] = target
        }
        if let note, !note.isEmpty {
            entry["note"] = Self.sanitizeLogText(note, limit: 160)
        }
        let immutableEntry = entry
        logLock.withLock {
            Self.appendAuditJSONL(immutableEntry, to: logPath)
        }
    }
}
