import SwiftUI
import AppKit

/// 支持按需激活为 Key Window 的浮动面板：默认 `.nonactivatingPanel` 零抢焦点，
/// 仅在用户点击草稿编辑框时才成为 Key Window 接收键盘输入。
private final class VoiceHUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

enum DraftEditorKeyAction: Equatable, Sendable {
    case send
    case insertNewline
    case cancel
    case passThrough
}

// MARK: - 纯遥控器闭环状态机（纯逻辑，供自测覆盖全部路径）

enum VoiceLoopPhase: Equatable, Sendable {
    case idle
    case listening(target: VoiceTarget, hasDraft: Bool)
    case transcribing(target: VoiceTarget, engineHint: String, hasDraft: Bool)
    case draft(segments: [String],
               target: VoiceTarget,
               engine: StandaloneASREngineKind?,
               latencyMs: Int?,
               scrollIndex: Int,
               notice: String?)
    case sending(target: VoiceTarget, sentText: String, elapsedSeconds: Int)
    case reply(target: VoiceTarget, text: String, scrollIndex: Int, copiedFlash: Bool)
    case toast(message: String, isError: Bool)

    /// 浮层处于激活态（listening / transcribing / draft / sending / reply）时 100% 接管遥控器实体键。
    var isCapturingRemoteKeys: Bool {
        switch self {
        case .listening, .transcribing, .draft, .sending, .reply:
            return true
        case .idle, .toast:
            return false
        }
    }
}

enum VoiceLoopEffect: Equatable, Sendable {
    case none
    case injectWindow(String)
    case sendToAgent(target: VoiceTarget, text: String)
    case copyReply(String)
    case openWeb(VoiceTarget)
    case backgroundSending
    case close
}

struct VoiceLoopMachine: Sendable {
    enum RefineStatus: Equatable, Sendable {
        case idle
        case refining(generation: UInt64)
        case refined(providerLabel: String?, showingRefined: Bool)
    }

    private(set) var phase: VoiceLoopPhase = .idle
    private(set) var draftSegments: [String] = []
    private(set) var currentTarget: VoiceTarget = .desktopAgent
    private(set) var lastSentTarget: VoiceTarget?
    private(set) var partialText: String = ""
    private(set) var partialEngine: StandaloneASREngineKind?
    private(set) var refineGeneration: UInt64 = 0
    private(set) var refineStatus: RefineStatus = .idle
    private(set) var hasManualEdit: Bool = false
    private(set) var rawDraftText: String?
    private(set) var refinedDraftText: String?
    private var rawDraftSegments: [String]?
    private var refineProviderLabel: String?
    private var lastEngine: StandaloneASREngineKind?
    private var lastLatencyMs: Int?

    var canToggleRefineOriginal: Bool {
        guard let raw = rawDraftText, let refined = refinedDraftText else { return false }
        return !raw.isEmpty && !refined.isEmpty && raw != refined
    }

    init(lastSentTarget: VoiceTarget? = nil) {
        self.lastSentTarget = lastSentTarget
    }

    private mutating func resetRefineState() {
        refineGeneration &+= 1
        refineStatus = .idle
        hasManualEdit = false
        rawDraftText = nil
        refinedDraftText = nil
        rawDraftSegments = nil
        refineProviderLabel = nil
    }

    mutating func setLastSentTarget(_ target: VoiceTarget?) {
        lastSentTarget = target
    }

    mutating func beginListening(defaultTarget: VoiceTarget) {
        partialText = ""
        partialEngine = nil
        resetRefineState()
        switch phase {
        case .draft(let segs, let target, let eng, let lat, _, _):
            draftSegments = segs
            currentTarget = target
            lastEngine = eng
            lastLatencyMs = lat
            phase = .listening(target: target, hasDraft: !segs.isEmpty)
        case .reply(let target, _, _, _):
            // 追问：沿用同一目标开启新一轮语音
            draftSegments = []
            currentTarget = target
            lastEngine = nil
            lastLatencyMs = nil
            phase = .listening(target: target, hasDraft: false)
        default:
            let initialTarget = lastSentTarget ?? defaultTarget
            draftSegments = []
            currentTarget = initialTarget
            lastEngine = nil
            lastLatencyMs = nil
            phase = .listening(target: initialTarget, hasDraft: false)
        }
    }

    mutating func updatePartialResult(text: String, engine: StandaloneASREngineKind) {
        switch phase {
        case .listening, .transcribing:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            partialText = trimmed
            partialEngine = engine
        default:
            return
        }
    }

    mutating func beginTranscribing(engineHint: String) {
        let hasDraft = !draftSegments.isEmpty
        phase = .transcribing(target: currentTarget, engineHint: engineHint, hasDraft: hasDraft)
    }

    mutating func handleShortOrEmptyAudio() {
        partialText = ""
        partialEngine = nil
        if !draftSegments.isEmpty {
            phase = .draft(
                segments: draftSegments,
                target: currentTarget,
                engine: lastEngine,
                latencyMs: lastLatencyMs,
                scrollIndex: max(0, draftSegments.count - 1),
                notice: "未识别到语音"
            )
        } else {
            phase = .idle
        }
    }

