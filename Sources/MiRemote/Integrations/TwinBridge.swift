import Foundation

/// 直通 Agent 线程连接配置（Friday 总控 / 数字分身共用）。默认全空，须在 config.json 中配置线程 ID 与 SSH 主机后才可发送。
struct TwinConfig: Sendable, Equatable {
    static let defaultFridayThreadId = ""
    static let defaultFridayWebURL   = ""
    static let defaultThreadId       = ""
    static let defaultSSHHost        = ""
    static let defaultWebURL         = ""

    var threadId: String = defaultThreadId
    var sshHost: String = defaultSSHHost
    var webURL: String = defaultWebURL

    static func from(settings: MappingConfig.Settings?) -> TwinConfig {
        twinConfig(from: settings)
    }

    static func twinConfig(from settings: MappingConfig.Settings?) -> TwinConfig {
        TwinConfig(
            threadId: (settings?.twinThreadId?.isEmpty == false) ? settings!.twinThreadId! : defaultThreadId,
            sshHost: (settings?.twinSSHHost?.isEmpty == false) ? settings!.twinSSHHost! : defaultSSHHost,
            webURL: (settings?.twinWebURL?.isEmpty == false) ? settings!.twinWebURL! : defaultWebURL
        )
    }

    static func fridayConfig(from settings: MappingConfig.Settings?) -> TwinConfig {
        TwinConfig(
            threadId: (settings?.fridayThreadId?.isEmpty == false) ? settings!.fridayThreadId! : defaultFridayThreadId,
            sshHost: (settings?.twinSSHHost?.isEmpty == false) ? settings!.twinSSHHost! : defaultSSHHost,
            webURL: (settings?.fridayWebURL?.isEmpty == false) ? settings!.fridayWebURL! : defaultFridayWebURL
        )
    }

    static func config(for target: VoiceTarget, settings: MappingConfig.Settings?) -> TwinConfig {
        switch target {
        case .friday:       return fridayConfig(from: settings)
        case .twin:         return twinConfig(from: settings)
        case .desktopAgent: return fridayConfig(from: settings)
        case .customWebhook: return fridayConfig(from: settings)
        case .window:       return fridayConfig(from: settings)
        }
    }
}

/// 发送前记录的线程水位，用于轮询回复时严格排除旧消息与未完成输出。
struct ThreadWatermark: Equatable, Sendable {
    var maxPosition: Int?
    var itemIds: Set<String>
    var latestRunId: String?
    var lastAssistantText: String?

    static func parse(from data: Data) -> ThreadWatermark {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ThreadWatermark(maxPosition: nil, itemIds: [], latestRunId: nil, lastAssistantText: nil)
        }
        let thread = obj["thread"] as? [String: Any]
        let latestRunId = thread?["latestRunId"] as? String
        let messages = (obj["messages"] as? [[String: Any]])
            ?? (thread?["messages"] as? [[String: Any]])
            ?? []
        var maxPos: Int?
        var ids = Set<String>()
        var lastAssistantText: String?
        for msg in messages {
            if let pos = msg["position"] as? Int {
                maxPos = maxPos.map { max($0, pos) } ?? pos
            }
            if let id = (msg["itemId"] as? String) ?? (msg["messageId"] as? String) ?? (msg["id"] as? String) {
                ids.insert(id)
            }
            let role = (msg["role"] as? String) ?? ""
            let type = (msg["type"] as? String) ?? ""
            if type == "assistant_message" || (type.isEmpty && role == "assistant") {
                if let t = msg["text"] as? String {
                    let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { lastAssistantText = trimmed }
                }
            }
        }
        return ThreadWatermark(maxPosition: maxPos, itemIds: ids, latestRunId: latestRunId, lastAssistantText: lastAssistantText)
    }
}

/// 分身/Friday 发送与回复结构。
struct TwinSendResult: Equatable, Sendable {
    let ok: Bool
    let commandArguments: [String]
    let sentMessageId: String?
    let baseline: ThreadWatermark?
    let errorMessage: String?
    let dryRun: Bool
}

struct TwinReply: Equatable, Sendable {
    let messageId: String?
    let role: String
    let text: String
}

enum TwinBridgeError: Error, LocalizedError {
    case invalidThreadId(String)
    case invalidSSHHost(String)
    case emptyPayload
    case sshFailed(Int32, String)

    var errorDescription: String? {
        switch self {
        case .invalidThreadId(let id): return "非法线程 ID: \(id)"
        case .invalidSSHHost(let h):   return "非法 SSH 主机别名: \(h)"
        case .emptyPayload:            return "发送内容为空"
        case .sshFailed(let code, let err): return "SSH 发送失败(\(code)): \(err)"
        }
    }
}

typealias AgentBridge = TwinBridge

