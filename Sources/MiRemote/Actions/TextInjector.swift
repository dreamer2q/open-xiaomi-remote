import Foundation
import AppKit
import CoreGraphics

/// 剪贴板快照：保存与恢复 NSPasteboard 上的多类型原始数据，确保 ⌘V 注入后不破坏用户原有剪贴板。
struct PasteboardSnapshot: Sendable {
    struct ItemData: Sendable {
        let entries: [(typeRaw: String, data: Data)]
    }

    let items: [ItemData]

    @MainActor
    static func capture(from pasteboard: NSPasteboard = .general) -> PasteboardSnapshot {
        let captured: [ItemData] = (pasteboard.pasteboardItems ?? []).map { item in
            let entries = item.types.compactMap { type -> (String, Data)? in
                guard let data = item.data(forType: type) else { return nil }
                return (type.rawValue, data)
            }
            return ItemData(entries: entries)
        }
        return PasteboardSnapshot(items: captured)
    }

    @MainActor
    func restore(to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        guard !items.isEmpty else { return }
        let pbItems: [NSPasteboardItem] = items.compactMap { itemData in
            guard !itemData.entries.isEmpty else { return nil }
            let item = NSPasteboardItem()
            for (typeRaw, data) in itemData.entries {
                item.setData(data, forType: NSPasteboard.PasteboardType(typeRaw))
            }
            return item
        }
        if !pbItems.isEmpty {
            pasteboard.writeObjects(pbItems)
        }
    }
}

/// 全局无痕文字上屏器：
///   - 短/长文本统一走「剪贴板安全快照 → 写入文本 → ⌘V → 180ms 后校验 changeCount 恢复原剪贴板」，
///     完美兼容中文、换行、Terminal/Ghostty/WeChat/浏览器/T3/VS Code，彻底摆脱任何输入法依赖；
///   - 同时保留 CGEvent Unicode 直注作为无剪贴板路径备选。
enum TextInjector {
    /// 粘贴后等待目标 App 读取剪贴板的窗口（ms）。
    static let restoreDelayMs = 180

    /// 写入文本到剪贴板并记录写入后的 changeCount，供 ⌘V 后安全恢复。
    @MainActor
    static func stageForPaste(_ text: String, on pasteboard: NSPasteboard = .general) -> (snapshot: PasteboardSnapshot, expectedChangeCount: Int) {
        let snapshot = PasteboardSnapshot.capture(from: pasteboard)
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return (snapshot, pasteboard.changeCount)
    }

    /// 仅当外部未改写剪贴板（changeCount 未变）时恢复快照，避免覆盖用户手动复制的新内容。
    @MainActor
    @discardableResult
    static func restoreIfUnchanged(_ snapshot: PasteboardSnapshot,
                                   expectedChangeCount: Int,
                                   on pasteboard: NSPasteboard = .general) -> Bool {
        guard pasteboard.changeCount == expectedChangeCount else { return false }
        snapshot.restore(to: pasteboard)
        return true
    }

    /// 投递文字到当前焦点窗口。空串或纯空白直接忽略并返回 false。
    @MainActor
    @discardableResult
    static func inject(_ text: String,
                       pasteboard: NSPasteboard = .general,
                       restoreDelayMs: Int = TextInjector.restoreDelayMs) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        // 短纯 ASCII 单行可用 Unicode 直注，其余（中文/多行/长文本）走快照保护粘贴
        if trimmed.count <= 16, trimmed.unicodeScalars.allSatisfy({ $0.isASCII && $0.value >= 0x20 }) {
            if postUnicodeString(trimmed) { return true }
        }

        let staged = stageForPaste(trimmed, on: pasteboard)
        postCommandV()

        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(restoreDelayMs)) {
            _ = restoreIfUnchanged(staged.snapshot,
                                   expectedChangeCount: staged.expectedChangeCount,
                                   on: pasteboard)
        }
        return true
    }

    /// 仅复制文本到剪贴板（HUD「复制」按钮使用）。
    @MainActor
    static func copyToClipboard(_ text: String, pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    // MARK: - 纯构建函数（供 SelfTest 在不 post 的情况下断言事件属性）

    /// 构造 ⌘V 的 down/up 事件。使用 .privateState 隔离修饰键状态，避免继承/污染系统 .combinedSessionState。
    /// down/up 都显式携带 .maskCommand（macOS 要求 ⌘V 的 up 也带 cmd 才能被 Chrome/Electron 正确识别为粘贴）。
    static func makeCommandVEvents(source: CGEventSource? = nil) -> (down: CGEvent, up: CGEvent)? {
        let src = source ?? CGEventSource(stateID: .privateState)
        let vKeyCode: CGKeyCode = 9 // kVK_ANSI_V
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: vKeyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: vKeyCode, keyDown: false) else { return nil }
        down.flags = .maskCommand
        up.flags = .maskCommand
        return (down, up)
    }

    /// 构造 Return 的 down/up 事件。使用 .privateState 并强制清空所有修饰位，
    /// 杜绝 ⌘V 后 60ms 补发的 Return 继承 HID/session 残留的 Command 修饰位，
    /// 避免误触发 Electron / Web 客户端的 mod+Enter（如发送并切换会话）快捷键。
    static func makeReturnEvents(source: CGEventSource? = nil) -> (down: CGEvent, up: CGEvent)? {
        let src = source ?? CGEventSource(stateID: .privateState)
        let returnKeyCode: CGKeyCode = 36 // kVK_Return
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: returnKeyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: returnKeyCode, keyDown: false) else { return nil }
        down.flags = []
        up.flags = []
        return (down, up)
    }

    /// 构造 Unicode 直注 down/up 事件，使用 .privateState 并显式清空所有修饰位。
    static func makeUnicodeEvents(chunk: Array<UInt16>.SubSequence,
                                  source: CGEventSource? = nil) -> (down: CGEvent, up: CGEvent)? {
        let src = source ?? CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else { return nil }
        down.flags = []
        up.flags = []
        let buf = Array(chunk)
        buf.withUnsafeBufferPointer { ptr in
            down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: ptr.baseAddress)
            up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: ptr.baseAddress)
        }
        return (down, up)
    }

    // MARK: - 真实投递（调用纯构建函数后 post 到 HID）

    private static func postCommandV() {
        guard let (down, up) = makeCommandVEvents() else { return }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    /// 补发 Return 键完成当前窗口消息发送（kVK_Return = 36）。
    static func postReturn() {
        guard let (down, up) = makeReturnEvents() else { return }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    @discardableResult
    static func postUnicodeString(_ text: String) -> Bool {
        let utf16 = Array(text.utf16)
        guard !utf16.isEmpty else { return true }
        let chunkSize = 20
        var i = 0
        while i < utf16.count {
            let chunk = utf16[i..<min(i + chunkSize, utf16.count)]
            guard let (down, up) = makeUnicodeEvents(chunk: chunk) else { return false }
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            i += chunkSize
            if i < utf16.count { usleep(8_000) }
        }
        return true
    }
}