    mutating func handleASRResult(rawText: String,
                                engine: StandaloneASREngineKind,
                                latencyMs: Int,
                                confirmBeforeSend: Bool,
                                notice: String? = nil) -> VoiceLoopEffect {
        partialText = ""
        partialEngine = nil
        guard let parsed = VoiceRouteResolver.parseSpokenPrefix(rawText) else {
            handleShortOrEmptyAudio()
            return .none
        }

        if let explicitTarget = parsed.target {
            currentTarget = explicitTarget
        }
        let target = parsed.target ?? currentTarget
        currentTarget = target
        lastEngine = engine
        lastLatencyMs = latencyMs

        if !confirmBeforeSend && draftSegments.isEmpty {
            resetRefineState()
            lastSentTarget = target
            if target == .window {
                phase = .toast(message: "已发送", isError: false)
                return .injectWindow(parsed.body)
            } else {
                phase = .sending(target: target, sentText: parsed.body, elapsedSeconds: 0)
                return .sendToAgent(target: target, text: parsed.body)
            }
        }

        resetRefineState()
        draftSegments.append(parsed.body)
        phase = .draft(
            segments: draftSegments,
            target: target,
            engine: engine,
            latencyMs: latencyMs,
            scrollIndex: max(0, draftSegments.count - 1),
            notice: notice
        )
        return .none
    }

    /// 最终定稿失败时，若已有非空实时预览文本，优雅保留进草稿不丢字；否则弹错误提示。
    mutating func handleASRFailed(errorMessage: String, confirmBeforeSend: Bool) -> VoiceLoopEffect {
        let fallback = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        let eng = partialEngine ?? .httpASR
        if !fallback.isEmpty {
            return handleASRResult(
                rawText: fallback,
                engine: eng,
                latencyMs: 0,
                confirmBeforeSend: confirmBeforeSend,
                notice: "定稿失败，已保留实时预览"
            )
        }
        partialText = ""
        partialEngine = nil
        showToast(errorMessage, isError: true)
        return .none
    }

    mutating func switchTarget(delta: Int) {
        guard case .draft(let segs, let target, let eng, let lat, let scroll, _) = phase else { return }
        let next = delta >= 0 ? target.next() : target.previous()
        currentTarget = next
        phase = .draft(segments: segs, target: next, engine: eng, latencyMs: lat, scrollIndex: scroll, notice: nil)
    }

    mutating func selectTarget(_ target: VoiceTarget) {
        guard case .draft(let segs, _, let eng, let lat, let scroll, _) = phase else { return }
        currentTarget = target
        phase = .draft(segments: segs, target: target, engine: eng, latencyMs: lat, scrollIndex: scroll, notice: nil)
    }

    /// 键盘编辑草稿时双向同步到状态机：保留后续语音追加的拼接基础与最新发送内容。
    /// 只要用户手工改动文本，立即标记 hasManualEdit=true 并递增 refineGeneration 废止在途润色。
    mutating func updateDraftText(_ newText: String) {
        guard case .draft(_, let target, let eng, let lat, let scroll, let notice) = phase else { return }
        let previousText = draftSegments.joined(separator: "\n")
        if newText != previousText {
            hasManualEdit = true
            refineGeneration &+= 1
            refineStatus = .idle
            rawDraftText = nil
            refinedDraftText = nil
            rawDraftSegments = nil
            refineProviderLabel = nil
        }
        draftSegments = newText.isEmpty ? [] : [newText]
        let hasText = !newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let nextNotice = hasText ? nil : notice
        phase = .draft(
            segments: draftSegments,
            target: target,
            engine: eng,
            latencyMs: lat,
            scrollIndex: scroll,
            notice: nextNotice
        )
    }

    mutating func beginRefining() -> (generation: UInt64, text: String, mode: String, target: String)? {
        guard case .draft(let segs, let target, _, _, _, _) = phase, !hasManualEdit else {
            return nil
        }
        let fullText = segs.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fullText.isEmpty else { return nil }
        refineGeneration &+= 1
        refineStatus = .refining(generation: refineGeneration)
        let mode = (target == .window) ? "dictation" : "chat"
        let targetStr = target.rawValue
        return (refineGeneration, fullText, mode, targetStr)
    }

    @discardableResult
    mutating func applyRefineResult(_ result: ASRRefineResult?, generation: UInt64) -> Bool {
        guard generation == refineGeneration, !hasManualEdit else { return false }
        guard case .draft(let segs, let target, let eng, let lat, let scroll, _) = phase else {
            return false
        }
        guard let result, result.ok, result.refined else {
            if case .refining = refineStatus {
                refineStatus = .idle
            }
            return false
        }
        let currentText = segs.joined(separator: "\n")
        let refined = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !refined.isEmpty, refined != currentText else {
            refineStatus = .idle
            return false
        }
        rawDraftSegments = segs
        rawDraftText = currentText
        refinedDraftText = refined
        refineProviderLabel = result.providerDisplayLabel
        draftSegments = [refined]
        refineStatus = .refined(providerLabel: refineProviderLabel, showingRefined: true)
        let maxIdx = max(0, Self.draftLines(for: draftSegments).count - 1)
        phase = .draft(
            segments: draftSegments,
            target: target,
            engine: eng,
            latencyMs: lat,
            scrollIndex: min(scroll, maxIdx),
            notice: nil
        )
        return true
    }

    @discardableResult
    mutating func toggleRefineOriginal() -> Bool {
        guard case .draft(_, let target, let eng, let lat, _, _) = phase,
              let raw = rawDraftText,
              let refined = refinedDraftText,
              raw != refined,
              case .refined(let label, let showingRefined) = refineStatus else {
            return false
        }
        let nextShowingRefined = !showingRefined
        draftSegments = nextShowingRefined ? [refined] : (rawDraftSegments ?? [raw])
        refineStatus = .refined(providerLabel: label, showingRefined: nextShowingRefined)
        phase = .draft(
            segments: draftSegments,
            target: target,
            engine: eng,
            latencyMs: lat,
            scrollIndex: 0,
            notice: nil
        )
        return true
    }

