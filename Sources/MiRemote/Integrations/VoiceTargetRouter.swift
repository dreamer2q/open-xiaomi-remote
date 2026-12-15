import Foundation

/// 语音闭环五大发送出口：Friday 总控、数字分身（均经 SSH 直通 T3 线程）、桌面助手（CUA）、自定义 AI Webhook、当前窗口。
enum VoiceTarget: String, CaseIterable, Equatable, Sendable {
    case friday
    case twin
    case desktopAgent
    case customWebhook
    case window

    var displayName: String {
        switch self {
        case .friday:        return "Friday 总控"
        case .twin:          return "数字分身"
        case .desktopAgent:  return "桌面助手"
        case .customWebhook: return "自定义 Webhook"
        case .window:        return "当前窗口"
        }
    }

    /// 顶部目标栏单行胶囊短标签。
    var chipName: String {
        switch self {
        case .friday:        return "Friday"
        case .twin:          return "数字分身"
        case .desktopAgent:  return "桌面助手"
        case .customWebhook: return "Webhook"
        case .window:        return "当前窗口"
        }
    }

    /// 顶部目标栏可见目标：自定义 Webhook 未启用时不显示，◀▶ 切换也随之跳过。
    static func visibleTargets(webhookEnabled: Bool) -> [VoiceTarget] {
        allCases.filter { $0 != .customWebhook || webhookEnabled }
    }

    /// 是否走 TwinBridge（SSH → 已配置主机的 `t3-user-send`）直通 T3 线程。
    var isTwinBridgeTarget: Bool { self == .friday || self == .twin }

    var isAgentTarget: Bool { self != .window }

    /// 在可见目标列表内循环（列表含自身；降级为整体循环）。
    func stepped(by delta: Int, within cycle: [VoiceTarget]) -> VoiceTarget {
        let step = delta >= 0 ? 1 : -1
        guard cycle.count > 1 else { return step > 0 ? next() : previous() }
        guard let idx = cycle.firstIndex(of: self) else {
            return step > 0 ? cycle[0] : cycle[cycle.count - 1]
        }
        return cycle[(idx + step + cycle.count) % cycle.count]
    }

    func next() -> VoiceTarget {
        switch self {
        case .friday:        return .twin
        case .twin:          return .desktopAgent
        case .desktopAgent:  return .customWebhook
        case .customWebhook: return .window
        case .window:        return .friday
        }
    }

    func previous() -> VoiceTarget {
        switch self {
        case .friday:        return .window
        case .twin:          return .friday
        case .desktopAgent:  return .twin
        case .customWebhook: return .desktopAgent
        case .window:        return .customWebhook
        }
    }
}

/// 口头前缀识别结果：target 非 nil 表示命中了显式口头前缀并已剥离。
struct VoicePrefixResult: Equatable, Sendable {
    let target: VoiceTarget?
    let body: String
}

/// 语音出口路由器：
///   - 「桌面助手 / 助手 / agent，」→ 高亮桌面助手并剥离前缀；
///   - 「问分身 / 分身，」→ 高亮数字分身并剥离前缀；
///   - 「问星期五 / 星期五 / Friday，」→ 高亮 Friday 总控并剥离前缀；
///   - 「webhook，」→ 高亮自定义 Webhook 并剥离前缀；
///   - 「输入 / 打字，」→ 高亮当前窗口并剥离前缀；
///   - 其余非空文本 → 保留当前默认目标，停在草稿等 OK 确认。
enum VoiceRouteResolver {
    private static let desktopAgentPrefixes = [
        "桌面助手，", "桌面助手,", "桌面助手：", "桌面助手:", "桌面助手 ", "桌面助手",
        "助手，", "助手,", "助手：", "助手:", "助手 ", "助手",
        "agent,", "agent:", "agent ",
    ]
    private static let twinPrefixes = [
        "问分身，", "问分身,", "问分身：", "问分身:", "问分身 ", "问分身",
        "分身，", "分身,", "分身：", "分身:", "分身 ",
    ]
    private static let fridayPrefixes = [
        "问星期五，", "问星期五,", "问星期五：", "问星期五:", "问星期五 ", "问星期五",
        "星期五，", "星期五,", "星期五：", "星期五:", "星期五 ",
        "friday，", "friday,", "friday：", "friday:", "friday ",
    ]
    private static let webhookPrefixes = [
        "webhook，", "webhook,", "webhook：", "webhook:", "webhook ",
    ]
    private static let windowPrefixes = [
        "输入，", "输入,", "输入：", "输入:", "输入 ",
        "打字，", "打字,", "打字：", "打字:", "打字 ",
    ]

    private static let trimChars = CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: "，,：:。"))

    static func parseSpokenPrefix(_ text: String) -> VoicePrefixResult? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let body = stripPrefix(trimmed, from: desktopAgentPrefixes, caseInsensitive: true) {
            return body.isEmpty ? nil : VoicePrefixResult(target: .desktopAgent, body: body)
        }
        if let body = stripPrefix(trimmed, from: twinPrefixes, caseInsensitive: false) {
            return body.isEmpty ? nil : VoicePrefixResult(target: .twin, body: body)
        }
        if let body = stripPrefix(trimmed, from: fridayPrefixes, caseInsensitive: true) {
            return body.isEmpty ? nil : VoicePrefixResult(target: .friday, body: body)
        }
        if let body = stripPrefix(trimmed, from: webhookPrefixes, caseInsensitive: true) {
            return body.isEmpty ? nil : VoicePrefixResult(target: .customWebhook, body: body)
        }
        if let body = stripPrefix(trimmed, from: windowPrefixes, caseInsensitive: false) {
            return body.isEmpty ? nil : VoicePrefixResult(target: .window, body: body)
        }
        return VoicePrefixResult(target: nil, body: trimmed)
    }

    private static func stripPrefix(_ text: String, from prefixes: [String], caseInsensitive: Bool) -> String? {
        let cmp = caseInsensitive ? text.lowercased() : text
        for prefix in prefixes {
            if cmp.hasPrefix(prefix) {
                return String(text.dropFirst(prefix.count)).trimmingCharacters(in: trimChars)
            }
        }
        return nil
    }
}

