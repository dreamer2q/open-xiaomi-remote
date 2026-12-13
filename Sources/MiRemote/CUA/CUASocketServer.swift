import Foundation
import ApplicationServices

// MARK: - 本地 0600 Unix Domain Socket 服务端 & 客户端（供 CLI / 外部 Agent 复用）

final class CUASocketServer: @unchecked Sendable {
    /// 环境变量覆盖 socket 路径：仅给临时测试 / 多实例隔离用，未设置时与历史行为完全一致。
    static func defaultSocketPath() -> String {
        if let override = ProcessInfo.processInfo.environment["MIREMOTE_CUA_SOCKET"],
           !override.isEmpty {
            return (override as NSString).expandingTildeInPath
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MiRemote", isDirectory: true)
            .appendingPathComponent("cua.sock").path
    }

    private let path: String
    private let queue = DispatchQueue(label: "com.miremote.cua.socket", qos: .userInitiated)
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?

    var onStatus: (() -> [String: Any])?
    var onObserve: ((_ includeScreenshot: Bool) -> [String: Any])?
    /// 后台按窗观察：app / window_id 为可选绑定，二者均空时退回前台默认行为。
    var onObserveTarget: ((_ app: String?, _ windowId: UInt32?, _ includeScreenshot: Bool) -> [String: Any])?
    var onListWindows: (() -> [String: Any])?
    var onCancel: (() -> Void)?
    var onRun: ((_ prompt: String, _ completion: @escaping @Sendable (CUAExecutionResult) -> Void) -> Void)?
    var onAct: ((_ action: String, _ args: [String: Any], _ completion: @escaping @Sendable ([String: Any]) -> Void) -> Void)?
    var onRequestScreenRecording: (() -> [String: Any])?
    var log: ((String) -> Void)?

    init(path: String = CUASocketServer.defaultSocketPath()) {
        self.path = path
    }

    func start() {
        queue.sync { startLocked() }
    }

    func stop() {
        queue.sync { stopLocked() }
    }

    private func startLocked() {
        guard listenFD < 0 else { return }
        // 兜底：accept 与 setsockopt 之间对端已关闭的竞态仍可能触发 SIGPIPE，进程级忽略。
        signal(SIGPIPE, SIG_IGN)
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            log?("CUA socket 创建失败: errno=\(errno)")
            return
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let fits = withUnsafeMutableBytes(of: &addr.sun_path) { buf -> Bool in
            let bytes = Array(path.utf8)
            guard bytes.count < buf.count else { return false }
            buf.baseAddress!.copyMemory(from: bytes, byteCount: bytes.count)
            return true
        }
        guard fits else {
            close(fd)
            log?("CUA socket 路径过长")
            return
        }

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        } == 0
        guard bound else {
            close(fd)
            log?("CUA socket bind 失败: errno=\(errno)")
            return
        }

        chmod(path, 0o600)

        guard listen(fd, 8) == 0 else {
            close(fd)
            unlink(path)
            log?("CUA socket listen 失败: errno=\(errno)")
            return
        }

        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPending()
        }
        source.setCancelHandler {
            close(fd)
        }
        acceptSource = source
        source.resume()
    }

    private func stopLocked() {
        acceptSource?.cancel()
        acceptSource = nil
        listenFD = -1
        unlink(path)
    }

    private func acceptPending() {
        guard listenFD >= 0 else { return }
        while true {
            var addr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &len)
                }
            }
            if clientFD < 0 {
                break
            }
            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            // 客户端提前断开（如存活探测）时回写会触发 SIGPIPE 杀掉整个进程；
            // 对端一旦关闭 setsockopt 就会失败，所以必须在 accept 当下设置。
            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count < 64 * 1024 {
            let n = read(fd, &chunk, chunk.count)
            if n > 0 {
                buffer.append(contentsOf: chunk[0..<n])
                if buffer.contains(0x0A) { break }
            } else {
                break
            }
        }

        let line = String(data: buffer, encoding: .utf8)?
            .split(separator: "\n", maxSplits: 1)
            .first
            .map(String.init) ?? ""

        guard let lineData = line.data(using: .utf8),
              let req = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let cmd = req["cmd"] as? String else {
            sendJSON(["ok": false, "error": "非法 JSON 请求"], to: fd)
            close(fd)
            return
        }

        switch cmd {
        case "status":
            let payload = onStatus?() ?? [
                "ok": true,
                "running": false,
                "axAuthorized": AXIsProcessTrusted(),
                "screenCaptureAuthorized": CGPreflightScreenCaptureAccess()
            ]
            sendJSON(payload, to: fd)
            close(fd)

        case "request_screen_recording":
            let payload = onRequestScreenRecording?() ?? ["ok": false, "error": "录屏授权处理器未初始化"]
            sendJSON(payload, to: fd)
            close(fd)

        case "list_windows":
            let payload = onListWindows?() ?? ["ok": false, "error": "窗口枚举处理器未初始化"]
            sendJSON(payload, to: fd)
            close(fd)

        case "observe":
            let includeScreenshot = (req["include_screenshot"] as? Bool)
                ?? (req["includeScreenshot"] as? Bool)
                ?? true
            let rawApp = (req["app"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let app = rawApp?.isEmpty == false ? rawApp : nil
            let rawWindow = req["window_id"] ?? req["windowId"]
            let windowId: UInt32? = {
                if let n = rawWindow as? Int, n >= 0 { return UInt32(n) }
                if let n = rawWindow as? Double, n >= 0 { return UInt32(n) }
                if let s = rawWindow as? String, let n = Int(s), n >= 0 { return UInt32(n) }
                return nil
            }()
            var payload: [String: Any]?
            if app != nil || windowId != nil {
                payload = onObserveTarget?(app, windowId, includeScreenshot)
            }
            let response = payload ?? onObserve?(includeScreenshot) ?? ["ok": false, "error": "observer 不可用"]
            sendJSON(response, to: fd)
            close(fd)

        case "cancel":
            onCancel?()
            sendJSON(["ok": true, "cancelled": true], to: fd)
            close(fd)

        case "run":
            let prompt = (req["prompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prompt.isEmpty else {
                sendJSON(["ok": false, "error": "缺少 prompt"], to: fd)
                close(fd)
                return
            }
            guard let onRun else {
                sendJSON(["ok": false, "error": "桌面助手未初始化"], to: fd)
                close(fd)
                return
            }
            onRun(prompt) { [weak self] res in
                let payload: [String: Any] = [
                    "ok": res.ok,
                    "status": res.status,
                    "message": res.message,
                    "steps": res.stepsCompleted,
                    "model": res.model,
                    "latencyMs": res.totalDurationMs
                ]
                self?.sendJSON(payload, to: fd)
                close(fd)
            }

        case "act":
            let actionName = (req["action"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if actionName == "desktop_list_windows" || actionName == "list_windows" {
                let payload = onListWindows?() ?? ["ok": false, "error": "窗口枚举处理器未初始化"]
                sendJSON(payload, to: fd)
                close(fd)
                return
            }
            guard !actionName.isEmpty else {
                sendJSON(["ok": false, "error": "缺少 action"], to: fd)
                close(fd)
                return
            }
            guard let onAct else {
                sendJSON(["ok": false, "error": "act 处理器未初始化"], to: fd)
                close(fd)
                return
            }
            let actionArgs = (req["args"] as? [String: Any]) ?? [:]
            onAct(actionName, actionArgs) { [weak self] payload in
                self?.sendJSON(payload, to: fd)
                close(fd)
            }

        default:
            sendJSON(["ok": false, "error": "未知命令：\(cmd)"], to: fd)
            close(fd)
        }
    }

    private func sendJSON(_ obj: [String: Any], to fd: Int32) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
              var text = String(data: data, encoding: .utf8) else { return }
        text += "\n"
        let bytes = Array(text.utf8)
        bytes.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let n = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                    usleep(1000)
                } else {
                    break
                }
            }
        }
    }
}

