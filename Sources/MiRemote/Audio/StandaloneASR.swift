import Foundation
import AVFoundation
import Speech
import Carbon

// MARK: - 独立语音识别引擎（可配置 HTTP/OpenAI 兼容 ASR + macOS 原生离线兜底）

enum StandaloneASREngineKind: String, Sendable {
    case httpASR = "HTTP ASR"
    case appleOffline = "Apple 离线"
}

struct StandaloneASRResult: Equatable, Sendable {
    let text: String
    let engine: StandaloneASREngineKind
    let latencyMs: Int
}

struct StandaloneASRConfig: Sendable, Equatable {
    static let defaultEndpoint = "https://api.example.com/api/asr/transcribe"
    static let defaultTokenPath = NSHomeDirectory() + "/.config/open-xiaomi-remote/asr-api.token"

    var endpoint: String = defaultEndpoint
    var tokenPath: String = defaultTokenPath
    var timeoutSeconds: TimeInterval = 8.0
    var minDurationSeconds: TimeInterval = 0.25

    static func from(settings: MappingConfig.Settings?) -> StandaloneASRConfig {
        StandaloneASRConfig(
            endpoint: (settings?.asrEndpoint?.isEmpty == false) ? settings!.asrEndpoint! : defaultEndpoint,
            tokenPath: (settings?.asrTokenPath?.isEmpty == false) ? settings!.asrTokenPath! : defaultTokenPath
        )
    }
}

enum StandaloneASRError: Error, LocalizedError {
    case emptyAudio
    case emptyTranscript
    case invalidEndpoint
    case missingToken
    case httpASRFailed(String)
    case offlineUnavailable(String)
    /// 主通道失败且 Apple 离线兜底也失败：保留两层真实原因，文案由 errorDescription 统一整理。
    case fallbackFailed(primary: String, offline: String)

    var errorDescription: String? {
        switch self {
        case .emptyAudio:                return "音频过短"
        case .emptyTranscript:           return "未识别到有效语音"
        case .invalidEndpoint:           return "ASR 接口地址无效"
        case .missingToken:              return "未配置 ASR Token"
        case .httpASRFailed(let msg):    return "HTTP ASR 失败: \(msg)"
        case .offlineUnavailable(let m): return "Apple 离线识别不可用: \(Self.offlineDescription(m))"
        case .fallbackFailed(let primary, let offline):
            return "\(primary)；\(Self.offlineDescription(offline))"
        }
    }

    /// Siri/听写被禁用或未授权时，把系统原始报错整理成可执行的中文指引，同时保留核心原因。
    static func offlineDescription(_ raw: String) -> String {
        let lower = raw.lowercased()
        let disabledKeywords = ["siri", "dictation", "disabled", "not authorized", "notauthorized", "未授权", "被拒绝", "受限"]
        if disabledKeywords.contains(where: { lower.contains($0) }) {
            return "Apple 离线不可用（请在系统设置→键盘中开启「听写」，无需开启 Siri）：\(raw)"
        }
        return "Apple 离线识别不可用: \(raw)"
    }

    /// 从兜底错误中提取未经包装的原始原因，避免重复添加「Apple 离线识别不可用」前缀。
    static func offlineRawDescription(_ error: Error) -> String {
        if let e = error as? StandaloneASRError, case .offlineUnavailable(let m) = e { return m }
        return error.localizedDescription
    }

    /// 供降级组合层使用：从任意主通道错误中提取稳定的中文原因文案。
    static func primaryDescription(_ error: Error) -> String {
        if let e = error as? StandaloneASRError {
            switch e {
            case .emptyAudio:          return "音频过短"
            case .emptyTranscript:     return "未识别到有效语音"
            case .invalidEndpoint:     return "ASR 接口地址无效"
            case .missingToken:        return "未配置 ASR Token"
            case .httpASRFailed(let m): return "HTTP ASR 失败: \(m)"
            case .offlineUnavailable:  return e.localizedDescription
            case .fallbackFailed:      return e.localizedDescription
            }
        }
        return error.localizedDescription
    }
}