    static func resolveDraftKeyAction(keyCode: UInt16,
                                      modifierFlags: NSEvent.ModifierFlags,
                                      hasMarkedText: Bool) -> DraftEditorKeyAction {
        // 中文输入法组合态期间放行 Enter / Esc 给输入法本身，避免误发送或误关窗
        if hasMarkedText { return .passThrough }
        let mods = modifierFlags.intersection([.shift, .command, .option, .control])
        switch keyCode {
        case 36, 76: // Return / Keypad Enter
            if mods == .shift { return .insertNewline }
            if mods.isEmpty || mods == .command { return .send }
            return .passThrough
        case 53: // Escape
            return mods.isEmpty ? .cancel : .passThrough
        default:
            return .passThrough
        }
    }

    mutating func scroll(delta: Int) {
        switch phase {
        case .draft(let segs, let target, let eng, let lat, let scroll, let notice):
            let lines = Self.draftLines(for: segs)
            let maxIdx = max(0, lines.count - 1)
            let next = max(0, min(maxIdx, scroll + delta))
            phase = .draft(segments: segs, target: target, engine: eng, latencyMs: lat, scrollIndex: next, notice: notice)
        case .reply(let target, let text, let scroll, let copied):
            let lines = Self.replyLines(for: text)
            let maxIdx = max(0, lines.count - 1)
            let next = max(0, min(maxIdx, scroll + delta))
            phase = .reply(target: target, text: text, scrollIndex: next, copiedFlash: copied)
        default:
            break
        }
    }

    mutating func okShortPress() -> VoiceLoopEffect {
        switch phase {
        case .draft(let segs, let target, let eng, let lat, _, _):
            let fullText = segs.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fullText.isEmpty else {
                phase = .draft(
                    segments: segs,
                    target: target,
                    engine: eng,
                    latencyMs: lat,
                    scrollIndex: 0,
                    notice: "草稿为空，请先输入或说话"
                )
                return .none
            }
            draftSegments = []
            resetRefineState()
            lastSentTarget = target
            if target == .window {
                phase = .toast(message: "已发送", isError: false)
                return .injectWindow(fullText)
            } else if target == .desktopAgent {
                phase = .idle
                return .sendToAgent(target: target, text: fullText)
            } else {
                phase = .sending(target: target, sentText: fullText, elapsedSeconds: 0)
                return .sendToAgent(target: target, text: fullText)
            }
        case .reply(let target, let text, let scroll, _):
            phase = .reply(target: target, text: text, scrollIndex: scroll, copiedFlash: true)
            return .copyReply(text)
        default:
            return .none
        }
    }

    mutating func okLongPress() -> VoiceLoopEffect {
        guard case .reply(let target, _, _, _) = phase else { return .none }
        return .openWeb(target)
    }

    mutating func backShortPress() -> VoiceLoopEffect {
        switch phase {
        case .draft(var segs, let target, let eng, let lat, _, _):
            resetRefineState()
            if segs.count > 1 {
                segs.removeLast()
                draftSegments = segs
                phase = .draft(
                    segments: segs,
                    target: target,
                    engine: eng,
                    latencyMs: lat,
                    scrollIndex: max(0, segs.count - 1),
                    notice: "已撤销最后一句"
                )
                return .none
            } else {
                draftSegments = []
                phase = .idle
                return .close
            }
        case .sending:
            resetRefineState()
            draftSegments = []
            phase = .idle
            return .backgroundSending
        case .reply, .listening, .transcribing:
            resetRefineState()
            draftSegments = []
            phase = .idle
            return .close
        case .idle, .toast:
            return .none
        }
    }

    mutating func backLongPress() -> VoiceLoopEffect {
        resetRefineState()
        draftSegments = []
        phase = .idle
        return .close
    }

    mutating func updateSendingProgress(elapsedSeconds: Int) {
        guard case .sending(let target, let text, _) = phase else { return }
        phase = .sending(target: target, sentText: text, elapsedSeconds: elapsedSeconds)
    }

    mutating func handleReplyReceived(text: String) {
        guard case .sending(let target, _, _) = phase else { return }
        let cleaned = Self.cleanMarkdown(text)
        phase = .reply(target: target, text: cleaned, scrollIndex: 0, copiedFlash: false)
    }

    mutating func handleAgentSentAsync(target: VoiceTarget, customTargetName: String? = nil) {
        draftSegments = []
        partialText = ""
        partialEngine = nil
        let label = customTargetName ?? target.displayName
        phase = .toast(message: "已发送给 \(label)（异步）", isError: false)
    }

    mutating func handleSendFailed(_ message: String) {
        phase = .toast(message: message, isError: true)
    }

    mutating func showToast(_ message: String, isError: Bool = false) {
        resetRefineState()
        draftSegments = []
        phase = .toast(message: message, isError: isError)
    }

    mutating func resetToIdle() {
        resetRefineState()
        draftSegments = []
        phase = .idle
    }

    static func draftLines(for segments: [String]) -> [String] {
        segments.joined(separator: "\n")
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
    }

    static func replyLines(for text: String) -> [String] {
        text.components(separatedBy: .newlines)
    }

