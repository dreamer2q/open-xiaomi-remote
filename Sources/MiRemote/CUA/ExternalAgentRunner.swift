import Foundation
import os

// MARK: - 外部 Agent CLI 驱动（剥离手写循环，通过标准 MCP 挂载桌面能力底座）

final class ExternalAgentRunner: @unchecked Sendable {
    typealias ProgressHandler = @Sendable (CUAProgressEvent) -> Void

    enum StreamEvent: Equatable, Sendable {
        case initSession(model: String)
        case toolUse(name: String, detail: String)
        case assistantText(String)
        case result(ok: Bool, text: String, numTurns: Int)
    }

    static let systemPrompt = """
    你是 macOS 桌面控制助手。请仅通过 mcp__desktop__* 工具观察屏幕（desktop_observe 默认带截图）并执行必要操作来完成用户的目标。
    规则：
    1. 优先用 desktop_list_windows 定位目标窗口；在 desktop_observe / desktop_click / desktop_type 中传入 app / window_id 默认走后台模式，避免打断用户前台操作。
    2. 每次操作前先用 desktop_observe 观察当前界面；若任务仅需查看或回答屏幕内容，不要点击或输入任何内容。
    3. 严禁尝试绕过安全拦截或操作密码框/隐私设置。
    4. 完成后用简洁、准确的中文直接汇报结果。
    """

    private struct State {
        var isRunning: Bool = false
        var cancelled: Bool = false
        var timedOut: Bool = false
        var toolCalls: Int = 0
        var maxTurns: Int = DesktopAgentConfig.defaultMaxTurns
        var statusText: String = ""
        var activeProcess: Process?
        var activeMCPConfigPath: String?
        var resolvedModel: String = DesktopAgentConfig.defaultModel
        var lastAssistantText: String = ""
        var finalResultText: String?
        var finalResultOK: Bool?
        var finalTurns: Int?
        var stdoutBuffer: Data = Data()
        var stderrBuffer: Data = Data()
    }

    private let socketPath: String
    private let logPath: String
    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private let workQueue = DispatchQueue(label: "com.miremote.cua.external", qos: .userInitiated)

    init(
        socketPath: String = CUASocketServer.defaultSocketPath(),
        logPath: String = CUAExecutor.defaultLogPath()
    ) {
        self.socketPath = socketPath
        self.logPath = logPath
    }

    var statusSnapshot: (running: Bool, step: Int, maxSteps: Int, statusText: String) {
        stateLock.withLock { ($0.isRunning, $0.toolCalls, $0.maxTurns, $0.statusText) }
    }

    /// 硬件级急停：向外部 Agent 子进程及其子进程（MCP Server）发送 SIGTERM，超时补 SIGKILL。
    func cancel() {
        let proc = stateLock.withLock { s -> Process? in
            guard s.isRunning else { return nil }
            s.cancelled = true
            s.statusText = "正在停止桌面助手…"
            return s.activeProcess
        }
        guard let proc else { return }
        terminateProcessTree(proc)
    }

    func run(
        prompt: String,
        config: DesktopAgentConfig = DesktopAgentConfig(),
        onProgress: ProgressHandler? = nil,
        completion: @escaping @Sendable (CUAExecutionResult) -> Void
    ) {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else {
            completion(CUAExecutionResult(
                ok: false, status: "failed", message: "指令为空",
                stepsCompleted: 0, model: config.model, totalDurationMs: 0, steps: []
            ))
            return
        }
        guard config.enabled else {
            completion(CUAExecutionResult(
                ok: false, status: "failed", message: "桌面助手已在配置中禁用",
                stepsCompleted: 0, model: config.model, totalDurationMs: 0, steps: []
            ))
            return
        }

        let started = stateLock.withLock { s -> Bool in
            if s.isRunning { return false }
            s.isRunning = true
            s.cancelled = false
            s.timedOut = false
            s.toolCalls = 0
            s.maxTurns = config.maxTurns
            s.statusText = "正在启动桌面助手…"
            s.activeProcess = nil
            s.activeMCPConfigPath = nil
            s.resolvedModel = config.model
            s.lastAssistantText = ""
            s.finalResultText = nil
            s.finalResultOK = nil
            s.finalTurns = nil
            s.stdoutBuffer = Data()
            s.stderrBuffer = Data()
            return true
        }
        guard started else {
            completion(CUAExecutionResult(
                ok: false, status: "failed", message: "桌面助手正在执行其他任务，请先按 Back 取消",
                stepsCompleted: 0, model: config.model, totalDurationMs: 0, steps: []
            ))
            return
        }

        workQueue.async { [weak self] in
            self?.executeProcess(
                prompt: trimmedPrompt,
                config: config,
                onProgress: onProgress,
                completion: completion
            )
        }
    }

