import Foundation
import AppKit
import CoreGraphics

// MARK: - `--cua-only` 无头桌面通道
// 无遥控器的 Mac 上只暴露 cua.sock：不接管 HID / 蓝牙 / 语音 / 浮层 HUD，
// 因此也绝不触碰 hidutil 映射。黄灯动作无 HUD 可确认，按 Fail-Closed 直接拒绝。

final class CUAOnlyService: @unchecked Sendable {
    private let observer = DesktopObserver()
    private let executor = CUAExecutor()
    private let server: CUASocketServer
    let socketPath: String

    init(socketPath: String = CUASocketServer.defaultSocketPath()) {
        self.socketPath = socketPath
        self.server = CUASocketServer(path: socketPath)
    }

    /// 目标 socket 上已有存活监听者（例如现役 MiRemote.app）时返回 true；
    /// 启动前必须先探测，否则 bind 前的 unlink 会把现役通道的 socket 文件抢走。
    static func socketHasLiveListener(at path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let fits = withUnsafeMutableBytes(of: &addr.sun_path) { buf -> Bool in
            let bytes = Array(path.utf8)
            guard bytes.count < buf.count else { return false }
            buf.baseAddress!.copyMemory(from: bytes, byteCount: bytes.count)
            return true
        }
        guard fits else { return false }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        } == 0
    }

    func start() {
        server.log = { log("CUA \($0)") }
        server.onStatus = { [weak self] in
            let perms = PermissionManager.snapshot()
            let front = NSWorkspace.shared.frontmostApplication
            return [
                "ok": true,
                "running": false,
                "mode": "cua-only",
                "axAuthorized": perms.status(for: .accessibility) == .granted,
                "inputMonitoringAuthorized": perms.status(for: .inputMonitoring) == .granted,
                "microphoneAuthorized": perms.status(for: .microphone) == .granted,
                "screenCaptureAuthorized": perms.status(for: .screenRecording) == .granted,
                "frontmostApp": [
                    "name": front?.localizedName ?? "",
                    "bundleId": front?.bundleIdentifier ?? "",
                    "pid": front?.processIdentifier ?? 0
                ],
                "availableTools": [
                    "desktop_list_windows", "desktop_observe", "desktop_click", "desktop_type",
                    "desktop_hotkey", "desktop_scroll", "desktop_open_app", "desktop_wait", "desktop_status"
                ],
                "externalAgentCommand": "",
                "step": 0,
                "maxTurns": DesktopAgentConfig.defaultMaxTurns,
                "timeoutSeconds": 0,
                "statusText": self == nil ? "" : "cua-only 无头模式"
            ]
        }
        server.onRequestScreenRecording = {
            let granted = CGRequestScreenCaptureAccess()
            if !granted,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                DispatchQueue.main.async { NSWorkspace.shared.open(url) }
            }
            return [
                "ok": true,
                "screenCaptureAuthorized": granted,
                "openedSettings": !granted,
                "message": granted
                    ? "屏幕录制权限已授权"
                    : "已触发屏幕录制授权并打开系统设置（隐私与安全性 → 录屏与系统录音），请勾选本程序"
            ]
        }
        func response(_ obs: DesktopObservation, includeScreenshot: Bool) -> [String: Any] {
            let authorized = CGPreflightScreenCaptureAccess()
            var resp: [String: Any] = [
                "ok": true,
                "observation": obs.toJSONObject(),
                "promptContext": obs.visionPromptContext ?? obs.promptContext,
                "screenCaptureAuthorized": authorized
            ]
            if let jpeg = obs.screenshotJPEGData {
                resp["screenshotBase64"] = jpeg.base64EncodedString()
                resp["screenshotMimeType"] = "image/jpeg"
            } else if includeScreenshot && !authorized {
                resp["degradedReason"] = "未授权屏幕录制权限，已自动降级为纯 AX 文本感知"
            }
            return resp
        }
        server.onObserve = { [observer] includeScreenshot in
            response(observer.observe(includeScreenshot: includeScreenshot).0, includeScreenshot: includeScreenshot)
        }
        server.onObserveTarget = { [observer] app, windowId, includeScreenshot in
            response(observer.observe(app: app, windowId: windowId, includeScreenshot: includeScreenshot).0,
                     includeScreenshot: includeScreenshot)
        }
        server.onListWindows = { [observer] in
            let windows = observer.listWindows()
            return ["ok": true, "windows": windows.map { $0.toJSONObject() }, "count": windows.count]
        }
        server.onCancel = {}
        server.onRun = { _, completion in
            completion(CUAExecutionResult(
                ok: false, status: "failed",
                message: "cua-only 模式不含内置桌面助手，请通过 macos-desktop MCP 的原子工具操作",
                stepsCompleted: 0, model: DesktopAgentConfig.defaultModel, totalDurationMs: 0, steps: []))
        }
        server.onAct = { [executor] actionName, args, completion in
            // onConfirm 缺省 → 黄灯 Fail-Closed 拒绝，红灯本来就硬拒。
            executor.executeSingleAction(actionName: actionName, args: args, onConfirm: nil, completion: completion)
        }
        server.start()
        log("cua-only 已启动：socket=\(socketPath)（仅桌面通道，无按键/语音接管）")
    }

    func stop() {
        server.stop()
    }
}