    /// 轻量整理 Markdown 符号，保留段落换行以便远距离阅读。
    static func cleanMarkdown(_ text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
        let cleaned: [String] = lines.map { raw in
            var s = raw
            // 去掉标题井号
            if let range = s.range(of: #"^\s{0,3}#{1,6}\s+"#, options: .regularExpression) {
                s.removeSubrange(range)
            }
            // 无序列表符号转圆点
            if let range = s.range(of: #"^(\s*)[-*]\s+"#, options: .regularExpression) {
                let indent = s[range].prefix { $0 == " " }
                s.replaceSubrange(range, with: "\(indent)• ")
            }
            s = s.replacingOccurrences(of: "**", with: "")
            s = s.replacingOccurrences(of: "__", with: "")
            s = s.replacingOccurrences(of: "`", with: "")
            return s
        }
        return cleaned.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - HUD 状态与控制器

@MainActor
final class VoiceHUDState: ObservableObject {
    @Published var phase: VoiceLoopPhase = .idle
    @Published var levelBars: [Float] = Array(repeating: 0.08, count: 14)
    @Published var elapsedSeconds: TimeInterval = 0
    @Published var partialText: String = ""
    @Published var existingDraftText: String = ""
    @Published var refineStatus: VoiceLoopMachine.RefineStatus = .idle
    @Published var canToggleRefineOriginal: Bool = false
}

@MainActor
final class VoiceHUDController {
    let state = VoiceHUDState()
    private var machine = VoiceLoopMachine()
    private let refiner: ASRRefiner
    private var activeRefineCancel: ASRRefiner.CancelHandler?
    private var panel: VoiceHUDPanel?
    private var previousFrontmostApp: NSRunningApplication?
    private var windowInjectWork: DispatchWorkItem?
    private var dismissWork: DispatchWorkItem?
    private var okHoldWork: DispatchWorkItem?
    private var backHoldWork: DispatchWorkItem?
    private var okDownInDraft = false
    private var okDownInReply = false
    private var okLongPressed = false
    private var backLongPressed = false
    private var lastCaptureActive = false

    private var activeSendToken: UUID?

    var defaultTargetProvider: () -> VoiceTarget = { .desktopAgent }
    var confirmBeforeSendProvider: () -> Bool = { true }
    var refineConfigProvider: () -> ASRRefineConfig = { ASRRefineConfig() }

    init(refiner: ASRRefiner = ASRRefiner()) {
        self.refiner = refiner
    }
    var onCaptureChanged: ((Bool) -> Void)?
    var onWillActivate: (() -> Void)?
    var onSendToAgent: ((VoiceTarget, String, UUID) -> Void)?
    var onInjectWindow: ((String) -> Void)?
    var onOpenWeb: ((VoiceTarget) -> Void)?
    var onDidSendToTarget: ((VoiceTarget) -> Void)?
    var onPhaseChanged: ((VoiceLoopPhase, String) -> Void)?

    private static let holdThreshold: TimeInterval = 0.45

    var isCapturingRemoteKeys: Bool {
        machine.phase.isCapturingRemoteKeys
    }

    /// 同步初始/配置变更后的默认目标（配置显式变更时覆盖记忆）。
    func syncTargetFromConfig(_ target: VoiceTarget) {
        machine.setLastSentTarget(target)
    }

    func showListening() {
        dismissWork?.cancel()
        windowInjectWork?.cancel()
        cancelActiveRefine()
        if case .idle = machine.phase {
            capturePreviousFrontmostApp()
        }
        state.elapsedSeconds = 0
        state.levelBars = Array(repeating: 0.08, count: 14)
        machine.beginListening(defaultTarget: defaultTargetProvider())
        syncStateAndPresent()
    }

    func updateLevel(rms: Float, elapsed: TimeInterval) {
        state.elapsedSeconds = elapsed
        var bars = state.levelBars
        bars.removeFirst()
        bars.append(min(1.0, max(0.08, rms * 4.5)))
        state.levelBars = bars
    }

    func updatePartialResult(text: String, engine: StandaloneASREngineKind) {
        machine.updatePartialResult(text: text, engine: engine)
        syncStateAndPresent()
    }

    func showRecognizing(engineHint: String = "Qwen3-ASR") {
        dismissWork?.cancel()
        machine.beginTranscribing(engineHint: engineHint)
        syncStateAndPresent()
    }

    func handleShortOrEmptyAudio() {
        dismissWork?.cancel()
        machine.handleShortOrEmptyAudio()
        syncStateAndPresent()
    }

    func handleASRResult(text: String, engine: StandaloneASREngineKind, latencyMs: Int) {
        dismissWork?.cancel()
        cancelActiveRefine()
        let effect = machine.handleASRResult(
            rawText: text,
            engine: engine,
            latencyMs: latencyMs,
            confirmBeforeSend: confirmBeforeSendProvider()
        )
        syncStateAndPresent()
        execute(effect)
        if case .none = effect, case .draft = machine.phase {
            startAsyncRefineIfNeeded()
        }
    }

    private func cancelActiveRefine() {
        activeRefineCancel?()
        activeRefineCancel = nil
    }

    private func startAsyncRefineIfNeeded() {
        let cfg = refineConfigProvider()
        guard cfg.enabled else { return }
        guard let req = machine.beginRefining() else { return }
        syncStateAndPresent()
        cancelActiveRefine()
        activeRefineCancel = refiner.refine(
            text: req.text,
            mode: req.mode,
            target: req.target,
            config: cfg
        ) { [weak self] result in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.machine.refineGeneration == req.generation {
                    self.activeRefineCancel = nil
                }
                let applied = self.machine.applyRefineResult(result, generation: req.generation)
                if applied || self.machine.refineGeneration == req.generation {
                    self.syncStateAndPresent()
                }
            }
        }
    }

    func handleASRFailed(_ errorMessage: String) {
        dismissWork?.cancel()
        let effect = machine.handleASRFailed(
            errorMessage: errorMessage,
            confirmBeforeSend: confirmBeforeSendProvider()
        )
        syncStateAndPresent()
        if case .none = effect, case .toast = machine.phase {
            scheduleAutoDismiss(after: 3.5)
        } else {
            execute(effect)
        }
    }

    func handleAgentSentAsync(token: UUID, target: VoiceTarget, customTargetName: String? = nil) {
        guard activeSendToken == token else { return }
        activeSendToken = nil
        dismissWork?.cancel()
        machine.handleAgentSentAsync(target: target, customTargetName: customTargetName)
        syncStateAndPresent()
        scheduleAutoDismiss(after: 1.2)
    }

    func updateSendingProgress(token: UUID, elapsedSeconds: Int) {
        guard activeSendToken == token else { return }
        machine.updateSendingProgress(elapsedSeconds: elapsedSeconds)
        syncStateAndPresent()
    }

    func handleAgentReply(token: UUID, replyText: String) {
        guard activeSendToken == token else { return }
        dismissWork?.cancel()
        machine.handleReplyReceived(text: replyText)
        syncStateAndPresent()
    }

    func handleAgentTimeout(token: UUID) {
        guard activeSendToken == token else { return }
        machine.showToast("等待回复超时，请在 T3 查看", isError: true)
        syncStateAndPresent()
        scheduleAutoDismiss(after: 4.0)
    }

    func handleAgentFailed(token: UUID, error: String) {
        guard activeSendToken == token else { return }
        machine.handleSendFailed("发送失败: \(error)")
        syncStateAndPresent()
        scheduleAutoDismiss(after: 4.5)
    }

    func showError(_ message: String) {
        dismissWork?.cancel()
        machine.showToast(message, isError: true)
        syncStateAndPresent()
        scheduleAutoDismiss(after: 3.5)
    }

    func hide() {
        dismissWork?.cancel()
        dismissWork = nil
        cancelActiveRefine()
        cancelHoldTimers()
        activeSendToken = nil
        machine.resetToIdle()
        syncStateAndPresent()
    }

    // MARK: - 遥控器实体键接管（uiCapture 回调）

    func handleRemoteKey(_ event: ButtonEvent) {
        if event.isDown {
            handleRemoteKeyDown(event.key)
        } else {
            handleRemoteKeyUp(event.key)
        }
    }

    private func handleRemoteKeyDown(_ key: RemoteKey) {
        switch key {
        case .left:
            machine.switchTarget(delta: -1)
            syncStateAndPresent()
        case .right:
            machine.switchTarget(delta: 1)
            syncStateAndPresent()
        case .up:
            machine.scroll(delta: -1)
            syncStateAndPresent()
        case .down:
            machine.scroll(delta: 1)
            syncStateAndPresent()
        case .ok:
            switch machine.phase {
            case .draft:
                okDownInDraft = true
            case .reply:
                okDownInReply = true
                okLongPressed = false
                okHoldWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.okDownInReply else { return }
                    self.okLongPressed = true
                    let effect = self.machine.okLongPress()
                    self.syncStateAndPresent()
                    self.execute(effect)
                }
                okHoldWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdThreshold, execute: work)
            default:
                break
            }
        case .back:
            if case .draft = machine.phase {
                backLongPressed = false
                backHoldWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.backLongPressed = true
                    let effect = self.machine.backLongPress()
                    self.syncStateAndPresent()
                    self.execute(effect)
                }
                backHoldWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdThreshold, execute: work)
            } else {
                let effect = machine.backShortPress()
                syncStateAndPresent()
                execute(effect)
            }
        default:
            // 其余键（含 voice / menu / home / tv / vol / power）一律吞掉，严禁泄漏到底层桌面窗口
            break
        }
    }

    private func handleRemoteKeyUp(_ key: RemoteKey) {
        switch key {
        case .ok:
            okHoldWork?.cancel()
            okHoldWork = nil
            if okDownInDraft {
                okDownInDraft = false
                let effect = machine.okShortPress()
                syncStateAndPresent()
                execute(effect)
            } else if okDownInReply {
                okDownInReply = false
                if !okLongPressed {
                    let effect = machine.okShortPress()
                    syncStateAndPresent()
                    execute(effect)
                }
            }
        case .back:
            backHoldWork?.cancel()
            backHoldWork = nil
            if case .draft = machine.phase, !backLongPressed {
                let effect = machine.backShortPress()
                syncStateAndPresent()
                execute(effect)
            }
            backLongPressed = false
        case .menu:
            if case .draft = machine.phase, machine.toggleRefineOriginal() {
                syncStateAndPresent()
            }
        default:
            break
        }
    }

    // MARK: - 动作副作用与面板控制

    private func execute(_ effect: VoiceLoopEffect) {
        switch effect {
        case .none:
            break
        case .injectWindow(let text):
            cancelActiveRefine()
            onDidSendToTarget?(.window)
            // 若用户曾点进 HUD 用键盘改字，先切回原前台窗口并短暂等待，再粘贴避免粘到 HUD 自身
            let myPid = ProcessInfo.processInfo.processIdentifier
            let miRemoteIsFront = NSApp.isActive
                || (panel?.isKeyWindow == true)
                || (NSWorkspace.shared.frontmostApplication?.processIdentifier == myPid)
            if miRemoteIsFront, let targetApp = previousFrontmostApp, !targetApp.isTerminated {
                panel?.resignKey()
                targetApp.activate()
                windowInjectWork?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    self?.onInjectWindow?(text)
                }
                windowInjectWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80), execute: work)
            } else {
                onInjectWindow?(text)
            }
            scheduleAutoDismiss(after: 1.2)
        case .sendToAgent(let target, let text):
            cancelActiveRefine()
            onDidSendToTarget?(target)
            let token = UUID()
            activeSendToken = token
            if target == .desktopAgent {
                restorePreviousFrontmostAppIfHUDWasKey()
                panel?.orderOut(nil)
            }
            onSendToAgent?(target, text, token)
        case .copyReply(let text):
            TextInjector.copyToClipboard(text)
        case .openWeb(let target):
            onOpenWeb?(target)
        case .backgroundSending:
            cancelActiveRefine()
            activeSendToken = nil
            cancelHoldTimers()
        case .close:
            cancelActiveRefine()
            activeSendToken = nil
            cancelHoldTimers()
        }
    }

    private func capturePreviousFrontmostApp() {
        let myPid = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != myPid {
            previousFrontmostApp = front
        }
    }

    private func restorePreviousFrontmostAppIfHUDWasKey() {
        let hudWasKey = panel?.isKeyWindow == true || NSApp.isActive
        if hudWasKey, let targetApp = previousFrontmostApp, !targetApp.isTerminated {
            targetApp.activate()
        }
    }

    private func updateDraftText(_ newText: String) {
        let prevHeight = estimatedHeight()
        machine.updateDraftText(newText)
        if machine.hasManualEdit {
            cancelActiveRefine()
        }
        state.phase = machine.phase
        state.existingDraftText = machine.draftSegments.joined(separator: "\n")
        state.refineStatus = machine.refineStatus
        state.canToggleRefineOriginal = machine.canToggleRefineOriginal
        let nextHeight = estimatedHeight()
        if abs(nextHeight - prevHeight) >= 1, let p = panel {
            let screen = NSScreen.main ?? NSScreen.screens.first
            let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
            let width: CGFloat = 540
            let x = visible.midX - width / 2
            let y = visible.minY + 48
            p.setFrame(NSRect(x: x, y: y, width: width, height: nextHeight), display: true)
        }
    }

    private func activateDraftEditorFocus() {
        let p = ensurePanel()
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        if !p.isKeyWindow {
            p.makeKeyAndOrderFront(nil)
        }
    }

    private func syncStateAndPresent() {
        state.phase = machine.phase
        state.partialText = machine.partialText
        state.existingDraftText = machine.draftSegments.joined(separator: "\n")
        state.refineStatus = machine.refineStatus
        state.canToggleRefineOriginal = machine.canToggleRefineOriginal
        onPhaseChanged?(machine.phase, machine.partialText)
        let shouldCapture = machine.phase.isCapturingRemoteKeys
        if shouldCapture != lastCaptureActive {
            lastCaptureActive = shouldCapture
            if shouldCapture {
                if previousFrontmostApp == nil {
                    capturePreviousFrontmostApp()
                }
                onWillActivate?()
            } else {
                cancelHoldTimers()
            }
            onCaptureChanged?(shouldCapture)
        }
        if case .idle = machine.phase {
            restorePreviousFrontmostAppIfHUDWasKey()
            panel?.orderOut(nil)
            previousFrontmostApp = nil
        } else {
            presentPanel()
        }
    }

    private func cancelHoldTimers() {
        okHoldWork?.cancel()
        okHoldWork = nil
        backHoldWork?.cancel()
        backHoldWork = nil
        okDownInDraft = false
        okDownInReply = false
        okLongPressed = false
        backLongPressed = false
    }

    private func scheduleAutoDismiss(after seconds: TimeInterval) {
        dismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.hide()
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func presentPanel() {
        let p = ensurePanel()
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let width: CGFloat = 540
        let height: CGFloat = estimatedHeight()
        let x = visible.midX - width / 2
        let y = visible.minY + 48
        p.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        p.orderFrontRegardless()
    }

    private func estimatedHeight() -> CGFloat {
        switch state.phase {
        case .idle:
            return 84
        case .listening, .transcribing:
            let hasLiveText = !state.partialText.isEmpty || !state.existingDraftText.isEmpty
            if !hasLiveText { return 92 }
            let combined = [state.existingDraftText, state.partialText].filter { !$0.isEmpty }.joined(separator: "\n")
            let estLines = max(2, min(6, combined.components(separatedBy: .newlines).count + combined.count / 24))
            return 104 + CGFloat(estLines) * 24
        case .toast:
            return 92
        case .draft(let segs, _, _, _, _, let notice):
            let joined = segs.joined(separator: "\n")
            let estLines = max(2, min(8, joined.components(separatedBy: .newlines).count + joined.count / 26))
            return 134 + CGFloat(estLines) * 24 + (notice != nil ? 24 : 0)
        case .sending:
            return 154
        case .reply(_, let text, _, _):
            let lines = max(4, min(14, VoiceLoopMachine.replyLines(for: text).count))
            return 126 + CGFloat(lines) * 22
        }
    }

    private func ensurePanel() -> VoiceHUDPanel {
        if let panel { return panel }
        let p = VoiceHUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 180),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // 严格高于普通 .floating 浮窗，低于 OverlayCenter（.statusBar）
        p.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.contentView = NSHostingView(rootView: VoiceHUDView(
            state: state,
            onSelectTarget: { [weak self] target in
                self?.machine.selectTarget(target)
                self?.syncStateAndPresent()
            },
            onDraftChange: { [weak self] newText in
                self?.updateDraftText(newText)
            },
            onRequestEditorFocus: { [weak self] in
                self?.activateDraftEditorFocus()
            },
            onSend: { [weak self] in
                guard let self else { return }
                let effect = self.machine.okShortPress()
                self.syncStateAndPresent()
                self.execute(effect)
            },
            onCopy: { [weak self] in
                guard let self else { return }
                let effect = self.machine.okShortPress()
                self.syncStateAndPresent()
                self.execute(effect)
            },
            onOpenWeb: { [weak self] target in
                self?.onOpenWeb?(target)
            },
            onToggleRefineOriginal: { [weak self] in
                guard let self else { return }
                if self.machine.toggleRefineOriginal() {
                    self.syncStateAndPresent()
                }
            },
            onClose: { [weak self] in
                self?.hide()
            }
        ))
        panel = p
        return p
    }
}

