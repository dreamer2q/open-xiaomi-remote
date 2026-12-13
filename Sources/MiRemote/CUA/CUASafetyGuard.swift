import Foundation

// MARK: - 代码级三档安全护栏（Red 硬拒 / Yellow 需遥控器 OK 确认 / Green 自动放行）

enum CUASafetyGuard {
    private static let blockedBundleIds: Set<String> = [
        "com.apple.securityagent",
        "com.apple.keychainaccess",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.lastpass.lastpass",
        "com.apple.passwords"
    ]

    private static let blockedAppNames: Set<String> = [
        "securityagent",
        "keychain access",
        "钥匙串访问",
        "1password",
        "bitwarden",
        "keepassxc",
        "keepass",
        "lastpass",
        "passwords",
        "密码"
    ]

    private static let sensitiveSettingsTitleKeywords: [String] = [
        "隐私", "安全", "辅助功能", "密码", "触控 id",
        "privacy", "security", "accessibility", "password", "passkeys", "touch id"
    ]

    /// 判断前台应用/窗口是否属于密码管理器或系统隐私安全界面（安全护栏与截屏隐私拦截共用）。
    static func isProtectedApp(frontmostApp: VisibleAppInfo?, windowTitle: String) -> Bool {
        guard let app = frontmostApp else { return false }
        let bundle = app.bundleId.lowercased()
        let name = app.name.lowercased()
        if blockedBundleIds.contains(bundle) || blockedAppNames.contains(name) {
            return true
        }
        if bundle.contains("keepass") {
            return true
        }
        if bundle == "com.apple.systempreferences" || bundle == "com.apple.system-settings" {
            let titleLower = windowTitle.lowercased()
            if sensitiveSettingsTitleKeywords.contains(where: { titleLower.contains($0) }) {
                return true
            }
        }
        return false
    }

    private static let yellowActionKeywords: [String] = [
        "发送", "提交", "删除", "支付", "付款", "购买", "清空", "移除",
        "send", "submit", "delete", "pay", "buy", "purchase", "checkout", "remove", "erase"
    ]

    private static let dangerousShellPatterns: [String] = [
        "rm -rf", "rm -fr", "sudo ", "tccutil", "shutdown", "reboot",
        "mkfs", "dd if=", ":(){", "chmod -r 777 /", "diskutil erase"
    ]

    static func evaluate(action: CUAAction, observation: DesktopObservation) -> SafetyVerdict {
        // 终止动作本身不执行桌面操作，直接放行以便正常收尾
        if case .finish = action { return .allow(reason: "finish") }
        if case .fail = action { return .allow(reason: "fail") }

        // 1. Red：受保护应用 / 系统安全设置页（后台模式按目标窗口判定，而非用户前台）
        let guardApp = observation.targetApp ?? observation.frontmostApp
        let guardTitle = observation.targetWindow?.title ?? observation.windowTitle
        if isProtectedApp(frontmostApp: guardApp, windowTitle: guardTitle),
           let app = guardApp {
            let bundle = app.bundleId.lowercased()
            if bundle == "com.apple.systempreferences" || bundle == "com.apple.system-settings" {
                return .deny(reason: "安全护栏拦截：禁止自动修改系统隐私/安全/密码设置")
            }
            return .deny(reason: "安全护栏拦截：禁止在受保护应用（\(app.name)）中自动操作")
        }

        // 2. Red：按动作类型校验
        switch action {
        case .clickElement(let id):
            if let el = observation.element(byId: id), el.isSecure {
                return .deny(reason: "安全护栏拦截：禁止点击密码/安全输入框（\(id)）")
            }
            if let el = observation.element(byId: id) {
                let haystack = "\(el.title) \(el.description)".lowercased()
                if let hit = yellowActionKeywords.first(where: { haystack.contains($0) }) {
                    return .confirm(reason: "点击「\(el.title.isEmpty ? el.description : el.title)」（命中敏感词：\(hit)）")
                }
            }
            return .allow(reason: "click_element")

        case .openURL(let urlStr):
            guard let url = URL(string: urlStr.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                return .deny(reason: "安全护栏拦截：仅允许 http/https 网页地址（拒绝：\(urlStr)）")
            }
            return .allow(reason: "open_url")

        case .pressHotkey(let keys):
            let normalized = normalizeHotkey(keys)
            let isFinder = guardApp?.bundleId.lowercased() == "com.apple.finder"
            if isFinder && (normalized == "cmd+backspace" || normalized == "cmd+delete") {
                return .deny(reason: "安全护栏拦截：禁止在 Finder 中自动执行删除快捷键（\(keys)）")
            }
            return .allow(reason: "press_hotkey")

        case .typeText(let text, _, let elementId, _, _):
            if let id = elementId, let el = observation.element(byId: id), el.isSecure {
                return .deny(reason: "安全护栏拦截：禁止向密码/安全输入框（\(id)）输入内容")
            }
            let lower = text.lowercased()
            if let hit = dangerousShellPatterns.first(where: { lower.contains($0) }) {
                return .deny(reason: "安全护栏拦截：禁止输入高危命令（命中：\(hit)）")
            }
            return .allow(reason: "type_text")

        case .askConfirm(let reason):
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            return .confirm(reason: trimmed.isEmpty ? "需要确认继续执行" : trimmed)

        case .openApp, .clickPoint, .scroll, .wait, .finish, .fail:
            return .allow(reason: action.name)
        }
    }

    private static func normalizeHotkey(_ raw: String) -> String {
        raw.lowercased()
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "+")
    }
}
