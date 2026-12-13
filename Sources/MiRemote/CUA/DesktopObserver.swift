import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import ScreenCaptureKit

// MARK: - 桌面观察协议（支持离线 mock 注入）

protocol DesktopObserving: AnyObject {
    func observe() -> (observation: DesktopObservation, elementRefs: [String: AXUIElement])
    func observe(includeScreenshot: Bool) -> (observation: DesktopObservation, elementRefs: [String: AXUIElement])
    /// 后台按窗观察：绑定 app / window_id 时不激活、不置顶目标应用。
    func observe(app: String?, windowId: UInt32?, includeScreenshot: Bool) -> (observation: DesktopObservation, elementRefs: [String: AXUIElement])
    /// 枚举屏幕上的常规应用窗口，供外部 Agent 先定位 window_id / pid。
    func listWindows() -> [DesktopWindowInfo]
}

extension DesktopObserving {
    func observe(includeScreenshot: Bool) -> (observation: DesktopObservation, elementRefs: [String: AXUIElement]) {
        observe()
    }

    func observe(app: String?, windowId: UInt32?, includeScreenshot: Bool) -> (observation: DesktopObservation, elementRefs: [String: AXUIElement]) {
        observe(includeScreenshot: includeScreenshot)
    }

    func listWindows() -> [DesktopWindowInfo] {
        []
    }
}

// MARK: - 录屏预检与 Vision-First 截图处理（绝不主动触发录屏权限弹窗）

enum ScreenCaptureHelper {
    static let maxLongSide: Int = 1280
    static let maxJPEGBytes: Int = 450 * 1024
    static let maxSoMElements: Int = 45

    private static let somInteractiveRoles: Set<String> = [
        "AXButton",
        "AXPopUpButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXTabButton",
        "AXMenuItem",
        "AXLink"
    ]

    /// 仅在已获得系统录屏授权且前台非受保护应用时截取前台窗口（或所在屏幕）；未授权/受保护直接返回 nil。
    static func captureFrontmostWindowIfAuthorized(
        frontmostApp: VisibleAppInfo?,
        windowTitle: String,
        windowFrame: CGRect?,
        elements: [DesktopElement],
        preflightCheck: () -> Bool = { CGPreflightScreenCaptureAccess() }
    ) -> (jpegData: Data, coordinateSpace: ScreenshotCoordinateSpace, somElements: [DesktopElement])? {
        guard !CUASafetyGuard.isProtectedApp(frontmostApp: frontmostApp, windowTitle: windowTitle) else {
            return nil
        }
        guard preflightCheck() else {
            return nil
        }

        if let pid = frontmostApp?.pid,
           let (winImg, winBounds) = captureFrontmostWindowImage(pid: pid, expectedFrame: windowFrame) {
            return processCapturedImage(
                image: winImg,
                logicalBounds: winBounds,
                frontmostApp: frontmostApp,
                windowTitle: windowTitle,
                elements: elements
            )
        }

        // 兜底：截取当前窗口中心或鼠标所在屏幕，避免多屏拼接导致坐标错乱
        let probePoint: CGPoint
        if let wf = windowFrame, wf.width > 0, wf.height > 0 {
            probePoint = CGPoint(x: wf.midX, y: wf.midY)
        } else {
            probePoint = CGEvent(source: nil)?.location ?? .zero
        }
        let displayID = displayContaining(point: probePoint) ?? CGMainDisplayID()
        let displayBounds = CGDisplayBounds(displayID)
        guard displayBounds.width > 0, displayBounds.height > 0,
              let displayImg = CGDisplayCreateImage(displayID) else {
            return nil
        }
        return processCapturedImage(
            image: displayImg,
            logicalBounds: displayBounds,
            frontmostApp: frontmostApp,
            windowTitle: windowTitle,
            elements: elements
        )
    }

    /// 后台按窗截图：ScreenCaptureKit 的 desktopIndependentWindow 过滤可在窗口被完全遮挡时独立成像，
    /// 不依赖前台、不激活目标应用。未授权/受保护应用直接返回 nil。
    static func captureWindowIfAuthorized(
        window: DesktopWindowInfo,
        targetApp: VisibleAppInfo?,
        elements: [DesktopElement],
        preflightCheck: () -> Bool = { CGPreflightScreenCaptureAccess() }
    ) -> (jpegData: Data, coordinateSpace: ScreenshotCoordinateSpace, somElements: [DesktopElement])? {
        guard !CUASafetyGuard.isProtectedApp(frontmostApp: targetApp, windowTitle: window.title) else {
            return nil
        }
        guard preflightCheck() else { return nil }
        guard let img = captureWindowImage(windowId: window.windowId, frame: window.frame) else {
            return nil
        }
        return processCapturedImage(
            image: img,
            logicalBounds: window.frame,
            frontmostApp: targetApp,
            windowTitle: window.title,
            elements: elements,
            targetPid: window.pid,
            windowId: window.windowId
        )
    }

