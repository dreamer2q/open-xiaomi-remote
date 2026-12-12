import Foundation

// MARK: - 规划器协议与响应模型（支持离线 mock 注入）

struct CUAPlanDecision: Equatable, Sendable {
    let thought: String
    let action: CUAAction
    let usedModel: String
}

protocol CUAPlanning: AnyObject {
    @discardableResult
    func planNextStep(
        prompt: String,
        step: Int,
        maxSteps: Int,
        history: [String],
        observation: DesktopObservation,
        config: DesktopAgentConfig,
        completion: @escaping @Sendable (Result<CUAPlanDecision, Error>) -> Void
    ) -> () -> Void
}

// MARK: - Magpie OpenAI 兼容规划器

final class CUAPlanner: CUAPlanning, @unchecked Sendable {
    typealias CancelHandler = @Sendable () -> Void
    typealias Transport = @Sendable (
        _ request: URLRequest,
        _ completion: @escaping @Sendable (Data?, URLResponse?, Error?) -> Void
    ) -> CancelHandler

    enum PlannerError: LocalizedError {
        case missingApiKey
        case invalidEndpoint
        case httpError(Int, String)
        case invalidResponse(String)
        case cancelled

        var errorDescription: String? {
            switch self {
            case .missingApiKey:            return "未找到桌面助手 API 凭据"
            case .invalidEndpoint:          return "无效的桌面助手接口地址"
            case .httpError(let code, _):   return "规划服务异常（HTTP \(code)）"
            case .invalidResponse(let msg): return "规划响应解析失败：\(msg)"
            case .cancelled:                return "已取消"
            }
        }
    }

