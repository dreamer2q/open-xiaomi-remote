import SwiftUI
import AppKit

// MARK: - 顶部居中悬浮进度胶囊 & 持久执行报告卡（零抢焦点、Apple 深色磨砂风）

private final class CUAHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class CUAHUDViewModel: ObservableObject {
    enum Mode: Equatable {
        case hidden
        case running(step: Int, maxSteps: Int, detail: String)
        case confirming(reason: String)
        case report(result: CUAExecutionResult)
    }

    @Published var mode: Mode = .hidden
    @Published var copiedToast: Bool = false
}

@MainActor
final class CUAHUDController {
    static let compactWidth: CGFloat = 460
    static let compactHeight: CGFloat = 54
    static let reportWidth: CGFloat = 540
    static let reportMinHeight: CGFloat = 150
    static let reportMaxHeight: CGFloat = 360
    static let reportAutoDismissSeconds: TimeInterval = 60.0

    private let viewModel = CUAHUDViewModel()
    private var panel: CUAHUDPanel?
    private var autoDismissWork: DispatchWorkItem?
    private var copiedToastResetWork: DispatchWorkItem?
    private var escKeyMonitor: Any?
    private var pendingConfirmRespond: ((Bool) -> Void)?
    private let presentUI: Bool
    private let copyHandler: (String) -> Void

    var onCancelRequested: (() -> Void)?
    var onCaptureChanged: (() -> Void)?
    var onOpenHistory: (() -> Void)?