    /// 对已捕获图像执行：等比缩放(<=1280) -> 密码框纯黑打码(+4px) -> 轻量 SoM 标注 -> 内存 JPEG 编码。
    static func processCapturedImage(
        image: CGImage,
        logicalBounds: CGRect,
        frontmostApp: VisibleAppInfo?,
        windowTitle: String,
        elements: [DesktopElement],
        targetPid: Int32? = nil,
        windowId: UInt32? = nil
    ) -> (jpegData: Data, coordinateSpace: ScreenshotCoordinateSpace, somElements: [DesktopElement])? {
        guard !CUASafetyGuard.isProtectedApp(frontmostApp: frontmostApp, windowTitle: windowTitle) else {
            return nil
        }
        guard logicalBounds.width > 0, logicalBounds.height > 0,
              image.width > 0, image.height > 0 else {
            return nil
        }

        let srcW = image.width
        let srcH = image.height
        let longSide = max(srcW, srcH)
        let scale = longSide > maxLongSide ? Double(maxLongSide) / Double(longSide) : 1.0
        let targetW = max(1, Int((Double(srcW) * scale).rounded()))
        let targetH = max(1, Int((Double(srcH) * scale).rounded()))

        let space = ScreenshotCoordinateSpace(
            originX: Double(logicalBounds.origin.x),
            originY: Double(logicalBounds.origin.y),
            logicalWidth: Double(logicalBounds.size.width),
            logicalHeight: Double(logicalBounds.size.height),
            imageWidth: targetW,
            imageHeight: targetH,
            targetPid: targetPid,
            windowId: windowId
        )

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: targetW * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        // 先在未翻转坐标系绘制原图，确保图像方向正向
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))

        // 再翻转坐标系使原点位于左上角，与 ScreenshotCoordinateSpace / AX 坐标一致
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(targetH))
        ctx.scaleBy(x: 1, y: -1)

        let canvasRect = CGRect(x: 0, y: 0, width: targetW, height: targetH)

        // 1. 密码框纯黑脱敏（四周各外扩 4px）
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for el in elements where el.isSecure {
            guard let frame = el.frame, frame.width > 0, frame.height > 0 else { continue }
            let mapped = space.toImageRect(frame).insetBy(dx: -4, dy: -4)
            let clipped = mapped.intersection(canvasRect)
            if !clipped.isNull && !clipped.isEmpty {
                ctx.fill(clipped)
            }
        }

        // 2. 轻量 SoM 标注（最多 45 个非敏感可见元素）
        let somElements = selectSoMElements(from: elements, logicalBounds: logicalBounds)
        drawSoMOverlays(somElements, space: space, canvasRect: canvasRect, in: ctx)

        ctx.restoreGState()

        guard let outputImage = ctx.makeImage() else {
            return nil
        }
        guard let jpegData = encodeJPEG(outputImage) else {
            return nil
        }
        return (jpegData, space, somElements)
    }

    static func selectSoMElements(
        from elements: [DesktopElement],
        logicalBounds: CGRect,
        limit: Int = maxSoMElements
    ) -> [DesktopElement] {
        let visible = elements.filter { el in
            guard !el.isSecure, let f = el.frame, f.width >= 4, f.height >= 4 else { return false }
            return f.intersects(logicalBounds)
        }
        let tier1 = visible.filter { DesktopObserver.keyInputRoles.contains($0.role) }
        let tier2 = visible.filter { !DesktopObserver.keyInputRoles.contains($0.role) && somInteractiveRoles.contains($0.role) }
        let tier3 = visible.filter { !DesktopObserver.keyInputRoles.contains($0.role) && !somInteractiveRoles.contains($0.role) }
        return Array((tier1 + tier2 + tier3).prefix(limit))
    }

    private static func drawSoMOverlays(
        _ elements: [DesktopElement],
        space: ScreenshotCoordinateSpace,
        canvasRect: CGRect,
        in ctx: CGContext
    ) {
        let borderColor = CGColor(red: 1.0, green: 0.36, blue: 0.0, alpha: 0.78)
        let badgeBg = CGColor(red: 0.85, green: 0.15, blue: 0.12, alpha: 0.90)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 10),
            .foregroundColor: NSColor.white
        ]

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        defer { NSGraphicsContext.restoreGraphicsState() }

        for el in elements {
            guard let frame = el.frame else { continue }
            let rawRect = space.toImageRect(frame)
            let box = rawRect.intersection(canvasRect)
            guard !box.isNull, box.width >= 4, box.height >= 4 else { continue }

            ctx.setStrokeColor(borderColor)
            ctx.setLineWidth(1.5)
            ctx.stroke(box.insetBy(dx: 0.75, dy: 0.75))

            let label = el.id as NSString
            let textSize = label.size(withAttributes: attrs)
            let badgeW = ceil(textSize.width) + 6
            let badgeH = ceil(textSize.height) + 2
            // 尽量将角标放在元素框左上角外侧上方，避免遮挡输入框内部文字
            let badgeX = min(max(0, box.minX), max(0, canvasRect.width - badgeW))
            let badgeY = box.minY >= badgeH ? (box.minY - badgeH) : box.minY
            let badgeRect = CGRect(x: badgeX, y: badgeY, width: badgeW, height: badgeH)

            ctx.setFillColor(badgeBg)
            ctx.fill(badgeRect)
            label.draw(at: CGPoint(x: badgeRect.minX + 3, y: badgeRect.minY + 1), withAttributes: attrs)
        }
    }

    private static func encodeJPEG(_ image: CGImage) -> Data? {
        if let high = encodeJPEGData(image, quality: 0.72) {
            if high.count <= maxJPEGBytes {
                return high
            }
            if let compact = encodeJPEGData(image, quality: 0.55) {
                return compact
            }
            return high
        }
        return nil
    }

    private static func encodeJPEGData(_ image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    private static func captureFrontmostWindowImage(pid: Int32, expectedFrame: CGRect?) -> (CGImage, CGRect)? {
        guard let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var candidates: [(id: CGWindowID, bounds: CGRect, score: Double)] = []
        for info in infoList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? Int32, ownerPID == pid,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0,
                  let winNum = info[kCGWindowNumber as String] as? UInt32,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 32, bounds.height >= 32 else {
                continue
            }
            let score: Double
            if let ef = expectedFrame {
                let dx = abs(bounds.origin.x - ef.origin.x)
                let dy = abs(bounds.origin.y - ef.origin.y)
                let dw = abs(bounds.width - ef.width)
                let dh = abs(bounds.height - ef.height)
                score = -(dx + dy + dw + dh)
            } else {
                score = Double(bounds.width * bounds.height)
            }
            candidates.append((CGWindowID(winNum), bounds, score))
        }
        guard let best = candidates.max(by: { $0.score < $1.score }) else {
            return nil
        }
        guard let img = CGWindowListCreateImage(.null, .optionIncludingWindow, best.id, [.boundsIgnoreFraming, .bestResolution]) else {
            return nil
        }
        return (img, best.bounds)
    }

    private final class ImageBox: @unchecked Sendable {
        var image: CGImage?
    }

    /// SCShareableContent → SCContentFilter(desktopIndependentWindow:) → SCScreenshotManager.captureImage。
    /// 同步桥接异步 API；超时或失败时退回公开的 CGWindowListCreateImage 兜底。
    static func captureWindowImage(windowId: UInt32, frame: CGRect, timeout: TimeInterval = 3.0) -> CGImage? {
        if #available(macOS 14.0, *) {
            let box = ImageBox()
            let sem = DispatchSemaphore(value: 0)
            Task.detached(priority: .userInitiated) {
                defer { sem.signal() }
                do {
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                    guard let scWindow = content.windows.first(where: { $0.windowID == windowId }) else { return }
                    let filter = SCContentFilter(desktopIndependentWindow: scWindow)
                    let cfg = SCStreamConfiguration()
                    let logicalW = max(1.0, frame.width > 0 ? frame.width : CGFloat(scWindow.frame.width))
                    let logicalH = max(1.0, frame.height > 0 ? frame.height : CGFloat(scWindow.frame.height))
                    let longSide = max(logicalW, logicalH)
                    let scale = longSide > CGFloat(maxLongSide) ? CGFloat(maxLongSide) / longSide : 1.0
                    cfg.width = max(1, Int((logicalW * scale).rounded()))
                    cfg.height = max(1, Int((logicalH * scale).rounded()))
                    cfg.showsCursor = false
                    box.image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                } catch {
                    // SCK 失败（窗口刚关闭/无录屏权限等）时由下面的公开 API 兜底。
                }
            }
            if sem.wait(timeout: .now() + timeout) == .success, let img = box.image {
                return img
            }
        }
        return CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(windowId), [.boundsIgnoreFraming, .bestResolution])
    }

    private static func displayContaining(point: CGPoint) -> CGDirectDisplayID? {
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(point, 1, nil, &count) == .success, count > 0 else {
            return nil
        }
        var displayID: CGDirectDisplayID = 0
        var actual: UInt32 = 0
        guard CGGetDisplaysWithPoint(point, 1, &displayID, &actual) == .success, actual > 0 else {
            return nil
        }
        return displayID
    }
}

