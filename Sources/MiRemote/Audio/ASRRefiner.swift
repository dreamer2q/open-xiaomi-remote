import Foundation

// MARK: - 异步 ASR 文本润色客户端（Fail-Open，绝不阻塞主草稿流）

struct ASRRefineConfig: Sendable, Equatable {
    static let defaultEndpoint = ""
    static let defaultTokenPath = "~/.config/open-xiaomi-remote/asr-refine.token"
    static let defaultTimeoutSeconds: TimeInterval = 3.5

    var enabled: Bool = true
    var endpoint: String = defaultEndpoint
    var tokenPath: String = defaultTokenPath
    var timeoutSeconds: TimeInterval = defaultTimeoutSeconds

    static func from(settings: MappingConfig.Settings?) -> ASRRefineConfig {
        let refine = settings?.asrRefine
        let ep = refine?.endpoint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tp = refine?.tokenPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let timeout = refine?.timeoutSeconds
        return ASRRefineConfig(
            enabled: refine?.enabled ?? true,
            endpoint: (ep?.isEmpty == false) ? ep! : defaultEndpoint,
            tokenPath: (tp?.isEmpty == false) ? tp! : defaultTokenPath,
            timeoutSeconds: (timeout != nil && timeout! > 0) ? timeout! : defaultTimeoutSeconds
        )
    }
}

struct ASRRefineResult: Equatable, Sendable {
    let ok: Bool
    let text: String
    let rawText: String
    let refined: Bool
    let provider: String?
    let model: String?
    let latencyMs: Int?
    let fallbackReason: String?
    var contextNeed: ScreenContext.Need? = nil
    var contextReason: String? = nil

    var providerDisplayLabel: String? {
        guard let p = provider?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty else {
            return nil
        }
        return p.lowercased() == "cf" ? "CF" : "备用"
    }
}

final class ASRRefiner: @unchecked Sendable {
    typealias CancelHandler = @Sendable () -> Void
    typealias Transport = @Sendable (
        _ request: URLRequest,
        _ completion: @escaping @Sendable (Data?, URLResponse?, Error?) -> Void
    ) -> CancelHandler

    static let urlSessionTransport: Transport = { request, completion in
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            completion(data, response, error)
        }
        task.resume()
        return { task.cancel() }
    }

    private let transport: Transport
    private let tokenLoader: @Sendable (String) -> String?
    private let timeoutQueue = DispatchQueue(label: "com.openxiaomiremote.asr.refine.timeout", qos: .utility)

    init(
        transport: @escaping Transport = ASRRefiner.urlSessionTransport,
        tokenLoader: @escaping @Sendable (String) -> String? = { CustomWebhookBridge.loadToken(from: $0) }
    ) {
        self.transport = transport
        self.tokenLoader = tokenLoader
    }

    /// 纯函数：解析 `/api/asr/refine` 响应 JSON；任何异常均 fail-open 返回 nil。
    static func parseResponse(data: Data, statusCode: Int) -> ASRRefineResult? {
        guard (200...299).contains(statusCode) else { return nil }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let ok = (obj["ok"] as? Bool) ?? false
        guard ok, let text = obj["text"] as? String else { return nil }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return nil }

        let rawText = (obj["raw_text"] as? String) ?? ""
        let refined = (obj["refined"] as? Bool) ?? false
        let provider = obj["provider"] as? String
        let model = obj["model"] as? String
        let latencyMs = obj["latency_ms"] as? Int
        let fallbackReason = obj["fallback_reason"] as? String

        return ASRRefineResult(
            ok: ok,
            text: trimmedText,
            rawText: rawText,
            refined: refined,
            provider: provider,
            model: model,
            latencyMs: latencyMs,
            fallbackReason: fallbackReason,
            contextNeed: (obj["context_need"] as? String).flatMap(ScreenContext.Need.init(rawValue:)),
            contextReason: obj["context_reason"] as? String
        )
    }

    /// 异步请求润色；超时、网络异常、非 200 或取消均安静 fail-open 返回 nil，不打印任何 token。
    @discardableResult
    func refine(
        text: String,
        mode: String,
        target: String,
        screenHint: [String: String]? = nil,
        config: ASRRefineConfig,
        completion: @escaping @Sendable (ASRRefineResult?) -> Void
    ) -> CancelHandler {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard config.enabled,
              !trimmed.isEmpty,
              let url = URL(string: config.endpoint),
              let token = tokenLoader(config.tokenPath) else {
            completion(nil)
            return {}
        }

        var payload: [String: Any] = [
            "text": trimmed,
            "mode": mode,
            "target": target,
        ]
        if let screenHint { payload["screen_hint"] = screenHint }
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            completion(nil)
            return {}
        }

        var request = URLRequest(url: url, timeoutInterval: config.timeoutSeconds)
        request.httpMethod = "POST"
        request.httpBody = bodyData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let lock = NSLock()
        final class RefineState: @unchecked Sendable {
            var finished = false
            var cancelTransport: CancelHandler?
            var timeoutWork: DispatchWorkItem?
        }
        let state = RefineState()

        let finish: @Sendable (ASRRefineResult?) -> Void = { result in
            lock.lock()
            guard !state.finished else {
                lock.unlock()
                return
            }
            state.finished = true
            let work = state.timeoutWork
            state.timeoutWork = nil
            lock.unlock()
            work?.cancel()
            completion(result)
        }

        let timerWork = DispatchWorkItem {
            lock.lock()
            let shouldCancel = !state.finished
            let cancelFn = state.cancelTransport
            lock.unlock()
            if shouldCancel {
                cancelFn?()
                finish(nil)
            }
        }
        lock.lock()
        state.timeoutWork = timerWork
        lock.unlock()
        timeoutQueue.asyncAfter(deadline: .now() + config.timeoutSeconds, execute: timerWork)

        let transportCancel = transport(request) { data, response, error in
            if error != nil {
                finish(nil)
                return
            }
            guard let http = response as? HTTPURLResponse, let data else {
                finish(nil)
                return
            }
            finish(Self.parseResponse(data: data, statusCode: http.statusCode))
        }

        lock.lock()
        let alreadyFinished = state.finished
        if !alreadyFinished {
            state.cancelTransport = transportCancel
        }
        lock.unlock()

        if alreadyFinished {
            transportCancel()
        }

        return {
            lock.lock()
            let wasFinished = state.finished
            let cancelFn = state.cancelTransport
            lock.unlock()
            if !wasFinished {
                cancelFn?()
                finish(nil)
            }
        }
    }
}
