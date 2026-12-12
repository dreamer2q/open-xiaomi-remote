import Foundation
import os

// MARK: - 闭环执行引擎（Observe -> Plan -> Safety -> Act -> Verify -> Feedback）

final class DesktopAgentLoop: @unchecked Sendable {
    typealias ConfirmHandler = @Sendable (_ reason: String, _ respond: @escaping @Sendable (Bool) -> Void) -> Void
    typealias ProgressHandler = @Sendable (CUAProgressEvent) -> Void

    static func defaultLogPath() -> String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/MiRemote/cua.jsonl").path
    }

    private let observer: DesktopObserving
    private let planner: CUAPlanning
    private let actuator: DesktopActuating
    private let logPath: String
    private let settleSeconds: TimeInterval
    private let confirmTimeoutSeconds: TimeInterval
    private let workerQueue = DispatchQueue(label: "com.miremote.cua.loop", qos: .userInitiated)

    private struct State {
        var isRunning: Bool = false
        var cancelled: Bool = false
        var currentStep: Int = 0
        var maxSteps: Int = DesktopAgentConfig.defaultMaxSteps
        var statusText: String = ""
        var activePlannerCancel: (() -> Void)?
        var pendingConfirmRespond: ((Bool) -> Void)?
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    init(
        observer: DesktopObserving = DesktopObserver(),
        planner: CUAPlanning = CUAPlanner(),
        actuator: DesktopActuating = DesktopActuator(),
        logPath: String = DesktopAgentLoop.defaultLogPath(),
        settleSeconds: TimeInterval = 0.35,
        confirmTimeoutSeconds: TimeInterval = 30.0
    ) {
        self.observer = observer
        self.planner = planner
        self.actuator = actuator
        self.logPath = logPath
        self.settleSeconds = settleSeconds
        self.confirmTimeoutSeconds = confirmTimeoutSeconds
    }

    var statusSnapshot: (running: Bool, step: Int, maxSteps: Int, statusText: String) {
        stateLock.withLock { ($0.isRunning, $0.currentStep, $0.maxSteps, $0.statusText) }
    }

    /// 立即急停：中断网络请求、拒绝挂起的黄灯确认并终止后续步骤。
    func cancel() {
        let callbacks = stateLock.withLock { s -> ((() -> Void)?, ((Bool) -> Void)?) in
            s.cancelled = true
            let pc = s.activePlannerCancel
            let cr = s.pendingConfirmRespond
            s.activePlannerCancel = nil
            s.pendingConfirmRespond = nil
            return (pc, cr)
        }
        callbacks.0?()
        callbacks.1?(false)
    }

    /// 原子执行单条外部动作（供 cua.sock `act` 与 MCP `desktop_act` 调用）：必经实时观察与三档安全护栏。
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
            action = try CUAPlanner.parseAction(name: trimmedAction, args: args)
        } catch {
            completion(["ok": false, "error": error.localizedDescription])
            return
        }

        workerQueue.async { [weak self] in
            guard let self else {
                completion(["ok": false, "error": "服务不可用"])
                return
            }
            let (obs, refs) = self.observer.observe()
            let verdict = CUASafetyGuard.evaluate(action: action, observation: obs)

            switch verdict {
            case .deny(let reason):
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

            let actRes = self.actuator.execute(action, elementRefs: refs, observation: obs) { false }
            var payload: [String: Any] = [
                "ok": actRes.ok,
                "tier": verdict.tier.rawValue,
                "action": action.name,
                "message": actRes.message
            ]
            if !actRes.ok {
                payload["error"] = actRes.message
            } else if !action.isTerminal {
                let (afterObs, _) = self.observer.observe()
                payload["state"] = [
                    "frontmostApp": afterObs.frontmostApp?.name ?? "",
                    "windowTitle": afterObs.windowTitle,
                    "elementsCount": afterObs.elements.count
                ]
            }
            completion(payload)
        }
    }

    func run(
        prompt: String,
        config: DesktopAgentConfig = DesktopAgentConfig(),
        onProgress: ProgressHandler? = nil,
        onConfirm: ConfirmHandler? = nil,
        completion: @escaping @Sendable (CUAExecutionResult) -> Void
    ) {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else {
            let res = CUAExecutionResult(ok: false, status: "failed", message: "指令为空", stepsCompleted: 0, model: config.model, totalDurationMs: 0, steps: [])
            completion(res)
            return
        }
        guard config.enabled else {
            let res = CUAExecutionResult(ok: false, status: "failed", message: "桌面助手已在配置中禁用", stepsCompleted: 0, model: config.model, totalDurationMs: 0, steps: [])
            completion(res)
            return
        }

        let acquired = stateLock.withLock { s -> Bool in
            if s.isRunning { return false }
            s.isRunning = true
            s.cancelled = false
            s.currentStep = 0
            s.maxSteps = config.maxSteps
            s.statusText = "准备观察桌面…"
            s.activePlannerCancel = nil
            s.pendingConfirmRespond = nil
            return true
        }
        guard acquired else {
            let res = CUAExecutionResult(ok: false, status: "failed", message: "桌面助手正在执行另一项任务", stepsCompleted: 0, model: config.model, totalDurationMs: 0, steps: [])
            completion(res)
            return
        }

        workerQueue.async { [weak self] in
            guard let self else { return }
            let result = self.executeLoop(
                prompt: trimmedPrompt,
                config: config,
                onProgress: onProgress,
                onConfirm: onConfirm
            )
            self.writeAuditLog(prompt: trimmedPrompt, result: result)
            self.stateLock.withLock { s in
                s.isRunning = false
                s.activePlannerCancel = nil
                s.pendingConfirmRespond = nil
                s.statusText = result.message
            }
            completion(result)
        }
    }

    private func isCancelled() -> Bool {
        stateLock.withLock { $0.cancelled }
    }

    static let repeatedScrollHint = "提示：已连续滚动，请优先从当前 PageText/元素中直接提取答案并调用 finish；若页面确实无目标信息请调整策略或调用 fail，勿继续重复 scroll。"

    static func observationFingerprint(_ obs: DesktopObservation) -> String {
        let appName = obs.frontmostApp?.name ?? ""
        let head = obs.elements.prefix(6).map { "\($0.role):\($0.title):\($0.value)" }.joined(separator: "|")
        return "\(appName)|\(obs.windowTitle)|\(obs.elements.count)|\(head)"
    }

    static func shouldInjectRepeatedScrollHint(
        stepRecords: [CUAStepRecord],
        recentActionSignatures: [String],
        recentObservationFingerprints: [String],
        history: [String]
    ) -> Bool {
        guard stepRecords.count >= 2, history.last != repeatedScrollHint else { return false }
        let lastTwoScroll = stepRecords.suffix(2).allSatisfy { $0.action == "scroll" }
        if lastTwoScroll { return true }

        let nAct = recentActionSignatures.count
        let nObs = recentObservationFingerprints.count
        if nAct >= 2 && nObs >= 2 &&
           recentActionSignatures[nAct - 1] == recentActionSignatures[nAct - 2] &&
           recentObservationFingerprints[nObs - 1] == recentObservationFingerprints[nObs - 2] {
            return true
        }
        return false
    }

    private func executeLoop(
        prompt: String,
        config: DesktopAgentConfig,
        onProgress: ProgressHandler?,
        onConfirm: ConfirmHandler?
    ) -> CUAExecutionResult {
        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(config.timeoutSeconds)
        var history: [String] = []
        var stepRecords: [CUAStepRecord] = []
        var recentActionSignatures: [String] = []
        var recentObservationFingerprints: [String] = []
        var usedModel = config.model

        onProgress?(.started(prompt: prompt, maxSteps: config.maxSteps))

        func finishResult(ok: Bool, status: String, message: String) -> CUAExecutionResult {
            let totalMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            switch status {
            case "finished":
                onProgress?(.finished(summary: message))
            case "cancelled":
                onProgress?(.cancelled(reason: message))
            default:
                onProgress?(.failed(reason: message))
            }
            return CUAExecutionResult(
                ok: ok,
                status: status,
                message: message,
                stepsCompleted: stepRecords.count,
                model: usedModel,
                totalDurationMs: totalMs,
                steps: stepRecords
            )
        }

        for step in 1...config.maxSteps {
            if isCancelled() {
                return finishResult(ok: false, status: "cancelled", message: "已急停取消")
            }
            if Date() >= deadline {
                return finishResult(ok: false, status: "timeout", message: "执行超时（\(Int(config.timeoutSeconds))s）")
            }

            let stepStart = Date()
            stateLock.withLock {
                $0.currentStep = step
                $0.statusText = "正在观察并规划…"
            }
            onProgress?(.step(current: step, maxSteps: config.maxSteps, description: "观察与规划中…"))

            // 1. Observe
            let (obs, refs) = observer.observe()
            if isCancelled() {
                return finishResult(ok: false, status: "cancelled", message: "已急停取消")
            }

            // 2. Plan（遇到 invalidResponse 自动进行 1 次单步 Self-Repair 重试）
            var chosenDecision: CUAPlanDecision?
            var repairHistory = history
            for attempt in 0...1 {
                let planSem = DispatchSemaphore(value: 0)
                let planBox = OSAllocatedUnfairLock<Result<CUAPlanDecision, Error>?>(initialState: nil)
                let cancelHandle = planner.planNextStep(
                    prompt: prompt,
                    step: step,
                    maxSteps: config.maxSteps,
                    history: repairHistory,
                    observation: obs,
                    config: config
                ) { result in
                    planBox.withLock { $0 = result }
                    planSem.signal()
                }
                stateLock.withLock { $0.activePlannerCancel = cancelHandle }

                let remaining = max(1.0, deadline.timeIntervalSinceNow)
                let waitRes = planSem.wait(timeout: .now() + remaining)
                stateLock.withLock { $0.activePlannerCancel = nil }
                let planResult = planBox.withLock { $0 }

                if isCancelled() {
                    return finishResult(ok: false, status: "cancelled", message: "已急停取消")
                }
                if waitRes == .timedOut {
                    cancelHandle()
                    return finishResult(ok: false, status: "timeout", message: "规划超时")
                }

                switch planResult {
                case .success(let d):
                    chosenDecision = d
                    usedModel = d.usedModel
                case .failure(let err):
                    if attempt == 0,
                       case CUAPlanner.PlannerError.invalidResponse(let parseMsg) = err,
                       !isCancelled(),
                       Date() < deadline {
                        repairHistory = history + [
                            "[Self-Repair] 上一次规划响应解析失败（\(parseMsg)），请通过 tool_calls 调用单个工具并确保参数完整合法。"
                        ]
                        continue
                    }
                    return finishResult(ok: false, status: "failed", message: err.localizedDescription)
                case .none:
                    return finishResult(ok: false, status: "failed", message: "规划无响应")
                }
                break
            }

            guard let decision = chosenDecision else {
                return finishResult(ok: false, status: "failed", message: "规划无响应")
            }

            // 3. Safety Guard
            let verdict = CUASafetyGuard.evaluate(action: decision.action, observation: obs)
            switch verdict {
            case .deny(let reason):
                let dt = Int(Date().timeIntervalSince(stepStart) * 1000)
                stepRecords.append(CUAStepRecord(step: step, action: decision.action.name, safetyTier: .red, ok: false, durationMs: dt))
                return finishResult(ok: false, status: "denied", message: reason)

            case .confirm(let reason):
                stateLock.withLock { $0.statusText = "等待确认：\(reason)" }
                onProgress?(.awaitingConfirm(reason: reason))
                let approved = waitForConfirm(reason: reason, onConfirm: onConfirm)
                if isCancelled() || !approved {
                    let dt = Int(Date().timeIntervalSince(stepStart) * 1000)
                    stepRecords.append(CUAStepRecord(step: step, action: decision.action.name, safetyTier: .yellow, ok: false, durationMs: dt))
                    return finishResult(ok: false, status: "cancelled", message: "未获确认，已取消操作")
                }

            case .allow:
                break
            }

            if isCancelled() {
                return finishResult(ok: false, status: "cancelled", message: "已急停取消")
            }

            // 4. Act
            let desc = decision.action.shortDisplay
            stateLock.withLock { $0.statusText = desc }
            onProgress?(.step(current: step, maxSteps: config.maxSteps, description: desc))

            let actRes = actuator.execute(decision.action, elementRefs: refs, observation: obs) { [weak self] in
                self?.isCancelled() ?? true
            }
            let dt = Int(Date().timeIntervalSince(stepStart) * 1000)
            stepRecords.append(CUAStepRecord(step: step, action: decision.action.name, safetyTier: verdict.tier, ok: actRes.ok, durationMs: dt))

            switch decision.action {
            case .finish(let summary):
                return finishResult(ok: true, status: "finished", message: summary)
            case .fail(let reason):
                return finishResult(ok: false, status: "failed", message: reason)
            default:
                history.append("Step \(step): \(decision.action.name) -> \(actRes.ok ? "ok" : "err"): \(actRes.message)")
                recentActionSignatures.append("\(decision.action.name):\(decision.action.shortDisplay)")
                recentObservationFingerprints.append(Self.observationFingerprint(obs))
                if Self.shouldInjectRepeatedScrollHint(
                    stepRecords: stepRecords,
                    recentActionSignatures: recentActionSignatures,
                    recentObservationFingerprints: recentObservationFingerprints,
                    history: history
                ) {
                    history.append(Self.repeatedScrollHint)
                }
            }

            // 5. Settle before next Observe
            if settleSeconds > 0 && step < config.maxSteps {
                let settleEnd = Date().addingTimeInterval(settleSeconds)
                while Date() < settleEnd {
                    if isCancelled() {
                        return finishResult(ok: false, status: "cancelled", message: "已急停取消")
                    }
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
        }

        return finishResult(ok: false, status: "failed", message: "已达到最大步数（\(config.maxSteps) 步）")
    }

    private func waitForConfirm(reason: String, onConfirm: ConfirmHandler?) -> Bool {
        guard let onConfirm else { return false } // Fail-Closed
        let sem = DispatchSemaphore(value: 0)
        let state = OSAllocatedUnfairLock<(resolved: Bool, approved: Bool)>(initialState: (false, false))

        let respond: @Sendable (Bool) -> Void = { choice in
            let shouldSignal = state.withLock { s -> Bool in
                guard !s.resolved else { return false }
                s.resolved = true
                s.approved = choice
                return true
            }
            if shouldSignal {
                sem.signal()
            }
        }

        stateLock.withLock { $0.pendingConfirmRespond = respond }
        onConfirm(reason, respond)
        let waitRes = sem.wait(timeout: .now() + confirmTimeoutSeconds)
        stateLock.withLock { $0.pendingConfirmRespond = nil }

        if waitRes == .timedOut {
            return false // Fail-Closed
        }
        return state.withLock { $0.approved }
    }

    // MARK: - 脱敏 JSONL 审计日志（0600 权限）

    static func sanitizeLogText(_ raw: String, limit: Int = 200) -> String {
        var text = raw.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let secretPatterns = [
            "(?i)bearer\\s+[A-Za-z0-9._\\-]+",
            "(?i)(api[_-]?key|token|password|passwd|secret)\\s*[:=]\\s*\\S+",
            "sk" + "-[A-Za-z0-9_\\-]{12,}"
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

    private func writeAuditLog(prompt: String, result: CUAExecutionResult) {
        let sanitizedMsg = Self.sanitizeLogText(result.message, limit: 200)
        if !result.ok {
            let errLine = "[CUA] failed status=\(result.status) steps=\(result.stepsCompleted) msg=\(sanitizedMsg)\n"
            if let errData = errLine.data(using: .utf8) {
                FileHandle.standardError.write(errData)
            }
        }

        let entry: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "prompt": Self.sanitizeLogText(prompt, limit: 80),
            "model": result.model,
            "status": result.status,
            "ok": result.ok,
            "message": sanitizedMsg,
            "stepsCount": result.stepsCompleted,
            "durationMs": result.totalDurationMs,
            "steps": result.steps.map { [
                "step": $0.step,
                "action": $0.action,
                "tier": $0.safetyTier.rawValue,
                "ok": $0.ok,
                "ms": $0.durationMs
            ] }
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: []),
              var line = String(data: data, encoding: .utf8) else { return }
        line += "\n"

        let dir = (logPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        if let fh = FileHandle(forWritingAtPath: logPath) {
            fh.seekToEndOfFile()
            if let lineData = line.data(using: .utf8) {
                fh.write(lineData)
            }
            try? fh.close()
        }
        chmod(logPath, 0o600)
    }
}