/// 内存 PCM 收集器（实现 PCMSink）：
///   - 零 BlackHole、零输入法切换，直接收集 16kHz / 16-bit / mono PCM；
///   - 实时计算 RMS 与时长供 HUD 波形展示；
///   - 录音期间单飞滑窗实时转写（650ms 节流、>=0.6s 起步、>=0.35s 增量、20s 窗口）；
///   - 结束时过滤 <0.25s 误触，输出小端序 Raw PCM Data，并递增 sessionID 丢弃迟到 partial。
final class StandaloneSpeechSink: PCMSink, @unchecked Sendable {
    typealias PartialRecognizer = @Sendable (
        _ pcmData: Data,
        _ sampleRate: Double,
        _ config: StandaloneASRConfig,
        _ onPartial: (@Sendable (String, StandaloneASREngineKind) -> Void)?,
        _ completion: @escaping @Sendable (Result<StandaloneASRResult, Error>) -> Void
    ) -> Void

    private let lock = NSLock()
    private var samples: [Int16] = []
    private var sampleRate: Double = 16000
    private var active = false
    private var sessionAgentMode = false
    private var sessionID: UInt64 = 0
    var activeSession: UInt64? { lock.withLock { active ? sessionID : nil } }
    private var finishing = false
    func setFinishing(_ value: Bool) { lock.withLock { finishing = value } }
    private var lastPartialSampleCount = 0
    private var partialInFlight = false
    private var partialTimer: DispatchSourceTimer?
    private let maxSamples = 16000 * 60   // 最长单次 60s，防内存无限增长
    private let minDurationSeconds: TimeInterval
    private let partialPollInterval: TimeInterval
    private let partialQueue = DispatchQueue(label: "com.openxiaomiremote.asr.partial", qos: .utility)

    /// 会话开始时查询当前是否处于直通 AI Agent 触发态。
    var resolveAgentMode: (() -> Bool)?
    var onStarted: ((_ agentMode: Bool, _ session: UInt64) -> Void)?
    var onLevel: ((_ rms: Float, _ elapsedSeconds: TimeInterval) -> Void)?
    var onPartialResult: ((_ text: String, _ engine: StandaloneASREngineKind) -> Void)?
    var onCompletedPCM: ((_ pcmData: Data, _ sampleRate: Double, _ durationSeconds: TimeInterval, _ agentMode: Bool, _ session: UInt64) -> Void)?
    var onDiscardedShort: ((UInt64) -> Void)?
    var partialConfigProvider: (() -> StandaloneASRConfig)?
    var partialRecognizer: PartialRecognizer = { pcmData, sampleRate, config, onPartial, completion in
        StandaloneSpeechEngine.transcribePartial(
            pcmData: pcmData,
            sampleRate: sampleRate,
            config: config,
            onPartial: onPartial,
            completion: completion
        )
    }

    init(minDurationSeconds: TimeInterval = 0.25,
         partialPollInterval: TimeInterval = 0.65) {
        self.minDurationSeconds = minDurationSeconds
        self.partialPollInterval = partialPollInterval
    }

    func streamStarted(sampleRate: Double) {
        let agent = resolveAgentMode?() ?? false
        lock.lock()
        self.sampleRate = sampleRate > 0 ? sampleRate : 16000
        self.samples.removeAll(keepingCapacity: true)
        self.samples.reserveCapacity(16000 * 5)
        self.active = true
        self.sessionAgentMode = agent
        self.sessionID &+= 1
        finishing = false
        self.lastPartialSampleCount = 0
        self.partialInFlight = false
        self.partialTimer?.cancel()
        self.partialTimer = nil
        if self.onPartialResult != nil, self.partialPollInterval > 0 {
            let timer = DispatchSource.makeTimerSource(queue: partialQueue)
            let intervalMs = max(50, Int(self.partialPollInterval * 1000))
            timer.schedule(deadline: .now() + .milliseconds(intervalMs),
                           repeating: .milliseconds(intervalMs))
            timer.setEventHandler { [weak self] in
                self?.pollPartialTick()
            }
            self.partialTimer = timer
            timer.resume()
        }
        let session = sessionID
        lock.unlock()
        onStarted?(agent, session)
    }

