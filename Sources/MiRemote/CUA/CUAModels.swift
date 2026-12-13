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
    let focused: Bool
    let frame: CGRect?

    init(
        id: String,
        role: String,
        title: String,
        description: String,
        value: String,
        centerX: Double,
        centerY: Double,
        enabled: Bool,
        isSecure: Bool,
        focused: Bool = false,
        frame: CGRect? = nil
    ) {
        self.id = id
        self.role = role
        self.title = title
        self.description = description
        self.value = value
        self.centerX = centerX
        self.centerY = centerY
        self.enabled = enabled
        self.isSecure = isSecure
        self.focused = focused
        self.frame = frame
    }

    func toJSONObject() -> [String: Any] {
        [
            "id": id,
            "role": role,
            "title": title,
            "description": description,
            "value": isSecure ? "<REDACTED>" : value,
            "center": ["x": Int(centerX.rounded()), "y": Int(centerY.rounded())],
            "enabled": enabled,
            "isSecure": isSecure,
            "focused": focused
        ]
    }
}

struct ScreenshotCoordinateSpace: Equatable, Sendable {
    let originX: Double
    let originY: Double
    let logicalWidth: Double
    let logicalHeight: Double
    let imageWidth: Int
    let imageHeight: Int
    /// 后台按窗截图时锚定的目标进程与窗口号（前台截图保持 nil）。
    let targetPid: Int32?
    let windowId: UInt32?

    init(
        originX: Double,
        originY: Double,
        logicalWidth: Double,
        logicalHeight: Double,
        imageWidth: Int,
        imageHeight: Int,
        targetPid: Int32? = nil,
        windowId: UInt32? = nil
    ) {
        self.originX = originX
        self.originY = originY
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.targetPid = targetPid
        self.windowId = windowId
    }

    /// 将截图画布像素坐标映射回 macOS 全局屏幕逻辑坐标（消除 Retina 缩放与多屏负坐标偏移）。
    func toScreenPoint(imageX: Double, imageY: Double) -> CGPoint {
        guard imageWidth > 0, imageHeight > 0, logicalWidth > 0, logicalHeight > 0 else {
            return CGPoint(x: originX + imageX, y: originY + imageY)
        }
        let sx = originX + (imageX / Double(imageWidth)) * logicalWidth
        let sy = originY + (imageY / Double(imageHeight)) * logicalHeight
        return CGPoint(x: sx, y: sy)
    }

    /// 将全局屏幕逻辑矩形映射到截图画布像素矩形（原点左上）。
    func toImageRect(_ logicalRect: CGRect) -> CGRect {
        guard imageWidth > 0, imageHeight > 0, logicalWidth > 0, logicalHeight > 0 else {
            return logicalRect
        }
        let scaleX = Double(imageWidth) / logicalWidth
        let scaleY = Double(imageHeight) / logicalHeight
        return CGRect(
            x: (Double(logicalRect.origin.x) - originX) * scaleX,
            y: (Double(logicalRect.origin.y) - originY) * scaleY,
            width: Double(logicalRect.size.width) * scaleX,
            height: Double(logicalRect.size.height) * scaleY
        )
    }
}

/// 屏幕上的常规应用窗口（后台按窗观察/操作的定位依据）。
struct DesktopWindowInfo: Equatable, Sendable {
    let windowId: UInt32
    let pid: Int32
    let app: String
    let bundleId: String
    let title: String
    let frame: CGRect
    let isFrontmost: Bool
    let onScreen: Bool

    func toJSONObject() -> [String: Any] {
        [
            "window_id": windowId,
            "pid": pid,
            "app": app,
            "bundle_id": bundleId,
            "title": title,
            "frame": [
                "x": Int(frame.origin.x.rounded()),
                "y": Int(frame.origin.y.rounded()),
                "w": Int(frame.size.width.rounded()),
                "h": Int(frame.size.height.rounded())
            ],
            "is_frontmost": isFrontmost,
            "on_screen": onScreen
        ]
    }
}

/// 原子动作的执行模式：background 走 postToPid / AX 直写，绝不抢键鼠与前台。
enum ActionMode: String, Equatable, Sendable {
    case background
    case foreground
}

/// 后台目标绑定（由 MCP 的 app / window_id / mode 参数解析而来）。
struct ActionTarget: Equatable, Sendable {
    var app: String?
    var windowId: UInt32?
    var pid: Int32?
    var mode: ActionMode?
    var windowFrame: CGRect?