// MARK: - CLI Socket 客户端

enum CUASocketClient {
    static func send(
        payload: [String: Any],
        socketPath: String = CUASocketServer.defaultSocketPath(),
        timeoutSeconds: Int = 60
    ) -> [String: Any]? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let fits = withUnsafeMutableBytes(of: &addr.sun_path) { buf -> Bool in
            let bytes = Array(socketPath.utf8)
            guard bytes.count < buf.count else { return false }
            buf.baseAddress!.copyMemory(from: bytes, byteCount: bytes.count)
            return true
        }
        guard fits else { return nil }

        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        } == 0
        guard connected else { return nil }

        guard let reqData = try? JSONSerialization.data(withJSONObject: payload, options: []),
              var reqText = String(data: reqData, encoding: .utf8) else { return nil }
        reqText += "\n"
        let outBytes = Array(reqText.utf8)
        let written = outBytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == outBytes.count else { return nil }

        var respData = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        while respData.count < 4 * 1024 * 1024 {
            let n = read(fd, &chunk, chunk.count)
            if n > 0 {
                respData.append(contentsOf: chunk[0..<n])
                if respData.contains(0x0A) { break }
            } else {
                break
            }
        }

        guard let line = String(data: respData, encoding: .utf8)?
            .split(separator: "\n", maxSplits: 1)
            .first
            .map(String.init),
              let lineData = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
            return nil
        }
        return obj
    }
}