/// 通用自定义 AI Webhook 配置（默认关闭，用户按需配置 URL + Bearer Token）。
struct CustomWebhookConfig: Sendable, Equatable {
    static let defaultEndpoint = "https://api.example.com/v1/agent/message"
    static let defaultTokenPath = "~/.config/open-xiaomi-remote/webhook.token"

    var enabled: Bool = false
    var endpoint: String = defaultEndpoint
    var tokenPath: String = defaultTokenPath
    var timeoutSeconds: TimeInterval = 15.0

    static func from(settings: MappingConfig.Settings?) -> CustomWebhookConfig {
        let wh = settings?.customWebhook
        let ep = wh?.endpoint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tp = wh?.tokenPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let timeout = wh?.timeoutSeconds
        return CustomWebhookConfig(
            enabled: wh?.enabled ?? false,
            endpoint: (ep?.isEmpty == false) ? ep! : defaultEndpoint,
            tokenPath: (tp?.isEmpty == false) ? tp! : defaultTokenPath,
            timeoutSeconds: (timeout != nil && timeout! > 0) ? timeout! : 15.0
        )
    }
}

/// 语音闭环运行配置。
struct VoiceLoopSettings: Sendable, Equatable {
    var confirmBeforeSend: Bool = true
    var defaultTarget: VoiceTarget = .friday
    var windowAutoReturn: Bool = true
    var waitForReply: Bool = false
    var customWebhook: CustomWebhookConfig = CustomWebhookConfig()
    var friday: TwinConfig = TwinConfig.fridayConfig(from: nil)
    var twin: TwinConfig = TwinConfig.twinConfig(from: nil)

    func config(for target: VoiceTarget) -> TwinConfig {
        target == .twin ? twin : friday
    }

    static func from(settings: MappingConfig.Settings?) -> VoiceLoopSettings {
        let target = settings?.defaultVoiceTarget.flatMap { VoiceTarget(rawValue: $0) } ?? .friday
        return VoiceLoopSettings(
            confirmBeforeSend: settings?.voiceConfirmBeforeSend ?? true,
            defaultTarget: target,
            windowAutoReturn: settings?.windowAutoReturn ?? true,
            waitForReply: settings?.voiceWaitForReply ?? false,
            customWebhook: CustomWebhookConfig.from(settings: settings),
            friday: TwinConfig.fridayConfig(from: settings),
            twin: TwinConfig.twinConfig(from: settings)
        )
    }
}

struct WebhookSendResult: Equatable, Sendable {
    let ok: Bool
    let replyText: String?
    let errorMessage: String?
    let dryRun: Bool
}

/// 通用自定义 AI Webhook 发送桥（支持 Bearer Token，仅允许 http/https）。
enum CustomWebhookBridge {
    static func validateEndpoint(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else {
            return nil
        }
        return url
    }

    static func loadToken(from path: String) -> String? {
        let expanded = (path as NSString).expandingTildeInPath
        guard let raw = try? String(contentsOfFile: expanded, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func parseReplyText(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        for key in ["reply", "text", "message", "output"] {
            if let s = obj[key] as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return t }
            }
        }
        return nil
    }

    static func send(text: String,
                     config: CustomWebhookConfig,
                     dryRun: Bool = false,
                     completion: @escaping @Sendable (WebhookSendResult) -> Void) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            completion(WebhookSendResult(ok: false, replyText: nil, errorMessage: "发送内容为空", dryRun: dryRun))
            return
        }
        guard config.enabled else {
            completion(WebhookSendResult(ok: false, replyText: nil, errorMessage: "自定义 Webhook 未启用", dryRun: dryRun))
            return
        }
        guard let url = validateEndpoint(config.endpoint) else {
            completion(WebhookSendResult(ok: false, replyText: nil, errorMessage: "Webhook URL 无效（仅支持 http/https）", dryRun: dryRun))
            return
        }
        if dryRun {
            completion(WebhookSendResult(ok: true, replyText: nil, errorMessage: nil, dryRun: true))
            return
        }

        let payload: [String: Any] = [
            "text": trimmed,
            "source": "open-xiaomi-remote",
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            completion(WebhookSendResult(ok: false, replyText: nil, errorMessage: "JSON 序列化失败", dryRun: false))
            return
        }

        var req = URLRequest(url: url, timeoutInterval: config.timeoutSeconds)
        req.httpMethod = "POST"
        req.httpBody = bodyData
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = loadToken(from: config.tokenPath) {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        URLSession.shared.dataTask(with: req) { data, resp, error in
            if let error {
                completion(WebhookSendResult(ok: false, replyText: nil, errorMessage: error.localizedDescription, dryRun: false))
                return
            }
            guard let http = resp as? HTTPURLResponse else {
                completion(WebhookSendResult(ok: false, replyText: nil, errorMessage: "无效响应", dryRun: false))
                return
            }
            guard (200...299).contains(http.statusCode) else {
                completion(WebhookSendResult(ok: false, replyText: nil, errorMessage: "HTTP \(http.statusCode)", dryRun: false))
                return
            }
            let reply = data.flatMap { parseReplyText(from: $0) }
            completion(WebhookSendResult(ok: true, replyText: reply, errorMessage: nil, dryRun: false))
        }.resume()
    }
}