// MARK: - 原生 AX 语义树感知（AXorcist 机制：唤醒 Web DOM、穿透空容器、WebArea 优先）

final class DesktopObserver: DesktopObserving {
    static let maxDepth = 20
    static let maxRawDepth = 64
    static let maxElements = 140
    static let maxWebAreaElements = 95
    static let maxPageTextChars = 1800
    static let maxDurationSeconds: TimeInterval = 0.300
    static let maxPromptContextChars = 11000
    static let maxElementFieldChars = 60

    static let keyInputRoles: Set<String> = [
        "AXTextArea",
        "AXTextField",
        "AXSearchField",
        "AXComboBox"
    ]

    /// 布局容器角色：穿透时不消耗有效深度，避免 Chrome/Electron 深层嵌套过早触顶
    static let passthroughContainerRoles: Set<String> = [
        "AXGroup",
        "AXGenericElement",
        "AXSplitGroup",
        "AXScrollArea",
        "AXLayoutArea",
        "AXLayoutItem",
        "AXSection",
        "AXList",
        "AXOutline",
        "AXTable",
        "AXRow",
        "AXCell",
        "AXWebArea",
        "AXUnknown"
    ]

    private static let interactiveRoles: Set<String> = [
        "AXButton",
        "AXTextField",
        "AXTextArea",
        "AXSecureTextField",
        "AXComboBox",
        "AXSearchField",
        "AXPopUpButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXTabButton",
        "AXMenuItem",
        "AXLink",
        "AXHeading",
        "AXStaticText"
    ]

    static func nextEffectiveDepth(current: Int, role: String) -> Int {
        passthroughContainerRoles.contains(role) ? current : current + 1
    }

    // MARK: - 窗口枚举（纯函数便于单测）