// MARK: - SwiftUI 浮层视图（大字高对比）

private struct VoiceHUDView: View {
    @ObservedObject var state: VoiceHUDState
    let onSelectTarget: (VoiceTarget) -> Void
    let onDraftChange: (String) -> Void
    let onRequestEditorFocus: () -> Void
    let onSend: () -> Void
    let onCopy: () -> Void
    let onOpenWeb: (VoiceTarget) -> Void
    let onToggleRefineOriginal: () -> Void
    let onClose: () -> Void

    var body: some View {
        Group {
            switch state.phase {
            case .idle:
                EmptyView()

            case .listening(let target, let hasDraft):
                let titleLabel = target.displayName
                let accent = targetColor(target)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 14) {
                        Circle()
                            .fill(accent)
                            .frame(width: 12, height: 12)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(hasDraft ? "继续说话追加 · \(titleLabel)" : "正在聆听 · \(titleLabel)")
                                .font(.system(size: 15, weight: .semibold))
                            Text(String(format: "%.1fs · 松开语音键完成", state.elapsedSeconds))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        HStack(spacing: 3) {
                            ForEach(Array(state.levelBars.enumerated()), id: \.offset) { _, level in
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(accent)
                                    .frame(width: 4, height: max(6, CGFloat(level) * 32))
                            }
                        }
                        .frame(height: 32)
                    }

                    if !state.existingDraftText.isEmpty || !state.partialText.isEmpty {
                        liveTranscriptPreview(showBreathingCursor: true, accentColor: accent)
                    }
                }

            case .transcribing(let target, let engineHint, _):
                let accent = targetColor(target)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        Text("⚡ 定稿中… (\(engineHint))")
                            .font(.system(size: 15, weight: .medium))
                        Spacer()
                        targetBadge(target)
                    }