    private func executeProcess(
        prompt: String,
        config: DesktopAgentConfig,
        onProgress: ProgressHandler?,
        completion: @escaping @Sendable (CUAExecutionResult) -> Void
    ) {
        let startTime = Date()

        guard let execPath = Self.resolveExecutable(configured: config.externalAgentCommand) else {
            finishRun(
                ok: false, status: "failed",
                message: "未找到外部 Agent CLI（claude），请在设置中配置 externalAgentCommand 或安装 Claude Code CLI",
                steps: 0, model: config.model, startTime: startTime,
                prompt: prompt, onProgress: onProgress, completion: completion
            )
            return
        }
        guard let mcpScriptPath = Self.resolveMCPServerScript() else {
            finishRun(
                ok: false, status: "failed",
                message: "未找到 cua_mcp_server.py，请检查应用资源完整性",
                steps: 0, model: config.model, startTime: startTime,
                prompt: prompt, onProgress: onProgress, completion: completion
            )
            return
        }
        guard let mcpConfigPath = Self.writeTempMCPConfig(
            pythonPath: Self.resolvePython3(),
            scriptPath: mcpScriptPath,
            socketPath: socketPath
        ) else {
            finishRun(
                ok: false, status: "failed",
                message: "创建临时 MCP 配置文件失败",
                steps: 0, model: config.model, startTime: startTime,
                prompt: prompt, onProgress: onProgress, completion: completion
            )
            return
        }

        stateLock.withLock { $0.activeMCPConfigPath = mcpConfigPath }
        onProgress?(.started(prompt: prompt, maxSteps: config.maxTurns))

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: execPath)

        // Keep attached window text out of process listings and the separate CUA audit log.
        let hasContext = prompt.contains("\n[当前屏幕上下文]\n")
        let input = hasContext ? Pipe() : nil
        var args = [
            "-p",
            "--output-format", "stream-json",
            "--verbose",
            "--mcp-config", mcpConfigPath,
            "--strict-mcp-config",
            "--tools", "",
            "--allowedTools", "mcp__desktop__*",
            "--max-turns", "\(config.maxTurns)",
            "--no-session-persistence",
            "--append-system-prompt", Self.systemPrompt
        ]
        if input == nil { args.insert(prompt, at: 1) }
        if !config.externalAgentModel.isEmpty {
            args.append(contentsOf: ["--model", config.externalAgentModel])
        }
        if !config.externalAgentArgs.isEmpty {
            args.append(contentsOf: config.externalAgentArgs)
        }
        proc.arguments = args