    /// 从 CGWindowListCopyWindowInfo 原始字典中筛出常规应用窗口：
    /// 仅保留 layer 0、有 owner PID、alpha>0、尺寸达标的窗口，剔除状态栏/ Dock / 系统悬浮层。
    /// 传入 regularPids 时进一步限定为常规前台应用进程。
    static func windowInfos(
        from rawList: [[String: Any]],
        frontmostPid: Int32?,
        regularPids: Set<Int32>? = nil
    ) -> [DesktopWindowInfo] {
        let excludedOwners: Set<String> = ["window server", "dock", "spotlight", "control center", "notification center"]
        var result: [DesktopWindowInfo] = []
        var frontmostMarked = false

        for info in rawList {
            guard let pid = info[kCGWindowOwnerPID as String] as? Int32, pid > 0 else { continue }
            if let regularPids, !regularPids.contains(pid) { continue }
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha > 0 else { continue }
            guard let winNum = info[kCGWindowNumber as String] as? UInt32 ?? (info[kCGWindowNumber as String] as? Int).map({ UInt32($0) }) else {
                continue
            }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 32, bounds.height >= 32 else {
                continue
            }
            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            if excludedOwners.contains(ownerName.lowercased()) { continue }
            let onScreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? false
            // 仅屏幕可见窗口参与枚举；离屏（最小化到 Dock）窗口不可操作也不该出现。
            guard onScreen else { continue }
            let isFrontmost = (!frontmostMarked && pid == frontmostPid)
            if isFrontmost { frontmostMarked = true }
            let bundleId = Self.bundleId(forPid: pid) ?? ""
            result.append(DesktopWindowInfo(
                windowId: winNum,
                pid: pid,
                app: ownerName,
                bundleId: bundleId,
                title: (info[kCGWindowName as String] as? String) ?? "",
                frame: bounds,
                isFrontmost: isFrontmost,
                onScreen: onScreen
            ))
        }

        return result.sorted { lhs, rhs in
            if lhs.isFrontmost != rhs.isFrontmost { return lhs.isFrontmost }
            let lhsArea = lhs.frame.width * lhs.frame.height
            let rhsArea = rhs.frame.width * rhs.frame.height
            return lhsArea > rhsArea
        }
    }

    private static func bundleId(forPid pid: Int32) -> String? {
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
    }

    /// 公开窗口枚举：不激活任何应用，仅读 CGWindowList。
    func listWindows() -> [DesktopWindowInfo] {
        guard let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let frontmostPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let regularPids = Set(NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
            .map { $0.processIdentifier })
        return Self.windowInfos(from: rawList, frontmostPid: frontmostPid, regularPids: regularPids)
    }

    /// 按 window_id 精确定位，或按 app 名称/bundleId/别名匹配该进程面积最大的可见窗口。
    func resolveWindow(app: String?, windowId: UInt32?) -> DesktopWindowInfo? {
        let windows = listWindows()
        if let windowId {
            return windows.first { $0.windowId == windowId }
        }
        guard let app, !app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let candidates = DesktopActuator.resolveAppCandidates(for: app).map { $0.lowercased() }
        return windows.first { win in
            let name = win.app.lowercased()
            let bundle = win.bundleId.lowercased()
            return candidates.contains { cand in
                name == cand || bundle == cand || name.contains(cand) || bundle.contains(cand)
            }
        }
    }

    func observe() -> (observation: DesktopObservation, elementRefs: [String: AXUIElement]) {
        observe(includeScreenshot: true)
    }

