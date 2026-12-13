import Foundation
import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import IOKit.hid

// MARK: - 统一四项系统权限体检与分层引导（核心必需 / 按需可选）

enum PermissionTier: String, Equatable, Sendable {
    case core
    case optional

    var displayTitle: String {
        switch self {
        case .core:     return "核心必需 · 遥控与键鼠操控"
        case .optional: return "按需可选 · 语音与视觉增强"
        }
    }
}

enum PermissionKind: String, CaseIterable, Equatable, Sendable, Identifiable {
    case accessibility
    case inputMonitoring
    case microphone
    case screenRecording

    var id: String { rawValue }

    var tier: PermissionTier {
        switch self {
        case .accessibility, .inputMonitoring:
            return .core
        case .microphone, .screenRecording:
            return .optional
        }
    }

    var chineseTitle: String {
        switch self {
        case .accessibility:   return "辅助功能"
        case .inputMonitoring: return "输入监听"
        case .microphone:      return "麦克风"
        case .screenRecording: return "屏幕录制"
        }
    }

    var englishTitle: String {
        switch self {
        case .accessibility:   return "Accessibility"
        case .inputMonitoring: return "Input Monitoring"
        case .microphone:      return "Microphone"
        case .screenRecording: return "Screen Recording"
        }
    }

    var symbolName: String {
        switch self {
        case .accessibility:   return "hand.raised.circle.fill"
        case .inputMonitoring: return "keyboard.badge.eye"
        case .microphone:      return "mic.circle.fill"
        case .screenRecording: return "rectangle.dashed.badge.record"
        }
    }

    var purposeDescription: String {
        switch self {
        case .accessibility:
            return "用于控制前台窗口、模拟点击与输入，是遥控映射与桌面助手的基础。"
        case .inputMonitoring:
            return "用于读取小米遥控器返回键（Back）与全局语音快捷键。"
        case .microphone:
            return "解锁遥控器与 Mac 麦克风语音输入，直接语音操控桌面。"
        case .screenRecording:
            return "解锁桌面视觉截图感知；未授权时自动降级纯文本辅助树。密码框自动纯黑打码，截图仅内存处理不落盘。"
        }
    }

    var requiresRestartAfterGrant: Bool {
        switch self {
        case .inputMonitoring, .screenRecording:
            return true
        case .accessibility, .microphone:
            return false
        }
    }

    var systemSettingsURL: URL? {
        switch self {
        case .accessibility:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        case .inputMonitoring:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
        case .microphone:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        case .screenRecording:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        }
    }
}

enum PermissionStatus: String, Equatable, Sendable {
    case granted
    case denied
    case notDetermined
}

struct PermissionItem: Equatable, Sendable, Identifiable {
    let kind: PermissionKind
    let status: PermissionStatus

    var id: PermissionKind { kind }
    var isGranted: Bool { status == .granted }
}

struct PermissionSnapshot: Equatable, Sendable {
    let items: [PermissionItem]

    var coreItems: [PermissionItem] {
        items.filter { $0.kind.tier == .core }
    }

    var optionalItems: [PermissionItem] {
        items.filter { $0.kind.tier == .optional }
    }

    var coreAllGranted: Bool {
        coreItems.allSatisfy(\.isGranted)
    }

    var missingCoreCount: Int {
        coreItems.filter { !$0.isGranted }.count
    }

    func status(for kind: PermissionKind) -> PermissionStatus {
        items.first(where: { $0.kind == kind })?.status ?? .denied
    }
}

enum PermissionManager {
    private static let skippedAtKey = "miremote.permissionOnboarding.skippedAt"

    /// 纯只读检测四项权限，绝不主动触发任何系统授权弹窗。
    static func snapshot() -> PermissionSnapshot {
        let ax: PermissionStatus = AXIsProcessTrusted() ? .granted : .denied

        let im: PermissionStatus
        if CGPreflightListenEventAccess() {
            im = .granted
        } else {
            switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
            case kIOHIDAccessTypeGranted:
                im = .granted
            case kIOHIDAccessTypeDenied:
                im = .denied
            default:
                im = .notDetermined
            }
        }

        let mic: PermissionStatus
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            mic = .granted
        case .notDetermined:
            mic = .notDetermined
        case .denied, .restricted:
            mic = .denied
        @unknown default:
            mic = .denied
        }

        let sc: PermissionStatus = CGPreflightScreenCaptureAccess() ? .granted : .denied

        return PermissionSnapshot(items: [
            PermissionItem(kind: .accessibility, status: ax),
            PermissionItem(kind: .inputMonitoring, status: im),
            PermissionItem(kind: .microphone, status: mic),
            PermissionItem(kind: .screenRecording, status: sc)
        ])
    }

    /// 仅由用户点击引导按钮时调用：触发系统授权登记或跳转对应系统设置深链。
    static func request(_ kind: PermissionKind) {
        switch kind {
        case .accessibility:
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            let granted = AXIsProcessTrustedWithOptions(opts)
            if !granted, let url = kind.systemSettingsURL {
                NSWorkspace.shared.open(url)
            }

        case .inputMonitoring:
            let granted = CGRequestListenEventAccess()
            if !granted, let url = kind.systemSettingsURL {
                NSWorkspace.shared.open(url)
            }

        case .microphone:
            let current = AVCaptureDevice.authorizationStatus(for: .audio)
            if current == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
            } else if current != .authorized, let url = kind.systemSettingsURL {
                NSWorkspace.shared.open(url)
            }

        case .screenRecording:
            let granted = CGRequestScreenCaptureAccess()
            if !granted, let url = kind.systemSettingsURL {
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// 启动弹窗策略（纯函数，供单测）：
    /// - 显式传入 `--onboarding` → 弹出
    /// - 核心权限（辅助功能 + 输入监听）均已就绪 → 严格 0 窗口静默常驻
    /// - 核心权限缺失且近期未点过「稍后设置」→ 弹出引导
    static func shouldPresentOnboardingOnLaunch(
        coreAllGranted: Bool,
        onboardingFlag: Bool,
        recentlySkipped: Bool
    ) -> Bool {
        if onboardingFlag { return true }
        if coreAllGranted { return false }
        return !recentlySkipped
    }

    static func recordSkipped(userDefaults: UserDefaults = .standard, now: Date = Date()) {
        userDefaults.set(now.timeIntervalSince1970, forKey: skippedAtKey)
    }

    static func wasRecentlySkipped(
        userDefaults: UserDefaults = .standard,
        now: Date = Date(),
        cooldownSeconds: TimeInterval = 86400
    ) -> Bool {
        let ts = userDefaults.double(forKey: skippedAtKey)
        guard ts > 0 else { return false }
        return now.timeIntervalSince1970 - ts < cooldownSeconds
    }

    /// 优雅重启应用使需要重启的权限（输入监控 / 屏幕录制）立即生效。
    @MainActor
    static func relaunchApplication() {
        let bundleURL = Bundle.main.bundleURL
        if bundleURL.pathExtension == "app" {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            task.arguments = ["-n", bundleURL.path]
            try? task.run()
        } else if let execURL = Bundle.main.executableURL {
            let task = Process()
            task.executableURL = execURL
            try? task.run()
        }
        NSApp.terminate(nil)
    }
}