        var env = ProcessInfo.processInfo.environment
        let execDir = (execPath as NSString).deletingLastPathComponent
        let basePath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let extraDirs = [execDir, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var pathParts = basePath.split(separator: ":").map(String.init)
        for dir in extraDirs.reversed() where !dir.isEmpty && !pathParts.contains(dir) {
            pathParts.insert(dir, at: 0)
        }
        env["PATH"] = pathParts.joined(separator: ":")
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        if let input { proc.standardInput = input }
        else { proc.standardInput = FileHandle.nullDevice }
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        stateLock.withLock { $0.activeProcess = proc }

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self?.consumeStdoutChunk(data, maxTurns: config.maxTurns, onProgress: onProgress)
        }

        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self?.stateLock.withLock { s in
                if s.stderrBuffer.count < 32 * 1024 {
                    s.stderrBuffer.append(data)
                }
            }
        }

        let timeoutWork = DispatchWorkItem { [weak self, weak proc] in
            guard let self, let proc, proc.isRunning else { return }
            self.stateLock.withLock {
                $0.timedOut = true
                $0.statusText = "桌面助手执行超时"
            }
            self.terminateProcessTree(proc)
        }
        workQueue.asyncAfter(deadline: .now() + config.timeoutSeconds, execute: timeoutWork)

        do {
            try proc.run()
        } catch {
            timeoutWork.cancel()
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            cleanupTempFile(mcpConfigPath)
            finishRun(
                ok: false, status: "failed",
                message: "启动外部 Agent 失败：\(error.localizedDescription)",
                steps: 0, model: config.model, startTime: startTime,
                prompt: prompt, onProgress: onProgress, completion: completion
            )
            return
        }

        if let input {
            let writer = input.fileHandleForWriting
            DispatchQueue.global(qos: .userInitiated).async {
                defer { try? writer.close() }
                _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
                try? writer.write(contentsOf: Data(prompt.utf8))
            }
        }
        proc.waitUntilExit()
        timeoutWork.cancel()
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil

        // 读取管道残留尾行
        let remainingOut = outPipe.fileHandleForReading.readDataToEndOfFile()
        if !remainingOut.isEmpty {
            consumeStdoutChunk(remainingOut, maxTurns: config.maxTurns, onProgress: onProgress)
        }
        flushTrailingStdout(maxTurns: config.maxTurns, onProgress: onProgress)
        cleanupTempFile(mcpConfigPath)

        let snap = stateLock.withLock { s in
            (
                cancelled: s.cancelled,
                timedOut: s.timedOut,
                toolCalls: s.toolCalls,
                model: s.resolvedModel,
                finalOK: s.finalResultOK,
                finalText: s.finalResultText,
                lastText: s.lastAssistantText,
                stderr: String(data: s.stderrBuffer, encoding: .utf8) ?? ""
            )
        }

        if snap.cancelled {
            finishRun(
                ok: false, status: "cancelled",
                message: "已取消桌面任务",
                steps: snap.toolCalls, model: snap.model, startTime: startTime,
                prompt: prompt, onProgress: onProgress, completion: completion
            )
            return
        }
        if snap.timedOut {
            finishRun(
                ok: false, status: "timeout",
                message: "桌面助手执行超时（>\(Int(config.timeoutSeconds))s）",
                steps: snap.toolCalls, model: snap.model, startTime: startTime,
                prompt: prompt, onProgress: onProgress, completion: completion
            )
            return
        }

        let exitOK = (proc.terminationStatus == 0)
        let resultOK = (snap.finalOK ?? exitOK) && exitOK
        let rawMsg = snap.finalText ?? (snap.lastText.isEmpty ? snap.stderr : snap.lastText)
        let trimmedMsg = rawMsg.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalMessage: String
        if !trimmedMsg.isEmpty {
            finalMessage = trimmedMsg
        } else {
            finalMessage = resultOK ? "已完成桌面任务" : "外部 Agent 异常退出（code=\(proc.terminationStatus)）"
        }

        finishRun(
            ok: resultOK,
            status: resultOK ? "finished" : "failed",
            message: finalMessage,
            steps: snap.toolCalls,
            model: snap.model,
            startTime: startTime,
            prompt: prompt,
            onProgress: onProgress,
            completion: completion
        )
    }

    private func consumeStdoutChunk(_ data: Data, maxTurns: Int, onProgress: ProgressHandler?) {
        let lines: [String] = stateLock.withLock { s in
            s.stdoutBuffer.append(data)
            var extracted: [String] = []
            while let nlRange = s.stdoutBuffer.firstRange(of: Data([0x0A])) {
                let lineData = s.stdoutBuffer.subdata(in: s.stdoutBuffer.startIndex..<nlRange.lowerBound)
                s.stdoutBuffer.removeSubrange(s.stdoutBuffer.startIndex..<nlRange.upperBound)
                if let str = String(data: lineData, encoding: .utf8) {
                    extracted.append(str)
                }
            }
            return extracted
        }
        for line in lines {
            handleStreamLine(line, maxTurns: maxTurns, onProgress: onProgress)
        }
    }

    private func flushTrailingStdout(maxTurns: Int, onProgress: ProgressHandler?) {
        let trailing: String? = stateLock.withLock { s in
            guard !s.stdoutBuffer.isEmpty else { return nil }
            let str = String(data: s.stdoutBuffer, encoding: .utf8)
            s.stdoutBuffer.removeAll()
            return str
        }
        if let trailing {
            handleStreamLine(trailing, maxTurns: maxTurns, onProgress: onProgress)
        }
    }

    private func handleStreamLine(_ line: String, maxTurns: Int, onProgress: ProgressHandler?) {
        guard let event = Self.parseStreamJSONLine(line) else { return }
        switch event {
        case .initSession(let model):
            if !model.isEmpty {
                stateLock.withLock { $0.resolvedModel = model }
            }

        case .toolUse(_, let detail):
            let stepNum = stateLock.withLock { s -> Int in
                s.toolCalls += 1
                s.statusText = detail
                return s.toolCalls
            }
            onProgress?(.step(current: stepNum, maxSteps: maxTurns, description: detail))

        case .assistantText(let text):
            if !text.isEmpty {
                stateLock.withLock { $0.lastAssistantText = text }
            }

        case .result(let ok, let text, let numTurns):
            stateLock.withLock { s in
                s.finalResultOK = ok
                if !text.isEmpty {
                    s.finalResultText = text
                }
                if numTurns > 0 {
                    s.finalTurns = numTurns
                }
            }
        }
    }

    private func finishRun(
        ok: Bool,
        status: String,
        message: String,
        steps: Int,
        model: String,
        startTime: Date,
        prompt: String,
        onProgress: ProgressHandler?,
        completion: @escaping @Sendable (CUAExecutionResult) -> Void
    ) {
        let durationMs = max(0, Int(Date().timeIntervalSince(startTime) * 1000))
        stateLock.withLock { s in
            s.isRunning = false
            s.activeProcess = nil
            s.activeMCPConfigPath = nil
            s.statusText = ""
        }

        let result = CUAExecutionResult(
            ok: ok,
            status: status,
            message: message,
            stepsCompleted: steps,
            model: model,
            totalDurationMs: durationMs,
            steps: []
        )

        let entry: [String: Any] = [
            "ts": ISO8601DateFormatter().string(from: Date()),
            "kind": "task",
            "runner": "external",
            "model": model,
            "status": status,
            "ok": ok,
            "toolCalls": steps,
            "durationMs": durationMs
        ]
        CUAExecutor.appendAuditJSONL(entry, to: logPath)

        switch status {
        case "finished":
            onProgress?(.finished(summary: message))
        case "cancelled":
            onProgress?(.cancelled(reason: message))
        default:
            onProgress?(.failed(reason: message))
        }
        completion(result)
    }

    private func terminateProcessTree(_ proc: Process) {
        let pid = proc.processIdentifier
        guard pid > 0 else { return }
        // 先终止子进程（cua_mcp_server.py），再向主进程发 SIGTERM
        Self.runPkill(signal: "TERM", parentPid: pid)
        kill(pid, SIGTERM)

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
            if proc.isRunning {
                Self.runPkill(signal: "KILL", parentPid: pid)
                kill(pid, SIGKILL)
            }
        }
    }

    private static func runPkill(signal: String, parentPid: Int32) {
        let killer = Process()
        killer.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        killer.arguments = ["-\(signal)", "-P", "\(parentPid)"]
        killer.standardOutput = FileHandle.nullDevice
        killer.standardError = FileHandle.nullDevice
        try? killer.run()
        killer.waitUntilExit()
    }

    private func cleanupTempFile(_ path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }

    // MARK: - stream-json 解析与工具状态文案（纯函数，供单测）

    static func parseStreamJSONLine(_ line: String) -> StreamEvent? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            return nil
        }

        switch type {
        case "system":
            if (obj["subtype"] as? String) == "init" {
                let model = (obj["model"] as? String) ?? ""
                return .initSession(model: model)
            }
            return nil

        case "assistant":
            guard let msg = obj["message"] as? [String: Any],
                  let content = msg["content"] as? [[String: Any]] else {
                return nil
            }
            // 优先提取 tool_use，便于实时更新 HUD
            for block in content {
                if (block["type"] as? String) == "tool_use",
                   let toolName = block["name"] as? String {
                    let input = block["input"] as? [String: Any]
                    let detail = humanReadableToolStatus(toolName: toolName, input: input)
                    return .toolUse(name: toolName, detail: detail)
                }
            }
            let texts = content.compactMap { block -> String? in
                guard (block["type"] as? String) == "text" else { return nil }
                return block["text"] as? String
            }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !texts.isEmpty {
                return .assistantText(texts)
            }
            return nil

        case "result":
            let isError = (obj["is_error"] as? Bool) ?? false
            let resultText = (obj["result"] as? String) ?? ""
            let turns = (obj["num_turns"] as? Int) ?? 0
            return .result(ok: !isError, text: resultText, numTurns: turns)

        default:
            return nil
        }
    }

    static func humanReadableToolStatus(toolName: String, input: [String: Any]?) -> String {
        let shortName = toolName
            .replacingOccurrences(of: "mcp__desktop__", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch shortName {
        case "desktop_list_windows":
            return "正在定位目标窗口…"
        case "desktop_observe":
            let app = input?["app"] as? String ?? ""
            if !app.isEmpty {
                return "正在后台查看 \(app) 窗口…"
            }
            return "正在查看屏幕…"
        case "desktop_click":
            if let el = input?["element_id"] as? String, !el.isEmpty {
                return "正在点击 \(el)…"
            }
            return "正在点击目标…"
        case "desktop_type":
            return "正在输入文本…"
        case "desktop_hotkey":
            if let keys = input?["keys"] as? String, !keys.isEmpty {
                return "正在按快捷键 \(keys)…"
            }
            return "正在按快捷键…"
        case "desktop_scroll":
            return "正在滚动页面…"
        case "desktop_open_app":
            if let app = input?["name"] as? String, !app.isEmpty {
                return "正在打开 \(app)…"
            }
            return "正在打开应用…"
        case "desktop_wait":
            return "正在等待界面响应…"
        case "desktop_status":
            return "正在检查桌面状态…"
        default:
            return "正在执行 \(shortName)…"
        }
    }

    // MARK: - 路径探测与临时 MCP 配置

    static func resolveExecutable(configured: String) -> String? {
        let fm = FileManager.default
        let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let expanded = (trimmed as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return expanded
            }
        }

        let envPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for dir in envPath.split(separator: ":") {
            let candidate = "\(dir)/claude"
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }

        let home = fm.homeDirectoryForCurrentUser.path
        var candidates = [
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "\(home)/.local/bin/claude",
            "\(home)/.npm-global/bin/claude"
        ]
        // 扫描 nvm 安装的 node 版本（按版本倒序优先最新）
        let nvmRoot = "\(home)/.nvm/versions/node"
        if let versions = try? fm.contentsOfDirectory(atPath: nvmRoot) {
            for ver in versions.sorted(by: >) {
                candidates.append("\(nvmRoot)/\(ver)/bin/claude")
            }
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    static func resolveMCPServerScript() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let resPath = Bundle.main.resourcePath {
            candidates.append((resPath as NSString).appendingPathComponent("cua_mcp_server.py"))
        }
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent().path {
            candidates.append((execDir as NSString).appendingPathComponent("cua_mcp_server.py"))
            candidates.append(((execDir as NSString).deletingLastPathComponent as NSString).appendingPathComponent("scripts/cua_mcp_server.py"))
        }
        candidates.append((fm.currentDirectoryPath as NSString).appendingPathComponent("scripts/cua_mcp_server.py"))
        return candidates.first { fm.fileExists(atPath: $0) }
    }

    static func resolvePython3() -> String {
        let fm = FileManager.default
        for path in ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"] {
            if fm.isExecutableFile(atPath: path) {
                return path
            }
        }
        return "/usr/bin/python3"
    }

    static func writeTempMCPConfig(pythonPath: String, scriptPath: String, socketPath: String) -> String? {
        let config: [String: Any] = [
            "mcpServers": [
                "desktop": [
                    "command": pythonPath,
                    "args": [scriptPath],
                    "env": [
                        "MIREMOTE_CUA_SOCK": socketPath
                    ]
                ]
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted]) else {
            return nil
        }
        let path = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("miremote-mcp-\(UUID().uuidString).json")
        guard FileManager.default.createFile(
            atPath: path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            return nil
        }
        return path
    }
}
