import Foundation
import CoreGraphics
import ApplicationServices

// MARK: - Desktop Observation Models

struct VisibleAppInfo: Equatable, Sendable {
    let name: String
    let bundleId: String
    let pid: Int32

    func toJSONObject() -> [String: Any] {
        [
            "name": name,
            "bundleId": bundleId,
            "pid": pid
        ]
    }
}

struct DesktopElement: Equatable, Sendable {
    let id: String
    let role: String
    let title: String
    let description: String
    let value: String
    let centerX: Double
    let centerY: Double
    let enabled: Bool
    let isSecure: Bool

    func toJSONObject() -> [String: Any] {
        [
            "id": id,
            "role": role,
            "title": title,
            "description": description,
            "value": isSecure ? "<REDACTED>" : value,
            "center": ["x": Int(centerX.rounded()), "y": Int(centerY.rounded())],
            "enabled": enabled,
            "isSecure": isSecure
        ]
    }
}

struct DesktopObservation: Equatable, Sendable {
    let timestamp: Date
    let frontmostApp: VisibleAppInfo?
    let windowTitle: String
    let windowFrame: CGRect?
    let visibleApps: [VisibleAppInfo]
    let elements: [DesktopElement]
    let axAuthorized: Bool
    let promptContext: String

    func element(byId id: String) -> DesktopElement? {
        elements.first { $0.id == id }
    }

    func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = [
            "timestamp": ISO8601DateFormatter().string(from: timestamp),
            "axAuthorized": axAuthorized,
            "windowTitle": windowTitle,
            "visibleApps": visibleApps.map { $0.toJSONObject() },
            "elements": elements.map { $0.toJSONObject() }
        ]
        if let frontmostApp {
            obj["frontmostApp"] = frontmostApp.toJSONObject()
        }
        if let windowFrame {
            obj["windowFrame"] = [
                "x": Int(windowFrame.origin.x.rounded()),
                "y": Int(windowFrame.origin.y.rounded()),
                "w": Int(windowFrame.size.width.rounded()),
                "h": Int(windowFrame.size.height.rounded())
            ]
        }
        return obj
    }
}

// MARK: - CUA Actions

enum CUAAction: Equatable, Sendable {
    case openApp(name: String)
    case openURL(url: String)
    case clickElement(id: String)
    case clickPoint(x: Double, y: Double, clicks: Int)
    case typeText(text: String, submit: Bool)
    case pressHotkey(keys: String)
    case scroll(dx: Double, dy: Double)
    case wait(ms: Int)
    case askConfirm(reason: String)
    case finish(summary: String)
    case fail(reason: String)

    var name: String {
        switch self {
        case .openApp:      return "open_app"
        case .openURL:      return "open_url"
        case .clickElement: return "click_element"
        case .clickPoint:   return "click_point"
        case .typeText:     return "type_text"
        case .pressHotkey:  return "press_hotkey"
        case .scroll:       return "scroll"
        case .wait:         return "wait"
        case .askConfirm:   return "ask_confirm"
        case .finish:       return "finish"
        case .fail:         return "fail"
        }
    }

    var shortDisplay: String {
        switch self {
        case .openApp(let name):          return "打开 \(name)"
        case .openURL(let url):           return "打开网页 \(url)"
        case .clickElement(let id):       return "点击 \(id)"
        case .clickPoint(let x, let y, _): return "点击 (\(Int(x)),\(Int(y)))"
        case .typeText(let text, _):      return "输入 \(String(text.prefix(16)))"
        case .pressHotkey(let keys):      return "快捷键 \(keys)"
        case .scroll:                     return "滚动页面"
        case .wait(let ms):               return "等待 \(ms)ms"
        case .askConfirm(let reason):     return "确认 \(reason)"
        case .finish(let summary):        return summary
        case .fail(let reason):           return reason
        }
    }

    var isTerminal: Bool {
        switch self {
        case .finish, .fail: return true
        default: return false
        }
    }
}

struct CUAActionResult: Equatable, Sendable {
    let ok: Bool
    let message: String

    static func success(_ message: String = "ok") -> CUAActionResult {
        CUAActionResult(ok: true, message: message)
    }

    static func failure(_ message: String) -> CUAActionResult {
        CUAActionResult(ok: false, message: message)
    }
}

// MARK: - Safety Guard Models

enum SafetyTier: String, Codable, Equatable, Sendable {
    case green
    case yellow
    case red
}

enum SafetyVerdict: Equatable, Sendable {
    case allow(reason: String)
    case confirm(reason: String)
    case deny(reason: String)

    var tier: SafetyTier {
        switch self {
        case .allow:   return .green
        case .confirm: return .yellow
        case .deny:    return .red
        }
    }
}

// MARK: - Config & Result Models

struct DesktopAgentConfig: Equatable, Sendable {
    static let defaultEndpoint = "https://api.example.com/v1/chat/completions"
    static let defaultModel = "gpt-4o-mini"
    static let defaultApiKeyPath = "~/.config/open-xiaomi-remote/cua-llm.token"
    static let defaultMaxSteps = 8
    static let defaultTimeoutSeconds: TimeInterval = 45.0

    var enabled: Bool = true
    var endpoint: String = defaultEndpoint
    var model: String = defaultModel
    var apiKeyPath: String = defaultApiKeyPath
    var maxSteps: Int = defaultMaxSteps
    var timeoutSeconds: TimeInterval = defaultTimeoutSeconds

    static func from(settings: MappingConfig.Settings?) -> DesktopAgentConfig {
        let cfg = settings?.desktopAgent
        let ep = cfg?.endpoint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mdl = cfg?.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyPath = cfg?.apiKeyPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let steps = cfg?.maxSteps
        let timeout = cfg?.timeoutSeconds
        return DesktopAgentConfig(
            enabled: cfg?.enabled ?? true,
            endpoint: (ep?.isEmpty == false) ? ep! : defaultEndpoint,
            model: (mdl?.isEmpty == false) ? mdl! : defaultModel,
            apiKeyPath: (keyPath?.isEmpty == false) ? keyPath! : defaultApiKeyPath,
            maxSteps: (steps != nil && steps! > 0) ? min(steps!, 20) : defaultMaxSteps,
            timeoutSeconds: (timeout != nil && timeout! > 0) ? timeout! : defaultTimeoutSeconds
        )
    }
}

struct CUAStepRecord: Equatable, Sendable {
    let step: Int
    let action: String
    let safetyTier: SafetyTier
    let ok: Bool
    let durationMs: Int
}

struct CUAExecutionResult: Equatable, Sendable {
    let ok: Bool
    let status: String // "finished", "failed", "cancelled", "denied", "timeout"
    let message: String
    let stepsCompleted: Int
    let model: String
    let totalDurationMs: Int
    let steps: [CUAStepRecord]
}

enum CUAProgressEvent: Equatable, Sendable {
    case started(prompt: String, maxSteps: Int)
    case step(current: Int, maxSteps: Int, description: String)
    case awaitingConfirm(reason: String)
    case finished(summary: String)
    case failed(reason: String)
    case cancelled(reason: String)
}