    func write(_ batch: [Int16]) {
        guard !batch.isEmpty else { return }
        var acc = 0.0
        for s in batch {
            let d = Double(s)
            acc += d * d
        }
        let rms = Float(min(1.0, (acc / Double(batch.count)).squareRoot() / 32768.0))

        lock.lock()
        guard active else { lock.unlock(); return }
        let remaining = maxSamples - samples.count
        if remaining > 0 {
            if batch.count <= remaining {
                samples.append(contentsOf: batch)
            } else {
                samples.append(contentsOf: batch.prefix(remaining))
            }
        }
        let elapsed = Double(samples.count) / sampleRate
        lock.unlock()

        onLevel?(rms, elapsed)
    }

    /// 检查是否满足单飞滑窗转写条件，满足则拍取 PCM 快照发起 partial 请求。
    func pollPartialTick() {
        lock.lock()
        guard active, !finishing, !partialInFlight, onPartialResult != nil else {
            lock.unlock()
            return
        }
        let rate = sampleRate > 0 ? sampleRate : 16000
        let total = samples.count
        let minTotal = Int(0.6 * rate)
        let minDelta = Int(0.35 * rate)
        guard total >= minTotal, (total - lastPartialSampleCount) >= minDelta else {
            lock.unlock()
            return
        }

        let maxWindowSamples = Int(20.0 * rate)
        let slice: [Int16] = total > maxWindowSamples ? Array(samples.suffix(maxWindowSamples)) : samples
        let capturedSession = sessionID
        partialInFlight = true
        lastPartialSampleCount = total
        let recognizer = partialRecognizer
        let config = partialConfigProvider?() ?? StandaloneASRConfig()
        lock.unlock()

        let pcm = Self.pcmData(from: slice)
        let emitPartial: @Sendable (String, StandaloneASREngineKind) -> Void = { [weak self] text, engine in
            guard let self else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            self.lock.lock()
            let valid = self.active && self.sessionID == capturedSession
            let callback = valid ? self.onPartialResult : nil
            self.lock.unlock()
            callback?(trimmed, engine)
        }

        recognizer(pcm, rate, config, emitPartial) { [weak self] result in
            guard let self else { return }
            self.lock.lock()
            // 仅当同一会话仍在录音中时才清 inFlight 并投递结果；旧会话回包自动丢弃
            let valid = self.active && self.sessionID == capturedSession
            if self.sessionID == capturedSession {
                self.partialInFlight = false
            }
            let callback = valid ? self.onPartialResult : nil
            self.lock.unlock()

            if valid, case .success(let res) = result {
                let trimmed = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    callback?(trimmed, res.engine)
                }
            }
        }
    }

    func streamStopped() { endStream(discard: false) }
    func cancelStream() { endStream(discard: true) }

    private func endStream(discard: Bool) {
        lock.lock()
        guard active else { lock.unlock(); return }
        active = false
        // 递增 sessionID，确保任何在途或迟到的 partial 回包都被安全丢弃
        let session = sessionID
        sessionID &+= 1
        partialInFlight = false
        partialTimer?.cancel()
        partialTimer = nil
        let captured = samples
        let rate = sampleRate
        let agent = sessionAgentMode
        samples.removeAll(keepingCapacity: false)
        lock.unlock()

        guard !discard else { return }
        let duration = Double(captured.count) / rate
        if duration < minDurationSeconds || captured.isEmpty {
            onDiscardedShort?(session)
            return
        }
        let data = Self.pcmData(from: captured)
        onCompletedPCM?(data, rate, duration, agent, session)
    }

    /// 纯函数：将 `[Int16]` 编码为 16-bit 小端序 Raw PCM `Data`。
    static func pcmData(from samples: [Int16]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for s in samples {
            var le = s.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }
}