    func observe(includeScreenshot: Bool) -> (observation: DesktopObservation, elementRefs: [String: AXUIElement]) {
        let now = Date()
        let axAuthorized = AXIsProcessTrusted()

        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontInfo: VisibleAppInfo? = frontApp.map {
            VisibleAppInfo(
                name: $0.localizedName ?? "Unknown",
                bundleId: $0.bundleIdentifier ?? "",
                pid: $0.processIdentifier
            )
        }

        let visibleApps: [VisibleAppInfo] = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
            .prefix(15)
            .map {
                VisibleAppInfo(
                    name: $0.localizedName ?? "Unknown",
                    bundleId: $0.bundleIdentifier ?? "",
                    pid: $0.processIdentifier
                )
            }

        var windowTitle = ""
        var windowFrame: CGRect? = nil
        var elements: [DesktopElement] = []
        var refs: [String: AXUIElement] = [:]
        var pageTexts: [String] = []
        var pageTextSet: Set<String> = []
        var pageTextChars = 0

        if axAuthorized, let pid = frontApp?.processIdentifier {
            let appElement = AXUIElementCreateApplication(pid)
            enableEnhancedAccessibilityIfNeeded(appElement: appElement)
            if let window = focusedOrFirstWindow(of: appElement) {
                windowTitle = stringAttr(window, kAXTitleAttribute) ?? ""
                windowFrame = frameOf(window)

                let deadline = now.addingTimeInterval(Self.maxDurationSeconds)
                // 优先抓取 AXWebArea 内的网页搜索框、链接、按钮与可读正文，避免被浏览器工具栏占满配额
                let webAreas = findWebAreas(in: window, maxRawDepth: 16, deadline: deadline)
                if !webAreas.isEmpty {
                    for webArea in webAreas {
                        if (elements.count >= Self.maxWebAreaElements && pageTextChars >= Self.maxPageTextChars) || Date() >= deadline {
                            break
                        }
                        traverse(
                            element: webArea,
                            effectiveDepth: 0,
                            rawDepth: 0,
                            deadline: deadline,
                            maxCount: Self.maxWebAreaElements,
                            skipWebAreas: false,
                            collectPageText: true,
                            elements: &elements,
                            refs: &refs,
                            pageTexts: &pageTexts,
                            pageTextSet: &pageTextSet,
                            pageTextChars: &pageTextChars
                        )
                    }
                    // 剩余配额补抓地址栏、标签页与窗口工具栏按钮
                    traverse(
                        element: window,
                        effectiveDepth: 0,
                        rawDepth: 0,
                        deadline: deadline,
                        maxCount: Self.maxElements,
                        skipWebAreas: true,
                        collectPageText: false,
                        elements: &elements,
                        refs: &refs,
                        pageTexts: &pageTexts,
                        pageTextSet: &pageTextSet,
                        pageTextChars: &pageTextChars
                    )
                } else {
                    traverse(
                        element: window,
                        effectiveDepth: 0,
                        rawDepth: 0,
                        deadline: deadline,
                        maxCount: Self.maxElements,
                        skipWebAreas: false,
                        collectPageText: false,
                        elements: &elements,
                        refs: &refs,
                        pageTexts: &pageTexts,
                        pageTextSet: &pageTextSet,
                        pageTextChars: &pageTextChars
                    )
                }
            }
        }

        let pageText = pageTexts.joined(separator: " | ")
        let promptContext = Self.buildPromptContext(
            frontmostApp: frontInfo,
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            visibleApps: visibleApps,
            elements: elements,
            axAuthorized: axAuthorized,
            pageText: pageText
        )

        let captured = includeScreenshot ? ScreenCaptureHelper.captureFrontmostWindowIfAuthorized(
            frontmostApp: frontInfo,
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            elements: elements
        ) : nil
        let visionPromptContext: String? = captured.map { cap in
            Self.buildVisionPromptContext(
                frontmostApp: frontInfo,
                windowTitle: windowTitle,
                visibleApps: visibleApps,
                coordinateSpace: cap.coordinateSpace,
                somElements: cap.somElements,
                allElements: elements,
                axAuthorized: axAuthorized
            )
        }

        let obs = DesktopObservation(
            timestamp: now,
            frontmostApp: frontInfo,
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            visibleApps: visibleApps,
            elements: elements,
            axAuthorized: axAuthorized,
            promptContext: promptContext,
            screenshotJPEGData: captured?.jpegData,
            coordinateSpace: captured?.coordinateSpace,
            visionPromptContext: visionPromptContext
        )
        return (obs, refs)
    }