    init(
        presentUI: Bool = true,
        copyHandler: ((String) -> Void)? = nil
    ) {
        self.presentUI = presentUI
        self.copyHandler = copyHandler ?? { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    deinit {
        if let monitor = escKeyMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    var currentMode: CUAHUDViewModel.Mode { viewModel.mode }
    var copiedToastVisible: Bool { viewModel.copiedToast }

    var isRunning: Bool {
        if case .running = viewModel.mode { return true }
        return false
    }

    var isConfirming: Bool {
        if case .confirming = viewModel.mode { return true }
        return false
    }

    var isShowingReport: Bool {
        if case .report = viewModel.mode { return true }
        return false
    }

    var isCapturingRemoteKeys: Bool {
        isRunning || isConfirming || isShowingReport
    }

    func handleProgress(_ event: CUAProgressEvent) {
        cancelTimers()

        switch event {
        case .started(_, let maxSteps):
            removeEscMonitor()
            viewModel.copiedToast = false
            viewModel.mode = .running(step: 1, maxSteps: maxSteps, detail: "准备观察桌面…")
            presentPanelIfNeeded()
            onCaptureChanged?()

        case .step(let current, let maxSteps, let description):
            removeEscMonitor()
            viewModel.copiedToast = false
            viewModel.mode = .running(step: current, maxSteps: maxSteps, detail: description)
            presentPanelIfNeeded()
            onCaptureChanged?()

        case .awaitingConfirm(let reason):
            removeEscMonitor()
            viewModel.copiedToast = false
            viewModel.mode = .confirming(reason: reason)
            presentPanelIfNeeded()
            onCaptureChanged?()

        case .finished(let summary):
            let fallback = CUAExecutionResult(
                ok: true,
                status: "finished",
                message: summary,
                stepsCompleted: 0,
                model: "",
                totalDurationMs: 0,
                steps: []
            )
            showReport(fallback)

        case .failed(let reason):
            let fallback = CUAExecutionResult(
                ok: false,
                status: "failed",
                message: reason,
                stepsCompleted: 0,
                model: "",
                totalDurationMs: 0,
                steps: []
            )
            showReport(fallback)

        case .cancelled(let reason):
            let fallback = CUAExecutionResult(
                ok: false,
                status: "cancelled",
                message: reason,
                stepsCompleted: 0,
                model: "",
                totalDurationMs: 0,
                steps: []
            )
            showReport(fallback)
        }
    }

    func showReport(_ result: CUAExecutionResult) {
        cancelTimers()
        pendingConfirmRespond = nil
        viewModel.copiedToast = false
        viewModel.mode = .report(result: result)
        presentPanelIfNeeded()
        installEscMonitorIfNeeded()
        onCaptureChanged?()
        scheduleAutoDismiss(after: Self.reportAutoDismissSeconds)
    }

    func requestConfirm(reason: String, respond: @escaping @Sendable (Bool) -> Void) {
        cancelTimers()
        removeEscMonitor()
        viewModel.copiedToast = false
        pendingConfirmRespond = respond
        viewModel.mode = .confirming(reason: reason)
        presentPanelIfNeeded()
        onCaptureChanged?()
    }

    func handleRemoteKey(_ event: ButtonEvent) {
        guard event.isDown else { return }
        switch viewModel.mode {
        case .confirming:
            switch event.key {
            case .ok:
                let cb = pendingConfirmRespond
                pendingConfirmRespond = nil
                cb?(true)
            case .back:
                let cb = pendingConfirmRespond
                pendingConfirmRespond = nil
                cb?(false)
            default:
                break
            }
        case .running:
            if event.key == .back {
                onCancelRequested?()
            }
        case .report:
            switch event.key {
            case .ok:
                copyCurrentReportResult()
            case .back:
                hide()
            default:
                break
            }
        case .hidden:
            break
        }
    }

    func copyCurrentReportResult() {
        guard case .report(let result) = viewModel.mode else { return }
        copyHandler(result.message)
        viewModel.copiedToast = true
        copiedToastResetWork?.cancel()
        let reset = DispatchWorkItem { [weak self] in
            self?.viewModel.copiedToast = false
        }
        copiedToastResetWork = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: reset)
        scheduleAutoDismiss(after: Self.reportAutoDismissSeconds)
    }

    func hide() {
        cancelTimers()
        removeEscMonitor()
        pendingConfirmRespond = nil
        viewModel.copiedToast = false
        viewModel.mode = .hidden
        panel?.orderOut(nil)
        onCaptureChanged?()
    }

    static func panelSize(for mode: CUAHUDViewModel.Mode) -> CGSize {
        switch mode {
        case .hidden, .running, .confirming:
            return CGSize(width: compactWidth, height: compactHeight)
        case .report(let result):
            let msgLines = result.message.components(separatedBy: "\n").reduce(0) { acc, line in
                acc + max(1, Int(ceil(Double(max(1, line.count)) / 34.0)))
            }
            let messageHeight = min(168, max(44, CGFloat(msgLines) * 20))
            let stepsHeight: CGFloat = result.steps.isEmpty
                ? 0
                : min(76, 20 + CGFloat((result.steps.count + 2) / 3) * 22)
            let total = 40 + messageHeight + stepsHeight + 34 + 34
            let clamped = min(reportMaxHeight, max(reportMinHeight, total))
            return CGSize(width: reportWidth, height: clamped)
        }
    }

    private func cancelTimers() {
        autoDismissWork?.cancel()
        autoDismissWork = nil
        copiedToastResetWork?.cancel()
        copiedToastResetWork = nil
    }

    private func scheduleAutoDismiss(after seconds: TimeInterval) {
        autoDismissWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.hide()
        }
        autoDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func installEscMonitorIfNeeded() {
        guard presentUI, escKeyMonitor == nil else { return }
        escKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // 53 = Escape
            guard event.keyCode == 53 else { return }
            DispatchQueue.main.async {
                self?.hide()
            }
        }
    }

    private func removeEscMonitor() {
        if let monitor = escKeyMonitor {
            NSEvent.removeMonitor(monitor)
            escKeyMonitor = nil
        }
    }

    private func presentPanelIfNeeded() {
        guard presentUI else { return }
        let p = ensurePanel()
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let size = Self.panelSize(for: viewModel.mode)
        let x = visible.midX - size.width / 2
        let y = visible.maxY - size.height - 18
        p.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        p.orderFrontRegardless()
    }

    private func ensurePanel() -> CUAHUDPanel {
        if let panel { return panel }
        let p = CUAHUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.compactWidth, height: Self.compactHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isMovableByWindowBackground = false
        p.hidesOnDeactivate = false

        let root = CUAHUDCapsuleView(
            viewModel: viewModel,
            onApprove: { [weak self] in
                let cb = self?.pendingConfirmRespond
                self?.pendingConfirmRespond = nil
                cb?(true)
            },
            onReject: { [weak self] in
                if case .confirming = self?.viewModel.mode {
                    let cb = self?.pendingConfirmRespond
                    self?.pendingConfirmRespond = nil
                    cb?(false)
                } else {
                    self?.onCancelRequested?()
                }
            },
            onCopy: { [weak self] in
                self?.copyCurrentReportResult()
            },
            onOpenHistory: { [weak self] in
                let openHistory = self?.onOpenHistory
                self?.hide()
                openHistory?()
            },
            onClose: { [weak self] in
                self?.hide()
            }
        )
        p.contentView = NSHostingView(rootView: root)
        self.panel = p
        return p
    }
}

private struct CUAHUDCapsuleView: View {
    @ObservedObject var viewModel: CUAHUDViewModel
    let onApprove: () -> Void
    let onReject: () -> Void
    let onCopy: () -> Void
    let onOpenHistory: () -> Void
    let onClose: () -> Void