    static let urlSessionTransport: Transport = { request, completion in
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            completion(data, response, error)
        }
        task.resume()
        return { task.cancel() }
    }

    static let defaultKeyLoader: @Sendable (String) -> String? = { path in
        let expanded = (path as NSString).expandingTildeInPath
        if let raw = try? String(contentsOfFile: expanded, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        for envKey in ["MAGPIE_API_KEY", "ANTHROPIC_AUTH_TOKEN"] {
            if let val = ProcessInfo.processInfo.environment[envKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                return val
            }
        }
        return nil
    }

    private let transport: Transport
    private let apiKeyLoader: @Sendable (String) -> String?

    init(
        transport: @escaping Transport = CUAPlanner.urlSessionTransport,
        apiKeyLoader: @escaping @Sendable (String) -> String? = CUAPlanner.defaultKeyLoader
    ) {
        self.transport = transport
        self.apiKeyLoader = apiKeyLoader
    }

    @discardableResult
    func planNextStep(
        prompt: String,
        step: Int,
        maxSteps: Int,
        history: [String],
        observation: DesktopObservation,
        config: DesktopAgentConfig,
        completion: @escaping @Sendable (Result<CUAPlanDecision, Error>) -> Void
    ) -> () -> Void {
        guard let apiKey = apiKeyLoader(config.apiKeyPath), !apiKey.isEmpty else {
            completion(.failure(PlannerError.missingApiKey))
            return {}
        }
        guard let url = URL(string: config.endpoint) else {
            completion(.failure(PlannerError.invalidEndpoint))
            return {}
        }

        let systemPrompt = Self.systemPrompt
        let historyText = history.isEmpty ? "(无)" : history.joined(separator: "\n")
        let userContent = """
        用户目标：\(prompt)
        当前进度：第 \(step)/\(maxSteps) 步
        历史动作：
        \(historyText)

        当前屏幕观察：
        \(observation.promptContext)
        """

        let body: [String: Any] = [
            "model": config.model,
            "temperature": 0,
            "max_tokens": 1024,
            "tools": Self.toolDefinitions,
            "tool_choice": "auto",
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userContent]
            ]
        ]

        guard let bodyData = try? JSONSerialization.data(withJSONObject: body, options: []) else {
            completion(.failure(PlannerError.invalidResponse("请求序列化失败")))
            return {}
        }

        var request = URLRequest(url: url, timeoutInterval: min(20.0, config.timeoutSeconds))
        request.httpMethod = "POST"
        request.httpBody = bodyData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        let cancelTransport = transport(request) { data, response, error in
            if let error {
                let nsErr = error as NSError
                if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                    completion(.failure(PlannerError.cancelled))
                } else {
                    completion(.failure(error))
                }
                return
            }
            guard let http = response as? HTTPURLResponse else {
                completion(.failure(PlannerError.invalidResponse("无 HTTP 响应")))
                return
            }
            guard (200...299).contains(http.statusCode) else {
                completion(.failure(PlannerError.httpError(http.statusCode, "")))
                return
            }
            guard let data else {
                completion(.failure(PlannerError.invalidResponse("空响应")))
                return
            }
            do {
                let decision = try Self.parseChatCompletion(data: data, fallbackModel: config.model)
                completion(.success(decision))
            } catch {
                completion(.failure(error))
            }
        }
        return cancelTransport
    }

    // MARK: - OpenAI Function Calling + 双保险降级解析

    static func parseChatCompletion(data: Data, fallbackModel: String) throws -> CUAPlanDecision {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PlannerError.invalidResponse("非 JSON 响应")
        }
        let usedModel = (root["model"] as? String) ?? fallbackModel
        guard let choices = root["choices"] as? [[String: Any]],
              let first = choices.first,
              let message = first["message"] as? [String: Any] else {
            throw PlannerError.invalidResponse("缺少 choices[0].message")
        }

        let thought = (message["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        // 1. 主路径：标准 OpenAI tool_calls
        if let toolCalls = message["tool_calls"] as? [[String: Any]],
           let firstCall = toolCalls.first,
           let fn = firstCall["function"] as? [String: Any],
           let fnName = fn["name"] as? String,
           !fnName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let args: [String: Any]
            if let argsDict = fn["arguments"] as? [String: Any] {
                args = argsDict
            } else if let argsStr = fn["arguments"] as? String {
                let trimmedArgs = argsStr.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedArgs.isEmpty {
                    args = [:]
                } else {
                    let extracted = extractJSONObject(from: trimmedArgs)
                    guard let argsData = extracted.data(using: .utf8),
                          let parsed = try? JSONSerialization.jsonObject(with: argsData) as? [String: Any] else {
                        throw PlannerError.invalidResponse("tool_calls.arguments 非合法 JSON")
                    }
                    args = parsed
                }
            } else {
                args = [:]
            }
            let action = try parseAction(name: fnName, args: args)
            return CUAPlanDecision(thought: thought, action: action, usedModel: usedModel)
        }

        // 2. 双保险降级：从文本 content 抽取第一个完整 JSON 对象
        guard let content = message["content"] as? String,
              !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PlannerError.invalidResponse("缺少 tool_calls 与 content")
        }
        let jsonText = extractJSONObject(from: content)
        guard let objData = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: objData) as? [String: Any] else {
            throw PlannerError.invalidResponse("模型输出非合法 JSON")
        }
        let jsonThought = (obj["thought"] as? String) ?? thought
        guard let actionName = (obj["action"] as? String) ?? (obj["name"] as? String) else {
            throw PlannerError.invalidResponse("缺少 action 字段")
        }
        // args 缺省时兼容顶层字段兜底
        let args = (obj["args"] as? [String: Any])
            ?? (obj["arguments"] as? [String: Any])
            ?? obj
        let action = try parseAction(name: actionName, args: args)
        return CUAPlanDecision(thought: jsonThought, action: action, usedModel: usedModel)
    }

    static func parseAction(name: String, args: [String: Any]) throws -> CUAAction {
        switch name.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "open_app":
            let app = stringArg(args["name"]) ?? ""
            guard !app.isEmpty else { throw PlannerError.invalidResponse("open_app 缺少 name") }
            return .openApp(name: app)

        case "open_url":
            let url = stringArg(args["url"]) ?? ""
            guard !url.isEmpty else { throw PlannerError.invalidResponse("open_url 缺少 url") }
            return .openURL(url: url)

        case "click_element":
            let id = stringArg(args["id"]) ?? ""
            guard !id.isEmpty else { throw PlannerError.invalidResponse("click_element 缺少 id") }
            return .clickElement(id: id)

        case "click_point":
            let x = numberArg(args["x"])
            let y = numberArg(args["y"])
            guard let x, let y else { throw PlannerError.invalidResponse("click_point 缺少 x/y") }
            let clicks = Int(numberArg(args["clicks"]) ?? 1)
            return .clickPoint(x: x, y: y, clicks: clicks)

        case "type_text":
            let text = stringArg(args["text"]) ?? ""
            let submit = boolArg(args["submit"]) ?? false
            return .typeText(text: text, submit: submit)

        case "press_hotkey":
            let keys = stringArg(args["keys"]) ?? ""
            guard !keys.isEmpty else { throw PlannerError.invalidResponse("press_hotkey 缺少 keys") }
            return .pressHotkey(keys: keys)

        case "scroll":
            let dx = numberArg(args["dx"]) ?? 0
            let dy = numberArg(args["dy"]) ?? 0
            return .scroll(dx: dx, dy: dy)

        case "wait":
            let ms = Int(numberArg(args["ms"]) ?? 500)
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
            throw PlannerError.invalidResponse("未知动作：\(name)")
        }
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

    /// 剥离 `<think>...</think>` 与 Markdown 代码块后，用括号深度+字符串转义状态机抽取第一个完整 JSON 对象。
    static func extractJSONObject(from raw: String) -> String {
        var cleaned = raw
        if let thinkRegex = try? NSRegularExpression(pattern: "<think>[\\s\\S]*?</think>", options: [.caseInsensitive]) {
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            cleaned = thinkRegex.stringByReplacingMatches(in: cleaned, options: [], range: range, withTemplate: "")
        }
        if let fenceRegex = try? NSRegularExpression(pattern: "```(?:json)?\\s*([\\s\\S]*?)```", options: [.caseInsensitive]) {
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            if let match = fenceRegex.firstMatch(in: cleaned, options: [], range: range),
               match.numberOfRanges >= 2,
               let innerRange = Range(match.range(at: 1), in: cleaned) {
                cleaned = String(cleaned[innerRange])
            }
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)

        var startIdx: String.Index?
        var depth = 0
        var inString = false
        var escaped = false

        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let ch = cleaned[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    if startIdx != nil {
                        inString = true
                    }
                } else if ch == "{" {
                    if startIdx == nil {
                        startIdx = idx
                    }
                    depth += 1
                } else if ch == "}" {
                    if startIdx != nil {
                        depth -= 1
                        if depth == 0 {
                            return String(cleaned[startIdx!...idx])
                        }
                    }
                }
            }
            idx = cleaned.index(after: idx)
        }
        return cleaned
    }

    static let toolDefinitions: [[String: Any]] = [
        [
            "type": "function",
            "function": [
                "name": "open_app",
                "description": "打开或激活 macOS 应用",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "name": ["type": "string", "description": "应用名称或 Bundle ID，如 Safari、Google Chrome"]
                    ],
                    "required": ["name"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "open_url",
                "description": "使用默认浏览器打开 http/https 网页",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "url": ["type": "string", "description": "完整的 http 或 https URL"]
                    ],
                    "required": ["url"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "click_element",
                "description": "点击当前屏幕观察列表中的元素编号",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "id": ["type": "string", "description": "元素编号，如 e1"]
                    ],
                    "required": ["id"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "click_point",
                "description": "点击屏幕绝对坐标",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "x": ["type": "number", "description": "屏幕 X 坐标"],
                        "y": ["type": "number", "description": "屏幕 Y 坐标"],
                        "clicks": ["type": "integer", "description": "点击次数，默认 1"]
                    ],
                    "required": ["x", "y"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "type_text",
                "description": "在当前焦点输入框输入文本",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "text": ["type": "string", "description": "要输入的文本内容"],
                        "submit": ["type": "boolean", "description": "输入后是否按回车提交，默认 false"]
                    ],
                    "required": ["text"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "press_hotkey",
                "description": "发送组合键（如 cmd+l, cmd+t, enter, escape, space, tab）",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "keys": ["type": "string", "description": "快捷键组合字符串"]
                    ],
                    "required": ["keys"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "scroll",
                "description": "滚动当前页面",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "dx": ["type": "number", "description": "水平滚动像素"],
                        "dy": ["type": "number", "description": "垂直滚动像素（负数为向下滚动）"]
                    ],
                    "required": ["dy"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "wait",
                "description": "等待界面响应（上限 2500ms）",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "ms": ["type": "integer", "description": "等待毫秒数"]
                    ],
                    "required": ["ms"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "ask_confirm",
                "description": "敏感操作前请求主人确认",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "reason": ["type": "string", "description": "需要确认的操作说明"]
                    ],
                    "required": ["reason"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "finish",
                "description": "目标达成或只读问答已从当前观察得出答案时立即结束",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "summary": ["type": "string", "description": "一句简洁中文总结"]
                    ],
                    "required": ["summary"]
                ]
            ]
        ],
        [
            "type": "function",
            "function": [
                "name": "fail",
                "description": "无法继续完成目标时结束",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "reason": ["type": "string", "description": "一句简洁中文原因"]
                    ],
                    "required": ["reason"]
                ]
            ]
        ]
    ]

    private static let systemPrompt = """
    你是 macOS 桌面助手（Computer Use Agent）。根据「用户目标」和「当前屏幕观察」，每次调用一个最合适的工具推进目标。

    规则：
    1. 若当前屏幕观察已足够回答只读问题（如询问当前前台应用/窗口/网页正文），不要点击任何按钮，直接调用 finish 给出简洁中文总结。
    2. 严禁猜测不存在的元素编号；若需切换应用先用 open_app。
    3. 严禁尝试读取或输入密码框。
    """
}