    /// 后台按窗观察：绑定 app / window_id 时既不 activate 也不置顶目标应用，
    /// 截图走 ScreenCaptureKit 独立窗口过滤，AX 树直接挂在目标 pid 上。
    func observe(app: String?, windowId: UInt32?, includeScreenshot: Bool)
        -> (observation: DesktopObservation, elementRefs: [String: AXUIElement]) {
        let hasApp = app?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        guard hasApp || windowId != nil else {
            return observe(includeScreenshot: includeScreenshot)
        }

        let now = Date()
        let axAuthorized = AXIsProcessTrusted()
        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontInfo: VisibleAppInfo? = frontApp.map {
            VisibleAppInfo(name: $0.localizedName ?? "Unknown", bundleId: $0.bundleIdentifier ?? "", pid: $0.processIdentifier)
        }
        let visibleApps: [VisibleAppInfo] = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
            .prefix(15)
            .map { VisibleAppInfo(name: $0.localizedName ?? "Unknown", bundleId: $0.bundleIdentifier ?? "", pid: $0.processIdentifier) }

        guard var targetWindow = resolveWindow(app: app, windowId: windowId) else {
            let obs = DesktopObservation(
                timestamp: now,
                frontmostApp: frontInfo,
                windowTitle: "",
                windowFrame: nil,
                visibleApps: visibleApps,
                elements: [],
                axAuthorized: axAuthorized,
                promptContext: "BackgroundTarget: not found (app=\(app ?? "-"), window_id=\(windowId.map(String.init) ?? "-"))"
            )
            return (obs, [:])
        }

        let targetInfo = NSRunningApplication(processIdentifier: targetWindow.pid).map {
            VisibleAppInfo(name: $0.localizedName ?? targetWindow.app, bundleId: $0.bundleIdentifier ?? targetWindow.bundleId, pid: $0.processIdentifier)
        }
        if let targetInfo {
            targetWindow = DesktopWindowInfo(
                windowId: targetWindow.windowId,
                pid: targetWindow.pid,
                app: targetInfo.name,
                bundleId: targetInfo.bundleId,
                title: targetWindow.title,
                frame: targetWindow.frame,
                isFrontmost: targetWindow.isFrontmost,
                onScreen: targetWindow.onScreen
            )
        }

        var elements: [DesktopElement] = []
        var refs: [String: AXUIElement] = [:]
        var pageTexts: [String] = []
        var pageTextSet: Set<String> = []
        var pageTextChars = 0
        var windowTitle = targetWindow.title
        var windowFrame: CGRect? = targetWindow.frame

        if axAuthorized {
            let appElement = AXUIElementCreateApplication(targetWindow.pid)
            enableEnhancedAccessibilityIfNeeded(appElement: appElement)
            if let winElement = axWindow(in: appElement, windowId: targetWindow.windowId, fallbackFrame: targetWindow.frame) {
                windowTitle = stringAttr(winElement, kAXTitleAttribute) ?? windowTitle
                windowFrame = frameOf(winElement) ?? windowFrame
                let deadline = now.addingTimeInterval(Self.maxDurationSeconds)
                traverse(
                    element: winElement,
                    effectiveDepth: 0,
                    rawDepth: 0,
                    deadline: deadline,
                    maxCount: Self.maxElements,
                    skipWebAreas: false,
                    collectPageText: false,
                    elements: &elements,
                    refs: &refs,
                    pageTexts: &pageTexts,
                    pageTextSet: &pageTextSet,
                    pageTextChars: &pageTextChars
                )
            }
        }
        if let frame = windowFrame {
            targetWindow = DesktopWindowInfo(
                windowId: targetWindow.windowId,
                pid: targetWindow.pid,
                app: targetWindow.app,
                bundleId: targetWindow.bundleId,
                title: windowTitle,
                frame: frame,
                isFrontmost: targetWindow.isFrontmost,
                onScreen: targetWindow.onScreen
            )
        }

        let targetContext = Self.buildPromptContext(
            frontmostApp: targetInfo,
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            visibleApps: visibleApps,
            elements: elements,
            axAuthorized: axAuthorized
        )
        let prefix = "BackgroundTarget: app=\(targetWindow.app) (\(targetWindow.bundleId), pid=\(targetWindow.pid)) window_id=\(targetWindow.windowId) mode=background\n"
            + (frontInfo.map { "ForegroundApp(actual): \($0.name)\n" } ?? "")
        let promptContext = prefix + targetContext

        let captured = includeScreenshot ? ScreenCaptureHelper.captureWindowIfAuthorized(
            window: targetWindow,
            targetApp: targetInfo,
            elements: elements
        ) : nil
        let visionPromptContext = Self.buildVisionPromptContext(
            frontmostApp: targetInfo,
            windowTitle: windowTitle,
            visibleApps: visibleApps,
            coordinateSpace: captured?.coordinateSpace ?? ScreenshotCoordinateSpace(
                originX: Double(targetWindow.frame.origin.x),
                originY: Double(targetWindow.frame.origin.y),
                logicalWidth: Double(targetWindow.frame.width),
                logicalHeight: Double(targetWindow.frame.height),
                imageWidth: 0,
                imageHeight: 0,
                targetPid: targetWindow.pid,
                windowId: targetWindow.windowId
            ),
            somElements: captured?.somElements ?? [],
            allElements: elements,
            axAuthorized: axAuthorized
        )

        let obs = DesktopObservation(
            timestamp: now,
            frontmostApp: frontInfo,
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            visibleApps: visibleApps,
            elements: elements,
            axAuthorized: axAuthorized,
            promptContext: promptContext,
            screenshotJPEGData: captured?.jpegData,
            coordinateSpace: captured?.coordinateSpace,
            visionPromptContext: visionPromptContext,
            targetApp: targetInfo,
            targetWindow: targetWindow
        )
        return (obs, refs)
    }

