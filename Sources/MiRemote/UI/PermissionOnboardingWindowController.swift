import AppKit
import SwiftUI

// MARK: - 首次权限申请与权限中心窗口（原生 Apple 极简风格 · 1.5s 实时轮询）

@MainActor
final class PermissionOnboardingViewModel: ObservableObject {
    @Published var snapshot: PermissionSnapshot = PermissionManager.snapshot()
    @Published var requestedRestartHint: Bool = false

    func refresh() {
        snapshot = PermissionManager.snapshot()
    }

    func requestPermission(_ kind: PermissionKind) {
        if kind.requiresRestartAfterGrant {
            requestedRestartHint = true
        }
        PermissionManager.request(kind)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.refresh()
        }
    }
}

@MainActor
final class PermissionOnboardingWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private var pollTimer: Timer?
    private let viewModel = PermissionOnboardingViewModel()

    var onFinish: (() -> Void)?

    var isVisible: Bool {
        window?.isVisible == true
    }

    func show() {
        viewModel.refresh()
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            startPolling()
            return
        }

        let rootView = PermissionOnboardingView(
            viewModel: viewModel,
            onRelaunch: {
                PermissionManager.relaunchApplication()
            },
            onDismiss: { [weak self] in
                self?.dismissWithSkipIfNeeded()
            }
        )

        let hosting = NSHostingController(rootView: rootView)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 620),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "MiRemote 权限引导中心"
        win.contentViewController = hosting
        win.isReleasedWhenClosed = false
        win.delegate = self
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = win
        startPolling()
    }

    func close() {
        stopPolling()
        window?.close()
    }

    private func dismissWithSkipIfNeeded() {
        viewModel.refresh()
        if !viewModel.snapshot.coreAllGranted {
            PermissionManager.recordSkipped()
        }
        close()
        onFinish?()
    }

    private func startPolling() {
        stopPolling()
        let timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.viewModel.refresh()
            }
        }
        pollTimer = timer
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.stopPolling()
        }
    }
}

private struct PermissionOnboardingView: View {
    @ObservedObject var viewModel: PermissionOnboardingViewModel
    var onRelaunch: () -> Void
    var onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerSection
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    tierSection(
                        title: PermissionTier.core.displayTitle,
                        items: viewModel.snapshot.coreItems,
                        isCore: true
                    )
                    tierSection(
                        title: PermissionTier.optional.displayTitle,
                        items: viewModel.snapshot.optionalItems,
                        isCore: false
                    )
                }
                .padding(.vertical, 2)
            }
            Divider()
            footerSection
        }
        .padding(20)
        .frame(width: 580, height: 620)
    }

    private var headerSection: some View {
        HStack(spacing: 12) {
            Image(systemName: viewModel.snapshot.coreAllGranted ? "checkmark.shield.fill" : "shield.lefthalf.filled")
                .font(.system(size: 30))
                .foregroundStyle(viewModel.snapshot.coreAllGranted ? .green : .orange)
            VStack(alignment: .leading, spacing: 3) {
                Text(viewModel.snapshot.coreAllGranted
                     ? "所有核心权限已就绪"
                     : "还需授权 \(viewModel.snapshot.missingCoreCount) 项核心权限")
                    .font(.title3.weight(.semibold))
                Text("在系统设置中勾选 MiRemote 后，此处状态会在 1.5 秒内自动变绿。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }

    private func tierSection(title: String, items: [PermissionItem], isCore: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(items) { item in
                permissionCard(item: item, isCore: isCore)
            }
        }
    }

    private func permissionCard(item: PermissionItem, isCore: Bool) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: item.kind.symbolName)
                .font(.system(size: 22))
                .foregroundStyle(badgeColor(for: item, isCore: isCore))
                .frame(width: 32)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("\(item.kind.chineseTitle)（\(item.kind.englishTitle)）")
                        .font(.body.weight(.medium))
                    statusBadge(item: item, isCore: isCore)
                }
                Text(item.kind.purposeDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if item.isGranted {
                Label("已就绪", systemImage: "checkmark.circle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
            } else {
                Button("申请并打开系统设置") {
                    viewModel.requestPermission(item.kind)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1)
        )
    }

    private func badgeColor(for item: PermissionItem, isCore: Bool) -> Color {
        if item.isGranted { return .green }
        return isCore ? .orange : .secondary
    }

    private func statusBadge(item: PermissionItem, isCore: Bool) -> some View {
        let color = badgeColor(for: item, isCore: isCore)
        let label: String = {
            if item.isGranted { return "已授权" }
            return isCore ? "未授权" : "可选未开启"
        }()
        return HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(color.opacity(0.12)))
    }

    private var footerSection: some View {
        HStack {
            Button("重启应用使新权限生效") {
                onRelaunch()
            }
            .buttonStyle(.bordered)
            .help("部分权限（如输入监控、屏幕录制）在系统设置勾选后需重启应用才能生效")

            Spacer()

            Button(viewModel.snapshot.coreAllGranted ? "完成" : "稍后设置") {
                onDismiss()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
        }
    }
}