    var hasWindowBinding: Bool {
        pid != nil || windowId != nil || (app?.isEmpty == false)
    }

    /// 未显式指定 mode 时：已解析出目标 pid 或观察来自后台窗口 → background，否则保持前台。
    func resolvedMode(observation: DesktopObservation) -> ActionMode {
        if let mode { return mode }
        if observation.coordinateSpace?.targetPid != nil { return .background }
        if pid != nil { return .background }
        return .foreground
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
    let screenshotJPEGData: Data?
    let coordinateSpace: ScreenshotCoordinateSpace?
    let visionPromptContext: String?
    /// 后台观察的目标应用/窗口；前台观察为 nil。
    let targetApp: VisibleAppInfo?
    let targetWindow: DesktopWindowInfo?

    init(
        timestamp: Date,
        frontmostApp: VisibleAppInfo?,
        windowTitle: String,
        windowFrame: CGRect?,
        visibleApps: [VisibleAppInfo],
        elements: [DesktopElement],
        axAuthorized: Bool,
        promptContext: String,
        screenshotJPEGData: Data? = nil,
        coordinateSpace: ScreenshotCoordinateSpace? = nil,
        visionPromptContext: String? = nil,
        targetApp: VisibleAppInfo? = nil,
        targetWindow: DesktopWindowInfo? = nil
    ) {
        self.timestamp = timestamp
        self.frontmostApp = frontmostApp
        self.windowTitle = windowTitle
        self.windowFrame = windowFrame
        self.visibleApps = visibleApps
        self.elements = elements
        self.axAuthorized = axAuthorized
        self.promptContext = promptContext
        self.screenshotJPEGData = screenshotJPEGData
        self.coordinateSpace = coordinateSpace
        self.visionPromptContext = visionPromptContext
        self.targetApp = targetApp
        self.targetWindow = targetWindow
    }

    func element(byId id: String) -> DesktopElement? {
        elements.first { $0.id == id }
    }

    func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = [
            "timestamp": ISO8601DateFormatter().string(from: timestamp),
            "axAuthorized": axAuthorized,
            "windowTitle": windowTitle,
            "visibleApps": visibleApps.map { $0.toJSONObject() },
            "elements": elements.map { $0.toJSONObject() },
            "visionUsed": screenshotJPEGData != nil,
            "screenshotBytes": screenshotJPEGData?.count ?? 0
        ]
        if let frontmostApp {
            obj["frontmostApp"] = frontmostApp.toJSONObject()
        }
        if let targetApp {
            obj["targetApp"] = targetApp.toJSONObject()
        }
        if let targetWindow {
            obj["targetWindow"] = targetWindow.toJSONObject()
        }
        if let windowFrame {
            obj["windowFrame"] = [
                "x": Int(windowFrame.origin.x.rounded()),
                "y": Int(windowFrame.origin.y.rounded()),
                "w": Int(windowFrame.size.width.rounded()),
                "h": Int(windowFrame.size.height.rounded())
            ]
        }
        if let space = coordinateSpace {
            var sizeInfo: [String: Any] = ["w": space.imageWidth, "h": space.imageHeight]
            if let targetPid = space.targetPid { sizeInfo["targetPid"] = targetPid }
            if let windowId = space.windowId { sizeInfo["windowId"] = windowId }
            obj["screenshotSize"] = sizeInfo
        }
        return obj
    }
}

// MARK: - CUA Actions

