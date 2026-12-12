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

    private static func postCommandV() {
        let src = CGEventSource(stateID: .combinedSessionState)
        let vKeyCode: CGKeyCode = 9 // kVK_ANSI_V
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: vKeyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: vKeyCode, keyDown: false) else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    /// 补发 Return 键完成当前窗口消息发送（kVK_Return = 36）。
    static func postReturn() {
        let src = CGEventSource(stateID: .combinedSessionState)
        let returnKeyCode: CGKeyCode = 36 // kVK_Return
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: returnKeyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: returnKeyCode, keyDown: false) else { return }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
    }

    @discardableResult
    static func postUnicodeString(_ text: String) -> Bool {
        let src = CGEventSource(stateID: .combinedSessionState)
        let utf16 = Array(text.utf16)
        guard !utf16.isEmpty else { return true }
        let chunkSize = 20
        var i = 0
        while i < utf16.count {
            let chunk = Array(utf16[i..<min(i + chunkSize, utf16.count)])
            guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else { return false }
            chunk.withUnsafeBufferPointer { buf in
                down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: buf.baseAddress)
                up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: buf.baseAddress)
            }
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            i += chunkSize
            if i < utf16.count { usleep(8_000) }
        }
        return true
    }
}