/// 直通 Agent 传输桥（支持 Friday 纯 UUID 与分身 mcp:<uuid>）：
///   - 发送前记录当前线程水位；
///   - 通过 `ssh -o BatchMode=yes -o ConnectTimeout=5 <host> "~/.local/bin/t3 thread send <id> - --json"`
///     经由 Pipe stdin 安全投递文本，零新增端口、杜绝 shell 注入；
///   - 投递成功后每 2 秒轮询 `t3 thread show <id> --messages 8 --json`（最长 90s）取回已完成的新回复。
enum TwinBridge {
    private static let allowedIdChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789:_-.")

    /// 严格校验 threadId：仅允许纯 UUID 或 `mcp:<uuid>`，防止任何命令注入。
    static func validateThreadId(_ threadId: String) -> Bool {
        let raw = threadId.hasPrefix("mcp:") ? String(threadId.dropFirst(4)) : threadId
        return UUID(uuidString: raw) != nil
    }

    static func validateSSHHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.count <= 128 else { return false }
        return host.unicodeScalars.allSatisfy { allowedIdChars.contains($0) || $0 == "@" }
    }

    static func buildSendArguments(sshHost: String, threadId: String) throws -> [String] {
        guard validateSSHHost(sshHost) else { throw TwinBridgeError.invalidSSHHost(sshHost) }
        guard validateThreadId(threadId) else { throw TwinBridgeError.invalidThreadId(threadId) }
        return [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=5",
            sshHost,
            "~/.local/bin/t3-user-send \(threadId) - --json",
        ]
    }

    static func buildShowArguments(sshHost: String, threadId: String, messages: Int = 2) throws -> [String] {
        guard validateSSHHost(sshHost) else { throw TwinBridgeError.invalidSSHHost(sshHost) }
        guard validateThreadId(threadId) else { throw TwinBridgeError.invalidThreadId(threadId) }
        let clamped = max(1, min(messages, 20))
        return [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=5",
            sshHost,
            "~/.local/bin/t3 thread show \(threadId) --messages \(clamped) --json",
        ]
    }

    /// 发送消息到 Agent 线程。`dryRun = true` 时仅校验参数与构造 stdin 负载，不启动 ssh 进程。
    static func send(text: String,
                     config: TwinConfig = TwinConfig(),
                     captureBaseline: Bool = true,
                     dryRun: Bool = false,
                     completion: @escaping @Sendable (TwinSendResult) -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            completion(TwinSendResult(ok: false, commandArguments: [], sentMessageId: nil, baseline: nil, errorMessage: "发送内容为空", dryRun: dryRun))
            return
        }

        let args: [String]
        let showArgs: [String]
        do {
            args = try buildSendArguments(sshHost: config.sshHost, threadId: config.threadId)
            showArgs = captureBaseline ? try buildShowArguments(sshHost: config.sshHost, threadId: config.threadId, messages: 8) : []
        } catch {
            completion(TwinSendResult(ok: false, commandArguments: [], sentMessageId: nil, baseline: nil, errorMessage: error.localizedDescription, dryRun: dryRun))
            return
        }

        if dryRun {
            completion(TwinSendResult(ok: true, commandArguments: args, sentMessageId: "dry-run", baseline: nil, errorMessage: nil, dryRun: true))
            return
        }

        DispatchQueue.global(qos: .userInitiated).async {
            // 仅在需要轮询回复时先记录线程水位，异步模式跳过以减半 SSH 耗时。
            let baseline: ThreadWatermark?
            if captureBaseline {
                let preShow = runSSH(arguments: showArgs, stdinData: nil)
                baseline = preShow.exitCode == 0 ? ThreadWatermark.parse(from: preShow.stdout) : nil
            } else {
                baseline = nil
            }

            let result = runSSH(arguments: args, stdinData: Data(trimmed.utf8))
            if result.exitCode == 0 {
                let msgId = parseSentMessageId(from: result.stdout)
                completion(TwinSendResult(ok: true, commandArguments: args, sentMessageId: msgId, baseline: baseline, errorMessage: nil, dryRun: false))
            } else {
                let errText = String(data: result.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let outText = String(data: result.stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let msg = errText.isEmpty ? (outText.isEmpty ? "exit \(result.exitCode)" : outText) : errText
                completion(TwinSendResult(ok: false, commandArguments: args, sentMessageId: nil, baseline: baseline, errorMessage: msg, dryRun: false))
            }
        }
    }

    /// 后台轮询 Agent 回复（最长 90s，每 2s 查一次 `t3 thread show --messages 8 --json`）。
    static func pollReply(baseline: ThreadWatermark?,
                          config: TwinConfig = TwinConfig(),
                          maxSeconds: TimeInterval = 90,
                          intervalSeconds: TimeInterval = 2.0,
                          onProgress: (@Sendable (Int) -> Void)? = nil,
                          onReply: @escaping @Sendable (TwinReply?) -> Void) {
        guard let args = try? buildShowArguments(sshHost: config.sshHost, threadId: config.threadId, messages: 8) else {
            onReply(nil)
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let start = Date()
            let deadline = start.addingTimeInterval(maxSeconds)
            while Date() < deadline {
                Thread.sleep(forTimeInterval: intervalSeconds)
                let elapsed = Int(Date().timeIntervalSince(start))
                onProgress?(elapsed)
                let res = runSSH(arguments: args, stdinData: nil)
                if res.exitCode == 0,
                   let reply = parseLatestReply(from: res.stdout, baseline: baseline) {
                    onReply(reply)
                    return
                }
            }
            onReply(nil)
        }
    }

    /// 兼容旧签名的轮询入口。
    static func pollReply(baselineMessageId: String?,
                          config: TwinConfig = TwinConfig(),
                          maxSeconds: TimeInterval = 90,
                          intervalSeconds: TimeInterval = 2.0,
                          onReply: @escaping @Sendable (TwinReply?) -> Void) {
        let baseline = baselineMessageId.map {
            ThreadWatermark(maxPosition: nil, itemIds: [$0], latestRunId: nil, lastAssistantText: nil)
        }
        pollReply(baseline: baseline, config: config, maxSeconds: maxSeconds, intervalSeconds: intervalSeconds, onProgress: nil, onReply: onReply)
    }

    /// 从 `t3 thread send --json` 输出提取发送消息 ID（若存在）。
    static func parseSentMessageId(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let msg = obj["message"] as? [String: Any], let id = msg["messageId"] as? String { return id }
        if let id = obj["messageId"] as? String { return id }
        if let id = obj["id"] as? String { return id }
        return nil
    }

    /// 从 `t3 thread show --messages 8 --json` 输出解析最新一条已完成的新助手回复。
    static func parseLatestReply(from data: Data, baseline: ThreadWatermark? = nil) -> TwinReply? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let thread = obj["thread"] as? [String: Any]
        let activeRunId = thread?["activeRunId"] as? String
        let messages = (obj["messages"] as? [[String: Any]])
            ?? (thread?["messages"] as? [[String: Any]])
            ?? []
        for msg in messages.reversed() {
            let role = (msg["role"] as? String) ?? ""
            let type = (msg["type"] as? String) ?? ""
            if !type.isEmpty {
                guard type == "assistant_message" else { continue }
            } else {
                guard role == "assistant" || (!role.isEmpty && role != "user") else { continue }
            }

            if let status = msg["status"] as? String {
                guard status == "completed" else { continue }
            } else if let msgRunId = msg["runId"] as? String, let activeRunId, msgRunId == activeRunId {
                continue
            }

            let msgId = (msg["itemId"] as? String) ?? (msg["messageId"] as? String) ?? (msg["id"] as? String)
            if let baseline {
                if let pos = msg["position"] as? Int, let basePos = baseline.maxPosition {
                    if pos <= basePos { continue }
                } else if let msgId, !baseline.itemIds.isEmpty {
                    if baseline.itemIds.contains(msgId) { continue }
                } else if let msgRunId = msg["runId"] as? String, let baseRunId = baseline.latestRunId {
                    if msgRunId == baseRunId { continue }
                } else if let baseText = baseline.lastAssistantText {
                    let candidate = extractText(from: msg).trimmingCharacters(in: .whitespacesAndNewlines)
                    if candidate == baseText { continue }
                }
            }

            let text = extractText(from: msg)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return TwinReply(messageId: msgId, role: role.isEmpty ? "assistant" : role, text: trimmed)
            }
        }
        return nil
    }

    /// 兼容旧签名的解析入口。
    static func parseLatestReply(from data: Data, ignoringMessageId: String?) -> TwinReply? {
        let baseline = ignoringMessageId.map {
            ThreadWatermark(maxPosition: nil, itemIds: [$0], latestRunId: nil, lastAssistantText: nil)
        }
        return parseLatestReply(from: data, baseline: baseline)
    }

    private static func extractText(from msg: [String: Any]) -> String {
        if let s = msg["text"] as? String { return s }
        if let s = msg["content"] as? String { return s }
        if let parts = msg["content"] as? [[String: Any]] {
            return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
        return ""
    }

    private static func runSSH(arguments: [String], stdinData: Data?) -> (exitCode: Int32, stdout: Data, stderr: Data) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        p.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe

        if let stdinData {
            let inPipe = Pipe()
            p.standardInput = inPipe
            do {
                try p.run()
            } catch {
                return (-1, Data(), Data(error.localizedDescription.utf8))
            }
            inPipe.fileHandleForWriting.write(stdinData)
            try? inPipe.fileHandleForWriting.close()
        } else {
            p.standardInput = FileHandle.nullDevice
            do {
                try p.run()
            } catch {
                return (-1, Data(), Data(error.localizedDescription.utf8))
            }
        }

        let stdout = outPipe.fileHandleForReading.readDataToEndOfFile()
        let stderr = errPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, stdout, stderr)
    }
}