    var body: some View {
        let size = CUAHUDController.panelSize(for: viewModel.mode)
        Group {
            switch viewModel.mode {
            case .hidden:
                EmptyView()

            case .running(let step, let maxSteps, let detail):
                capsuleShell(accent: .blue) {
                    HStack(spacing: 10) {
                        Text("🤖 第 \(step)/\(maxSteps) 步")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                        Text("· \(detail)")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 8)
                        Button(action: onReject) {
                            Text("Back 急停")
                                .font(.system(size: 11, weight: .medium))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(.white.opacity(0.14)))
                                .foregroundStyle(.white.opacity(0.84))
                        }
                        .buttonStyle(.plain)
                    }
                }

            case .confirming(let reason):
                capsuleShell(accent: .orange) {
                    HStack(spacing: 10) {
                        Text("⚠️ 确认：\(reason)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 8)
                        HStack(spacing: 6) {
                            Button(action: onApprove) {
                                Text("OK 放行")
                                    .font(.system(size: 11, weight: .semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(Color.orange.opacity(0.85)))
                                    .foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)
                            Button(action: onReject) {
                                Text("Back 取消")
                                    .font(.system(size: 11, weight: .medium))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(.white.opacity(0.14)))
                                    .foregroundStyle(.white.opacity(0.84))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

            case .report(let result):
                reportCardView(result: result)
            }
        }
        .frame(width: size.width, height: size.height)
    }

    private func reportMeta(for status: String) -> (icon: String, title: String, accent: Color) {
        switch status {
        case "finished":
            return ("✓", "执行完成", .green)
        case "denied":
            return ("⛔", "已拦截", .red)
        case "cancelled":
            return ("⏹", "已取消", .orange)
        case "timeout":
            return ("⏱", "执行超时", .orange)
        default:
            return ("✕", "未完成", .red)
        }
    }

    @ViewBuilder
    private func reportCardView(result: CUAExecutionResult) -> some View {
        let meta = reportMeta(for: result.status)
        let durationSec = String(format: "%.1fs", Double(result.totalDurationMs) / 1000.0)

        VStack(alignment: .leading, spacing: 10) {
            // 1. 顶部状态栏
            HStack(spacing: 8) {
                Text(meta.icon)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(meta.accent)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(meta.accent.opacity(0.18)))

                Text(meta.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)

                Spacer()

                if result.stepsCompleted > 0 || result.totalDurationMs > 0 {
                    Text("\(result.stepsCompleted) 步 · \(durationSec)")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.62))
                }
            }

            Divider().overlay(.white.opacity(0.10))

            // 2. 结果正文区（多行完整展示，超出可滚动）
            ScrollView(.vertical, showsIndicators: true) {
                Text(result.message.isEmpty ? "（无返回内容）" : result.message)
                    .font(.system(size: 13.5, weight: .regular))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 168)

            // 3. 步骤轨迹区
            if !result.steps.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(result.steps.enumerated()), id: \.offset) { _, step in
                            HStack(spacing: 4) {
                                Text("\(step.step). \(step.action)")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                Text(step.ok ? "✓" : "✕")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(step.ok ? Color.green : Color.red)
                            }
                            .foregroundStyle(.white.opacity(0.82))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(.white.opacity(0.08))
                            )
                        }
                    }
                }
                .frame(height: 24)
            }

            // 4. 底部交互提示条
            HStack(spacing: 8) {
                if viewModel.copiedToast {
                    Text("✓ 已复制结果到剪贴板")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.green)
                } else {
                    Text("OK 复制结果 · Back / Esc 关闭")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.58))
                }

                Spacer()

                Button(action: onCopy) {
                    Text("复制")
                        .font(.system(size: 11.5, weight: .semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(meta.accent.opacity(0.24)))
                        .foregroundStyle(.white.opacity(0.92))
                }
                .buttonStyle(.plain)

                Button("历史目录", action: onOpenHistory)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .buttonStyle(.plain)

                Button(action: onClose) {
                    Text("关闭")
                        .font(.system(size: 11.5, weight: .medium))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(.white.opacity(0.12)))
                        .foregroundStyle(.white.opacity(0.84))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(nsColor: NSColor(calibratedWhite: 0.10, alpha: 0.90)))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(meta.accent.opacity(0.42), lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(0.45), radius: 18, y: 6)
    }

    @ViewBuilder
    private func capsuleShell<Content: View>(accent: Color, @ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                Capsule()
                    .fill(Color.black.opacity(0.82))
                    .overlay(
                        Capsule().strokeBorder(accent.opacity(0.55), lineWidth: 1)
                    )
            )
            .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
    }
}