    /// 在目标进程 AX 树中按窗口号精确匹配，缺失时退回该进程焦点/首个窗口。
    private func axWindow(in appElement: AXUIElement, windowId: UInt32, fallbackFrame: CGRect) -> AXUIElement? {
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let windows = windowsRef as? [AXUIElement], !windows.isEmpty {
            for win in windows {
                var numRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, "AXWindowNumber" as CFString, &numRef) == .success,
                   let num = numRef as? Int, UInt32(num) == windowId {
                    return win
                }
            }
            // 无窗口号时按位置/尺寸匹配 CG 窗口框
            for win in windows {
                if let frame = frameOf(win),
                   abs(frame.origin.x - fallbackFrame.origin.x) < 2,
                   abs(frame.origin.y - fallbackFrame.origin.y) < 2,
                   abs(frame.width - fallbackFrame.width) < 2,
                   abs(frame.height - fallbackFrame.height) < 2 {
                    return win
                }
            }
        }
        return focusedOrFirstWindow(of: appElement)
    }

    static func buildVisionPromptContext(
        frontmostApp: VisibleAppInfo?,
        windowTitle: String,
        visibleApps: [VisibleAppInfo],
        coordinateSpace: ScreenshotCoordinateSpace,
        somElements: [DesktopElement],
        allElements: [DesktopElement],
        axAuthorized: Bool
    ) -> String {
        var lines: [String] = []
        lines.append("AXAuthorized: \(axAuthorized)")
        if let app = frontmostApp {
            lines.append("FrontmostApp: \(app.name) (\(app.bundleId), pid=\(app.pid))")
        } else {
            lines.append("FrontmostApp: none")
        }
        if !windowTitle.isEmpty {
            lines.append("WindowTitle: \(truncate(windowTitle, limit: 120))")
        }
        lines.append("ScreenshotSize: \(coordinateSpace.imageWidth)x\(coordinateSpace.imageHeight)")
        if !visibleApps.isEmpty {
            let appNames = visibleApps.prefix(15).map { $0.name }.joined(separator: ", ")
            lines.append("VisibleApps: \(appNames)")
        }
        let keyInputs = allElements.filter { keyInputRoles.contains($0.role) }
        let keyInputIds = Set(keyInputs.map(\.id))
        if !keyInputs.isEmpty {
            lines.append("KeyInputs (\(keyInputs.count)):")
            for el in keyInputs {
                lines.append(formatElementLine(el))
            }
        }
        let otherSom = somElements.filter { !keyInputIds.contains($0.id) }
        if !otherSom.isEmpty {
            lines.append("SoMElements (\(otherSom.count)):")
            for el in otherSom {
                lines.append(formatElementLine(el))
            }
        }
        return lines.joined(separator: "\n")
    }

    static func summarizePageText(from elements: [DesktopElement], maxChars: Int = maxPageTextChars) -> String {
        var snippets: [String] = []
        var seen: Set<String> = []
        var total = 0

        for el in elements {
            guard !el.isSecure, el.role == "AXStaticText" || el.role == "AXHeading" else { continue }
            let raw = !el.value.isEmpty ? el.value : (!el.title.isEmpty ? el.title : el.description)
            let cleaned = raw.replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard cleaned.count > 1, !seen.contains(cleaned) else { continue }
            let addedCost = cleaned.count + (snippets.isEmpty ? 0 : 3)
            if total + addedCost > maxChars { break }
            seen.insert(cleaned)
            snippets.append(cleaned)
            total += addedCost
        }
        return snippets.joined(separator: " | ")
    }

    static func buildPromptContext(
        frontmostApp: VisibleAppInfo?,
        windowTitle: String,
        windowFrame: CGRect?,
        visibleApps: [VisibleAppInfo],
        elements: [DesktopElement],
        axAuthorized: Bool,
        pageText: String = ""
    ) -> String {
        var lines: [String] = []
        lines.append("AXAuthorized: \(axAuthorized)")
        if let app = frontmostApp {
            lines.append("FrontmostApp: \(app.name) (\(app.bundleId), pid=\(app.pid))")
        } else {
            lines.append("FrontmostApp: none")
        }
        if !windowTitle.isEmpty {
            lines.append("WindowTitle: \(truncate(windowTitle, limit: 120))")
        }
        if let f = windowFrame {
            lines.append("WindowFrame: (\(Int(f.origin.x)),\(Int(f.origin.y)),\(Int(f.width))x\(Int(f.height)))")
        }
        if !visibleApps.isEmpty {
            let appNames = visibleApps.prefix(15).map { $0.name }.joined(separator: ", ")
            lines.append("VisibleApps: \(appNames)")
        }
        let effectivePageText = pageText.isEmpty ? summarizePageText(from: elements) : pageText
        if !effectivePageText.isEmpty {
            lines.append("PageText: \(truncate(effectivePageText, limit: maxPageTextChars))")
        }
        let keyInputs = elements.filter { keyInputRoles.contains($0.role) }
        let keyInputIds = Set(keyInputs.map(\.id))
        if !keyInputs.isEmpty {
            lines.append("KeyInputs (\(keyInputs.count)):")
            for el in keyInputs {
                lines.append(formatElementLine(el))
            }
        }

        let headerAndKeyInputs = lines.joined(separator: "\n")

        let remainingElements = elements.filter { !keyInputIds.contains($0.id) }
        var elementLines: [String] = ["Elements (\(remainingElements.count)):"]
        for el in remainingElements {
            elementLines.append(formatElementLine(el))
        }

        let joined = headerAndKeyInputs + "\n" + elementLines.joined(separator: "\n")
        if joined.count <= maxPromptContextChars {
            return joined
        }
        // KeyInputs 保底置顶区绝不截断；超限时仅截断后续 Elements 区域。
        let minSafePrefix = headerAndKeyInputs.count
        let cutoff = max(minSafePrefix, maxPromptContextChars)
        if joined.count <= cutoff {
            return joined
        }
        return String(joined.prefix(cutoff)) + "\n...(truncated)"
    }

    private static func formatElementLine(_ el: DesktopElement) -> String {
        var parts: [String] = ["[\(el.id)] \(el.role)"]
        let title = truncate(el.title, limit: maxElementFieldChars)
        let desc = truncate(el.description, limit: maxElementFieldChars)
        if !title.isEmpty { parts.append("title=\"\(title)\"") }
        if !desc.isEmpty { parts.append("desc=\"\(desc)\"") }
        if el.isSecure {
            parts.append("value=\"<REDACTED>\" [SECURE]")
        } else {
            let val = truncate(el.value, limit: maxElementFieldChars)
            if !val.isEmpty {
                parts.append("value=\"\(val)\"")
            }
        }
        parts.append("at=(\(Int(el.centerX.rounded())),\(Int(el.centerY.rounded())))")
        if el.focused { parts.append("[focused]") }
        if !el.enabled { parts.append("disabled") }
        return parts.joined(separator: " ")
    }

    // MARK: - AX Helpers

    /// 唤醒 Chromium / Electron / 浏览器网页 DOM AX 树
    private func enableEnhancedAccessibilityIfNeeded(appElement: AXUIElement) {
        if boolAttr(appElement, "AXEnhancedUserInterface") != true {
            _ = AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
        if boolAttr(appElement, "AXManualAccessibility") != true {
            _ = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
    }

    private func findWebAreas(in element: AXUIElement, maxRawDepth: Int, deadline: Date) -> [AXUIElement] {
        var result: [AXUIElement] = []
        var queue: [(AXUIElement, Int)] = [(element, 0)]
        var head = 0
        while head < queue.count, Date() < deadline, result.count < 4 {
            let (node, depth) = queue[head]
            head += 1
            let role = stringAttr(node, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" {
                result.append(node)
                continue
            }
            guard depth < maxRawDepth else { continue }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children {
                    queue.append((child, depth + 1))
                }
            }
        }
        return result
    }

    private func focusedOrFirstWindow(of app: AXUIElement) -> AXUIElement? {
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let win = focusedRef,
           CFGetTypeID(win) == AXUIElementGetTypeID() {
            return (win as! AXUIElement)
        }
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let list = windowsRef as? [AXUIElement],
           let first = list.first {
            return first
        }
        return nil
    }

    private func traverse(
        element: AXUIElement,
        effectiveDepth: Int,
        rawDepth: Int,
        deadline: Date,
        maxCount: Int,
        skipWebAreas: Bool,
        collectPageText: Bool,
        elements: inout [DesktopElement],
        refs: inout [String: AXUIElement],
        pageTexts: inout [String],
        pageTextSet: inout Set<String>,
        pageTextChars: inout Int
    ) {
        let needElements = elements.count < maxCount
        let needPageText = collectPageText && pageTextChars < Self.maxPageTextChars
        if effectiveDepth > Self.maxDepth || rawDepth > Self.maxRawDepth || (!needElements && !needPageText) || Date() >= deadline {
            return
        }

        let role = stringAttr(element, kAXRoleAttribute) ?? ""
        if skipWebAreas && role == "AXWebArea" {
            return
        }
        let subrole = stringAttr(element, kAXSubroleAttribute) ?? ""
        let isSecure = (role == "AXSecureTextField" || subrole == "AXSecureTextField")

        if Self.interactiveRoles.contains(role) || isSecure {
            let title = Self.truncate(stringAttr(element, kAXTitleAttribute) ?? "", limit: 80)
            let desc = Self.truncate(stringAttr(element, kAXDescriptionAttribute) ?? "", limit: 80)
            // 密码隐私红线：遇到 AXSecureTextField 绝不读取 kAXValueAttribute
            let value: String = isSecure
                ? "<REDACTED>"
                : Self.truncate(stringAttr(element, kAXValueAttribute) ?? "", limit: 120)

            let isTextOnly = (role == "AXStaticText" || role == "AXHeading")
            if needPageText && isTextOnly && !isSecure {
                let candidate = !value.isEmpty ? value : (!title.isEmpty ? title : desc)
                if candidate.count > 1 && !pageTextSet.contains(candidate) {
                    let addedCost = candidate.count + (pageTexts.isEmpty ? 0 : 3)
                    if pageTextChars + addedCost <= Self.maxPageTextChars {
                        pageTextSet.insert(candidate)
                        pageTexts.append(candidate)
                        pageTextChars += addedCost
                    }
                }
            }

            if needElements {
                let frame = frameOf(element)
                let hasContent = !title.isEmpty || !desc.isEmpty || !value.isEmpty

                // 静态文本与标题仅保留有实际内容的节点，避免空标签占满配额
                if (!isTextOnly || hasContent), let frame, frame.width > 0, frame.height > 0 {
                    let idx = elements.count + 1
                    let id = "e\(idx)"
                    let enabled = boolAttr(element, kAXEnabledAttribute) ?? true
                    let focused = boolAttr(element, kAXFocusedAttribute) ?? false
                    let item = DesktopElement(
                        id: id,
                        role: role.isEmpty ? "AXUnknown" : role,
                        title: title,
                        description: desc,
                        value: value,
                        centerX: Double(frame.midX),
                        centerY: Double(frame.midY),
                        enabled: enabled,
                        isSecure: isSecure,
                        focused: focused,
                        frame: frame
                    )
                    elements.append(item)
                    refs[id] = element
                }
            }
        }

        let stillNeedElements = elements.count < maxCount
        let stillNeedPageText = collectPageText && pageTextChars < Self.maxPageTextChars
        if (!stillNeedElements && !stillNeedPageText) || Date() >= deadline {
            return
        }

        let childEffectiveDepth = Self.nextEffectiveDepth(current: effectiveDepth, role: role)
        var childrenRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
           let children = childrenRef as? [AXUIElement] {
            for child in children {
                let canContinue = (elements.count < maxCount) || (collectPageText && pageTextChars < Self.maxPageTextChars)
                if !canContinue || Date() >= deadline { break }
                traverse(
                    element: child,
                    effectiveDepth: childEffectiveDepth,
                    rawDepth: rawDepth + 1,
                    deadline: deadline,
                    maxCount: maxCount,
                    skipWebAreas: skipWebAreas,
                    collectPageText: collectPageText,
                    elements: &elements,
                    refs: &refs,
                    pageTexts: &pageTexts,
                    pageTextSet: &pageTextSet,
                    pageTextChars: &pageTextChars
                )
            }
        }
    }

    private func stringAttr(_ element: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let val = ref else {
            return nil
        }
        if let s = val as? String {
            return s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private func boolAttr(_ element: AXUIElement, _ attr: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let val = ref as? Bool else {
            return nil
        }
        return val
    }

    private func frameOf(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef,
              let sizeVal = sizeRef else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }

    private static func truncate(_ text: String, limit: Int) -> String {
        let singleLine = text.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > limit else { return singleLine }
        return String(singleLine.prefix(limit)) + "…"
    }
}