/// 识别调度器：优先可配置 HTTP ASR，不可达/无 token/超时/错误时自动降级 Apple 原生离线识别。
enum StandaloneSpeechEngine {
    private struct HTTPASRResponse: Decodable {
        let ok: Bool?
        let text: String?
        let error: String?
    }

    /// HTTP ASR 响应解析结果：区分「服务端确认无文本」与「协议/JSON 错误或服务端显式失败」。
    enum HTTPParseResult {
        case text(String)
        case emptyTranscript
        case invalid
    }

    /// 纯函数：解析 HTTP ASR 响应 JSON（兼容 `{"ok":true,"text":...}` 与 OpenAI `{"text":...}`）。
    /// HTTP 200 且 ok != false 但 text 为空/纯空白 → .emptyTranscript（静音/短音，不降级 Apple）。
    static func parseHTTPResponse(_ data: Data) -> HTTPParseResult {
        guard let decoded = try? JSONDecoder().decode(HTTPASRResponse.self, from: data),
              decoded.ok != false else {
            return .invalid
        }
        guard let text = decoded.text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return .emptyTranscript
        }
        return .text(text)
    }

    /// 安全读取 Bearer Token（绝不打日志）。
    static func loadToken(from path: String) -> String? {
        guard let raw = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 主识别入口：HTTP ASR 优先，自动降级 Apple 离线兜底。
    static func transcribe(pcmData: Data,
                           sampleRate: Double = 16000,
                           config: StandaloneASRConfig = StandaloneASRConfig(),
                           onPartial: (@Sendable (String, StandaloneASREngineKind) -> Void)? = nil,
                           onFallbackToOffline: (@Sendable () -> Void)? = nil,
                           completion: @escaping @Sendable (Result<StandaloneASRResult, Error>) -> Void) {
        let startedAt = DispatchTime.now().uptimeNanoseconds
        transcribeWithFallback(
            pcmData: pcmData,
            primary: { data, done in
                transcribeWithHTTP(pcmData: data, sampleRate: sampleRate, config: config, startedAt: startedAt, completion: done)
            },
            onFallback: onFallbackToOffline,
            fallback: { data, done in
                transcribeWithAppleOffline(pcmData: data, sampleRate: sampleRate, startedAt: startedAt, onPartial: onPartial, completion: done)
            },
            completion: completion
        )
    }

    /// 实时预览识别入口：2.5s 短超时，HTTP ASR 优先，不可达时降级 Apple 离线流式 partial。
    static func transcribePartial(pcmData: Data,
                                  sampleRate: Double = 16000,
                                  config: StandaloneASRConfig = StandaloneASRConfig(),
                                  onPartial: (@Sendable (String, StandaloneASREngineKind) -> Void)? = nil,
                                  completion: @escaping @Sendable (Result<StandaloneASRResult, Error>) -> Void) {
        var partialCfg = config
        partialCfg.timeoutSeconds = min(config.timeoutSeconds, 2.5)
        transcribe(
            pcmData: pcmData,
            sampleRate: sampleRate,
            config: partialCfg,
            onPartial: onPartial,
            onFallbackToOffline: nil,
            completion: completion
        )
    }

    /// 可注入的降级组合原语（供单元测试确定性验证自动降级逻辑）。
    static func transcribeWithFallback(
        pcmData: Data,
        primary: (_ data: Data, _ done: @escaping @Sendable (Result<StandaloneASRResult, Error>) -> Void) -> Void,
        onFallback: (@Sendable () -> Void)? = nil,
        fallback: @escaping (_ data: Data, _ done: @escaping @Sendable (Result<StandaloneASRResult, Error>) -> Void) -> Void,
        completion: @escaping @Sendable (Result<StandaloneASRResult, Error>) -> Void
    ) {
        guard !pcmData.isEmpty else {
            completion(.failure(StandaloneASRError.emptyAudio))
            return
        }
        primary(pcmData) { result in
            switch result {
            case .success(let res):
                completion(.success(res))
            case .failure(let primaryError):
                // 静音/短音由主通道明确判空，不能再降级到 Apple 离线误报 Siri/听写错误刷屏。
                if let asrError = primaryError as? StandaloneASRError,
                   case .emptyTranscript = asrError {
                    completion(.failure(asrError))
                    return
                }
                if let asrError = primaryError as? StandaloneASRError,
                   case .emptyAudio = asrError {
                    completion(.failure(asrError))
                    return
                }
                onFallback?()
                fallback(pcmData) { fallbackResult in
                    switch fallbackResult {
                    case .success:
                        completion(fallbackResult)
                    case .failure(let offlineError):
                        let primaryReason = StandaloneASRError.primaryDescription(primaryError)
                        let offlineReason = StandaloneASRError.offlineRawDescription(offlineError)
                        completion(.failure(StandaloneASRError.fallbackFailed(
                            primary: primaryReason,
                            offline: offlineReason
                        )))
                    }
                }
            }
        }
    }

    private static func transcribeWithHTTP(pcmData: Data,
                                           sampleRate: Double,
                                           config: StandaloneASRConfig,
                                           startedAt: UInt64,
                                           completion: @escaping @Sendable (Result<StandaloneASRResult, Error>) -> Void) {
        guard let url = URL(string: config.endpoint) else {
            completion(.failure(StandaloneASRError.invalidEndpoint))
            return
        }
        guard let token = loadToken(from: config.tokenPath) else {
            completion(.failure(StandaloneASRError.missingToken))
            return
        }

        var req = URLRequest(url: url, timeoutInterval: config.timeoutSeconds)
        req.httpMethod = "POST"
        req.setValue("audio/pcm; rate=\(Int(sampleRate))", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.httpBody = pcmData

        URLSession.shared.dataTask(with: req) { data, resp, error in
            if let error {
                completion(.failure(StandaloneASRError.httpASRFailed(error.localizedDescription)))
                return
            }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200, let data else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                completion(.failure(StandaloneASRError.httpASRFailed("HTTP \(code)")))
                return
            }
            switch parseHTTPResponse(data) {
            case .text(let text):
                let ms = Int((DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000)
                completion(.success(StandaloneASRResult(text: text, engine: .httpASR, latencyMs: ms)))
            case .emptyTranscript:
                completion(.failure(StandaloneASRError.emptyTranscript))
            case .invalid:
                completion(.failure(StandaloneASRError.httpASRFailed("响应解析失败或服务返回错误")))
            }
        }.resume()
    }

    /// Apple 原生离线语音识别兜底（直接吃同一份 16kHz Int16 PCM）。
    static func transcribeWithAppleOffline(pcmData: Data,
                                           sampleRate: Double = 16000,
                                           startedAt: UInt64 = DispatchTime.now().uptimeNanoseconds,
                                           onPartial: (@Sendable (String, StandaloneASREngineKind) -> Void)? = nil,
                                           completion: @escaping @Sendable (Result<StandaloneASRResult, Error>) -> Void) {
        let runRecognition = {
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
                    ?? SFSpeechRecognizer() else {
                completion(.failure(StandaloneASRError.offlineUnavailable("无法初始化 SFSpeechRecognizer")))
                return
            }
            guard recognizer.isAvailable else {
                completion(.failure(StandaloneASRError.offlineUnavailable("语音识别服务暂不可用")))
                return
            }
            guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                             sampleRate: sampleRate,
                                             channels: 1,
                                             interleaved: true) else {
                completion(.failure(StandaloneASRError.offlineUnavailable("音频格式构造失败")))
                return
            }
            let frameCount = AVAudioFrameCount(pcmData.count / 2)
            guard frameCount > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
                completion(.failure(StandaloneASRError.emptyAudio))
                return
            }
            buffer.frameLength = frameCount
            pcmData.withUnsafeBytes { raw in
                if let src = raw.baseAddress, let dst = buffer.int16ChannelData?[0] {
                    memcpy(dst, src, pcmData.count)
                }
            }

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = (onPartial != nil)
            if recognizer.supportsOnDeviceRecognition {
                request.requiresOnDeviceRecognition = true
            }
            request.append(buffer)
            request.endAudio()

            final class OnceGuard: @unchecked Sendable {
                private let lock = NSLock()
                private var fired = false
                func take() -> Bool {
                    lock.lock(); defer { lock.unlock() }
                    if fired { return false }
                    fired = true
                    return true
                }
            }
            let guardOnce = OnceGuard()
            recognizer.recognitionTask(with: request) { result, error in
                if let result {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !result.isFinal {
                        if !text.isEmpty {
                            onPartial?(text, .appleOffline)
                        }
                        return
                    }
                    guard guardOnce.take() else { return }
                    let ms = Int((DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000)
                    completion(.success(StandaloneASRResult(text: text, engine: .appleOffline, latencyMs: ms)))
                } else if let error {
                    guard guardOnce.take() else { return }
                    completion(.failure(StandaloneASRError.offlineUnavailable(error.localizedDescription)))
                }
            }
        }

        let status = SFSpeechRecognizer.authorizationStatus()
        switch status {
        case .authorized:
            runRecognition()
        case .notDetermined:
            SFSpeechRecognizer.requestAuthorization { newStatus in
                if newStatus == .authorized {
                    runRecognition()
                } else {
                    completion(.failure(StandaloneASRError.offlineUnavailable("未授权语音识别权限")))
                }
            }
        default:
            completion(.failure(StandaloneASRError.offlineUnavailable("语音识别权限被拒绝或受限")))
        }
    }
}