enum CUAAction: Equatable, Sendable {
    case openApp(name: String)
    case openURL(url: String)
    case clickElement(id: String)
    case clickPoint(x: Double, y: Double, clicks: Int, button: String = "left")
    case typeText(text: String, submit: Bool, elementId: String? = nil, x: Double? = nil, y: Double? = nil)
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
        case .clickPoint(let x, let y, _, let button):
            return button == "right" ? "右键 (\(Int(x)),\(Int(y)))" : "点击 (\(Int(x)),\(Int(y)))"
        case .typeText(let text, _, let elementId, let x, let y):
            if let elementId {
                return "在 \(elementId) 输入 \(String(text.prefix(16)))"
            }
            if let x, let y {
                return "在 (\(Int(x)),\(Int(y))) 输入 \(String(text.prefix(16)))"
            }
            return "输入 \(String(text.prefix(16)))"
        case .pressHotkey(let keys):      return "快捷键 \(keys)"
        case .scroll:                     return "滚动页面"
        case .wait(let ms):               return "等待 \(ms)ms"
        case .askConfirm(let reason):     return "确认 \(reason)"
        case .finish(let summary):        return summary
        case .fail(let reason):           return reason
        }
    }

    /// 脱敏操作目标摘要（用于审计日志，严禁包含 type_text 明文与 URL 查询参数）。
    var sanitizedTarget: String? {
        switch self {
        case .openApp(let name):
            return "app:\(name)"
        case .openURL(let urlStr):
            let host = URL(string: urlStr.trimmingCharacters(in: .whitespacesAndNewlines))?.host ?? "link"
            return "url:\(host)"
        case .clickElement(let id):
            return id
        case .clickPoint(let x, let y, _, let button):
            return button == "right" ? "right(\(Int(x.rounded())),\(Int(y.rounded())))" : "(\(Int(x.rounded())),\(Int(y.rounded())))"
        case .typeText(let text, let submit, let elementId, let x, let y):
            if let elementId {
                return "text(target=\(elementId),len=\(text.count),submit=\(submit))"
            }
            if let x, let y {
                return "text(target=(\(Int(x.rounded())),\(Int(y.rounded()))),len=\(text.count),submit=\(submit))"
            }
            return "text(len=\(text.count),submit=\(submit))"
        case .pressHotkey(let keys):
            return "hotkey:\(keys)"
        case .scroll(let dx, let dy):
            return "scroll(\(Int(dx.rounded())),\(Int(dy.rounded())))"
        case .wait(let ms):
            return "wait:\(ms)ms"
        case .askConfirm:
            return "confirm"
        case .finish, .fail:
            return nil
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
    static let defaultModel = "claude"
    static let defaultMaxTurns = 30
    static let defaultTimeoutSeconds: TimeInterval = 600.0
    static let maxTurnsRange = 1...100
    static let timeoutSecondsRange: ClosedRange<TimeInterval> = 5.0...3600.0

    var enabled: Bool = true
    var externalAgentCommand: String = ""
    var externalAgentArgs: [String] = []
    var externalAgentModel: String = ""
    var maxTurns: Int = defaultMaxTurns
    var timeoutSeconds: TimeInterval = defaultTimeoutSeconds

    var model: String {
        externalAgentModel.isEmpty ? Self.defaultModel : externalAgentModel
    }

    static func from(settings: MappingConfig.Settings?) -> DesktopAgentConfig {
        let cfg = settings?.desktopAgent
        let cmd = cfg?.externalAgentCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let args = (cfg?.externalAgentArgs ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let extModel = cfg?.externalAgentModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let rawTurns = cfg?.maxTurns ?? cfg?.maxSteps
        let resolvedMaxTurns: Int
        if let turns = rawTurns, turns > 0 {
            resolvedMaxTurns = min(max(turns, maxTurnsRange.lowerBound), maxTurnsRange.upperBound)
        } else {
            resolvedMaxTurns = defaultMaxTurns
        }

        let resolvedTimeout: TimeInterval
        if let timeout = cfg?.timeoutSeconds, timeout > 0 {
            resolvedTimeout = min(max(timeout, timeoutSecondsRange.lowerBound), timeoutSecondsRange.upperBound)
        } else {
            resolvedTimeout = defaultTimeoutSeconds
        }

        return DesktopAgentConfig(
            enabled: cfg?.enabled ?? true,
            externalAgentCommand: cmd,
            externalAgentArgs: args,
            externalAgentModel: extModel,
            maxTurns: resolvedMaxTurns,
            timeoutSeconds: resolvedTimeout
        )
    }
}

struct CUAStepRecord: Equatable, Sendable {
    let step: Int
    let action: String
    let target: String?
    let safetyTier: SafetyTier
    let ok: Bool
    let durationMs: Int
    let visionUsed: Bool
    let screenshotBytes: Int

    init(
        step: Int,
        action: String,
        target: String? = nil,
        safetyTier: SafetyTier,
        ok: Bool,
        durationMs: Int,
        visionUsed: Bool = false,
        screenshotBytes: Int = 0
    ) {
        self.step = step
        self.action = action
        self.target = target
        self.safetyTier = safetyTier
        self.ok = ok
        self.durationMs = durationMs
        self.visionUsed = visionUsed
        self.screenshotBytes = screenshotBytes
    }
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