                    if !state.existingDraftText.isEmpty || !state.partialText.isEmpty {
                        liveTranscriptPreview(showBreathingCursor: false, accentColor: accent)
                    }
                }

            case .draft(let segments, let target, let engine, let latencyMs, let scrollIndex, let notice):
                let draftText = segments.joined(separator: "\n")
                VStack(alignment: .leading, spacing: 10) {
                    // 顶部大字胶囊切换栏
                    HStack(spacing: 8) {
                        ForEach(VoiceTarget.allCases, id: \.self) { item in
                            let selected = item == target
                            Button { onSelectTarget(item) } label: {
                                Text(item.displayName)
                                    .font(.system(size: 13, weight: selected ? .bold : .medium))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(
                                        Capsule().fill(selected ? targetColor(item) : Color.primary.opacity(0.08))
                                    )
                                    .foregroundStyle(selected ? Color.white : Color.primary)
                            }
                            .buttonStyle(.plain)
                        }
                        Spacer()
                        refineStatusView
                        if let engine, let latencyMs {
                            Text("\(engine.rawValue) \(latencyMs)ms")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let notice {
                        Text(notice)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.orange)
                    }

                    // 中部大字可编辑草稿区（点击激活面板为 Key Window，随时键盘精修）
                    ZStack(alignment: .topLeading) {
                        if draftText.isEmpty {
                            Text("输入或继续说话…")
                                .font(.system(size: 18, weight: .medium))
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 6)
                                .allowsHitTesting(false)
                        }
                        DraftTextEditor(
                            text: draftText,
                            scrollIndex: scrollIndex,
                            accentColor: NSColor(targetColor(target)),
                            onTextChange: onDraftChange,
                            onRequestFocus: onRequestEditorFocus,
                            onSend: onSend,
                            onCancel: onClose
                        )
                        .frame(minHeight: 54, maxHeight: 190)
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.primary.opacity(0.045))
                    )

                    Divider().opacity(0.4)

                    // 底部遥控器 + 键盘提示条
                    HStack {
                        Text("点击文字可键盘编辑 · Enter / OK 发送 · 语音追加 · ◀▶ 切目标")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("发送", action: onSend)
                            .controlSize(.small)
                            .buttonStyle(.borderedProminent)
                    }
                }

            case .sending(let target, let sentText, let elapsed):
                let sendingLabel = target.displayName
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("\(sendingLabel)思考中… \(elapsed)s")
                            .font(.system(size: 15, weight: .semibold))
                            .monospacedDigit()
                        Spacer()
                        targetBadge(target)
                    }
                    Text(sentText)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Divider().opacity(0.4)
                    HStack {
                        Text("返回 收起（后台继续执行）")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("T3 打开") { onOpenWeb(target) }
                            .controlSize(.small)
                    }
                }

            case .reply(let target, let text, let scrollIndex, let copiedFlash):
                let lines = VoiceLoopMachine.replyLines(for: text)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.bubble.fill")
                            .foregroundStyle(targetColor(target))
                        Text("\(target.displayName) 回复")
                            .font(.system(size: 14, weight: .bold))
                        if copiedFlash {
                            Text("已复制回复")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.green.opacity(0.22)))
                                .foregroundStyle(.green)
                        }
                        Spacer()
                        Button("关闭", action: onClose)
                            .buttonStyle(.borderless)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(lines.enumerated()), id: \.offset) { idx, line in
                                    Text(line.isEmpty ? " " : line)
                                        .font(.system(size: 16))
                                        .foregroundStyle(.primary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .id(idx)
                                }
                            }
                        }
                        .frame(maxHeight: 280)
                        .onChange(of: scrollIndex) { _, newIdx in
                            withAnimation(.easeOut(duration: 0.15)) {
                                proxy.scrollTo(min(newIdx, max(0, lines.count - 1)), anchor: .top)
                            }
                        }
                    }

                    Divider().opacity(0.4)

                    HStack {
                        Text("语音 追问 · ▲▼ 翻页 · OK 复制（长按打开T3） · 返回 关闭")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button(copiedFlash ? "已复制" : "复制", action: onCopy)
                            .controlSize(.small)
                    }
                }

            case .toast(let message, let isError):
                HStack(spacing: 10) {
                    Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(isError ? .orange : .green)
                    Text(message)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(2)
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThickMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(.white.opacity(0.22), lineWidth: 1)
                )
        )
        .padding(6)
    }

    @ViewBuilder
    private func liveTranscriptPreview(showBreathingCursor: Bool, accentColor: Color) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if !state.existingDraftText.isEmpty {
                        Text(state.existingDraftText)
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.75))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !state.partialText.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: 2) {
                            Text(state.partialText)
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(.primary)
                            if showBreathingCursor {
                                BreathingCursorView(color: accentColor)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Color.clear
                        .frame(height: 1)
                        .id("live-bottom")
                }
            }
            .frame(maxHeight: 150)
            .onChange(of: state.partialText) { _, _ in
                withAnimation(.easeOut(duration: 0.12)) {
                    proxy.scrollTo("live-bottom", anchor: .bottom)
                }
            }
        }
    }

    private func targetColor(_ target: VoiceTarget) -> Color {
        switch target {
        case .desktopAgent:  return .orange
        case .customWebhook: return .purple
        case .window:        return .green
        }
    }

    private func targetBadge(_ target: VoiceTarget) -> some View {
        Text(target.displayName)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule().fill(targetColor(target).opacity(0.22)))
            .foregroundStyle(targetColor(target))
    }

    @ViewBuilder
    private var refineStatusView: some View {
        switch state.refineStatus {
        case .idle:
            EmptyView()
        case .refining:
            Text("✨ 润色中…")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .foregroundStyle(.secondary)
        case .refined(let providerLabel, let showingRefined):
            if state.canToggleRefineOriginal {
                Button(action: onToggleRefineOriginal) {
                    let badge = showingRefined
                        ? (providerLabel.map { "✨ 已润色 · \($0)" } ?? "✨ 已润色")
                        : "原文"
                    let hint = showingRefined ? "Menu 还原原文" : "Menu 用润色稿"
                    HStack(spacing: 4) {
                        Text(badge)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(showingRefined ? Color.accentColor : Color.secondary)
                        Text(hint)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct BreathingCursorView: View {
    let color: Color
    @State private var visible = true

    var body: some View {
        RoundedRectangle(cornerRadius: 1.5)
            .fill(color)
            .frame(width: 3, height: 18)
            .opacity(visible ? 0.95 : 0.2)
            .animation(.easeInOut(duration: 0.55).repeatForever(autoreverses: true), value: visible)
            .onAppear { visible = false }
    }
}

/// 草稿区底层 AppKit 文本视图：支持首次点击即激活 HUD 为 Key Window、Enter/⌘Enter 发送、
/// Shift+Enter 换行、Esc 取消，以及中文输入法组合态保护。
private final class DraftNSTextView: NSTextView {
    var onRequestFocus: (() -> Void)?
    var onSend: (() -> Void)?
    var onCancel: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onRequestFocus?()
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self {
            let action = VoiceLoopMachine.resolveDraftKeyAction(
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags,
                hasMarkedText: hasMarkedText()
            )
            switch action {
            case .send:
                onSend?()
                return true
            case .cancel:
                onCancel?()
                return true
            case .insertNewline, .passThrough:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let action = VoiceLoopMachine.resolveDraftKeyAction(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags,
            hasMarkedText: hasMarkedText()
        )
        switch action {
        case .send:
            onSend?()
        case .insertNewline:
            insertNewline(nil)
        case .cancel:
            onCancel?()
        case .passThrough:
            super.keyDown(with: event)
        }
    }
}

private struct DraftTextEditor: NSViewRepresentable {
    let text: String
    let scrollIndex: Int
    let accentColor: NSColor
    let onTextChange: (String) -> Void
    let onRequestFocus: () -> Void
    let onSend: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder

        let textView = DraftNSTextView()
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.usesFindBar = false
        textView.allowsUndo = true
        textView.isEditable = true
        textView.isSelectable = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.font = .systemFont(ofSize: 18, weight: .medium)
        textView.textColor = .labelColor
        textView.insertionPointColor = accentColor
        textView.textContainerInset = NSSize(width: 2, height: 4)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.delegate = context.coordinator
        textView.string = text
        textView.onRequestFocus = onRequestFocus
        textView.onSend = onSend
        textView.onCancel = onCancel

        scrollView.documentView = textView
        context.coordinator.textView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = context.coordinator.textView else { return }
        context.coordinator.parent = self
        textView.onRequestFocus = onRequestFocus
        textView.onSend = onSend
        textView.onCancel = onCancel
        textView.insertionPointColor = accentColor

        // 仅在外部状态变化（语音追加、遥控删句、异步润色/还原）且非输入法组合态时同步文本，避免打断光标与拼音候选
        if textView.string != text && !textView.hasMarkedText() {
            context.coordinator.isProgrammaticUpdate = true
            textView.string = text
            let end = (text as NSString).length
            textView.setSelectedRange(NSRange(location: end, length: 0))
            textView.scrollRangeToVisible(NSRange(location: end, length: 0))
            context.coordinator.isProgrammaticUpdate = false
        }

        if context.coordinator.lastScrollIndex != scrollIndex {
            context.coordinator.lastScrollIndex = scrollIndex
            let lines = text.components(separatedBy: .newlines)
            if !lines.isEmpty {
                let targetLine = max(0, min(lines.count - 1, scrollIndex))
                var charOffset = 0
                for i in 0..<targetLine {
                    charOffset += (lines[i] as NSString).length + 1
                }
                let len = (lines[targetLine] as NSString).length
                textView.scrollRangeToVisible(NSRange(location: charOffset, length: len))
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: DraftTextEditor
        weak var textView: DraftNSTextView?
        var lastScrollIndex: Int = 0
        var isProgrammaticUpdate = false

        init(_ parent: DraftTextEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard !isProgrammaticUpdate,
                  let tv = notification.object as? NSTextView else { return }
            parent.onTextChange(tv.string)
        }
    }
}