// MARK: - 本机默认麦克风采集（供全局快捷键触发，不依赖遥控器）

final class LocalMicCapture: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let sink: PCMSink
    private let lock = NSLock()
    private var running = false

    init(sink: PCMSink) {
        self.sink = sink
    }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    @discardableResult
    func start() -> Bool {
        lock.lock()
        if running { lock.unlock(); return true }
        lock.unlock()

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0,
              let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                               sampleRate: 16000,
                                               channels: 1,
                                               interleaved: true),
              let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            return false
        }

        sink.streamStarted(sampleRate: 16000)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let ratio = 16000.0 / inputFormat.sampleRate
            let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }
            var err: NSError?
            var consumed = false
            converter.convert(to: converted, error: &err) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard err == nil, converted.frameLength > 0, let ptr = converted.int16ChannelData?[0] else { return }
            let samples = Array(UnsafeBufferPointer(start: ptr, count: Int(converted.frameLength)))
            self.sink.write(samples)
        }

        do {
            try engine.start()
            lock.lock(); running = true; lock.unlock()
            return true
        } catch {
            input.removeTap(onBus: 0)
            sink.streamStopped()
            return false
        }
    }

    func stop() {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false
        lock.unlock()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        sink.streamStopped()
    }
}

// MARK: - 全局语音快捷键（Carbon RegisterEventHotKey，无需额外权限）

@MainActor
final class GlobalVoiceHotkey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var isRecording = false
    var onToggle: ((_ active: Bool) -> Void)?

    func configure(hotkeyName: String?) {
        stop()
        guard hotkeyName == "option_space" else { return }

        var eventSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData -> OSStatus in
                guard let userData else { return noErr }
                let me = Unmanaged<GlobalVoiceHotkey>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated { me.handlePressed() }
                return noErr
            },
            1, &eventSpec, selfPtr, &handlerRef
        )
        guard status == noErr else { return }

        let hotKeyID = EventHotKeyID(signature: OSType(0x4D525648), id: 1) // 'MRVH'
        RegisterEventHotKey(UInt32(kVK_Space), UInt32(optionKey), hotKeyID,
                            GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    private func handlePressed() {
        isRecording.toggle()
        onToggle?(isRecording)
    }

    func resetState() {
        isRecording = false
    }

    func stop() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
        hotKeyRef = nil
        handlerRef = nil
        isRecording = false
    }
}
