import Foundation
import AppKit
import CoreBluetooth
import CoreGraphics
import os

// ponytail: CLT 不带 XCTest/Swift Testing，测试编进二进制用 --self-test 跑；装了 Xcode 后可迁回 testTarget

/// 测试内的标准 IMA ADPCM 编码器，与被测解码器共用步长/索引表，
/// 用来构造已知向量：正弦波 → 编码 → 解码 → 比对 RMS 误差。
private struct IMAEncoder {
    static let stepTable: [Int32] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
        34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
        157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658,
        724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024,
        3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    ]
    static let indexTable: [Int] = [-1, -1, -1, -1, 2, 4, 6, 8]

    var predictor: Int32 = 0
    var stepIndex: Int = 0

    mutating func reset(predictor: Int16, stepIndex: Int) {
        self.predictor = Int32(predictor)
        self.stepIndex = min(max(stepIndex, 0), 88)
    }

    mutating func encodeNibble(_ sample: Int16) -> UInt8 {
        let step = IMAEncoder.stepTable[stepIndex]
        var diff = Int32(sample) - predictor
        var nibble: UInt8 = 0
        if diff < 0 { nibble = 0x08; diff = -diff }

        var tempStep = step
        if diff >= tempStep { nibble |= 0x04; diff -= tempStep }
        tempStep >>= 1
        if diff >= tempStep { nibble |= 0x02; diff -= tempStep }
        tempStep >>= 1
        if diff >= tempStep { nibble |= 0x01 }

        var predDiff = step >> 3
        if nibble & 4 != 0 { predDiff += step }
        if nibble & 2 != 0 { predDiff += step >> 1 }
        if nibble & 1 != 0 { predDiff += step >> 2 }
        predictor += (nibble & 0x08 != 0) ? -predDiff : predDiff
        predictor = min(max(predictor, -32768), 32767)

        stepIndex += IMAEncoder.indexTable[Int(nibble & 0x07)]
        stepIndex = min(max(stepIndex, 0), 88)
        return nibble
    }

    mutating func encode(_ samples: [Int16]) -> Data {
        var data = Data()
        var i = 0
        while i + 1 < samples.count {
            let hi = encodeNibble(samples[i])
            let lo = encodeNibble(samples[i + 1])
            data.append((hi << 4) | lo)
            i += 2
        }
        return data
    }
}

private func rms(_ a: [Int16], _ b: [Int16]) -> Double {
    precondition(a.count == b.count)
    var acc = 0.0
    for i in 0..<a.count {
        let d = Double(a[i]) - Double(b[i])
        acc += d * d
    }
    return (a.isEmpty ? 0 : (acc / Double(a.count)).squareRoot())
}

enum SelfTest {
    private static var failures = 0

    private static func expect(_ cond: Bool, _ name: String, _ detail: String = "") {
        if cond {
            print("  ok  \(name)")
        } else {
            failures += 1
            print("FAIL  \(name)\(detail.isEmpty ? "" : " — \(detail)")")
        }
    }

    private static func testReleaseTail() {
        func delay(_ extra: String) -> Int? {
            let data = Data((#"{"holdMs":350,"doubleMs":250"# + extra + "}").utf8)
            return (try? JSONDecoder().decode(MappingConfig.Settings.self, from: data))?.releaseTailMs
        }
        expect(delay("") == 1500 && delay(#", "voiceReleaseTailMs":-10"#) == 0
               && delay(#", "voiceReleaseTailMs":5000"#) == 3000, "收尾：缺省 1500，负数归零，上限 3000")
        let sink = StandaloneSpeechSink(minDurationSeconds: 0, partialPollInterval: 0)
        let app = VoiceBridgeApp(outputName: nil, wavPath: nil, gainDB: 0, verbose: false,
                                 switchInput: true, doubao: false, standaloneSink: sink)
        let bridge = ATVVBridge(delegate: app, offline: true)
        let done = DispatchSemaphore(value: 0)
        let sizes = OSAllocatedUnfairLock(initialState: [Int]())
        sink.onCompletedPCM = { pcm, _, _, _, _ in
            sizes.withLock { $0.append(pcm.count) }
            done.signal()
        }
        let start: [UInt8] = [0x04, 3, 2, 1]
        var settings = MappingConfig.Settings()
        settings.voiceReleaseTailMs = 60
        bridge.configureReleaseTail(settings)
        bridge.replayForTest(control: start, frames: 1)
        let release = DispatchTime.now()
        bridge.replayForTest(control: [0])
        bridge.replayForTest(control: [0], frames: 1)
        expect(sink.activeSession != nil && sizes.withLock { $0.isEmpty }, "收尾：松键后仍接收尾帧，重复结束信号不提前提交")
        let finished = done.wait(timeout: .now() + .seconds(1)) == .success
        let elapsed = (DispatchTime.now().uptimeNanoseconds - release.uptimeNanoseconds) / 1_000_000
        expect(finished && elapsed >= 60 && sink.activeSession == nil && sizes.withLock { $0 == [960] },
               "收尾：到期仅交付一次，含松键前后两帧 960 字节", "\(elapsed) ms")

        bridge.replayForTest(control: start, frames: 1)
        let original = sink.activeSession
        bridge.replayForTest(control: [0])
        bridge.replayForTest(control: [8])
        bridge.replayForTest(control: [4, 3, 2, 2], frames: 1)
        expect(done.wait(timeout: .now() + .milliseconds(95)) == .timedOut && original != nil
               && sink.activeSession == original, "收尾：重按续录保留原会话，旧定时器不误停")
        settings.voiceReleaseTailMs = 0
        bridge.configureReleaseTail(settings)
        bridge.replayForTest(control: [0])
        expect(done.wait(timeout: .now()) == .success && sizes.withLock { $0 == [960, 960] }
               && sink.activeSession == nil, "收尾：热改 0 后松键同步提交，续录不丢前段")

        settings.voiceReleaseTailMs = 80
        bridge.configureReleaseTail(settings)
        MainActor.assumeIsolated {
            let hud = VoiceHUDController(presentUI: false)
            hud.onCancelRecording = { bridge.cancelRemoteRecording(session: $0) }
            for action in ["Esc", "返回", "关闭"] {
                bridge.replayForTest(control: start, frames: 1)
                hud.showListening(session: sink.activeSession)
                bridge.replayForTest(control: [0])
                hud.setReleaseTail(true)
                if action == "返回" { hud.handleRemoteKey(ButtonEvent(key: .back, isDown: true, timeNs: 0)) }
                else if action == "Esc" { hud.cancelTail() }
                else { hud.hide() }
                bridge.replayForTest()
                expect(!hud.state.finishing && hud.state.phase == .idle && sink.activeSession == nil,
                       "收尾：\(action) 取消并清空草稿及录音")
            }
        }
        bridge.replayForTest(control: start, frames: 1)
        if let original { bridge.cancelRemoteRecording(session: original) }
        bridge.replayForTest()
        expect(done.wait(timeout: .now() + .milliseconds(110)) == .timedOut && sink.activeSession != nil
               && sizes.withLock { $0.count == 2 }, "收尾：取消不送识别，旧取消与旧定时器不影响新会话")
        if let id = sink.activeSession { bridge.cancelRemoteRecording(session: id) }
        bridge.replayForTest()
    }

    static func run() -> Int32 {
        testReleaseTail()
        do {
            let response = ASRRefiner.parseResponse(data: Data(#"{"ok":true,"text":"测试","context_need":"image","context_reason":"界面"}"#.utf8), statusCode: 200)
            expect(response?.contextNeed == .image && response?.contextReason == "界面", "L1：解析润色服务的意图和原因")
            let intent = ScreenContextChoice.intent
            expect(intent("总结这个网页", nil) == .text && intent("列个清单", nil) == .none
                   && intent("看当前窗口", ScreenContext.Need.none) == .text && intent("别带上下文，看这个按钮", .image) == .none
                   && intent("界面", ScreenContext.Need.none) == .none, "L1：显式口令优先，服务缺字段时本地兜底")
            let office = ScreenContext(appName: "浏览器", bundleId: "test", windowTitle: "办公页",
                                       url: "https://confidential.internal.example.com/path?token=fixture-url", selectedText: "测试摘录")
            var choice = ScreenContextChoice(snapshot: office)
            choice.suggestion = .image
            choice.update(target: .friday, text: "带上下文")
            expect(choice.locked && !choice.attached && choice.hint == nil, "L1：办公网页不自动发往 Friday，也不发送标题提示")
            choice.toggle()
            expect(choice.attached && choice.hint == nil, "L1：仅手动允许当前目标携带办公文本")
            choice.update(target: .twin, text: "界面")
            expect(!choice.attached && choice.locked, "L1：切换个人目标后不复用同意")
            choice.update(target: .desktopAgent, text: "界面")
            expect(choice.attached && choice.hint == nil, "L1：桌面助手按意图附文本，不发送办公提示")
            choice.toggle()
            choice.update(target: .desktopAgent, text: "看当前窗口")
            expect(!choice.attached, "L1：后到的意图不覆盖手动选择")
            let publicPage = ScreenContext(appName: "浏览器", bundleId: "test", windowTitle: "教程",
                url: "https://example.org/docs?token=fixture-url#frag", selectedText: "Bearer fixture-secret\nsk-fixture-key\ntoken=fixture-value\n" + String(repeating: "字", count: 1800), focusedSnippet: "不应附带")
            let input = String(repeating: "正文", count: 1000)
            let payload = publicPage.payload(for: .friday, text: input)
            expect(payload.hasPrefix(input + "\n\n[当前屏幕上下文]") && payload.count <= input.count + 1502
                   && publicPage.selectedText?.count == 1200 && !payload.contains("fixture") && !payload.contains("不应附带")
                   && publicPage.url == "https://example.org/docs" && publicPage.payload(for: .window, text: input) == input,
                   "L1：脱敏、截断、选区优先，保留完整语音，当前窗口不注入")
            MainActor.assumeIsolated {
                let hud = VoiceHUDController(presentUI: false)
                hud.captureScreen = { deliver in deliver(office) }
                hud.defaultTargetProvider = { .friday }
                hud.refineConfigProvider = { ASRRefineConfig(enabled: false) }
                var sent: (ExecutionRun, String)?
                hud.onSendToAgent = { run, text, _ in sent = (run, text) }
                hud.showListening()
                hud.handleASRResult(text: "总结这个网页", engine: .httpASR, latencyMs: 10)
                expect(hud.state.context.locked && !hud.state.context.attached, "L1：草稿显式锁定办公来源")
                hud.state.context.toggle()
                hud.handleRemoteKey(ButtonEvent(key: .ok, isDown: true, timeNs: 0))
                hud.handleRemoteKey(ButtonEvent(key: .ok, isDown: false, timeNs: 0))
                expect(sent?.0.attachedContextApp == "浏览器" && sent?.0.finalInput == "总结这个网页"
                       && sent?.1.contains("测试摘录") == true && hud.state.context.snapshot == nil,
                       "L1：历史输入不含屏幕块，发送后清空快照")
                hud.hide()
                var delayed: (@MainActor (ScreenContext?) -> Void)?
                hud.captureScreen = { delayed = $0 }
                hud.showListening(session: 1)
                hud.showListening(session: 3)
                delayed?(publicPage)
                hud.handleASRResult(text: "看当前窗口", engine: .httpASR, latencyMs: 20, session: 1)
                expect(hud.speechSession == 3 && hud.state.context.snapshot == publicPage && !hud.state.context.attached,
                       "L1：过期识别不复用新会话快照")
                hud.hide(); delayed?(office)
                expect(hud.state.context.snapshot == nil, "L1：取消后丢弃迟到快照")
            }
        }
        do {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("miremote-history-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = ExecutionHistory(directory: directory)
            let empty = try store.recent()
            expect(empty.isEmpty, "历史：目录尚不存在时无记录")
            let first = ExecutionRun(target: .desktopAgent, finalInput: "最终输入\n第二行",
                                     voice: VoiceRunInput(rawTranscript: "原始转写", refinedTranscript: "润色文本", asrLatencyMs: 195))
            let syntheticSecret = "synthetic-unlabelled-value"
            let reply = "完整结果\n第二行"
            try store.append(first, result: reply, elapsedMs: 319)
            let second = ExecutionRun(target: .customWebhook, finalInput: "测试输入 \(syntheticSecret)")
            try store.append(second, result: "部分结果\nCookie: sid=synthetic-cookie; session=second-cookie",
                             error: "Authorization: Basic synthetic-auth\n失败详情", elapsedMs: 42, secrets: [syntheticSecret])
            let records = try ExecutionHistory(directory: directory).recent()
            expect(records.map(\.id) == [second.id, first.id], "历史：重新打开后按追加顺序倒序回读")
            let success = records.last
            expect(success?.target == .desktop && success?.status == .success && success?.rawTranscript == "原始转写"
                   && success?.refinedTranscript == "润色文本" && success?.finalInput == first.finalInput
                   && success?.resultText == reply && success?.errorMessage == nil && success?.asrLatencyMs == 195
                   && success?.elapsedMs == 319, "历史：成功记录完整保留输入、输出和耗时")
            let failed = records.first
            expect(failed?.target == .webhook && failed?.status == .error
                   && failed?.errorMessage?.contains("失败详情") == true && failed?.elapsedMs == 42,
                   "历史：失败记录保留可读错误信息")
            let ledger = directory.appendingPathComponent("runs.jsonl")
            let formatter = ISO8601DateFormatter()
            formatter.timeZone = .current
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let day = formatter.string(from: first.startedAt).prefix(10)
            let archive = directory.appendingPathComponent("\(day).md")
            let jsonl = try String(contentsOf: ledger, encoding: .utf8)
            let md = try String(contentsOf: archive, encoding: .utf8)
            let combined = jsonl + md
            expect([syntheticSecret, "synthetic-cookie", "second-cookie", "synthetic-auth"].allSatisfy { !combined.contains($0) }
                   && jsonl.split(separator: "\n").count == 2 && md.contains("完整结果\n    第二行"),
                   "历史：JSONL 每条一行，Markdown 保留多行，两个文件都不写入测试凭据")
            func mode(_ url: URL) throws -> Int? {
                try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            }
            let modes = try [directory, ledger, archive].map(mode)
            expect(modes == [0o700, 0o600, 0o600], "历史：目录 0700，文件 0600")

            let torn = try FileHandle(forWritingTo: ledger)
            _ = try torn.seekToEnd()
            try torn.write(contentsOf: Data("{\"id\":".utf8))
            try torn.close()
            try store.append(first, result: "更新结果", elapsedMs: 410)
            let updated = try store.recent()
            let limited = try store.recent(limit: 1)
            expect(updated.map(\.id) == [first.id, second.id] && limited == Array(updated.prefix(1))
                   && updated.first?.resultText == "更新结果" && updated.first?.elapsedMs == 410,
                   "历史：残行不阻断追加，同一 ID 只回读最新结果，限制条数生效")
        } catch {
            expect(false, "历史：临时目录写入与回读失败（\((error as NSError).code)）")
        }

        // 1. 正弦波 round-trip：RMS 误差应在满量程 5% 以内
        do {
            let n = 4000
            var sine = [Int16]()
            let amp = 20000.0
            for i in 0..<n {
                sine.append(Int16(amp * sin(2.0 * Double.pi * Double(i) * 300.0 / 16000.0)))
            }
            var enc = IMAEncoder()
            enc.reset(predictor: sine[0], stepIndex: 0)
            let encoded = enc.encode(sine)
            let dec = ADPCMDecoder()
            dec.reset(predictor: sine[0], stepIndex: 0)
            let decoded = dec.decode(encoded)
            expect(decoded.count == encoded.count * 2, "sine 解码样本数")
            let error = rms(Array(sine.prefix(decoded.count)), decoded)
            expect(error / 65535.0 < 0.05, "sine RMS 误差", "rms=\(error)")
        }

        // 2. reset 后从同步值继续解码
        do {
            var enc = IMAEncoder()
            enc.reset(predictor: 1000, stepIndex: 10)
            let samples: [Int16] = [1200, 1500, 900, 300, -200, -800, -100, 400]
            let encoded = enc.encode(samples)
            let dec = ADPCMDecoder()
            dec.reset(predictor: -5000, stepIndex: 50)
            _ = dec.decode(Data([0x12, 0x34, 0x56]))
            dec.reset(predictor: 1000, stepIndex: 10)
            let decoded = dec.decode(encoded)
            expect(rms(samples, decoded) < 200, "resync 闭环误差")
        }

        // 3. nibble 顺序：高 nibble 先解
        do {
            let dec = ADPCMDecoder()
            dec.reset(predictor: 0, stepIndex: 0)
            let decoded = dec.decode(Data([0xAB]))
            expect(decoded.count == 2, "0xAB 解出两样本")
            expect(decoded.count == 2 && decoded[0] < 0, "高 nibble 0xA 先解出负样本")
            var predictor: Int32 = 0
            var stepIndex = 0
            func ref(_ nib: UInt8) -> Int16 {
                let step = IMAEncoder.stepTable[stepIndex]
                var diff = step >> 3
                if nib & 4 != 0 { diff += step }
                if nib & 2 != 0 { diff += step >> 1 }
                if nib & 1 != 0 { diff += step >> 2 }
                predictor += (nib & 0x08 != 0) ? -diff : diff
                predictor = min(max(predictor, -32768), 32767)
                stepIndex += IMAEncoder.indexTable[Int(nib & 0x07)]
                stepIndex = min(max(stepIndex, 0), 88)
                return Int16(predictor)
            }
            expect(decoded[0] == ref(0xA) && decoded[1] == ref(0xB), "nibble 逐步参考对照")
        }

        // 4. FrameAccumulator：1 字节一包
        do {
            var acc = FrameAccumulator(frameSize: 4)
            var frames = [Data]()
            for b in [UInt8(1), 2, 3, 4, 5, 6, 7, 8, 9] {
                frames.append(contentsOf: acc.append(Data([b])))
            }
            expect(frames.count == 2 && Array(frames[0]) == [1, 2, 3, 4] && Array(frames[1]) == [5, 6, 7, 8],
                   "FrameAccumulator 逐字节重组")
        }

        // 5. FrameAccumulator：粘包 + 余量
        do {
            var acc = FrameAccumulator(frameSize: 3)
            let frames = acc.append(Data([1, 2, 3, 4, 5, 6, 7]))
            let more = acc.append(Data([8, 9]))
            expect(frames.count == 2 && Array(frames[0]) == [1, 2, 3] && Array(frames[1]) == [4, 5, 6]
                   && more.count == 1 && Array(more[0]) == [7, 8, 9], "FrameAccumulator 粘包/余量")
        }

        // 6. stepIndex 上界 clamp
        do {
            let dec = ADPCMDecoder()
            dec.reset(predictor: 0, stepIndex: 80)
            let decoded = dec.decode(Data(repeating: 0x77, count: 50))
            expect(decoded.count == 100 && decoded.last == 32767, "stepIndex 上界 clamp + 样本饱和")
        }

        // 7. stepIndex 下界 clamp
        do {
            let dec = ADPCMDecoder()
            dec.reset(predictor: 0, stepIndex: -10)
            expect(dec.decode(Data([0x00, 0x00])).count == 4, "stepIndex 下界 clamp")
        }

        // 8. PCMPostprocessor 平滑跨批连续
        do {
            let pp = PCMPostprocessor(gainDB: 0)
            let b1 = pp.process([100, 200, 300])
            let b2 = pp.process([400, 500])
            expect(b1.count == 3 && b2.count == 2 && b2[0] == 300, "平滑跨批连续", "b2[0]=\(b2.first.map(String.init) ?? "-")")
        }

        // 9. PCMPostprocessor 增益 clamp
        do {
            let pp = PCMPostprocessor(gainDB: 40)
            let out = pp.process([1000, 1000, 1000])
            expect(out.count == 3 && out.last == 32767, "增益放大 clamp")
        }

        // 固件 2671 真机回归：这些字节来自同 VID/PID 遥控器的 GATT 抓包。
        // 测试直接调用 ATVVBridge 运行时采用的纯协议入口，锁住写入属性和字段偏移。
        do {
            expect(ATVVBridge.preferredWriteType(for: [.writeWithoutResponse]) == .withoutResponse,
                   "ATVV TX 遵循 writeWithoutResponse 特征属性")
            expect(ATVVBridge.preferredWriteType(for: [.write]) == .withResponse,
                   "ATVV TX 保留 write-with-response 回退")

            let caps2671: [UInt8] = [0x0B, 0x01, 0x00, 0x02, 0x00, 0x00, 0x78, 0x00, 0x00]
            let parsed2671 = ATVVBridge.parseCapabilities(caps2671)
            expect(parsed2671?.version == 0x0100
                   && parsed2671?.codecMask == 0x02
                   && parsed2671?.frameSize == 120,
                   "固件 2671 能力帧识别 16kHz/120B", "\(String(describing: parsed2671))")

            let capsV10: [UInt8] = [0x0B, 0x01, 0x00, 0x02, 0x03, 0x00, 0x78]
            expect(ATVVBridge.parseCapabilities(capsV10)?.codecMask == 0x02,
                   "ATVV v1 codec 字段只读 byte[3]")

            let capsLegacy: [UInt8] = [0x0B, 0x00, 0x01, 0x00, 0x02, 0x00, 0x78]
            expect(ATVVBridge.parseCapabilities(capsLegacy)?.codecMask == 0x02,
                   "旧版 CAPS codec 低字节布局仍兼容")

            let streamStart: [UInt8] = [0x04, 0x03, 0x02, 0x7A]
            expect(ATVVBridge.parseStreamSessionID(streamStart) == 0x7A,
                   "AUDIO_START stream ID 读取 byte[3]")

            let syncFrame: [UInt8] = [0x0A, 0x02, 0x00, 0x05, 0x12, 0x34, 0x21]
            let sync = ATVVBridge.parseSync(syncFrame)
            expect(sync?.predictor == Int16(0x1234) && sync?.stepIndex == 0x21,
                   "AUDIO_SYNC predictor/step 读取 byte[4...6]")

            expect(ATVVBridge.microphoneOpenCommand(version: 0x0100, codec: 0x02)
                   == [0x0C, 0x00], "ATVV v1 MIC_OPEN 布局")
            expect(ATVVBridge.microphoneCloseCommand(version: 0x0100, sessionID: 0x7A)
                   == [0x0D, 0x7A], "ATVV v1 MIC_CLOSE 使用单字节 stream ID")
        }

        // M2 模块自测
        expect(MappingEngine.selfCheck(), "MappingEngine 状态机自测")
        expect(MappingEngine.tapRouteSelfCheck(), "M3 方向键分流快照/判定自测")
        expect(ActionRunner.selfCheck(), "ActionRunner 键表/修饰位自测")
        expect(WorkspaceActions.selfCheck(), "WorkspaceActions 工作区动作目录自测")
        expect(Set(KeyRemapper.table.map(\.key)).isSuperset(of: [.volUp, .volDown]),
               "音量键进入映射引擎（基础音量 / AI 数字 2、3）")

        // M4-1. Action JSON 编解码往返（全部新旧 case）
        do {
            let actions: [Action] = [
                .keyStroke(key: "a", mods: ["left_cmd"]), .system("mute"),
                .openApp("com.apple.Terminal"), .shell("true"), .voice,
                .layerMomentary(1), .layerToggle(2), .none,
                .windowCycle(scope: "app"), .windowCycle(scope: "global"),
                .tabJump(dir: 1, index: nil), .tabJump(dir: -1, index: nil), .tabJump(dir: nil, index: 3),
                .focusInput, .mouseMode,
                .macro(steps: [.action(.keyStroke(key: "return", mods: [])),
                               .delay(ms: 100), .text("hello 世界"),
                               .action(.macro(steps: [.text("x")]))]),
            ]
            var bad: String? = nil
            for a in actions {
                let back = try JSONDecoder().decode(Action.self, from: JSONEncoder().encode(a))
                if back != a { bad = "\(a)"; break }
            }
            expect(bad == nil, "Action JSON 往返", bad ?? "")
        } catch { expect(false, "Action JSON 往返", "\(error)") }

        // M4-2. 新格式 JSON 字面量解析（scope 省略默认 app；macro 混合步骤）
        do {
            let d = JSONDecoder()
            expect(try d.decode(Action.self, from: Data(#"{"type":"window_cycle"}"#.utf8))
                       == .windowCycle(scope: "app"), "window_cycle 无 scope 默认 app")
            expect(try d.decode(Action.self, from: Data(#"{"type":"tab_jump","index":2}"#.utf8))
                       == .tabJump(dir: nil, index: 2), "tab_jump index 模式解析")
            let macroJSON = #"{"type":"macro","steps":[{"type":"focus_input"},{"type":"delay","ms":50},{"type":"text","value":"hi"},{"type":"key_stroke","key":"return"}]}"#
            expect(try d.decode(Action.self, from: Data(macroJSON.utf8))
                       == .macro(steps: [.action(.focusInput), .delay(ms: 50), .text("hi"),
                                         .action(.keyStroke(key: "return", mods: []))]),
                   "macro 混合步骤 JSON 解析")
        } catch { expect(false, "M4 新格式 JSON 解析", "\(error)") }

        // M4-3. 旧配置 JSON 向后兼容（M2 生成的 config.json 结构原样解析）
        do {
            let legacy = #"""
            {"version":1,"settings":{"holdMs":350,"doubleMs":0},"profiles":{"global":{
              "ok":{"tap":{"type":"key_stroke","key":"return","mods":[]}},
              "menu":{"tap":{"type":"system","value":"mission_control"}},
              "tv":{"tap":{"type":"open_app","value":"com.apple.systempreferences"}},
              "voice":{"tap":{"type":"voice"}}}}}
            """#
            let cfg = try JSONDecoder().decode(MappingConfig.self, from: Data(legacy.utf8))
            expect(cfg.profiles["global"]?["ok"]?.tap == .keyStroke(key: "return", mods: [])
                   && cfg.profiles["global"]?["menu"]?.tap == .system("mission_control")
                   && cfg.profiles["global"]?["voice"]?.tap == .voice,
                   "旧配置 JSON 向后兼容")
        } catch { expect(false, "旧配置 JSON 向后兼容", "\(error)") }

        // M4-4. Macro 步骤序列纯逻辑（假 primitives 记录顺序与延时；嵌套限深 1 层）
        do {
            final class Recorder: MacroPrimitives {
                var log: [String] = []
                func perform(_ action: Action) { log.append("act(\(actionTag(action)))") }
                func typeText(_ text: String) { log.append("text(\(text))") }
                func wait(ms: Int) { log.append("wait(\(ms))") }
                private func actionTag(_ a: Action) -> String {
                    if case .keyStroke(let k, _) = a { return k }
                    return "?"
                }
            }
            let steps: [MacroStep] = [
                .action(.keyStroke(key: "a", mods: [])),
                .delay(ms: 50),
                .text("hi"),
                .action(.macro(steps: [.text("in"),
                                       .action(.macro(steps: [.text("deep")]))])), // 第 2 层应被忽略
            ]
            let rec = Recorder()
            MacroEngine.execute(steps, primitives: rec, depth: 0)
            expect(rec.log == ["act(a)", "wait(20)", "wait(50)", "wait(20)", "text(hi)",
                               "wait(20)", "text(in)", "wait(20)"],
                   "Macro 步骤顺序/间隔/嵌套限深", "\(rec.log)")
        }

        // M4-5. MouseMode 加速曲线纯函数
        expect(MouseMode.speed(afterSeconds: 0) == 4.0, "MouseMode 初速 4px/tick")
        expect(abs(MouseMode.speed(afterSeconds: 0.75) - 22.0) < 0.001, "MouseMode 中点 22px/tick")
        expect(MouseMode.speed(afterSeconds: 1.5) == 40.0, "MouseMode 1.5s 满速 40px/tick")
        expect(MouseMode.speed(afterSeconds: 10) == 40.0, "MouseMode 满速封顶")
        expect(MouseMode.speed(afterSeconds: -1) == 4.0, "MouseMode 负时长取初速")

        // M4-6. MouseMode 方向向量（对角线/相消）
        do {
            let d1 = MouseMode.delta(dirs: [.up, .right], speed: 10)
            expect(d1.dx == 10 && d1.dy == -10, "MouseMode 对角线向量")
            let d2 = MouseMode.delta(dirs: [.left, .right], speed: 10)
            expect(d2.dx == 0 && d2.dy == 0, "MouseMode 反向相消")
        }

        // M4-7. FocusInput 终端白名单判定
        expect(FocusInput.isTerminalApp("com.mitchellh.ghostty")
               && FocusInput.isTerminalApp("com.apple.Terminal")
               && FocusInput.isTerminalApp("com.googlecode.iterm2"), "FocusInput 终端白名单命中")
        expect(!FocusInput.isTerminalApp("com.google.Chrome")
               && !FocusInput.isTerminalApp(nil), "FocusInput 非终端/空 bundle 判非")
        let focusRoot = CGRect(x: 0, y: 0, width: 1200, height: 900)
        let sidebarSearch = FocusInput.candidateScore(
            role: "AXSearchField", label: "Search",
            frame: CGRect(x: 20, y: 80, width: 220, height: 32), rootFrame: focusRoot,
            focused: false, editable: true)
        let bottomComposer = FocusInput.candidateScore(
            role: "AXTextArea", label: "Message composer",
            frame: CGRect(x: 280, y: 720, width: 800, height: 120), rootFrame: focusRoot,
            focused: false, editable: true)
        expect(bottomComposer > sidebarSearch, "FocusInput 底部编辑区优先于侧栏搜索框")

        // M4-8. WindowSwitcher 纯逻辑（循环下标 + 全局目标挑选）
        expect(WindowSwitcher.nextIndex(after: 0, count: 3) == 1
               && WindowSwitcher.nextIndex(after: 2, count: 3) == 0
               && WindowSwitcher.nextIndex(after: 5, count: 0) == 0, "WindowSwitcher 循环下标")
        do {
            typealias W = WindowSwitcher.WindowInfo
            let wins = [W(pid: 1, windowID: 11, title: "front"),
                        W(pid: 2, windowID: 22, title: ""),
                        W(pid: 3, windowID: 33, title: "titled")]
            expect(WindowSwitcher.pickGlobalTarget(wins)?.windowID == 33, "全局切换有标题优先")
            expect(WindowSwitcher.pickGlobalTarget([wins[0], wins[1]])?.windowID == 22, "全局切换无标题兜底")
            expect(WindowSwitcher.pickGlobalTarget([wins[0]]) == nil, "单窗口不切换")
        }

        // Presets-1. 所有预设的每个 KeyBinding 能被 JSONEncoder/Decoder 无损往返
        do {
            let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
            let dec = JSONDecoder()
            var bad: String? = nil
            outer: for preset in Presets.all {
                for (key, binding) in preset.bindings {
                    let d1 = try enc.encode(binding)
                    let d2 = try enc.encode(dec.decode(KeyBinding.self, from: d1))
                    if d1 != d2 { bad = "\(preset.id).\(key)"; break outer }
                }
            }
            expect(bad == nil, "预设 KeyBinding JSON 往返", bad ?? "")
        } catch { expect(false, "预设 KeyBinding JSON 往返", "\(error)") }

        // Presets-2. 预设内所有 key_stroke 的键名/修饰名都在 ActionRunner 表内（防拼错）
        do {
            func collectKeyStrokes(_ a: Action, into out: inout [(String, [String])]) {
                switch a {
                case .keyStroke(let k, let m): out.append((k, m))
                case .macro(let steps):
                    for s in steps { if case .action(let inner) = s { collectKeyStrokes(inner, into: &out) } }
                default: break
                }
            }
            var badName: String? = nil
            outer: for preset in Presets.all {
                for (key, binding) in preset.bindings {
                    var strokes = [(String, [String])]()
                    for act in Presets.actions(in: binding) { collectKeyStrokes(act, into: &strokes) }
                    for (k, mods) in strokes {
                        if ActionRunner.keyCodes[k.lowercased()] == nil {
                            badName = "\(preset.id).\(key) 未知键名 '\(k)'"; break outer
                        }
                        for m in mods where ActionRunner.modifiers[m.lowercased()] == nil {
                            badName = "\(preset.id).\(key) 未知修饰 '\(m)'"; break outer
                        }
                    }
                }
            }
            expect(badName == nil, "预设键名/修饰名全部有效", badName ?? "")
        }

        // Presets-3. apply 合并语义：空配置写入 / 不覆盖用户绑定 / force 覆盖 / 层槽合并
        do {
            // (a) 空配置：per-app 预设写进对应 bundle profile
            var cfg = MappingConfig()
            Presets.apply(Presets.iina, to: &cfg)
            expect(cfg.profiles["com.colliderli.iina"]?["ok"]?.tap == .keyStroke(key: "space", mods: []),
                   "apply 空配置写入 per-app")

            // (b) 不覆盖用户已设的同一槽位，但补齐用户未设的槽
            var cfg2 = MappingConfig()
            cfg2.profiles["com.colliderli.iina"] = ["ok": KeyBinding(tap: .system("mute"))]
            Presets.apply(Presets.iina, to: &cfg2)   // 预设 ok.tap=space，与用户冲突
            expect(cfg2.profiles["com.colliderli.iina"]?["ok"]?.tap == .system("mute"),
                   "apply 不覆盖用户已有槽位")
            expect(cfg2.profiles["com.colliderli.iina"]?["up"]?.tap == .keyStroke(key: "f", mods: []),
                   "apply 仍补齐用户未设的键")

            // (c) force=true 覆盖用户绑定
            var cfg3 = MappingConfig()
            cfg3.profiles["com.colliderli.iina"] = ["ok": KeyBinding(tap: .system("mute"))]
            Presets.apply(Presets.iina, to: &cfg3, force: true)
            expect(cfg3.profiles["com.colliderli.iina"]?["ok"]?.tap == .keyStroke(key: "space", mods: []),
                   "apply force 覆盖用户绑定")

            // (d) 层绑定类并入 global 的 layers["2"]，不动用户已有 base tap
            var cfg4 = MappingConfig()
            cfg4.profiles["global"] = ["ok": KeyBinding(tap: .keyStroke(key: "return", mods: []))]
            Presets.apply(Presets.aiApprovalLayer, to: &cfg4)
            expect(cfg4.profiles["global"]?["ok"]?.tap == .keyStroke(key: "return", mods: []),
                   "层预设保留 base tap")
            expect(cfg4.profiles["global"]?["ok"]?.layers?["2"] == .keyStroke(key: "return", mods: []),
                   "层预设写入 layers[2]")
            expect(cfg4.profiles["global"]?["menu"]?.layers?["2"] == .keyStroke(key: "tab", mods: ["left_shift"]),
                   "层预设 Shift+Tab 切自动模式")

            // (e) 两个层预设叠加，各自的 layer[2] 键互不覆盖
            Presets.apply(Presets.multiAgentBindings, to: &cfg4)
            expect(cfg4.profiles["global"]?["left"]?.layers?["2"] == .tabJump(dir: -1, index: nil)
                   && cfg4.profiles["global"]?["right"]?.layers?["2"] == .tabJump(dir: 1, index: nil),
                   "多 agent 层预设叠加到 layer[2]")
        }

        // Presets-4. v1 老配置只迁移一次：保留用户手势，补齐 Profile/导航入口与可用双击窗口。
        do {
            var legacy = MappingConfig()
            legacy.version = 1
            legacy.settings.doubleMs = 50
            legacy.profiles["global"] = [
                "menu": KeyBinding(tap: .system("display_sleep")),
                "ok": KeyBinding(gesture: ["up": .openApp("com.example.custom")]),
            ]
            let migrated = migrateConfigIfNeeded(legacy)
            // v1→v2 曾把 menu.tap 设为导航模式，v4（心智模型 v2）再统一改写为窗口选择器浮层。
            expect(migrated.version == MappingConfig.currentVersion
                   && migrated.settings.doubleMs == 250
                   && migrated.profiles["global"]?["menu"]?.tap == .overlay("window_picker"),
                   "v1 迁移版本/菜单键 v2 语义/双击窗口")
            // 零同按原则：预设不再注入 OK 手势，但用户自己设过的手势必须原样保留。
            expect(migrated.profiles["global"]?["ok"]?.gesture?["up"] == .openApp("com.example.custom")
                   && migrated.profiles["global"]?["ok"]?.gesture?["down"] == nil,
                   "v1 迁移保留用户手势且不注入新手势")
            expect(migrated.profiles["com.mitchellh.ghostty"] != nil
                   && migrated.profiles["com.openai.codex"] != nil
                   && migrated.profiles["com.google.Chrome"] != nil
                   && migrated.profiles["com.apple.Safari"] != nil
                   && migrated.profiles["com.anthropic.claudefordesktop"] != nil
                   && migrated.profiles["com.openai.chat"] != nil
                   && migrated.profiles["com.tencent.xinWeChat"] != nil,
                   "v1 迁移补齐高频 Profile（含 ChatGPT 桌面版）")

            var alreadyV2 = migrated
            alreadyV2.version = 2
            alreadyV2.voiceProfiles = nil
            alreadyV2.profiles.removeValue(forKey: "com.mitchellh.ghostty")
            let migratedV3 = migrateConfigIfNeeded(alreadyV2)
            expect(migratedV3.profiles["com.mitchellh.ghostty"] == nil,
                   "v2→v3 不补回用户删除的 Profile")
            expect(migratedV3.version == MappingConfig.currentVersion
                   && migratedV3.voiceProfiles?["global"] == VoiceTriggerRule(),
                   "v2→v3 补全全局语音触发规则")

            var voiceRules = migratedV3.voiceProfiles ?? [:]
            voiceRules["com.example.writer"] = VoiceTriggerRule(
                keyName: "f13", mode: "tap", imeBundlePrefix: nil)
            let appVoice = VoiceTriggerRouting.resolve(voiceRules, bundleID: "com.example.writer")
            let inheritedVoice = VoiceTriggerRouting.resolve(voiceRules, bundleID: "com.example.other")
            expect(appVoice == VoiceTriggerConfig(keyName: "f13", mode: .tap, imeBundlePrefix: nil),
                   "语音快捷键按 App 覆盖")
            expect(inheritedVoice == VoiceTriggerConfig(), "未配置 App 继承全局语音快捷键")
            voiceRules["com.example.bad"] = VoiceTriggerRule(
                keyName: "invalid", mode: "invalid", imeBundlePrefix: nil)
            let safeVoice = VoiceTriggerRouting.resolve(voiceRules, bundleID: "com.example.bad")
            expect(safeVoice.keyName == "right_option" && safeVoice.mode == .hold,
                   "坏语音按键/模式安全回退")
        }

        // 加固-1. Action 严格解码：未知 type 抛错（拼写错误不再伪装成 .none），显式 none 正常。
        do {
            let d = JSONDecoder()
            expect((try? d.decode(Action.self, from: Data(#"{"type":"warp_drive"}"#.utf8))) == nil,
                   "Action 未知 type 抛解码错误")
            expect((try? d.decode(Action.self, from: Data(#"{"type":"none"}"#.utf8))) == Action.none,
                   "Action 显式 none 正常解码")
            expect((try? d.decode(MacroStep.self, from: Data(#"{"type":"warp_drive"}"#.utf8))) == nil,
                   "MacroStep 未知 type 抛解码错误")
            expect((try? d.decode(MappingConfig.self, from: Data(
                #"{"version":1,"settings":{"holdMs":350,"doubleMs":0},"profiles":{"global":{"ok":{"tap":{"type":"tpyo"}}}}}"#.utf8))) == nil,
                   "含未知动作的整份配置解码失败（触发 main 回退默认配置）")
        }

        // 加固-2. hidutil UserKeyMapping 输出解析（install 保存前值 / uninstall 恢复用）
        do {
            expect(KeyRemapper.parseUserKeyMapping("")?.isEmpty == true, "空输出 → 空映射")
            expect(KeyRemapper.parseUserKeyMapping("RegistryID  Key  Value\n100001209 UserKeyMapping (null)\n")?.isEmpty == true,
                   "(null) → 空映射")
            expect(KeyRemapper.parseUserKeyMapping("100001209 UserKeyMapping (\n)\n")?.isEmpty == true,
                   "空数组 → 空映射")
            // 实机 --get 输出原样（含表头、缩进）
            let sample = """
            RegistryID  Key                   Value
            100001209   UserKeyMapping   (
                    {
                    HIDKeyboardModifierMappingDst = 30064771177;
                    HIDKeyboardModifierMappingSrc = 30064771146;
                },
                    {
                    HIDKeyboardModifierMappingDst = 30064771178;
                    HIDKeyboardModifierMappingSrc = 30064771173;
                }
            )
            """
            let pairs = KeyRemapper.parseUserKeyMapping(sample)
            expect(pairs?.count == 2
                   && pairs?[0].src == 30064771146 && pairs?[0].dst == 30064771177
                   && pairs?[1].src == 30064771173 && pairs?[1].dst == 30064771178,
                   "plist 风格条目解析", "\(String(describing: pairs))")
            expect(KeyRemapper.parseUserKeyMapping("hidutil: unexpected error") == nil,
                   "无法识别输出 → nil（解析失败，按空映射恢复并记日志）")
            expect(KeyRemapper.parseUserKeyMapping("( { HIDKeyboardModifierMappingSrc = 1; } )") == nil,
                   "条目缺 Dst → nil（解析失败）")
        }

        // 终审-1. hidutil 映射在位判据：完整 (src,dst) 对比（缺失/错目标/同源重复都不算在位）。
        do {
            let good = KeyRemapper.expectedMappingPairs
            expect(KeyRemapper.mappingSatisfied(good), "映射在位：完整正确表 → true")
            expect(KeyRemapper.mappingSatisfied(good + [((0x700000000 as UInt64) + 0x999, (0x700000000 as UInt64) + 0x998)]),
                   "映射在位：额外第三方条目不影响判定")
            expect(!KeyRemapper.mappingSatisfied(Array(good.dropFirst())),
                   "映射在位：缺一条 → false")
            var wrongDst = good
            wrongDst[0].dst &+= 1
            expect(!KeyRemapper.mappingSatisfied(wrongDst),
                   "映射在位：目标被改错 → false（健康检查会修复）")
            expect(!KeyRemapper.mappingSatisfied(good + [(good[0].src, good[0].dst &+ 1)]),
                   "映射在位：同源冲突重复条目 → false")
        }

        // 终审-2. 单实例锁 owner 信息解析（GUI/CLI 分流提示的判定依据）。
        do {
            let owner = HealthMonitor.parseLockOwner(Data(#"{"pid":1234,"mode":"cli"}"#.utf8))
            expect(owner == HealthMonitor.LockOwner(pid: 1234, mode: "cli"), "锁 owner JSON 解析")
            expect(HealthMonitor.parseLockOwner(Data()) == nil, "锁 owner 空内容 → nil")
            expect(HealthMonitor.parseLockOwner(Data("garbage".utf8)) == nil, "锁 owner 坏内容 → nil")
            if let data = try? JSONEncoder().encode(HealthMonitor.LockOwner(pid: getpid(), mode: "gui")) {
                expect(HealthMonitor.parseLockOwner(data)?.mode == "gui", "锁 owner 编码往返")
            } else { expect(false, "锁 owner 编码往返") }
        }

        // 终审-3. 健康态三态化：映射查询失败 ≠ 缺失（保留旧值 + degraded 提示）。
        do {
            var s = HealthSources(keysEnabled: true, bleConnected: true, tapAlive: true,
                                  mappingInstalled: true, accessibilityGranted: true,
                                  inputMonitoringGranted: true)
            s.mappingQueryFailed = true
            if case .degraded(let why) = HealthMonitor.computeOverall(s) {
                expect(why.count == 1 && why[0].contains("查询失败"),
                       "健康态：查询失败 → degraded 提示（映射仍按在位算）", "\(why)")
            } else {
                expect(false, "健康态：查询失败应为 degraded",
                       HealthMonitor.describe(HealthMonitor.computeOverall(s)))
            }
            s.suspended = true
            if case .degraded(let why) = HealthMonitor.computeOverall(s) {
                expect(why.allSatisfy { !$0.contains("查询失败") }, "健康态：暂停期间不报查询失败", "\(why)")
            }
        }

        // 终审-4. 方向键分流：鼠标模式捕获态 → 吞给引擎（MouseMode 消费），autorepeat 吞弃。
        do {
            var r = TapRoute()
            r.nativeDirections = [.up, .down, .left, .right]
            expect(KeyRemapper.directionVerdict(key: .up, isRepeat: false, route: r) == .rewrite(126),
                   "鼠标模式关闭：方向仍原生改写")
            r.mouseCapture = true
            expect(KeyRemapper.directionVerdict(key: .up, isRepeat: false, route: r) == .engine,
                   "鼠标模式：方向 → engine")
            expect(KeyRemapper.directionVerdict(key: .up, isRepeat: true, route: r) == .drop,
                   "鼠标模式：autorepeat → drop")
            r.mouseCapture = false
            r.systemUICapture = true
            expect(KeyRemapper.directionVerdict(key: .left, isRepeat: false, route: r) == .engine
                   && KeyRemapper.directionVerdict(key: .right, isRepeat: true, route: r) == .drop,
                   "调度中心模式：方向 → engine，autorepeat → drop")
            var ui = r
            ui.uiCapture = true
            expect(KeyRemapper.directionVerdict(key: .up, isRepeat: false, route: ui) == .engine,
                   "浮层捕获优先级不受鼠标位影响")
        }

        // Tab 按键名大小写解析（keyCode 48）
        expect(ActionRunner.resolveKeyCode("tab") == 48
               && ActionRunner.resolveKeyCode("Tab") == 48
               && ActionRunner.resolveKeyCode("TAB") == 48,
               "Tab 按键名大小写解析为 keyCode 48")

        // 终审-5. 宏 delay 解码限界：负数拒绝、超大 clamp 到 60s（防 useconds_t trap）。
        do {
            let d = JSONDecoder()
            expect((try? d.decode(MacroStep.self, from: Data(#"{"type":"delay","ms":-5}"#.utf8))) == nil,
                   "宏 delay 负数解码拒绝")
            expect((try? d.decode(MacroStep.self, from: Data(#"{"type":"delay","ms":99999999}"#.utf8)))
                       == .delay(ms: MacroStep.maxDelayMs),
                   "宏 delay 超大值 clamp 到上限")
            expect((try? d.decode(MacroStep.self, from: Data(#"{"type":"delay","ms":0}"#.utf8)))
                       == .delay(ms: 0), "宏 delay 0 合法")
        }

        // 加固-3. resetInputState：清瞬时层/OK 物理态/在途定时器（设备移除/睡眠/tap 失效恢复路径）
        expect(MappingEngine.resetSelfCheck(), "MappingEngine resetInputState 自测")
        expect(MappingEngine.escapeHatchSelfCheck(), "全局逃生键（长按菜单 1.5s）自测")
        expect(MappingEngine.suspendSelfCheck(), "暂停遥控 suspend/resume 状态机自测")

        // 暂停遥控：健康判定与自动重装豁免（纯逻辑）。
        do {
            var s = HealthSources()
            s.keysEnabled = true
            s.bleConnected = true
            s.tapAlive = false          // 暂停期间 tap/映射不按故障判定
            s.mappingInstalled = false
            s.suspended = true
            if case .degraded(let why) = HealthMonitor.computeOverall(s) {
                expect(why.count == 1 && why[0].contains("暂停"), "健康态：暂停 → 仅提示不算故障", "\(why)")
            } else {
                expect(false, "健康态：暂停应为 degraded 提示", HealthMonitor.describe(HealthMonitor.computeOverall(s)))
            }
            s.suspended = false
            if case .broken = HealthMonitor.computeOverall(s) {} else {
                expect(false, "健康态：恢复后 tap 失效重新按故障判定")
            }
            expect(!TapEngine.shouldAutoReinstall(suspended: true, tapEnabled: true, mappingInstalled: false)
                   && TapEngine.shouldAutoReinstall(suspended: false, tapEnabled: true, mappingInstalled: false)
                   && !TapEngine.shouldAutoReinstall(suspended: false, tapEnabled: true, mappingInstalled: true)
                   && !TapEngine.shouldAutoReinstall(suspended: false, tapEnabled: false, mappingInstalled: false),
                   "TapEngine 自动重装判据：暂停/在位/无 tap 一律豁免")
        }

        // M6-1. EnvironmentCheck API 健全性：只断言可调用不崩、返回结构完整，
        //       不断言具体授权状态（取决于运行环境）。
        do {
            func stateTag(_ s: EnvCheckState) -> String {
                switch s {
                case .granted: return "granted"
                case .denied: return "denied"
                case .unknown: return "unknown"
                }
            }
            let ax = EnvironmentCheck.accessibility()
            expect(ax.guideURL?.scheme == "x-apple.systempreferences",
                   "EnvCheck 辅助功能可调用+设置面板URL", stateTag(ax.state))
            let im = EnvironmentCheck.inputMonitoring()
            expect(im.guideURL?.scheme == "x-apple.systempreferences",
                   "EnvCheck 输入监控可调用+设置面板URL", stateTag(im.state))
            let bh = EnvironmentCheck.blackHole()
            expect(bh.guideURL?.host == "existential.audio",
                   "EnvCheck BlackHole 可调用+官方下载URL", stateTag(bh.state))
            let rc = EnvironmentCheck.remoteConnected()
            expect((rc.state == .granted || rc.state == .denied)
                   && rc.guideURL?.scheme == "x-apple.systempreferences",
                   "EnvCheck 遥控器枚举可调用+蓝牙面板URL", stateTag(rc.state))

            expect(!PermissionGate.needsOnboarding(
                hasCompletedOnboarding: true, bluetooth: .allowedAlways,
                accessibility: .granted, inputMonitoring: .granted),
                "启动权限门槛：向导完成且三项授权齐全 → 不弹")
            expect(PermissionGate.needsOnboarding(
                hasCompletedOnboarding: true, bluetooth: .denied,
                accessibility: .granted, inputMonitoring: .granted),
                "启动权限门槛：蓝牙撤权 → 重弹向导")
            expect(PermissionGate.needsOnboarding(
                hasCompletedOnboarding: true, bluetooth: .allowedAlways,
                accessibility: .denied, inputMonitoring: .granted),
                "启动权限门槛：辅助功能撤权 → 重弹向导")
            expect(PermissionGate.needsOnboarding(
                hasCompletedOnboarding: false, bluetooth: .allowedAlways,
                accessibility: .granted, inputMonitoring: .granted),
                "启动权限门槛：首次启动 → 弹向导")
            expect(PermissionGate.shouldUseReauth(
                hasCompletedOnboarding: true, bluetooth: .allowedAlways,
                lostCorePermissions: ["辅助功能"]),
                "启动权限路由：仅核心权限撤销 → 精简重授权")
            expect(!PermissionGate.shouldUseReauth(
                hasCompletedOnboarding: true, bluetooth: .denied,
                lostCorePermissions: ["辅助功能"]),
                "启动权限路由：蓝牙与核心权限同时失效 → 完整向导")
        }

        // 稳定性-1. HealthMonitor.computeOverall 四源汇聚纯逻辑
        do {
            var s = HealthSources(keysEnabled: true, bleConnected: true, tapAlive: true,
                                  mappingInstalled: true, accessibilityGranted: true,
                                  inputMonitoringGranted: true)
            expect(HealthMonitor.computeOverall(s) == .healthy, "健康态：四源全好 → healthy")
            s.bleConnected = false
            if case .degraded(let why) = HealthMonitor.computeOverall(s) {
                expect(why.count == 1 && why[0].contains("蓝牙"), "健康态：BLE 断开 → degraded(蓝牙)", "\(why)")
            } else { expect(false, "健康态：BLE 断开 → degraded") }
            s.tapAlive = false
            if case .broken(let why) = HealthMonitor.computeOverall(s) {
                expect(why.contains(where: { $0.contains("CGEventTap") }), "健康态：tap 失效 → broken", "\(why)")
            } else { expect(false, "健康态：tap 失效 → broken") }
            s = HealthSources(keysEnabled: false, bleConnected: true, tapAlive: false,
                              mappingInstalled: false, accessibilityGranted: true,
                              inputMonitoringGranted: true)
            expect(HealthMonitor.computeOverall(s) == .healthy, "健康态：未启用按键模式时 tap/映射不参与判定")
            s.accessibilityGranted = false
            if case .broken = HealthMonitor.computeOverall(s) {
                expect(true, "健康态：辅助功能撤权 → broken")
            } else { expect(false, "健康态：辅助功能撤权 → broken") }
            s = HealthSources(keysEnabled: true, bleConnected: true, tapAlive: true,
                              mappingInstalled: false, accessibilityGranted: true,
                              inputMonitoringGranted: true)
            if case .degraded(let why) = HealthMonitor.computeOverall(s) {
                expect(why.contains(where: { $0.contains("中转映射") }), "健康态：映射缺失 → degraded(映射)", "\(why)")
            } else { expect(false, "健康态：映射缺失 → degraded") }
        }

        // 稳定性-2. 单实例锁：路径生成 + flock 独占互斥（同进程二次 open 也拿不到）
        do {
            expect(HealthMonitor.lockFilePath().hasSuffix("OpenXiaomiRemote/miremote.lock"),
                   "锁文件路径生成", HealthMonitor.lockFilePath())
            let tmp = NSTemporaryDirectory() + "miremote-selftest-\(getpid()).lock"
            defer { unlink(tmp) }
            let fd1 = HealthMonitor.tryLock(path: tmp)
            expect(fd1 != nil, "首次加锁成功")
            expect(HealthMonitor.tryLock(path: tmp) == nil, "锁被持有时二次加锁失败（独占非阻塞）")
            if let fd1 { flock(fd1, LOCK_UN); close(fd1) }
            let fd2 = HealthMonitor.tryLock(path: tmp)
            expect(fd2 != nil, "释放后可重新加锁")
            if let fd2 { flock(fd2, LOCK_UN); close(fd2) }
        }

        // 稳定性-3. --login-item 参数解析三态 + 非法值
        do {
            expect(LoginItemCommand(rawValue: "on") == .on
                   && LoginItemCommand(rawValue: "off") == .off
                   && LoginItemCommand(rawValue: "status") == .status, "--login-item 三态解析")
            expect(LoginItemCommand(rawValue: "enable") == nil
                   && LoginItemCommand(rawValue: "") == nil, "--login-item 非法值拒绝")
        }

        // 稳定性-4. RepairReport 结构与文案纯逻辑（needsUser/exitCode/lines）
        do {
            let allOK = RepairReport(items: [
                RepairItem(name: "甲", status: .ok, message: "已就绪", guideURL: nil),
                RepairItem(name: "乙", status: .repaired, message: "已清理", guideURL: nil),
                RepairItem(name: "丙", status: .info, message: "仅提示", guideURL: nil),
            ])
            expect(!allOK.needsUser && allOK.exitCode == 0, "RepairReport 全好/已修/提示 → 退出码 0")
            let bad = RepairReport(items: [
                RepairItem(name: "权限", status: .needsUser, message: "去系统设置勾选",
                           guideURL: URL(string: "x-apple.systempreferences:com.apple.preference.security")),
            ])
            expect(bad.needsUser && bad.exitCode == 1, "RepairReport 有需处理项 → 退出码 1")
            let lines = bad.lines()
            expect(lines.count == 1 && lines[0].contains("[需处理]") && lines[0].contains("权限")
                   && lines[0].contains("去系统设置勾选") && lines[0].contains("x-apple.systempreferences"),
                   "RepairReport 文案含标记/名称/指引/URL", lines.first ?? "")
            expect(allOK.lines().allSatisfy { !$0.contains("http") },
                   "非需处理项不拼接 guideURL")
        }
        // M5-1. ConfigStore 写回往返（临时文件；pretty/sortedKeys 编码稳定）
        do {
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("miremote-selftest-\(ProcessInfo.processInfo.processIdentifier).json")
            defer { try? FileManager.default.removeItem(at: tmp) }
            var cfg = MappingConfig()
            cfg.settings.holdMs = 420
            cfg.settings.doubleMs = 250
            cfg.profiles["global"] = [
                "ok": KeyBinding(tap: .keyStroke(key: "return", mods: ["right_option"]),
                                 hold: .layerMomentary(1),
                                 gesture: ["up": .system("mission_control")],
                                 layers: ["2": .keyStroke(key: "1", mods: [])]),
            ]
            cfg.profiles["com.example.app"] = ["tv": KeyBinding(tap: .shell("true"))]
            expect(ConfigStore.save(cfg, to: tmp), "ConfigStore 写入成功")
            let back = ConfigStore.load(from: tmp)
            expect(back?.settings.holdMs == 420 && back?.settings.doubleMs == 250
                   && back?.profiles["global"]?["ok"]?.tap == .keyStroke(key: "return", mods: ["right_option"])
                   && back?.profiles["global"]?["ok"]?.layers?["2"] == .keyStroke(key: "1", mods: [])
                   && back?.profiles["com.example.app"]?["tv"]?.tap == .shell("true"),
                   "ConfigStore 写回往返")
            // 损坏文件 → load 返回 nil（UI 体检页「恢复默认配置」路径）
            try? Data("not json".utf8).write(to: tmp)
            expect(ConfigStore.load(from: tmp) == nil, "ConfigStore 损坏文件返回 nil")
        }

        // M5-2. Action 人类可读摘要（ActionPicker 关闭态 / 预设预览共用的纯函数）
        expect(ActionSummary.selfCheck(), "ActionSummary 摘要渲染")

        // M5-3. RemoteDiagram 几何命中测试（13 键 + 空白区）
        expect(RemoteDiagramGeometry.selfCheck(), "RemoteDiagram 命中测试")

        // M5-4. 键展示元数据齐备（13 键中文名/usage/徽标）
        expect(KeyDisplay.selfCheck(), "KeyDisplay 13 键元数据齐备")

        // 电量特征解析：实机 GATT 0x2A19 当前上报 0x61（97%）。
        expect(ATVVBridge.parseBatteryLevel(Data([0x61])) == 97, "Battery Level 0x61 → 97%")
        expect(ATVVBridge.parseBatteryLevel(Data([0xFF])) == 100, "Battery Level 坏值钳到 100%")
        expect(ATVVBridge.parseBatteryLevel(Data()) == nil, "Battery Level 空包忽略")

        // ===== M5 v2：浮层体系 / uiCapture 路由 / 默认配置 v2 =====

        // v2-1. uiCapture 路由纯逻辑：捕获态事件全量转交浮层、方向键分流吞给引擎、关闭恢复。
        expect(MappingEngine.uiCaptureSelfCheck(), "MappingEngine uiCapture 路由自测")

        // v2-2. Action.overlay JSON 往返 + 未知浮层名不影响解码（名字是自由字符串）。
        do {
            let a = Action.overlay("window_picker")
            let back = try JSONDecoder().decode(Action.self, from: JSONEncoder().encode(a))
            expect(back == a, "Action.overlay JSON 往返")
            let parsed = try JSONDecoder().decode(
                Action.self, from: Data(#"{"type":"overlay","value":"system_menu"}"#.utf8))
            expect(parsed == .overlay("system_menu"), "overlay JSON 字面量解析")
        } catch { expect(false, "Action.overlay JSON", "\(error)") }

        // v2-3. show_desktop 走 Mission Control 系统入口，不依赖用户 Fn/F11 快捷键偏好。
        expect(WorkspaceActions.shortcuts[.showDesktop] == nil,
               "show_desktop 使用直接系统入口而非易失效的 Fn+F11")
        TransientSystemUI.markMissionControlEntered(nowNs: 100)
        expect(TransientSystemUI.isMissionControlActive(nowNs: 101),
               "Mission Control 进入后方向捕获态有效")
        expect(TransientSystemUI.consumeMissionControlExit(nowNs: 101),
               "Mission Control 进入后退出令牌可消费")
        expect(!TransientSystemUI.consumeMissionControlExit(nowNs: 102),
               "Mission Control 退出令牌只消费一次")
        TransientSystemUI.markMissionControlEntered(nowNs: 100)
        expect(!TransientSystemUI.consumeMissionControlExit(nowNs: 21_000_000_000),
               "Mission Control 退出令牌超时自动作废")

        // v2-4. 浮层数据模型：系统功能菜单目录 + 网格移动纯逻辑。
        expect(SystemMenuCatalog.selfCheck(), "系统功能菜单目录/网格移动自测")
        expect(WindowPickerFlow.nextAfterMenu(currentAppOnly: false) == true
               && WindowPickerFlow.nextAfterMenu(currentAppOnly: true) == nil,
               "窗口选择器菜单键：全局 → 当前 App → 关闭")
        expect(WindowSwitcher.globalListOptions.rawValue == CGWindowListOption.excludeDesktopElements.rawValue
               && !WindowSwitcher.globalListOptions.contains(.optionOnScreenOnly)
               && WindowSwitcher.visibleListOptions.contains(.optionOnScreenOnly),
               "窗口选择器全局范围使用 optionAll 跨桌面")

        // v2-5. 默认配置 v2 结构断言（DESIGN §3.1b 心智模型）。
        do {
            let cfg = defaultConfig()
            let g = cfg.profiles["global"]
            expect(g?["home"]?.tap == .system("mission_control")
                   && g?["home"]?.hold == .overlay("tutorial")
                   && g?["home"]?.double == nil,
                   "默认配置 v10：Home=调度中心/教程浮层，无双击等待")
            expect(g?["menu"]?.tap == .overlay("window_picker")
                   && g?["menu"]?.hold == .overlay("system_menu"),
                   "默认配置 v2：菜单=窗口选择器/系统功能菜单")
            expect(g?["tv"]?.tap == .overlay("system_menu")
                   && g?["tv"]?.hold == .overlay("app_wheel")
                   && g?["tv"]?.double == nil,
                   "默认配置 v10：TV=系统功能菜单/App 轮盘，双击不定义")
            expect(g?["tv"]?.layers?["2"] == nil,
                   "默认配置 v2：TV 层2 留空保证再按退出")
            // 零同按原则（DESIGN §3.1b）：整份默认配置不含 OK+方向手势与瞬时层入口。
            do {
                var combo: String? = nil
                outer: for (profile, keys) in cfg.profiles {
                    for (key, b) in keys {
                        if let gestures = b.gesture, !gestures.isEmpty { combo = "\(profile).\(key).gesture"; break outer }
                        for slot in [b.tap, b.hold, b.double] {
                            if case .layerMomentary = slot { combo = "\(profile).\(key) momentary"; break outer }
                        }
                    }
                }
                expect(combo == nil, "默认配置零同按组合（无手势/无瞬时层入口）", combo ?? "")
            }
            let baseNavigationOverride = cfg.profiles.first { profile, keys in
                guard profile != "global" else { return false }
                return ["home", "menu"].contains { key in
                    guard let b = keys[key] else { return false }
                    return b.tap != nil || b.hold != nil || b.double != nil
                }
            }
            expect(baseNavigationOverride == nil,
                   "支持 App 默认不覆盖 Home/菜单基础语义",
                   baseNavigationOverride?.key ?? "")
            expect(cfg.profiles["com.openai.codex"]?["home"]?.layers?["2"] == .focusInput
                   && cfg.profiles["com.colliderli.iina"]?["menu"]?.layers?["2"]
                        == .keyStroke(key: "s", mods: ["left_ctrl", "left_shift"]),
                   "App 专属 Home/菜单动作改放控制模式")
            expect(g?["volUp"]?.tap == .system("volume_up")
                   && g?["volDown"]?.tap == .system("volume_down"),
                   "默认配置 v2：音量±=系统音量")
            expect(g?["volUp"]?.layers?["2"] == .tabJump(dir: 1, index: nil)
                   && g?["volDown"]?.layers?["2"] == .tabJump(dir: -1, index: nil),
                   "默认配置 v2：控制模式内 ±=切 Agent")
            expect(g?["ok"]?.layers?["2"] == .keyStroke(key: "return", mods: [])
                   && g?["back"]?.layers?["2"] == .keyStroke(key: "escape", mods: [])
                   && g?["menu"]?.layers?["2"] == .keyStroke(key: "tab", mods: ["left_shift"]),
                   "默认配置 v2：控制模式 OK=Enter/返回=Esc/菜单=Shift+Tab")
            // 控制模式 HUD 数据源：默认配置能产出非空键位表，末行=退出提示。
            let rows = OverlayCenter.controlModeRows(config: cfg, profile: "global")
            expect(rows.count >= 5 && rows.last?.1 == "退出控制模式",
                   "控制模式 HUD 键位表数据源")

            // 飞书不覆盖 TV base 槽，且该 App 有自己的层2 键位。
            let larkRows = OverlayCenter.controlModeRows(config: cfg, profile: "com.electron.lark")
            expect(cfg.profiles["com.electron.lark"]?["tv"]?.tap == nil
                   && cfg.profiles["global"]?["tv"]?.tap == .overlay("system_menu")
                   && larkRows.contains { $0.1.contains("⌥") && $0.1.contains("⇧") },
                   "飞书不覆盖 TV base 槽，且 HUD 列出飞书静音")

            // profile 切换提示条：飞书列 OK，未覆盖基础态的 App 不打扰。
            // 端到端：默认配置下切到飞书，按一次 OK 必须真的发出 ⌘Return（用户实际场景）。
            expect(MappingEngine.baseOverrideSelfCheck(), "飞书 OK 短按端到端产出 ⌘Return")

            let larkHints = HintBarCatalog.hints(forBaseProfile: "com.electron.lark", config: cfg)
            expect(larkHints.count == 1 && larkHints[0].keys == [.ok]
                   && larkHints[0].text.contains("⌘")
                   && HintBarCatalog.hints(forBaseProfile: "us.zoom.xos", config: cfg).isEmpty,
                   "profile 切换提示条：飞书提示 OK=⌘Return，Zoom 无基础覆盖不提示")
        }

        // v2-6. v3→当前版本迁移：心智模型 v2 + Home 单按调度中心。
        do {
            var old = MappingConfig()
            old.version = 3
            old.voiceProfiles = ["global": VoiceTriggerRule()]
            old.profiles["global"] = [
                "home": KeyBinding(tap: .system("launchpad")),
                "menu": KeyBinding(tap: .layerToggle(3)),
                "tv": KeyBinding(tap: .openApp("com.apple.systempreferences"),
                                 hold: .layerMomentary(1),
                                 double: .layerToggle(2),
                                 layers: ["2": .keyStroke(key: "1", mods: [])]),
                "volUp": KeyBinding(tap: .system("volume_up"),
                                    layers: ["2": .keyStroke(key: "2", mods: [])]),
                "volDown": KeyBinding(tap: .system("volume_down"),
                                      layers: ["2": .keyStroke(key: "3", mods: [])]),
                "ok": KeyBinding(tap: .keyStroke(key: "return", mods: [])),
            ]
            old.profiles["com.mitchellh.ghostty"] = [
                "tv": KeyBinding(tap: .keyStroke(key: "return", mods: ["left_cmd", "left_shift"]),
                                 double: .layerToggle(2)),
            ]
            let cfg = migrateConfigIfNeeded(old)
            let g = cfg.profiles["global"]
            expect(cfg.version == MappingConfig.currentVersion
                   && g?["home"]?.tap == .system("mission_control")
                   && g?["home"]?.double == nil
                   && g?["menu"]?.tap == .overlay("window_picker")
                   && g?["tv"]?.tap == .overlay("system_menu")
                   && g?["tv"]?.double == nil
                   && g?["tv"]?.layers?["2"] == nil,
                   "v3→v10 心智模型 v2 + TV 单击系统功能菜单 + Home 调度中心")
            expect(g?["volUp"]?.layers?["2"] == .tabJump(dir: 1, index: nil)
                   && g?["volDown"]?.layers?["2"] == .tabJump(dir: -1, index: nil)
                   && g?["ok"]?.hold == nil
                   && g?["tv"]?.hold == .overlay("app_wheel"),
                   "v3→v4 层2 音量切 Agent + 零同按（不注入 OK 瞬时层）+ TV 长按=轮盘")
            let ghosttyTV = cfg.profiles["com.mitchellh.ghostty"]?["tv"]
            expect(ghosttyTV?.double == nil && ghosttyTV?.tap == nil,
                   "v3→v4 per-app 旧 TV 接线清除")
        }

        // v2-8. v6→v7：已有安装也强制切到 Home 单按调度中心，并消除双击等待。
        do {
            var old = defaultConfig()
            old.version = 6
            old.profiles["global"]?["home"]?.tap = .system("show_desktop")
            old.profiles["global"]?["home"]?.double = .system("mission_control")
            let cfg = migrateConfigIfNeeded(old)
            expect(cfg.version == MappingConfig.currentVersion
                   && cfg.profiles["global"]?["home"]?.tap == .system("mission_control")
                   && cfg.profiles["global"]?["tv"]?.tap == .overlay("system_menu")
                   && cfg.profiles["global"]?["home"]?.double == nil,
                   "v6→v10 Home 调度中心 + TV 单按系统功能菜单且无双击等待")
        }

        // v2-9. v7→v8：飞书 TV 键归还控制模式，静音搬进控制模式菜单；用户改过的不动。
        do {
            let mute = Action.keyStroke(key: "d", mods: ["left_option", "left_shift"])
            var old = defaultConfig()
            old.version = 7
            old.profiles["com.electron.lark"] = ["tv": KeyBinding(tap: mute)]
            let cfg = migrateConfigIfNeeded(old)
            let lark = cfg.profiles["com.electron.lark"]
            expect(cfg.version == MappingConfig.currentVersion
                   && lark?["tv"]?.tap == nil
                   && lark?["menu"]?.layers?["2"] == mute
                   && lark?["ok"]?.tap == .keyStroke(key: "return", mods: ["left_cmd"]),
                   "v7→v8 飞书 TV 归还控制模式、静音搬到控制模式菜单、OK=⌘Enter")

            // 用户把 TV 改成了别的动作 → 迁移不得回收（只认老预设原值）。
            var custom = defaultConfig()
            custom.version = 7
            custom.profiles["com.electron.lark"] = ["tv": KeyBinding(tap: .focusInput)]
            let kept = migrateConfigIfNeeded(custom)
            expect(kept.profiles["com.electron.lark"]?["tv"]?.tap == .focusInput,
                   "v7→v8 用户自改的飞书 TV 绑定不被迁移覆盖")
        }

        // v2-7. v5→v6：只清理内置支持 App 的 Home/菜单基础槽，并搬入层2。
        do {
            var old = MappingConfig()
            old.version = 5
            old.profiles["global"] = defaultConfig().profiles["global"]
            old.profiles["com.openai.codex"] = [
                "home": KeyBinding(tap: .focusInput),
                "menu": KeyBinding(tap: .layerToggle(3)),
            ]
            old.profiles["com.colliderli.iina"] = [
                "menu": KeyBinding(tap: .layerToggle(3),
                                   hold: .keyStroke(key: "s", mods: ["left_ctrl", "left_shift"])),
            ]
            old.profiles["com.example.custom"] = [
                "home": KeyBinding(tap: .system("spotlight")),
            ]
            let cfg = migrateConfigIfNeeded(old)
            expect(cfg.version == MappingConfig.currentVersion
                   && cfg.profiles["com.openai.codex"]?["home"]?.tap == nil
                   && cfg.profiles["com.openai.codex"]?["home"]?.layers?["2"] == .focusInput
                   && cfg.profiles["com.openai.codex"]?["menu"]?.tap == nil,
                   "v5→v6 支持 App 基础导航槽统一")
            expect(cfg.profiles["com.colliderli.iina"]?["menu"]?.hold == nil
                   && cfg.profiles["com.colliderli.iina"]?["menu"]?.layers?["2"]
                        == .keyStroke(key: "s", mods: ["left_ctrl", "left_shift"]),
                   "v5→v6 媒体菜单动作搬入层2")
            expect(cfg.profiles["com.example.custom"]?["home"]?.tap == .system("spotlight"),
                   "v5→v6 用户自建 Profile 不改写")
        }

        // v2-9. 预设不再劫持 v2 系统导航键的 base 槽位。
        do {
            var bad: String? = nil
            for p in Presets.all {
                if p.bindings["home"]?.tap != nil || p.bindings["home"]?.hold != nil
                    || p.bindings["home"]?.double != nil { bad = "\(p.id).home.base"; break }
                if p.bindings["menu"]?.tap != nil { bad = "\(p.id).menu.tap"; break }
                if p.bindings["menu"]?.hold != nil || p.bindings["menu"]?.double != nil {
                    bad = "\(p.id).menu.base"; break
                }
            }
            if bad == nil {
                for p in [Presets.coreGestures, Presets.aiApprovalLayer, Presets.multiAgentBindings]
                        + Presets.workPresets {
                    if p.bindings["tv"]?.tap != nil { bad = "\(p.id).tv.tap"; break }
                    if p.bindings["tv"]?.double != nil { bad = "\(p.id).tv.double"; break }
                    if p.bindings["tv"]?.layers?["2"] != nil { bad = "\(p.id).tv.layers[2]"; break }
                }
            }
            expect(bad == nil, "预设不占用 v2 导航键 base 槽位", bad ?? "")
        }

        // M5-5. 录制键名反查表：常用键可反查、别名不夺位
        expect(KeyNameLookup.canonical[36] == "return"
               && KeyNameLookup.canonical[53] == "escape"
               && KeyNameLookup.canonical[51] == "delete"
               && KeyNameLookup.canonical[126] == "up_arrow",
               "KeyNameLookup 反查表规范名")
        // 修饰键设备位 → 名称
        expect(KeyNameLookup.mods(fromRawFlags: 0x08 | 0x02).sorted() == ["left_cmd", "left_shift"]
               && KeyNameLookup.mods(fromRawFlags: 0x40) == ["right_option"],
               "KeyNameLookup 左右修饰位解析")
        // EV-1. Agent 事件 JSON 行协议解析（合法/未知字段/非法/未知事件）
        do {
            let full = AgentEvent.parse(line:
                #"{"event":"waiting_approval","source":"claude-code","session":"s1","cwd":"/p","message":"批准?","extra":123}"#)
            expect(full == AgentEvent(kind: .waitingApproval, source: "claude-code",
                                      session: "s1", cwd: "/p", message: "批准?"),
                   "AgentEvent 合法行解析（未知字段忽略）")
            expect(AgentEvent.parse(line: #"{"event":"agent_done"}"#)?.kind == .agentDone
                   && AgentEvent.parse(line: #"{"event":"agent_done"}"#)?.session == "",
                   "AgentEvent 缺省字段取空串")
            expect(AgentEvent.parse(line: "not json") == nil, "AgentEvent 非法 JSON 丢弃")
            expect(AgentEvent.parse(line: #"{"event":"reboot"}"#) == nil, "AgentEvent 未知事件丢弃")
        }

        // EV-2. socket 路径生成 + 等待列表状态机（同 session 去重、done 移除）
        do {
            expect(EventListener.socketPath().hasSuffix("/OpenXiaomiRemote/events.sock"),
                   "events.sock 路径生成", EventListener.socketPath())
            let listener = EventListener()
            listener.track(AgentEvent(kind: .waitingApproval, source: "cc", session: "a", cwd: "/1", message: "m1"))
            listener.track(AgentEvent(kind: .agentNeedsInput, source: "cc", session: "b", cwd: "/2", message: "m2"))
            listener.track(AgentEvent(kind: .waitingApproval, source: "cc", session: "a", cwd: "/1", message: "m3"))
            expect(listener.pendingApprovals.count == 2
                   && listener.pendingApprovals.first { $0.session == "a" }?.message == "m3",
                   "pendingApprovals 同 session 去重更新")
            listener.track(AgentEvent(kind: .agentDone, source: "cc", session: "a", cwd: "/1", message: ""))
            expect(listener.pendingApprovals.map(\.session) == ["b"], "agent_done 移除对应 session")
        }

        // EV-3. Claude hooks 注入合并：幂等 + 保留用户已有条目 + 卸载还原（临时目录实测文件操作）
        do {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("miremote-hooks-test-\(ProcessInfo.processInfo.processIdentifier)")
            defer { try? FileManager.default.removeItem(at: dir) }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let settings = dir.appendingPathComponent("settings.json")
            let script = dir.appendingPathComponent("miremote-notify.sh")
            let original = """
            {"model":"opus","hooks":{"Notification":[{"matcher":"*","hooks":[{"type":"command","command":"other-tool.sh"}]}],\
            "Stop":[{"hooks":[{"type":"command","command":"other-tool.sh stop"}]}]}}
            """
            try? Data(original.utf8).write(to: settings)

            expect(ClaudeHooks.install(settings: settings, script: script).code == 0, "hooks install 成功")
            expect(FileManager.default.isExecutableFile(atPath: script.path), "发信脚本已写入且可执行")
            expect(FileManager.default.fileExists(atPath: settings.appendingPathExtension("miremote-bak").path),
                   "安装前已备份 settings.json")
            let read = { () -> [String: Any] in
                (try? JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any]) ?? [:]
            }
            let afterInstall = read()
            expect(ClaudeHooks.installed(settings: settings), "install 后 status=已安装")
            let notif = (afterInstall["hooks"] as? [String: Any])?["Notification"] as? [[String: Any]] ?? []
            expect(notif.count == 3 && notif.contains { $0["matcher"] as? String == "permission_prompt" }
                   && notif.contains { $0["matcher"] as? String == "agent_needs_input" }
                   && notif.contains { $0["matcher"] as? String == "*" },
                   "注入 permission_prompt/agent_needs_input 且保留用户已有条目", "\(notif.count)")
            _ = ClaudeHooks.install(settings: settings, script: script)
            expect(NSDictionary(dictionary: read()).isEqual(to: afterInstall), "再次 install 幂等（内容不变）")

            expect(ClaudeHooks.uninstall(settings: settings, script: script).code == 0, "hooks uninstall 成功")
            let afterUninstall = read()
            let origObj = (try? JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any]) ?? [:]
            expect(NSDictionary(dictionary: afterUninstall).isEqual(to: origObj),
                   "uninstall 只删自己的条目，还原为原始配置")
            expect(!FileManager.default.fileExists(atPath: script.path), "uninstall 移除发信脚本")
            expect(!ClaudeHooks.installed(settings: settings), "uninstall 后 status=未安装")
        }

        // ===== 体验修复批次（persona 报告 N-29/P2/P4/P6/P7）=====

        // FX-1. doubleMs 收敛（P7）：默认配置里存在双击绑定的键（Zoom TV），故 doubleMs 必须 >0。
        do {
            let cfg = defaultConfig()
            let hasDouble = cfg.profiles.values.contains { profile in
                profile.values.contains { $0.double != nil }
            }
            expect(hasDouble, "默认配置存在双击绑定（Zoom TV）")
            expect(cfg.settings.doubleMs == 250 && MappingConfig.Settings().doubleMs == 250,
                   "doubleMs 默认 250（有双击绑定时窗口必须 >0）", "\(cfg.settings.doubleMs)")
        }

        // FX-2. 鼠标模式入口（P4）：默认配置电源长按 = mouse_mode。
        expect(defaultConfig().profiles["global"]?["power"]?.hold == .mouseMode,
               "默认配置：电源长按=鼠标模式入口")

        // FX-3. MRU 回切纯逻辑（P6）：压栈去重/截断 + 回切目标挑选。
        do {
            var s: [String] = []
            s = KeyMapperApp.mruPush(s, "a")
            s = KeyMapperApp.mruPush(s, "b")
            s = KeyMapperApp.mruPush(s, "c")
            expect(s == ["c", "b", "a"], "MRU 压栈最新在前", "\(s)")
            s = KeyMapperApp.mruPush(s, "b")
            expect(s == ["b", "c", "a"], "MRU 重复项上浮去重", "\(s)")
            s = KeyMapperApp.mruPush(s, "d")
            expect(s == ["d", "b", "c", "a"], "MRU 容量 5 内不截断", "\(s)")
            s = KeyMapperApp.mruPush(s, "e"); s = KeyMapperApp.mruPush(s, "f")
            expect(s == ["f", "e", "d", "b", "c"], "MRU 容量截断到 5", "\(s)")
            expect(KeyMapperApp.mruBackTarget(s, current: "f") == "e", "MRU 回切=第一个非当前项")
            expect(KeyMapperApp.mruBackTarget(["d"], current: "d") == nil, "MRU 只有当前项时无目标")
            expect(KeyMapperApp.mruBackTarget([], current: nil) == nil, "MRU 空栈无目标")
        }

        // FX-4. app_mru_back 是合法的 system 动作 JSON（可绑定）。
        do {
            let parsed = try? JSONDecoder().decode(
                Action.self, from: Data(#"{"type":"system","value":"app_mru_back"}"#.utf8))
            expect(parsed == .system("app_mru_back"), "system(app_mru_back) JSON 可解析绑定")
        }

        // FX-5. vibe 对齐抽查：ChatGPT 桌面预设入库、飞书静音键改官方值、
        // 零同按原则下预设不占 TV hold（长按让位全局 App 轮盘）、不含 OK 手势。
        do {
            expect(Presets.workPresets.contains { $0.id == "ai_chatgpt_desktop" }
                   && Presets.chatGPT.bundleID == "com.openai.chat"
                   && Presets.chatGPT.bindings["menu"]?.layers?["2"] == .keyStroke(key: "k", mods: ["left_cmd"]),
                   "ChatGPT 桌面预设（控制模式菜单=Cmd+K）")
            expect(Presets.feishu.bundleID == "com.electron.lark"
                   && Presets.feishu.bindings["menu"]?.layers?["2"]
                       == .keyStroke(key: "d", mods: ["left_option", "left_shift"])
                   && Presets.feishu.bindings["tv"] == nil
                   && Presets.feishu.bindings["ok"]?.tap == .keyStroke(key: "return", mods: ["left_cmd"]),
                   "飞书：OK=⌘Enter 发送、静音进控制模式菜单、TV 归还控制模式")
            expect(Presets.weChat.bindings["menu"]?.layers?["2"] != nil
                   && Presets.weChat.bindings["menu"]?.tap == nil,
                   "微信控制模式菜单=文件传输助手宏且不占菜单 base 槽")
            var combo: String? = nil
            outer: for p in Presets.layerPresets + Presets.workPresets {
                for (key, b) in p.bindings {
                    if let g = b.gesture, !g.isEmpty { combo = "\(p.id).\(key).gesture"; break outer }
                    if key == "tv", b.hold != nil { combo = "\(p.id).tv.hold"; break outer }
                }
            }
            expect(combo == nil, "工作/层预设零同按：无手势、TV hold 让位轮盘", combo ?? "")
        }

        // CZ-1. Settings 新增覆盖项向后兼容：旧 JSON（无新字段）照常解码为 nil/默认。
        do {
            let old = #"{"holdMs":350,"doubleMs":250}"#
            let s = try? JSONDecoder().decode(MappingConfig.Settings.self, from: Data(old.utf8))
            expect(s != nil && s?.remoteVendorID == nil && s?.remoteProductID == nil
                   && s?.voiceOutputDevice == nil && s?.terminalApps == nil,
                   "旧 settings JSON 解码兼容（新字段全 nil）")
            let new = #"{"holdMs":350,"doubleMs":250,"remoteVendorID":4660,"remoteProductID":43981,"voiceOutputDevice":"Loopback Audio","terminalApps":["com.example.term"]}"#
            let s2 = try? JSONDecoder().decode(MappingConfig.Settings.self, from: Data(new.utf8))
            expect(s2?.remoteVendorID == 0x1234 && s2?.remoteProductID == 0xABCD
                   && s2?.voiceOutputDevice == "Loopback Audio"
                   && s2?.terminalApps == ["com.example.term"],
                   "新 settings 字段解码")
        }

        // CZ-2. 遥控器 VID/PID 注入贯通：hidutil matching 串与 VID/PID 同步生成，
        // 默认值与历史硬编码字面量逐字节一致。
        do {
            expect(RemoteIdentity.hidutilMatching(vendorID: 0x2717, productID: 0x32B8)
                   == #"{"VendorID":0x2717,"ProductID":0x32B8}"#,
                   "hidutil matching 默认串与旧硬编码一致")
            RemoteIdentity.configure(vendorID: 0x1234, productID: 0xABCD)
            expect(RemoteIdentity.vendorID == 0x1234
                   && RemoteIdentity.hidutilMatching == #"{"VendorID":0x1234,"ProductID":0xABCD}"#,
                   "配置注入的 VID/PID 贯通到 matching 串")
            RemoteIdentity.configure(vendorID: nil, productID: nil)
            expect(RemoteIdentity.vendorID == 0x2717 && RemoteIdentity.productID == 0x32B8,
                   "VID/PID 配置缺省回落内置默认")
        }

        // CZ-3. 终端白名单可追加：配置项与内置列表合并，互不覆盖。
        do {
            FocusInput.extraTerminalBundles = ["com.example.myterm"]
            expect(FocusInput.isTerminalApp("com.example.myterm")
                   && FocusInput.isTerminalApp("com.apple.Terminal")
                   && !FocusInput.isTerminalApp("com.google.Chrome"),
                   "终端白名单配置追加生效且内置列表保留")
            FocusInput.extraTerminalBundles = []
        }

        // CZ-4. 语音触发三级合并：CLI 覆盖 配置(voiceProfiles.global) 覆盖 内置默认。
        do {
            let d = AppServices.startupVoiceTriggerConfig(globalRule: nil, cliKey: nil, cliMode: nil, cliIME: nil)
            expect(d == VoiceTriggerConfig(), "无配置无 CLI = 内置默认（右Option/hold/豆包）")
            let rule = VoiceTriggerRule(keyName: "fn", mode: "tap", imeBundlePrefix: "com.example.ime")
            let c = AppServices.startupVoiceTriggerConfig(globalRule: rule, cliKey: nil, cliMode: nil, cliIME: nil)
            expect(c.keyName == "fn" && c.mode == .tap && c.imeBundlePrefix == "com.example.ime",
                   "配置 global 规则覆盖内置默认")
            let cli = AppServices.startupVoiceTriggerConfig(
                globalRule: rule, cliKey: "f13", cliMode: "double", cliIME: .some(nil))
            expect(cli.keyName == "f13" && cli.mode == .double && cli.imeBundlePrefix == nil,
                   "CLI 三件套覆盖配置（--ime none → 不切输入法）")
            let bad = AppServices.startupVoiceTriggerConfig(
                globalRule: rule, cliKey: "no_such_key", cliMode: "no_such_mode", cliIME: nil)
            expect(bad.keyName == "fn" && bad.mode == .tap, "CLI 坏值安全回落配置值")
        }

        // CZ-5. 独立 ASR（PCM 编码 + HTTP/OpenAI 协议解析 + 失败自动降级 Apple 离线 + 短音频防误触）
        do {
            let pcm = StandaloneSpeechSink.pcmData(from: [0x0102, -1])
            expect(pcm == Data([0x02, 0x01, 0xFF, 0xFF]), "PCM 16-bit 小端序编码正确")

            func httpText(_ json: String) -> String? {
                if case .text(let t) = StandaloneSpeechEngine.parseHTTPResponse(Data(json.utf8)) { return t }
                return nil
            }
            func isHTTPEmpty(_ json: String) -> Bool {
                if case .emptyTranscript = StandaloneSpeechEngine.parseHTTPResponse(Data(json.utf8)) { return true }
                return false
            }
            func isHTTPInvalid(_ json: String) -> Bool {
                if case .invalid = StandaloneSpeechEngine.parseHTTPResponse(Data(json.utf8)) { return true }
                return false
            }
            expect(httpText(#"{"ok":true,"text":"  你好世界  "}"#) == "你好世界",
                   "HTTP ASR 正常响应解析")
            expect(httpText(#"{"text":"  OpenAI 兼容响应  "}"#) == "OpenAI 兼容响应",
                   "OpenAI 兼容 ASR 响应解析")
            expect(isHTTPInvalid(#"{"ok":false,"text":"ignored"}"#),
                   "HTTP ASR ok=false 触发降级")
            expect(isHTTPEmpty(#"{"ok":true,"text":"   "}"#),
                   "HTTP ASR 200 空文本判为 emptyTranscript（不降级 Apple）")
            expect(isHTTPEmpty(#"{"text":""}"#),
                   "HTTP ASR 200 ok 缺省 + 空文本判为 emptyTranscript")
            expect(isHTTPInvalid("not json"),
                   "HTTP ASR 非法 JSON 触发降级")

            nonisolated(unsafe) var fallbackCalled = false
            nonisolated(unsafe) var gotResult: StandaloneASRResult?
            StandaloneSpeechEngine.transcribeWithFallback(
                pcmData: Data([0, 0, 1, 0]),
                primary: { _, done in done(.failure(StandaloneASRError.httpASRFailed("timeout"))) },
                onFallback: { fallbackCalled = true },
                fallback: { _, done in
                    done(.success(StandaloneASRResult(text: "离线识别结果", engine: .appleOffline, latencyMs: 42)))
                },
                completion: { res in
                    if case .success(let r) = res { gotResult = r }
                }
            )
            expect(fallbackCalled && gotResult?.engine == .appleOffline && gotResult?.text == "离线识别结果",
                   "HTTP ASR 失败时自动无感降级到 Apple 离线识别")

            // ASR 兜底报错优化：HTTP 200 空文本 / 空音频直接报错，不触发 Apple 离线兜底。
            for (caseName, noFallbackError): (String, StandaloneASRError) in [
                ("HTTP 200 空文本", .emptyTranscript), ("空音频", .emptyAudio)
            ] {
                nonisolated(unsafe) var unexpectedFallback = false
                nonisolated(unsafe) var finalError: Error?
                StandaloneSpeechEngine.transcribeWithFallback(
                    pcmData: Data([0, 0, 1, 0]),
                    primary: { _, done in done(.failure(noFallbackError)) },
                    onFallback: { unexpectedFallback = true },
                    fallback: { _, done in done(.success(StandaloneASRResult(text: "不应走到这里", engine: .appleOffline, latencyMs: 1))) },
                    completion: { res in if case .failure(let err) = res { finalError = err } }
                )
                let sameCase: Bool
                if let e = finalError as? StandaloneASRError {
                    switch (noFallbackError, e) {
                    case (.emptyTranscript, .emptyTranscript), (.emptyAudio, .emptyAudio): sameCase = true
                    default: sameCase = false
                    }
                } else { sameCase = false }
                expect(!unexpectedFallback && sameCase,
                       "\(caseName)直接报错且不触发 Apple 兜底")
            }

            // 主通道超时 + Apple 离线 Siri/听写禁用：最终错误必须同时含主原因与中文「听写」指引。
            nonisolated(unsafe) var fallbackCalled2 = false
            nonisolated(unsafe) var dualError: Error?
            StandaloneSpeechEngine.transcribeWithFallback(
                pcmData: Data([0, 0, 1, 0]),
                primary: { _, done in done(.failure(StandaloneASRError.httpASRFailed("timeout"))) },
                onFallback: { fallbackCalled2 = true },
                fallback: { _, done in done(.failure(StandaloneASRError.offlineUnavailable("Siri/Dictation disabled, not authorized"))) },
                completion: { res in if case .failure(let err) = res { dualError = err } }
            )
            let dualMessage = dualError?.localizedDescription ?? ""
            expect(fallbackCalled2 && dualMessage.contains("timeout") &&
                   dualMessage.contains("听写") && dualMessage.contains("系统设置"),
                   "主失败 + Apple Siri/听写禁用：双层原因 + 中文听写指引", dualMessage)

            let sink = StandaloneSpeechSink(minDurationSeconds: 0.25)
            var discarded = false
            var completedLen = 0
            sink.onDiscardedShort = { _ in discarded = true }
            sink.onCompletedPCM = { data, _, _, _, _ in completedLen = data.count }
            sink.streamStarted(sampleRate: 16000)
            sink.write([Int16](repeating: 100, count: 1000)) // 62.5ms < 250ms
            sink.streamStopped()
            expect(discarded && completedLen == 0, "短于 0.25s 语音作为误触丢弃")

            discarded = false
            sink.streamStarted(sampleRate: 16000)
            sink.write([Int16](repeating: 100, count: 4800)) // 300ms >= 250ms
            sink.streamStopped()
            expect(!discarded && completedLen == 9600, "有效时长语音正常输出 PCM")
        }

        // CZ-6. 语音出口路由（口头前缀识别与剥离）
        do {
            expect(VoiceRouteResolver.parseSpokenPrefix("桌面助手，今天安排") == VoicePrefixResult(target: .desktopAgent, body: "今天安排"),
                   "口头前缀「桌面助手」自动分流到桌面助手并剥离前缀")
            expect(VoiceRouteResolver.parseSpokenPrefix("webhook, 帮我查下状态") == VoicePrefixResult(target: .customWebhook, body: "帮我查下状态"),
                   "口头前缀「webhook」自动分流到自定义 Webhook 并剥离前缀")
            expect(VoiceRouteResolver.parseSpokenPrefix("桌面助手") == nil,
                   "仅口头前缀无正文时不发送")
            expect(VoiceRouteResolver.parseSpokenPrefix("问分身，帮我看下那个 PR") == VoicePrefixResult(target: .twin, body: "帮我看下那个 PR"),
                   "CZ-T1. 口头前缀「问分身，」→ 分身目标并剥离前缀")
            expect(VoiceRouteResolver.parseSpokenPrefix("星期五，同步一下进度") == VoicePrefixResult(target: .friday, body: "同步一下进度"),
                   "CZ-T1. 口头前缀「星期五，」→ Friday 目标并剥离前缀")
            expect(VoiceRouteResolver.parseSpokenPrefix("Friday, status please") == VoicePrefixResult(target: .friday, body: "status please"),
                   "CZ-T1. 英文前缀「Friday,」不区分大小写")
            expect(VoiceRouteResolver.parseSpokenPrefix("问分身") == nil, "CZ-T1. 空正文不路由")
            expect(VoiceTarget.friday.next() == .twin && VoiceTarget.window.next() == .friday && VoiceTarget.friday.previous() == .window,
                   "CZ-T1. 目标轮转 friday → twin → … → window → friday 闭环")
            expect(VoiceTarget.visibleTargets(webhookEnabled: false) == [.friday, .twin, .desktopAgent, .window]
                   && VoiceTarget.visibleTargets(webhookEnabled: true) == VoiceTarget.allCases,
                   "CZ-T1. 自定义 Webhook 未启用时不出现在顶部目标栏")
            expect(VoiceTarget.desktopAgent.stepped(by: 1, within: VoiceTarget.visibleTargets(webhookEnabled: false)) == .window
                   && VoiceTarget.window.stepped(by: 1, within: VoiceTarget.visibleTargets(webhookEnabled: false)) == .friday
                   && VoiceTarget.twin.stepped(by: -1, within: VoiceTarget.visibleTargets(webhookEnabled: false)) == .friday,
                   "CZ-T1. ◀▶ 切目标跳过未启用的自定义 Webhook")
            expect(VoiceTarget.friday.chipName == "Friday" && VoiceTarget.customWebhook.chipName == "Webhook"
                   && VoiceTarget.allCases.allSatisfy { !$0.chipName.isEmpty },
                   "CZ-T1. 顶部目标胶囊为紧凑短标签")
            expect(VoiceLoopSettings.from(settings: nil).defaultTarget == .friday, "CZ-T1. 无配置时默认 Friday 总控")
            expect(TwinBridge.validateThreadId("00000000-0000-4000-8000-000000000001"), "CZ-T1. Friday 纯 UUID 线程 ID 合法")
            expect(TwinBridge.validateThreadId("mcp:00000000-0000-4000-8000-000000000002"), "CZ-T1. 分身 mcp: 前缀线程 ID 合法")
            expect(!TwinBridge.validateThreadId("mcp:123; rm -rf /") && !TwinBridge.validateSSHHost("agent-host && whoami"),
                   "CZ-T1. 拒绝命令注入式线程 ID 与 SSH 主机")
            if let args = try? TwinBridge.buildSendArguments(sshHost: "agent-host", threadId: "00000000-0000-4000-8000-000000000001") {
                expect(args.contains("-o") && args.last?.contains("t3-user-send 00000000-0000-4000-8000-000000000001 - --json") == true,
                       "CZ-T1. SSH 发送命令只经已配置主机 t3-user-send")
            }
            TwinBridge.send(text: "测试不发真消息 $(whoami)", config: TwinConfig(threadId: "00000000-0000-4000-8000-000000000001", sshHost: "agent-host", webURL: ""), dryRun: true) { res in
                expect(res.ok && res.dryRun, "CZ-T1. dryRun 不启动任何进程")
            }
            if let reply = TwinBridge.parseLatestReply(from: Data(#"{"messages":[{"type":"assistant_message","status":"completed","itemId":"a1","text":"收到"}]}"#.utf8), baseline: nil) {
                expect(reply.text == "收到", "CZ-T1. 解析分身最新完成回复")
            }

            expect(VoiceRouteResolver.parseSpokenPrefix("普通输入文本") == VoicePrefixResult(target: nil, body: "普通输入文本"),
                   "普通文本保留当前默认目标")
        }

        // CZ-7. CustomWebhookBridge 参数校验、dryRun 安全投递与回复 JSON 解析
        do {
            expect(CustomWebhookBridge.validateEndpoint("https://api.example.com/v1/agent/message") != nil,
                   "合法 https Webhook URL 通过校验")
            expect(CustomWebhookBridge.validateEndpoint("file:///etc/passwd") == nil,
                   "非 http/https 的 Webhook URL 被严格拒绝")

            let whCfg = CustomWebhookConfig(enabled: true, endpoint: "https://api.example.com/hook", tokenPath: "/unused", timeoutSeconds: 10)
            nonisolated(unsafe) var dryResult: WebhookSendResult?
            CustomWebhookBridge.send(text: "测试 dry-run", config: whCfg, dryRun: true) { res in
                dryResult = res
            }
            expect(dryResult?.ok == true && dryResult?.dryRun == true,
                   "CustomWebhookBridge dryRun 校验通过")

            let disabledCfg = CustomWebhookConfig(enabled: false, endpoint: "https://api.example.com/hook", tokenPath: "/unused", timeoutSeconds: 10)
            nonisolated(unsafe) var disabledResult: WebhookSendResult?
            CustomWebhookBridge.send(text: "测试关闭", config: disabledCfg, dryRun: true) { res in
                disabledResult = res
            }
            expect(disabledResult?.ok == false, "未启用 Webhook 时安全拦截")

            let replyJSON = Data(#"{"reply":"收到，已处理"}"#.utf8)
            expect(CustomWebhookBridge.parseReplyText(from: replyJSON) == "收到，已处理",
                   "CustomWebhookBridge 正确解析回复 JSON")
        }

        // CZ-8. 剪贴板快照保护（隔离 pasteboard 验证写入、changeCount 守卫与恢复）
        MainActor.assumeIsolated {
            let pb = NSPasteboard.withUniqueName()
            pb.clearContents()
            pb.setString("用户原有剪贴板", forType: .string)
            let staged = TextInjector.stageForPaste("语音注入文本", on: pb)
            expect(pb.string(forType: .string) == "语音注入文本", "粘贴前写入识别文本")
            let restored = TextInjector.restoreIfUnchanged(staged.snapshot,
                                                           expectedChangeCount: staged.expectedChangeCount,
                                                           on: pb)
            expect(restored && pb.string(forType: .string) == "用户原有剪贴板",
                   "changeCount 未变时安全恢复原剪贴板")

            let staged2 = TextInjector.stageForPaste("第二次注入", on: pb)
            pb.clearContents()
            pb.setString("用户新复制的内容", forType: .string)
            let skipped = TextInjector.restoreIfUnchanged(staged2.snapshot,
                                                          expectedChangeCount: staged2.expectedChangeCount,
                                                          on: pb)
            expect(!skipped && pb.string(forType: .string) == "用户新复制的内容",
                   "外部改写剪贴板后不覆盖用户新内容")
        }

        // CZ-9. Settings 新字段解码与默认值兼容
        do {
            let s = try? JSONDecoder().decode(
                MappingConfig.Settings.self,
                from: Data(#"{"holdMs":350,"doubleMs":250,"voiceMode":"standalone_asr","globalVoiceHotkey":"option_space","agentVoiceTrigger":"layer2_voice","voiceConfirmBeforeSend":true,"defaultVoiceTarget":"desktopAgent","windowAutoReturn":true}"#.utf8)
            )
            expect(s?.voiceMode == "standalone_asr"
                   && s?.globalVoiceHotkey == "option_space"
                   && s?.agentVoiceTrigger == "layer2_voice"
                   && s?.voiceConfirmBeforeSend == true
                   && s?.defaultVoiceTarget == "desktopAgent"
                   && s?.windowAutoReturn == true,
                   "Settings 新语音配置字段解码正常")

            let defLoop = VoiceLoopSettings.from(settings: nil)
            expect(defLoop.confirmBeforeSend == true
                   && defLoop.defaultTarget == .friday
                   && defLoop.windowAutoReturn == true
                   && defLoop.customWebhook.enabled == false,
                   "缺省配置默认指向 Friday 总控且开启草稿确认，Webhook 默认关闭")
        }

        // CZ-11. 口头前缀高亮与纯遥控器语音闭环状态机全路径
        do {
            expect(VoiceRouteResolver.parseSpokenPrefix("助手，帮我看下日志") == VoicePrefixResult(target: .desktopAgent, body: "帮我看下日志"),
                   "口头前缀「助手」自动切到桌面助手并剥离前缀")
            expect(VoiceRouteResolver.parseSpokenPrefix("webhook，总结一下今天") == VoicePrefixResult(target: .customWebhook, body: "总结一下今天"),
                   "口头前缀「webhook」自动切到自定义 Webhook 并剥离前缀")
            expect(VoiceRouteResolver.parseSpokenPrefix("输入，你好世界") == VoicePrefixResult(target: .window, body: "你好世界"),
                   "口头前缀「输入」自动切到当前窗口并剥离前缀")
            expect(VoiceRouteResolver.parseSpokenPrefix("桌面助手") == nil,
                   "仅口头前缀无正文返回 nil")

            var sm = VoiceLoopMachine()
            expect(sm.phase == .idle && !sm.phase.isCapturingRemoteKeys, "初始 idle 不接管按键")

            sm.beginListening(defaultTarget: .desktopAgent)
            expect(sm.phase == .listening(target: .desktopAgent, hasDraft: false) && sm.phase.isCapturingRemoteKeys,
                   "listening 激活并接管遥控器实体键")

            sm.beginTranscribing(engineHint: "HTTP ASR")
            expect(sm.phase.isCapturingRemoteKeys, "transcribing 保持接管遥控器实体键")

            let eff1 = sm.handleASRResult(rawText: "第一句指令", engine: .httpASR, latencyMs: 120, confirmBeforeSend: true)
            expect(eff1 == .none, "草稿模式识别后停在 draft 不误发")
            if case .draft(let segs, let tgt, _, _, _, _) = sm.phase {
                expect(segs == ["第一句指令"] && tgt == .desktopAgent, "默认高亮桌面助手")
            } else {
                expect(false, "应当进入 draft 态")
            }

            // 追加第二句
            sm.beginListening(defaultTarget: .desktopAgent)
            let eff2 = sm.handleASRResult(rawText: "第二句补充", engine: .httpASR, latencyMs: 110, confirmBeforeSend: true)
            expect(eff2 == .none, "追加识别停留在 draft 不误发")
            if case .draft(let segs, _, _, _, _, _) = sm.phase {
                expect(segs == ["第一句指令", "第二句补充"], "再次语音追加到草稿末尾")
            } else {
                expect(false, "追加后应当仍在 draft 态")
            }

            // 短按返回撤销最后一句
            let backPop = sm.backShortPress()
            expect(backPop == .none, "撤销最后一句不退出浮层")
            if case .draft(let segs, _, _, _, _, _) = sm.phase {
                expect(segs == ["第一句指令"], "短按返回仅撤销最后一句")
            } else {
                expect(false, "撤销一句后应当仍在 draft 态")
            }

            // 左右切换目标：desktopAgent -> customWebhook -> window -> desktopAgent
            sm.switchTarget(delta: 1)
            if case .draft(_, let t1, _, _, _, _) = sm.phase { expect(t1 == .customWebhook, "右键切换到自定义 Webhook") }
            sm.switchTarget(delta: 1)
            if case .draft(_, let t2, _, _, _, _) = sm.phase { expect(t2 == .window, "右键切换到当前窗口") }
            sm.switchTarget(delta: -1)
            if case .draft(_, let t3, _, _, _, _) = sm.phase { expect(t3 == .customWebhook, "左键切回自定义 Webhook") }

            // OK 短按发送
            let sendEff = sm.okShortPress()
            expect(sendEff == .sendToAgent(target: .customWebhook, text: "第一句指令"), "OK 短按触发发送到选中目标")
            expect(sm.phase == .sending(target: .customWebhook, sentText: "第一句指令", elapsedSeconds: 0) && sm.phase.isCapturingRemoteKeys,
                   "进入 sending 等待回复态")

            sm.updateSendingProgress(elapsedSeconds: 12)
            expect(sm.phase == .sending(target: .customWebhook, sentText: "第一句指令", elapsedSeconds: 12), "sending 实时更新秒数")

            sm.handleReplyReceived(text: "## 结论\n**已完成** 处理\n- 第一项")
            if case .reply(let rTarget, let rText, _, let copied) = sm.phase {
                expect(rTarget == .customWebhook && !rText.contains("**") && rText.contains("• 第一项") && !copied,
                       "reply 态轻量清理 Markdown 并保留换行")
            } else {
                expect(false, "应当进入 reply 态")
            }

            let copyEff = sm.okShortPress()
            expect(copyEff == .copyReply("结论\n已完成 处理\n• 第一项"), "reply 态 OK 短按复制回复")
            let webEff = sm.okLongPress()
            expect(webEff == .openWeb(.customWebhook), "reply 态 OK 长按触发 openWeb")

            // 追问沿用同一目标
            sm.beginListening(defaultTarget: .desktopAgent)
            expect(sm.phase == .listening(target: .customWebhook, hasDraft: false), "reply 态按语音追问沿用同一目标")

            let closeEff = sm.backShortPress()
            expect(closeEff == .close && sm.phase == .idle && !sm.phase.isCapturingRemoteKeys,
                   "返回关闭浮层并释放按键接管")
        }

        // CZ-9. 实时 partial 单飞节流、sessionID 防旧包污染、定稿失败保留预览与异步发送收口
        do {
            let sink = StandaloneSpeechSink(minDurationSeconds: 0.25, partialPollInterval: 0)
            let stateLock = NSLock()
            nonisolated(unsafe) var callCount = 0
            nonisolated(unsafe) var pendingCompletions: [@Sendable (Result<StandaloneASRResult, Error>) -> Void] = []
            nonisolated(unsafe) var receivedPartials: [(String, StandaloneASREngineKind)] = []

            sink.onPartialResult = { text, eng in
                stateLock.lock()
                receivedPartials.append((text, eng))
                stateLock.unlock()
            }
            sink.partialRecognizer = { _, _, _, _, completion in
                stateLock.lock()
                callCount += 1
                pendingCompletions.append(completion)
                stateLock.unlock()
            }

            sink.streamStarted(sampleRate: 16000)
            sink.write([Int16](repeating: 120, count: 6400)) // 0.4s < 0.6s
            sink.pollPartialTick()
            expect(callCount == 0, "累计不足 0.6s 不触发 partial")

            sink.write([Int16](repeating: 120, count: 4800)) // 累计 0.7s >= 0.6s
            sink.pollPartialTick()
            expect(callCount == 1, "达到 0.6s 触发首次 partial")

            sink.write([Int16](repeating: 120, count: 6400)) // 再增 0.4s，但上一请求仍在途
            sink.pollPartialTick()
            expect(callCount == 1, "partial 单飞节流：在途时不并发堆积")

            // 结束本轮并开启新一轮，旧会话延迟回包必须被 sessionID 丢弃
            sink.streamStopped()
            sink.streamStarted(sampleRate: 16000)
            let staleCompletion: (@Sendable (Result<StandaloneASRResult, Error>) -> Void)? = {
                stateLock.lock(); defer { stateLock.unlock() }
                return pendingCompletions.isEmpty ? nil : pendingCompletions.removeFirst()
            }()
            staleCompletion?(.success(StandaloneASRResult(text: "旧会话迟到文本", engine: .httpASR, latencyMs: 50)))
            expect(receivedPartials.isEmpty, "sessionID 拦截旧会话迟到 partial 防止污染")

            // 新会话触发 partial 并成功回调
            sink.write([Int16](repeating: 120, count: 11200)) // 0.7s
            sink.pollPartialTick()
            expect(callCount == 2, "新会话达到 0.6s 正常发起 partial")
            let freshCompletion: (@Sendable (Result<StandaloneASRResult, Error>) -> Void)? = {
                stateLock.lock(); defer { stateLock.unlock() }
                return pendingCompletions.isEmpty ? nil : pendingCompletions.removeFirst()
            }()
            freshCompletion?(.success(StandaloneASRResult(text: "实时出字预览", engine: .httpASR, latencyMs: 40)))
            expect(receivedPartials.count == 1 && receivedPartials[0].0 == "实时出字预览",
                   "新会话 partial 正常回调更新 HUD")
            sink.streamStopped()

            // 状态机：定稿失败回退保留预览 + 纯异步 Fire-and-Forget 收口
            var sm = VoiceLoopMachine()
            sm.beginListening(defaultTarget: .customWebhook)
            sm.updatePartialResult(text: "明天上午十点开会", engine: .httpASR)
            expect(sm.partialText == "明天上午十点开会", "listening 态实时保存 partial 预览")
            sm.beginTranscribing(engineHint: "HTTP ASR")
            expect(sm.partialText == "明天上午十点开会", "transcribing 态继续保留预览文本不闪烁清空")
            let failEff = sm.handleASRFailed(errorMessage: "timeout", confirmBeforeSend: true)
            expect(failEff == .none, "定稿失败但有预览时回退草稿不丢字")
            if case .draft(let segs, _, _, _, _, let notice) = sm.phase {
                expect(segs == ["明天上午十点开会"] && notice == "定稿失败，已保留实时预览",
                       "草稿保留非空预览并提示定稿失败")
            } else {
                expect(false, "定稿失败有预览时应当进入 draft 态")
            }
            _ = sm.okShortPress()
            sm.handleAgentSentAsync(target: .customWebhook)
            expect(sm.phase == .toast(message: "已发送给 自定义 Webhook（异步）", isError: false)
                   && !sm.phase.isCapturingRemoteKeys,
                   "异步发送后立即切到确认 toast 并释放按键接管")
        }

        // CZ-10. 静默后台启动判定与 config.json 语音闭环热重载
        do {
            expect(!GUIAppDelegate.shouldShowWindowOnLaunch(
                accessibilityGranted: true, inputMonitoringGranted: true,
                showWindowFlag: false, uiPreview: false),
                   "权限全绿且无 --show-window 时静默驻留菜单栏")
            expect(GUIAppDelegate.shouldShowWindowOnLaunch(
                accessibilityGranted: true, inputMonitoringGranted: false,
                showWindowFlag: false, uiPreview: false),
                   "缺少输入监控权限时自动弹窗引导")
            expect(GUIAppDelegate.shouldShowWindowOnLaunch(
                accessibilityGranted: false, inputMonitoringGranted: true,
                showWindowFlag: false, uiPreview: false),
                   "缺少辅助功能权限时自动弹窗引导")
            expect(GUIAppDelegate.shouldShowWindowOnLaunch(
                accessibilityGranted: true, inputMonitoringGranted: true,
                showWindowFlag: true, uiPreview: false),
                   "显式 --show-window 时拉起设置窗口")

            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("miremote-hotreload-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: tmp) }

            var initialCfg = defaultConfig()
            initialCfg.settings.voiceConfirmBeforeSend = true
            initialCfg.settings.defaultVoiceTarget = "desktopAgent"
            initialCfg.settings.windowAutoReturn = true
            initialCfg.settings.voiceWaitForReply = false
            initialCfg.settings.voiceMode = "standalone_asr"
            initialCfg.settings.asrEndpoint = "http://127.0.0.1:18791/api/asr/transcribe"
            expect(ConfigStore.save(initialCfg, to: tmp), "写入初始临时 config.json")

            var opts = AppServices.Options()
            opts.configPath = tmp.path
            let svc = AppServices(options: opts)
            expect(svc.debugASRSettings.loop.waitForReply == false
                   && svc.debugASRSettings.loop.defaultTarget == .desktopAgent
                   && svc.voiceApp.standaloneASR == true,
                   "初始语音配置加载正确")

            let watcher = ConfigWatcher(url: tmp) { reloaded in
                svc.applyConfig(reloaded)
            }
            var updatedCfg = initialCfg
            updatedCfg.settings.voiceConfirmBeforeSend = false
            updatedCfg.settings.defaultVoiceTarget = "customWebhook"
            updatedCfg.settings.customWebhook = MappingConfig.CustomWebhookSettings(
                enabled: true,
                endpoint: "https://api.example.com/hook",
                tokenPath: "~/.config/open-xiaomi-remote/webhook.token",
                timeoutSeconds: 20.0
            )
            updatedCfg.settings.windowAutoReturn = false
            updatedCfg.settings.voiceWaitForReply = true
            updatedCfg.settings.voiceMode = "legacy_ime"
            updatedCfg.settings.asrEndpoint = "http://127.0.0.1:18792/api/asr/transcribe"
            expect(ConfigStore.save(updatedCfg, to: tmp), "写入变更后的 config.json")

            let reloaded = watcher.checkForChanges()
            let cur = svc.debugASRSettings
            expect(reloaded
                   && cur.loop.confirmBeforeSend == false
                   && cur.loop.defaultTarget == .customWebhook
                   && cur.loop.customWebhook.enabled == true
                   && cur.loop.customWebhook.endpoint == "https://api.example.com/hook"
                   && cur.loop.windowAutoReturn == false
                   && cur.loop.waitForReply == true
                   && cur.asr.endpoint == "http://127.0.0.1:18792/api/asr/transcribe"
                   && svc.voiceApp.standaloneASR == false,
                   "config.json 热重载覆盖全部语音闭环字段，零重启生效")
        }

        // CZ-11. HUD 草稿键盘编辑双向同步与快捷键判定
        do {
            var sm = VoiceLoopMachine()
            sm.beginListening(defaultTarget: .customWebhook)
            _ = sm.handleASRResult(rawText: "原始识别文本", engine: .httpASR, latencyMs: 90, confirmBeforeSend: true)

            // 1) 键盘手改后再按 OK 发送改后文案
            sm.updateDraftText("键盘精修后的文本")
            if case .draft(let segs, _, _, _, _, _) = sm.phase {
                expect(segs == ["键盘精修后的文本"], "updateDraftText 实时同步键盘修改内容")
            } else {
                expect(false, "修改草稿后应当仍在 draft 态")
            }

            // 2) 手改后再次语音追加，拼接在改后文案后面
            sm.beginListening(defaultTarget: .customWebhook)
            _ = sm.handleASRResult(rawText: "追加第二句", engine: .httpASR, latencyMs: 85, confirmBeforeSend: true)
            if case .draft(let segs, _, _, _, _, _) = sm.phase {
                expect(segs == ["键盘精修后的文本", "追加第二句"], "键盘修改后再次语音追加拼接在改后文案之后")
            } else {
                expect(false, "追加后应当仍在 draft 态")
            }

            // 3) 手改清空后禁止空发送并给提示
            sm.updateDraftText("   \n  ")
            let emptySendEff = sm.okShortPress()
            expect(emptySendEff == .none, "草稿全删空或纯空白时不触发空发送")
            if case .draft(_, _, _, _, _, let notice) = sm.phase {
                expect(notice == "草稿为空，请先输入或说话", "空草稿按发送停留在 draft 并给出提示")
            } else {
                expect(false, "空草稿按发送应当留在 draft 态")
            }

            // 4) 补字后恢复可发送改后最新文案
            sm.updateDraftText("最终发送文案")
            let finalEff = sm.okShortPress()
            expect(finalEff == .sendToAgent(target: .customWebhook, text: "最终发送文案"),
                   "补字后按 OK 发送编辑后的最新文本")

            // 5) 快捷键判定：Enter / ⌘Enter 发送 vs Shift+Enter 换行 vs Esc 收起 vs IME 组合态保护
            expect(VoiceLoopMachine.resolveDraftKeyAction(keyCode: 36, modifierFlags: [], hasMarkedText: false) == .send,
                   "Enter 无 Shift 判定为发送")
            expect(VoiceLoopMachine.resolveDraftKeyAction(keyCode: 36, modifierFlags: [.command], hasMarkedText: false) == .send,
                   "⌘Enter 判定为发送")
            expect(VoiceLoopMachine.resolveDraftKeyAction(keyCode: 36, modifierFlags: [.shift], hasMarkedText: false) == .insertNewline,
                   "Shift+Enter 判定为插入换行")
            expect(VoiceLoopMachine.resolveDraftKeyAction(keyCode: 53, modifierFlags: [], hasMarkedText: false) == .cancel,
                   "Esc 判定为取消收起")
            expect(VoiceLoopMachine.resolveDraftKeyAction(keyCode: 36, modifierFlags: [], hasMarkedText: true) == .passThrough,
                   "输入法组合态时 Enter 放行给输入法不误发送")
            expect(VoiceLoopMachine.resolveDraftKeyAction(keyCode: 53, modifierFlags: [], hasMarkedText: true) == .passThrough,
                   "输入法组合态时 Esc 放行给输入法不误关窗")
        }

        // CZ-12. 记住上次发送目标（Sticky Last Voice Target）与跨重启恢复
        do {
            let suiteName = "com.miremote.selftest.sticky.\(UUID().uuidString)"
            let suite = UserDefaults(suiteName: suiteName)!
            defer { suite.removePersistentDomain(forName: suiteName) }

            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("miremote-sticky-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: tmp) }

            var cfg = defaultConfig()
            cfg.settings.defaultVoiceTarget = "desktopAgent"
            expect(ConfigStore.save(cfg, to: tmp), "写入粘性目标测试临时配置")

            var opts = AppServices.Options()
            opts.configPath = tmp.path
            opts.userDefaults = suite
            let svc1 = AppServices(options: opts)
            expect(svc1.resolvedDefaultVoiceTarget() == .desktopAgent, "从未发送过时回退 config.defaultVoiceTarget")

            // 发给 window 后，开启下一轮默认目标为 window
            var sm = VoiceLoopMachine(lastSentTarget: svc1.resolvedDefaultVoiceTarget())
            sm.beginListening(defaultTarget: svc1.resolvedDefaultVoiceTarget())
            _ = sm.handleASRResult(rawText: "输入测试", engine: .httpASR, latencyMs: 80, confirmBeforeSend: true)
            sm.selectTarget(.window)
            let winEff = sm.okShortPress()
            expect(winEff == .injectWindow("输入测试"), "切到当前窗口并发送")
            svc1.recordLastVoiceTarget(.window)

            sm.resetToIdle()
            sm.beginListening(defaultTarget: svc1.resolvedDefaultVoiceTarget())
            expect(sm.phase == .listening(target: .window, hasDraft: false),
                   "发给 window 后下一轮默认高亮 window")

            // 切回 customWebhook 发送后，再开下一轮默认目标为 customWebhook
            _ = sm.handleASRResult(rawText: "帮我查一下", engine: .httpASR, latencyMs: 80, confirmBeforeSend: true)
            sm.selectTarget(.customWebhook)
            let whEff = sm.okShortPress()
            expect(whEff == .sendToAgent(target: .customWebhook, text: "帮我查一下"), "切回 customWebhook 并发送")
            svc1.recordLastVoiceTarget(.customWebhook)

            // 模拟进程重启：新建 AppServices + VoiceLoopMachine 从同一 UserDefaults 恢复
            let svc2 = AppServices(options: opts)
            expect(svc2.resolvedDefaultVoiceTarget() == .customWebhook, "重启后从 UserDefaults 自动恢复上次目标 customWebhook")
            var smRestarted = VoiceLoopMachine(lastSentTarget: svc2.resolvedDefaultVoiceTarget())
            smRestarted.beginListening(defaultTarget: svc2.resolvedDefaultVoiceTarget())
            expect(smRestarted.phase == .listening(target: .customWebhook, hasDraft: false),
                   "重启后新一轮录音默认落在上次记住的目标 customWebhook")

            // config.json 修改其他字段但未改 defaultVoiceTarget，不覆盖已记住的 customWebhook
            let watcher = ConfigWatcher(url: tmp) { reloaded in svc2.applyConfig(reloaded) }
            cfg.settings.windowAutoReturn = false
            expect(ConfigStore.save(cfg, to: tmp), "保存未改 defaultVoiceTarget 的配置")
            _ = watcher.checkForChanges()
            expect(svc2.resolvedDefaultVoiceTarget() == .customWebhook,
                   "config.json 改其他字段时不覆盖粘性目标 customWebhook")

            // config.json 显式修改 defaultVoiceTarget 后，热重载同步更新当前默认目标
            cfg.settings.defaultVoiceTarget = "window"
            expect(ConfigStore.save(cfg, to: tmp), "保存显式修改 defaultVoiceTarget=window 的配置")
            _ = watcher.checkForChanges()
            expect(svc2.resolvedDefaultVoiceTarget() == .window,
                   "config.json 显式修改 defaultVoiceTarget 后热重载同步更新为 window")
        }

        // CZ-13. TextInjector 合成事件修饰位隔离：⌘V 后补发的 Return 必须零修饰，
        // 防止继承残留 Command 修饰位触发客户端 mod+Enter（发送并切换会话）。
        // 全部在内存中构造 CGEvent，不 post 到 HID，零副作用。
        do {
            func hasAnyModifier(_ f: CGEventFlags) -> Bool {
                return f.contains(.maskCommand) || f.contains(.maskShift)
                    || f.contains(.maskAlternate) || f.contains(.maskControl)
                    || f.contains(.maskSecondaryFn)
            }

            // 1) 单次 Return：键码 36，down/up 都不得携带任何修饰位
            if let r = TextInjector.makeReturnEvents() {
                expect(r.down.getIntegerValueField(.keyboardEventKeycode) == 36
                       && r.up.getIntegerValueField(.keyboardEventKeycode) == 36
                       && r.down.type == .keyDown && r.up.type == .keyUp,
                       "CZ-13 Return 事件键码与 keyDown/keyUp 类型正确")
                expect(r.down.flags.isEmpty && r.up.flags.isEmpty && !hasAnyModifier(r.down.flags) && !hasAnyModifier(r.up.flags),
                       "CZ-13 Return 单发 down/up flags 完全为空")
            } else {
                expect(false, "CZ-13 makeReturnEvents 返回 nil")
            }

            // 2) ⌘V 的 down/up 仅携带 .maskCommand，不混杂其他修饰位
            if let v = TextInjector.makeCommandVEvents() {
                expect(v.down.getIntegerValueField(.keyboardEventKeycode) == 9
                       && v.up.getIntegerValueField(.keyboardEventKeycode) == 9,
                       "CZ-13 ⌘V 事件键码为 kVK_ANSI_V(9)")
                expect(v.down.flags.contains(.maskCommand),
                       "CZ-13 ⌘V down 携带 .maskCommand")
                expect(v.up.flags.contains(.maskCommand),
                       "CZ-13 ⌘V up 携带 .maskCommand（Chrome/Electron 粘贴兼容性）")
                expect(!v.down.flags.contains(.maskShift) && !v.down.flags.contains(.maskControl)
                       && !v.down.flags.contains(.maskAlternate) && !v.up.flags.contains(.maskShift)
                       && !v.up.flags.contains(.maskControl) && !v.up.flags.contains(.maskAlternate),
                       "CZ-13 ⌘V down/up 不混杂其他修饰键")
            } else {
                expect(false, "CZ-13 makeCommandVEvents 返回 nil")
            }

            // 3) 核心回归场景：连续构造 ⌘V 后紧跟 Return（含共享 source 与 .combinedSessionState 源），
            //    Return 的 down/up 仍必须零修饰，彻底拦截 mod+Enter 误切会话
            let sharedPrivateSrc = CGEventSource(stateID: .privateState)
            if let _ = TextInjector.makeCommandVEvents(source: sharedPrivateSrc),
               let rShared = TextInjector.makeReturnEvents(source: sharedPrivateSrc),
               let rCombined = TextInjector.makeReturnEvents(source: CGEventSource(stateID: .combinedSessionState)),
               let rFresh = TextInjector.makeReturnEvents() {
                expect(!hasAnyModifier(rShared.down.flags) && !hasAnyModifier(rShared.up.flags)
                       && rShared.down.flags.isEmpty && rShared.up.flags.isEmpty,
                       "CZ-13 ⌘V 之后同源紧跟的 Return down/up 零修饰")
                expect(!hasAnyModifier(rCombined.down.flags) && !hasAnyModifier(rCombined.up.flags)
                       && rCombined.down.flags.isEmpty && rCombined.up.flags.isEmpty,
                       "CZ-13 显式传入 .combinedSessionState 时 Return down/up 仍强制归零")
                expect(!hasAnyModifier(rFresh.down.flags) && !hasAnyModifier(rFresh.up.flags)
                       && rFresh.down.flags.isEmpty && rFresh.up.flags.isEmpty,
                       "CZ-13 ⌘V 之后默认 .privateState 构造的 Return down/up 零修饰")
            } else {
                expect(false, "CZ-13 ⌘V→Return 链构造失败")
            }

            // 4) Unicode 直注 down/up（含传入 .combinedSessionState）也不得携带任何修饰位
            let sampleUTF16 = Array("hello".utf16)
            if let u = TextInjector.makeUnicodeEvents(chunk: sampleUTF16[...]),
               let uCombined = TextInjector.makeUnicodeEvents(chunk: sampleUTF16[...],
                                                              source: CGEventSource(stateID: .combinedSessionState)) {
                expect(u.down.flags.isEmpty && u.up.flags.isEmpty
                       && uCombined.down.flags.isEmpty && uCombined.up.flags.isEmpty,
                       "CZ-13 Unicode 事件 down/up flags 完全为空")
            } else {
                expect(false, "CZ-13 makeUnicodeEvents 返回 nil")
            }
        }

        // MM-3. 鼠标模式多显示器跨屏钳位（左右/上下/错位 L 形/越界最近屏）
        do {
            let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
            let right = CGRect(x: 1920, y: 120, width: 2560, height: 1440) // 错位右屏
            let top = CGRect(x: 0, y: -1080, width: 1920, height: 1080)   // 上方副屏
            let displays = [main, right, top]

            expect(MouseMode.clampPointToDisplays(CGPoint(x: 2400, y: 800), displays: displays) == CGPoint(x: 2400, y: 800),
                   "右屏内坐标原样放行")
            expect(MouseMode.clampPointToDisplays(CGPoint(x: 500, y: -400), displays: displays) == CGPoint(x: 500, y: -400),
                   "上方副屏内坐标原样放行")
            expect(MouseMode.clampPointToDisplays(CGPoint(x: 2100, y: 50), displays: displays) == CGPoint(x: 2100, y: 120),
                   "错位 L 形缺口钳位到最近的右屏顶边")
            expect(MouseMode.clampPointToDisplays(CGPoint(x: 5000, y: 800), displays: displays) == CGPoint(x: 4479, y: 800),
                   "右屏外越界钳位到右屏右边界")
            expect(MouseMode.clampPointToDisplays(CGPoint(x: -50, y: 500), displays: displays) == CGPoint(x: 0, y: 500),
                   "主屏左越界钳位到主屏左边")
        }

        // REFINE-1. ASRRefineConfig 解码与默认值、ASRRefiner 响应解析与超时 fail-open
        do {
            let defaultCfg = ASRRefineConfig.from(settings: nil)
            expect(defaultCfg.enabled == true
                   && defaultCfg.endpoint == ASRRefineConfig.defaultEndpoint
                   && defaultCfg.timeoutSeconds == 3.5,
                   "ASRRefineConfig 默认开启、指向占位 endpoint、3.5s 超时")

            let customData = Data(#"{"holdMs":350,"doubleMs":250,"asrRefine":{"enabled":false,"endpoint":"http://127.0.0.1:9999/refine","tokenPath":"/tmp/t.tok","timeoutSeconds":1.8}}"#.utf8)
            let customSettings = try? JSONDecoder().decode(MappingConfig.Settings.self, from: customData)
            let customCfg = ASRRefineConfig.from(settings: customSettings)
            expect(customCfg.enabled == false
                   && customCfg.endpoint == "http://127.0.0.1:9999/refine"
                   && customCfg.tokenPath == "/tmp/t.tok"
                   && customCfg.timeoutSeconds == 1.8,
                   "ASRRefineConfig 正确解析自定义覆盖项")

            let okCF = Data(#"{"ok":true,"text":"帮我看下日志。","raw_text":"帮我看下日志","refined":true,"provider":"cf","model":"@cf/qwen","latency_ms":420,"fallback_reason":null}"#.utf8)
            let parsedCF = ASRRefiner.parseResponse(data: okCF, statusCode: 200)
            expect(parsedCF?.refined == true && parsedCF?.text == "帮我看下日志。" && parsedCF?.providerDisplayLabel == "CF",
                   "ASRRefiner 正确解析 CF 润色结果")

            let okFallback = Data(#"{"ok":true,"text":"改好了。","raw_text":"改好了","refined":true,"provider":"glm","latency_ms":510}"#.utf8)
            let parsedFB = ASRRefiner.parseResponse(data: okFallback, statusCode: 200)
            expect(parsedFB?.providerDisplayLabel == "备用",
                   "ASRRefiner 非 CF 通道标为备用")

            expect(ASRRefiner.parseResponse(data: okCF, statusCode: 500) == nil,
                   "ASRRefiner 非 200 状态码 fail-open 返回 nil")
            expect(ASRRefiner.parseResponse(data: Data("not-json".utf8), statusCode: 200) == nil,
                   "ASRRefiner 非法 JSON fail-open 返回 nil")

            // 超时 fail-open 与 cancel 回调
            final class CancelProbe: @unchecked Sendable {
                var cancelled = false
                var authHeader: String?
                var bodyDict: [String: Any]?
                var timeoutResult: ASRRefineResult? = ASRRefineResult(
                    ok: true, text: "sentinel", rawText: "", refined: true,
                    provider: nil, model: nil, latencyMs: nil, fallbackReason: nil
                )
            }
            let probe = CancelProbe()
            let timeoutRefiner = ASRRefiner(
                transport: { req, _ in
                    probe.authHeader = req.value(forHTTPHeaderField: "Authorization")
                    if let body = req.httpBody {
                        probe.bodyDict = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
                    }
                    return { probe.cancelled = true }
                },
                tokenLoader: { _ in "mock-secret-token" }
            )
            let timeoutSem = DispatchSemaphore(value: 0)
            let fastCfg = ASRRefineConfig(enabled: true, endpoint: "http://127.0.0.1:8080/api/asr/refine", tokenPath: "/unused", timeoutSeconds: 0.05)
            _ = timeoutRefiner.refine(text: "测试超时", mode: "dictation", target: "window", config: fastCfg) { res in
                probe.timeoutResult = res
                timeoutSem.signal()
            }
            _ = timeoutSem.wait(timeout: .now() + 1.0)
            expect(probe.timeoutResult == nil && probe.cancelled,
                   "ASRRefiner 超时触发 cancel 并 fail-open 返回 nil")
            expect(probe.authHeader == "Bearer mock-secret-token"
                   && (probe.bodyDict?["mode"] as? String) == "dictation"
                   && (probe.bodyDict?["target"] as? String) == "window",
                   "ASRRefiner 请求携带 Bearer 鉴权与 mode/target 字段")
        }

        // REFINE-2. 异步润色状态机 + 5 大交互场景（正常替换+Menu切换 / 手工编辑保护 / 润色中OK秒发 / 超时fail-open / 追说合稿）
        do {
            // 场景 1：正常异步润色替换 + Menu 键在润色稿与原文间来回切换
            var sm = VoiceLoopMachine()
            sm.beginListening(defaultTarget: .desktopAgent)
            _ = sm.handleASRResult(rawText: "帮我看下那个日志", engine: .httpASR, latencyMs: 120, confirmBeforeSend: true)
            let req1 = sm.beginRefining()
            expect(req1 != nil && req1?.mode == "chat" && req1?.target == "desktopAgent",
                   "场景1：进入 draft 后立即发起异步 refine 请求")
            if case .refining(let gen) = sm.refineStatus {
                expect(gen == req1?.generation, "场景1：状态胶囊进入 refining")
            } else {
                expect(false, "场景1：应当处于 refining 状态")
            }

            let refineRes = ASRRefineResult(
                ok: true,
                text: "帮我看一下那个日志。",
                rawText: "帮我看下那个日志",
                refined: true,
                provider: "cf",
                model: "@cf/qwen",
                latencyMs: 320,
                fallbackReason: nil
            )
            let applied = sm.applyRefineResult(refineRes, generation: req1!.generation)
            expect(applied && sm.draftSegments == ["帮我看一下那个日志。"],
                   "场景1：异步返回后静默替换为润色稿")
            expect(sm.canToggleRefineOriginal && sm.rawDraftText == "帮我看下那个日志",
                   "场景1：内存保留 rawDraftText 且支持一键还原")
            if case .refined(let label, let showingRefined) = sm.refineStatus {
                expect(label == "CF" && showingRefined, "场景1：状态胶囊显示 CF 已润色")
            } else {
                expect(false, "场景1：应当处于 refined 状态")
            }

            expect(sm.toggleRefineOriginal() && sm.draftSegments == ["帮我看下那个日志"],
                   "场景1：Menu 键一键还原原文")
            expect(sm.toggleRefineOriginal() && sm.draftSegments == ["帮我看一下那个日志。"],
                   "场景1：再次按 Menu 切回润色稿")

            // 场景 2：用户手动键盘编辑后，迟到的 Refine 响应绝不覆盖手工文本
            var smEdit = VoiceLoopMachine()
            smEdit.beginListening(defaultTarget: .window)
            _ = smEdit.handleASRResult(rawText: "原始文本", engine: .httpASR, latencyMs: 100, confirmBeforeSend: true)
            let reqEdit = smEdit.beginRefining()!
            smEdit.updateDraftText("用户手工改后的文本")
            expect(smEdit.hasManualEdit && smEdit.refineStatus == .idle,
                   "场景2：键盘修改后立即标记 hasManualEdit 并退出 refining")
            let lateApplied = smEdit.applyRefineResult(refineRes, generation: reqEdit.generation)
            expect(!lateApplied && smEdit.draftSegments == ["用户手工改后的文本"],
                   "场景2：迟到的 Refine 响应绝不覆盖手工文本")

            // 场景 3：在 ✨ 润色中… 时按 OK 立即取消并发送，不阻塞（通过 VoiceHUDController + Mock Transport 验证）
            final class MockRefineHarness: @unchecked Sendable {
                var requests: [(text: String, mode: String, target: String, completion: @Sendable (Data?, URLResponse?, Error?) -> Void)] = []
                var cancelCount = 0
            }
            let harness = MockRefineHarness()
            let mockRefiner = ASRRefiner(
                transport: { req, completion in
                    let body = req.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                    let text = (body["text"] as? String) ?? ""
                    let mode = (body["mode"] as? String) ?? ""
                    let target = (body["target"] as? String) ?? ""
                    harness.requests.append((text, mode, target, completion))
                    return { harness.cancelCount += 1 }
                },
                tokenLoader: { _ in "mock-token" }
            )
            MainActor.assumeIsolated {
                var sentPayloads: [(VoiceTarget, String)] = []
                let hud = VoiceHUDController(refiner: mockRefiner, presentUI: false)
                hud.defaultTargetProvider = { .desktopAgent }
                hud.confirmBeforeSendProvider = { true }
                hud.refineConfigProvider = {
                    ASRRefineConfig(enabled: true, endpoint: "http://127.0.0.1:8080/api/asr/refine", tokenPath: "/unused", timeoutSeconds: 3.5)
                }
                hud.onSendToAgent = { run, _, _ in
                    sentPayloads.append((run.target, run.finalInput))
                    expect(run.voice.rawTranscript == "在润色中直接发送" && run.voice.asrLatencyMs == 80,
                           "历史保留发出时的原始转写与 ASR 延迟")
                }

                let lines = (1...8).map { "第\($0)行：确认会议时间和材料。" }.joined(separator: "\n")
                let short = VoiceHUDController.contentHeight("草稿", visibleHeight: 800)
                let eight = VoiceHUDController.contentHeight(lines, visibleHeight: 800)
                let wrapped = VoiceHUDController.contentHeight(String(repeating: "自然换行", count: 50), visibleHeight: 800)
                let capped = VoiceHUDController.contentHeight(String(repeating: lines, count: 10), visibleHeight: 800)
                expect(short == 54 && eight >= 8 * 20 && wrapped > short && eight < capped
                       && capped + VoiceHUDController.chromeHeight == 440, "HUD：真实换行与八行草稿增高，超长内容限在可用屏高 55%")
                hud.showListening()
                let initial = hud.panelFrame
                hud.updatePartialResult(text: lines, engine: .httpASR)
                let expanded = hud.panelFrame
                let writes = hud.frameUpdateCount
                hud.updatePartialResult(text: "较短的中间结果", engine: .httpASR)
                hud.updatePartialResult(text: lines, engine: .httpASR)
                hud.setReleaseTail(true)
                hud.showRecognizing()
                hud.handleASRResult(text: lines, engine: .httpASR, latencyMs: 110)
                expect((expanded?.height ?? 0) > (initial?.height ?? .infinity) && expanded?.origin == initial?.origin
                       && hud.panelFrame == expanded && hud.frameUpdateCount == writes,
                       "HUD：录音回修、收尾、识别、草稿和润色中不重复写 frame，底边固定")
                let ok = HTTPURLResponse(url: URL(string: "http://127.0.0.1:8080/api/asr/refine")!, statusCode: 200,
                                         httpVersion: nil, headerFields: nil)!
                harness.requests[0].completion(Data(#"{"ok":true,"text":"确认会议。","refined":true,"provider":"cf"}"#.utf8), ok, nil)
                for _ in 0..<50 {
                    // 回调投递到主队列：状态到达即停止，避免固定时长等待造成边界失败。
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                    if hud.state.existingDraftText != lines { break }
                }
                expect(hud.state.existingDraftText == "确认会议。" && hud.panelFrame == expanded && hud.frameUpdateCount == writes,
                       "HUD：短润色稿不缩回长原文的窗口")
                for expected in [lines, "确认会议。"] {
                    hud.handleRemoteKey(ButtonEvent(key: .menu, isDown: true, timeNs: 0))
                    hud.handleRemoteKey(ButtonEvent(key: .menu, isDown: false, timeNs: 0))
                    expect(hud.state.existingDraftText == expected && hud.panelFrame == expanded && hud.frameUpdateCount == writes,
                           "HUD：Menu 对比只替换正文，不改变窗口或重发 frame")
                }
                hud.hide()
                harness.requests.removeAll()
                harness.cancelCount = 0

                hud.showListening()
                hud.handleASRResult(text: "在润色中直接发送", engine: .httpASR, latencyMs: 80)
                expect(harness.requests.count == 1, "场景3：HUD 进入 draft 后自动发起 1 次异步 refine")
                if case .refining = hud.state.refineStatus {
                    expect(true, "场景3：HUD 状态胶囊显示润色中")
                } else {
                    expect(false, "场景3：HUD 应当处于 refining")
                }

                // 模拟在润色中按下并松开 OK 键
                hud.handleRemoteKey(ButtonEvent(key: .ok, isDown: true, timeNs: 0))
                hud.handleRemoteKey(ButtonEvent(key: .ok, isDown: false, timeNs: 0))
                expect(harness.cancelCount == 1 && sentPayloads.count == 1 && sentPayloads.first?.1 == "在润色中直接发送",
                       "场景3：润色中按 OK 立即取消在途 Refine 并零等待发送当前草稿")
                hud.hide()

                // 场景 4：Refine 报错/超时 fail-open 保留原文且无异常态
                harness.requests.removeAll()
                harness.cancelCount = 0
                hud.showListening()
                hud.handleASRResult(text: "报错保留原文", engine: .httpASR, latencyMs: 90)
                expect(harness.requests.count == 1, "场景4：发起 refine")
                let url = URL(string: "http://127.0.0.1:8080/api/asr/refine")!
                let resp500 = HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!
                harness.requests[0].completion(Data(), resp500, nil)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                if case .draft(let segs, _, _, _, _, let notice) = hud.state.phase {
                    expect(segs == ["报错保留原文"] && notice == nil && hud.state.refineStatus == .idle,
                           "场景4：Refine 非 200 时 fail-open 静默保留原文且无异常提示")
                } else {
                    expect(false, "场景4：应当停留在 draft 态")
                }
                hud.hide()

                // 场景 5：追说拼接取消旧 Refine 并对合稿发起新 Refine
                harness.requests.removeAll()
                harness.cancelCount = 0
                hud.showListening()
                hud.handleASRResult(text: "第一段话", engine: .httpASR, latencyMs: 80)
                expect(harness.requests.count == 1, "场景5：第一段进入 draft 发起第 1 次 refine")

                // 在第一段仍在润色中时，再次按住语音键追说第二段
                hud.showListening()
                expect(harness.cancelCount == 1, "场景5：再次按语音键追说立即取消上一段在途 refine")
                hud.handleASRResult(text: "第二段话", engine: .httpASR, latencyMs: 85)
                expect(harness.requests.count == 2 && harness.requests[1].text == "第一段话\n第二段话",
                       "场景5：追说识别后对合并后的草稿全文发起新的 refine")

                // 模拟新 refine 响应返回并测试 Menu 键切换
                let okData = Data(#"{"ok":true,"text":"第一段话，第二段话。","raw_text":"第一段话\n第二段话","refined":true,"provider":"cf"}"#.utf8)
                let resp200 = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                harness.requests[1].completion(okData, resp200, nil)
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                expect(hud.state.existingDraftText == "第一段话，第二段话。" && hud.state.canToggleRefineOriginal,
                       "场景5：合稿润色成功替换草稿")
                hud.handleRemoteKey(ButtonEvent(key: .menu, isDown: true, timeNs: 0))
                hud.handleRemoteKey(ButtonEvent(key: .menu, isDown: false, timeNs: 0))
                expect(hud.state.existingDraftText == "第一段话\n第二段话",
                       "场景5：HUD 按遥控器 Menu 键还原合稿原文")
                hud.hide()
            }
        }

        // CUA-2 ~ CUA-14 & PERM-1：桌面原子底座 + 安全护栏 + 0600 Socket + ExternalAgentRunner + 权限引导
        do {
            final class MockObserver: DesktopObserving {
                var obs: DesktopObservation
                init(_ obs: DesktopObservation) { self.obs = obs }
                func observe() -> (observation: DesktopObservation, elementRefs: [String: AXUIElement]) {
                    (obs, [:])
                }
            }

            final class MockActuator: DesktopActuating {
                var executed: [CUAAction] = []
                var lastTarget: ActionTarget?
                func execute(
                    _ action: CUAAction,
                    target: ActionTarget?,
                    elementRefs: [String: AXUIElement],
                    observation: DesktopObservation,
                    isCancelled: () -> Bool
                ) -> CUAActionResult {
                    executed.append(action)
                    lastTarget = target
                    return .success("mock-ok")
                }
            }

            func makeObs(
                appName: String = "Safari",
                bundleId: String = "com.apple.Safari",
                windowTitle: String = "Demo",
                elements: [DesktopElement] = [
                    DesktopElement(id: "e1", role: "AXButton", title: "搜索", description: "", value: "", centerX: 100, centerY: 100, enabled: true, isSecure: false)
                ]
            ) -> DesktopObservation {
                DesktopObservation(
                    timestamp: Date(),
                    frontmostApp: VisibleAppInfo(name: appName, bundleId: bundleId, pid: 123),
                    windowTitle: windowTitle,
                    windowFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
                    visibleApps: [VisibleAppInfo(name: appName, bundleId: bundleId, pid: 123)],
                    elements: elements,
                    axAuthorized: true,
                    promptContext: "FrontmostApp: \(appName)"
                )
            }

            let tempLog = NSTemporaryDirectory() + "miremote-cua-test-\(UUID().uuidString).jsonl"
            defer { try? FileManager.default.removeItem(atPath: tempLog) }

            // CUA-2: 红灯硬拒（密码框、SecurityAgent、非 http(s) URL、危险命令）全部拦截
            do {
                let secureObs = makeObs(elements: [
                    DesktopElement(id: "e1", role: "AXSecureTextField", title: "密码", description: "", value: "<REDACTED>", centerX: 50, centerY: 50, enabled: true, isSecure: true)
                ])
                expect(CUASafetyGuard.evaluate(action: .clickElement(id: "e1"), observation: secureObs).tier == .red,
                       "CUA-2：isSecure=true 密码框被 Red 硬拒")

                let secAgentObs = makeObs(appName: "SecurityAgent", bundleId: "com.apple.SecurityAgent")
                expect(CUASafetyGuard.evaluate(action: .clickPoint(x: 100, y: 100, clicks: 1), observation: secAgentObs).tier == .red,
                       "CUA-2：SecurityAgent 前台被 Red 硬拒")

                let normalObs = makeObs()
                expect(CUASafetyGuard.evaluate(action: .openURL(url: "file:///etc/passwd"), observation: normalObs).tier == .red,
                       "CUA-2：file:// 非 http(s) URL 被 Red 硬拒")
                expect(CUASafetyGuard.evaluate(action: .openURL(url: "javascript:alert(1)"), observation: normalObs).tier == .red,
                       "CUA-2：javascript: URL 被 Red 硬拒")
                expect(CUASafetyGuard.evaluate(action: .typeText(text: "rm -rf /tmp/demo", submit: true), observation: normalObs).tier == .red,
                       "CUA-2：危险命令 rm -rf 被 Red 硬拒")
            }

            // CUA-3: 黄灯确认（点击「发送」按钮）
            do {
                let sendObs = makeObs(elements: [
                    DesktopElement(id: "e1", role: "AXButton", title: "发送", description: "", value: "", centerX: 200, centerY: 200, enabled: true, isSecure: false)
                ])
                expect(CUASafetyGuard.evaluate(action: .clickElement(id: "e1"), observation: sendObs).tier == .yellow,
                       "CUA-3：点击「发送」按钮触发 Yellow 档")
            }

            // CUA-5: CUASocketServer 0600 权限 + status/observe(含截图开关)/cancel JSON 往返 + VoiceTarget.desktopAgent 路由
            do {
                let sockPath = "/tmp/mr-cua-\(ProcessInfo.processInfo.processIdentifier)-\(Int.random(in: 1000...9999)).sock"
                let server = CUASocketServer(path: sockPath)
                var cancelTriggered = false
                server.onStatus = { ["ok": true, "running": false, "axAuthorized": true, "step": 0, "maxTurns": 30] }
                server.onObserve = { includeScreenshot in
                    var obj: [String: Any] = ["ok": true, "observation": makeObs().toJSONObject()]
                    if includeScreenshot {
                        obj["screenshotBase64"] = "AQID"
                        obj["screenshotMimeType"] = "image/jpeg"
                    }
                    return obj
                }
                server.onCancel = { cancelTriggered = true }
                server.onListWindows = {
                    ["ok": true, "windows": [
                        ["window_id": 42, "pid": 999, "app": "TextEdit", "bundle_id": "com.apple.TextEdit",
                         "title": "未命名", "is_frontmost": false, "on_screen": true]
                    ]]
                }
                server.onObserveTarget = { app, windowId, includeScreenshot in
                    var obj = makeObs().toJSONObject()
                    obj["ok"] = true
                    obj["backgroundTarget"] = [
                        "app": app ?? "",
                        "windowId": windowId.map { Int($0) } ?? -1
                    ]
                    if includeScreenshot { obj["screenshotBase64"] = "AQID" }
                    return obj
                }
                server.start()
                defer { server.stop() }

                var st = stat()
                let statOK = stat(sockPath, &st) == 0
                let perm = st.st_mode & 0o777
                expect(statOK && perm == 0o600, "CUA-5：CUASocketServer 文件权限为 0600", "perm=\(String(perm, radix: 8))")

                let statusResp = CUASocketClient.send(payload: ["cmd": "status"], socketPath: sockPath, timeoutSeconds: 3)
                expect((statusResp?["ok"] as? Bool) == true && (statusResp?["maxTurns"] as? Int) == 30,
                       "CUA-5：socket status JSON 往返正确")

                let obsResp = CUASocketClient.send(payload: ["cmd": "observe", "include_screenshot": true], socketPath: sockPath, timeoutSeconds: 3)
                let obsDict = obsResp?["observation"] as? [String: Any]
                expect((obsResp?["ok"] as? Bool) == true &&
                       (obsDict?["windowTitle"] as? String) == "Demo" &&
                       (obsResp?["screenshotBase64"] as? String) == "AQID",
                       "CUA-5：socket observe JSON 往返与 screenshotBase64 透传正确")

                let obsNoImg = CUASocketClient.send(payload: ["cmd": "observe", "include_screenshot": false], socketPath: sockPath, timeoutSeconds: 3)
                expect((obsNoImg?["ok"] as? Bool) == true && obsNoImg?["screenshotBase64"] == nil,
                       "CUA-5：socket observe(include_screenshot=false) 跳过截图")

                let listResp = CUASocketClient.send(payload: ["cmd": "list_windows"], socketPath: sockPath, timeoutSeconds: 3)
                let listedWindows = listResp?["windows"] as? [[String: Any]]
                expect((listResp?["ok"] as? Bool) == true &&
                       (listedWindows?.first?["window_id"] as? Int) == 42 &&
                       (listedWindows?.first?["bundle_id"] as? String) == "com.apple.TextEdit",
                       "CUA-5：socket list_windows JSON 往返包含 window_id/pid/bundle_id")

                let bgObsResp = CUASocketClient.send(
                    payload: ["cmd": "observe", "app": "TextEdit", "window_id": 42, "include_screenshot": false],
                    socketPath: sockPath, timeoutSeconds: 3
                )
                let bgTarget = bgObsResp?["backgroundTarget"] as? [String: Any]
                expect((bgObsResp?["ok"] as? Bool) == true &&
                       (bgTarget?["app"] as? String) == "TextEdit" &&
                       (bgTarget?["windowId"] as? Int) == 42 &&
                       bgObsResp?["screenshotBase64"] == nil,
                       "CUA-5：socket observe 透传 app/window_id 到后台观察处理器")

                let cancelResp = CUASocketClient.send(payload: ["cmd": "cancel"], socketPath: sockPath, timeoutSeconds: 3)
                expect((cancelResp?["ok"] as? Bool) == true && cancelTriggered,
                       "CUA-5：socket cancel JSON 往返并触发回调")

                var vm = VoiceLoopMachine()
                vm.beginListening(defaultTarget: .desktopAgent)
                _ = vm.handleASRResult(rawText: "帮我打开 Safari", engine: .httpASR, latencyMs: 120, confirmBeforeSend: true)
                vm.selectTarget(.desktopAgent)
                let eff = vm.okShortPress()
                expect(eff == .sendToAgent(target: .desktopAgent, text: "帮我打开 Safari") && vm.phase == .idle,
                       "CUA-5：VoiceTarget.desktopAgent 选中并发送后收起草稿并路由到桌面助手")
            }

            // CUA-8: cua.sock act 必过三档安全护栏 + AX 容器穿透深度判定
            do {
                let act = MockActuator()
                let sendObs = makeObs(elements: [
                    DesktopElement(id: "e1", role: "AXButton", title: "发送", description: "", value: "", centerX: 100, centerY: 100, enabled: true, isSecure: false)
                ])
                let executor = CUAExecutor(observer: MockObserver(sendObs), actuator: act, logPath: tempLog)

                let sockPath = "/tmp/mr-cua-act-\(ProcessInfo.processInfo.processIdentifier)-\(Int.random(in: 1000...9999)).sock"
                let server = CUASocketServer(path: sockPath)
                let approveBox = OSAllocatedUnfairLock<Bool>(initialState: false)
                server.onAct = { actionName, args, completion in
                    executor.executeSingleAction(
                        actionName: actionName,
                        args: args,
                        onConfirm: { _, respond in
                            let allow = approveBox.withLock { $0 }
                            respond(allow)
                        },
                        completion: completion
                    )
                }
                server.start()
                defer { server.stop() }

                // Red 拦截
                let redResp = CUASocketClient.send(payload: ["cmd": "act", "action": "open_url", "args": ["url": "file:///etc/passwd"]], socketPath: sockPath, timeoutSeconds: 3)
                expect((redResp?["ok"] as? Bool) == false && (redResp?["tier"] as? String) == "red" && act.executed.isEmpty,
                       "CUA-8：cua.sock act Red 档硬拒且零执行")

                // Yellow 拒绝
                approveBox.withLock { $0 = false }
                let yellowDeny = CUASocketClient.send(payload: ["cmd": "act", "action": "click_element", "args": ["id": "e1"]], socketPath: sockPath, timeoutSeconds: 3)
                expect((yellowDeny?["ok"] as? Bool) == false && (yellowDeny?["tier"] as? String) == "yellow" && act.executed.isEmpty,
                       "CUA-8：cua.sock act Yellow 档拒绝时不执行")

                // Yellow 放行
                approveBox.withLock { $0 = true }
                let yellowAllow = CUASocketClient.send(payload: ["cmd": "act", "action": "click_element", "args": ["id": "e1"]], socketPath: sockPath, timeoutSeconds: 3)
                expect((yellowAllow?["ok"] as? Bool) == true && (yellowAllow?["tier"] as? String) == "yellow" && act.executed == [.clickElement(id: "e1")],
                       "CUA-8：cua.sock act Yellow 档确认后执行")

                // Green 放行
                let greenResp = CUASocketClient.send(payload: ["cmd": "act", "action": "open_app", "args": ["name": "Safari"]], socketPath: sockPath, timeoutSeconds: 3)
                expect((greenResp?["ok"] as? Bool) == true && (greenResp?["tier"] as? String) == "green" && act.executed.contains(.openApp(name: "Safari")),
                       "CUA-8：cua.sock act Green 档直接放行")

                // AX 容器穿透
                expect(DesktopObserver.nextEffectiveDepth(current: 5, role: "AXGroup") == 5 &&
                       DesktopObserver.nextEffectiveDepth(current: 5, role: "AXGenericElement") == 5 &&
                       DesktopObserver.nextEffectiveDepth(current: 5, role: "AXWebArea") == 5 &&
                       DesktopObserver.nextEffectiveDepth(current: 5, role: "AXButton") == 6 &&
                       DesktopObserver.maxDepth == 20 &&
                       DesktopObserver.maxElements == 140 &&
                       DesktopObserver.maxPromptContextChars == 11000,
                       "CUA-8：AX 容器穿透不消耗有效深度且预算升级为 20/140/11000")
            }

            // CUA-ONLY: socket 路径环境变量覆盖 + 存活监听探测（--cua-only 不得抢占现役通道）
            do {
                let tmpSock = "/tmp/miremote-cuaonly-selftest-\(getpid()).sock"
                setenv("MIREMOTE_CUA_SOCKET", tmpSock, 1)
                expect(CUASocketServer.defaultSocketPath() == tmpSock, "CUA-ONLY：MIREMOTE_CUA_SOCKET 覆盖默认 socket 路径")
                expect(!CUAOnlyService.socketHasLiveListener(at: tmpSock), "CUA-ONLY：无监听者时探测为 false")
                let svc = CUAOnlyService()
                svc.start()
                expect(CUAOnlyService.socketHasLiveListener(at: tmpSock), "CUA-ONLY：启动后探测到存活监听者")
                var st = stat()
                expect(stat(tmpSock, &st) == 0 && (st.st_mode & 0o777) == 0o600, "CUA-ONLY：socket 权限 0600")
                let status = CUASocketClient.send(payload: ["cmd": "status"], socketPath: tmpSock, timeoutSeconds: 3)
                expect((status?["ok"] as? Bool) == true && (status?["mode"] as? String) == "cua-only", "CUA-ONLY：status 可用且标记 cua-only")
                let runResp = CUASocketClient.send(payload: ["cmd": "run", "prompt": "x"], socketPath: tmpSock, timeoutSeconds: 3)
                expect((runResp?["ok"] as? Bool) == false, "CUA-ONLY：内置桌面助手 run 被拒绝")
                svc.stop()
                expect(access(tmpSock, F_OK) != 0, "CUA-ONLY：stop 后清理 socket 文件")
                unsetenv("MIREMOTE_CUA_SOCKET")
            }

            // CUA-9: CUAHUDController 报告态 OK 复制 / Back 关闭 + 网页 PageText 摘录 + 连续 scroll 纠偏提示
            do {
                // 1) CUAHUDController 报告态交互
                let hudChecks: (showOK: Bool, copyOK: Bool, hideOK: Bool) = MainActor.assumeIsolated {
                    var copiedText: String? = nil
                    var captureChangedCount = 0
                    let hud = CUAHUDController(presentUI: false) { text in
                        copiedText = text
                    }
                    hud.onCaptureChanged = { captureChangedCount += 1 }
                    let sampleRes = CUAExecutionResult(
                        ok: true,
                        status: "finished",
                        message: "当前公网 IP 为 203.0.113.42\n归属地：本地测试网络",
                        stepsCompleted: 3,
                        model: "group/tier-light",
                        totalDurationMs: 2450,
                        steps: [
                            CUAStepRecord(step: 1, action: "open_url", safetyTier: .green, ok: true, durationMs: 400),
                            CUAStepRecord(step: 2, action: "click_element", safetyTier: .green, ok: true, durationMs: 800),
                            CUAStepRecord(step: 3, action: "finish", safetyTier: .green, ok: true, durationMs: 200)
                        ]
                    )
                    hud.showReport(sampleRes)
                    let cardSize = CUAHUDController.panelSize(for: hud.currentMode)
                    let showOK = hud.isShowingReport && hud.isCapturingRemoteKeys &&
                        cardSize.width == 540 && cardSize.height >= 150 && cardSize.height <= 360

                    hud.handleRemoteKey(ButtonEvent(key: .ok, isDown: true, timeNs: 1))
                    let copyOK = copiedText == sampleRes.message && hud.copiedToastVisible

                    hud.handleRemoteKey(ButtonEvent(key: .back, isDown: true, timeNs: 2))
                    let hideOK = !hud.isShowingReport && !hud.isCapturingRemoteKeys &&
                        hud.currentMode == .hidden && captureChangedCount >= 2
                    return (showOK, copyOK, hideOK)
                }
                expect(hudChecks.showOK, "CUA-9：showReport 展开持久报告卡片并接管遥控器按键")
                expect(hudChecks.copyOK, "CUA-9：报告态按 OK 复制完整结果并显示已复制提示")
                expect(hudChecks.hideOK, "CUA-9：报告态按 Back 立即收起并释放按键接管")

                // 2) DesktopObserver PageText 摘录（跳过 1 字杂项、去重、保密隔离）
                var mixedElements: [DesktopElement] = []
                for i in 1...75 {
                    mixedElements.append(DesktopElement(
                        id: "e\(i)", role: "AXLink", title: "导航链接\(i)", description: "", value: "",
                        centerX: 100, centerY: Double(i * 10), enabled: true, isSecure: false
                    ))
                }
                mixedElements.append(DesktopElement(
                    id: "e76", role: "AXStaticText", title: "·", description: "", value: "·",
                    centerX: 200, centerY: 300, enabled: true, isSecure: false
                ))
                mixedElements.append(DesktopElement(
                    id: "e77", role: "AXHeading", title: "本机 IP 地址查询结果", description: "", value: "",
                    centerX: 200, centerY: 340, enabled: true, isSecure: false
                ))
                mixedElements.append(DesktopElement(
                    id: "e78", role: "AXStaticText", title: "", description: "", value: "IP: 203.0.113.42",
                    centerX: 200, centerY: 380, enabled: true, isSecure: false
                ))
                mixedElements.append(DesktopElement(
                    id: "e79", role: "AXStaticText", title: "", description: "", value: "IP: 203.0.113.42",
                    centerX: 200, centerY: 380, enabled: true, isSecure: false
                ))
                mixedElements.append(DesktopElement(
                    id: "e80", role: "AXSecureTextField", title: "密码", description: "", value: "TOP_SECRET_PASS",
                    centerX: 200, centerY: 420, enabled: true, isSecure: true
                ))
                let ctx = DesktopObserver.buildPromptContext(
                    frontmostApp: VisibleAppInfo(name: "Google Chrome", bundleId: "com.google.Chrome", pid: 100),
                    windowTitle: "当前 IP - 百度搜索",
                    windowFrame: CGRect(x: 0, y: 0, width: 1280, height: 800),
                    visibleApps: [],
                    elements: mixedElements,
                    axAuthorized: true
                )
                expect(ctx.contains("PageText:") &&
                       ctx.contains("本机 IP 地址查询结果") &&
                       ctx.contains("IP: 203.0.113.42") &&
                       !ctx.contains("TOP_SECRET_PASS") &&
                       !ctx.contains("PageText: · "),
                       "CUA-9：PageText 保留网页正文且不被导航链接挤占，同时严守密码隔离")

            }

            // CUA-10: DesktopAgentConfig 默认 maxTurns=30 / timeoutSeconds=600s、钳制范围与旧配置向下兼容
            do {
                let defaultCfg = DesktopAgentConfig.from(settings: nil)
                expect(defaultCfg.maxTurns == 30 && defaultCfg.timeoutSeconds == 600.0 && defaultCfg.model == "claude",
                       "CUA-10：DesktopAgentConfig 默认 maxTurns=30、timeoutSeconds=600.0、model=claude")

                let jsonLegacy = Data(#"{"holdMs":350,"doubleMs":250,"desktopAgent":{"maxSteps":40,"timeoutSeconds":600,"endpoint":"https://example.com","apiKeyPath":"~/.foo"}}"#.utf8)
                let sLegacy = try? JSONDecoder().decode(MappingConfig.Settings.self, from: jsonLegacy)
                let cfgLegacy = DesktopAgentConfig.from(settings: sLegacy)
                expect(sLegacy != nil && cfgLegacy.maxTurns == 40 && cfgLegacy.timeoutSeconds == 600.0,
                       "CUA-10：向下兼容旧版 desktopAgent 配置字段并继承 maxSteps")

                let jsonHigh = Data(#"{"holdMs":350,"doubleMs":250,"desktopAgent":{"maxTurns":999,"timeoutSeconds":9999,"externalAgentCommand":"/usr/local/bin/claude","externalAgentModel":"sonnet"}}"#.utf8)
                let sHigh = try? JSONDecoder().decode(MappingConfig.Settings.self, from: jsonHigh)
                let cfgHigh = DesktopAgentConfig.from(settings: sHigh)
                expect(sHigh != nil && cfgHigh.maxTurns == 100 && cfgHigh.timeoutSeconds == 3600.0 && cfgHigh.model == "sonnet",
                       "CUA-10：maxTurns 钳制上限 100、timeoutSeconds 钳制上限 3600s 且解析 externalAgentModel")

                let jsonLow = Data(#"{"holdMs":350,"doubleMs":250,"desktopAgent":{"maxTurns":1,"timeoutSeconds":1}}"#.utf8)
                let sLow = try? JSONDecoder().decode(MappingConfig.Settings.self, from: jsonLow)
                let cfgLow = DesktopAgentConfig.from(settings: sLow)
                expect(sLow != nil && cfgLow.maxTurns == 1 && cfgLow.timeoutSeconds == 5.0,
                       "CUA-10：timeoutSeconds 正值下限钳制为 5.0s")
            }

            // CUA-11: KeyInputs 保底置顶不截断
            do {
                // a) 110 个长描述 AXButton 排在前面，1 个 AXTextArea 排在末尾 (e111)
                var tgElements: [DesktopElement] = []
                let longDesc = String(repeating: "会话消息预览内容比较长需要被截断", count: 6)
                for i in 1...110 {
                    tgElements.append(DesktopElement(
                        id: "e\(i)",
                        role: "AXButton",
                        title: "会话联系人 \(i)",
                        description: longDesc,
                        value: "",
                        centerX: 180,
                        centerY: Double(100 + i * 20),
                        enabled: true,
                        isSecure: false
                    ))
                }
                tgElements.append(DesktopElement(
                    id: "e111",
                    role: "AXTextArea",
                    title: "消息输入框",
                    description: "Write a message...",
                    value: "",
                    centerX: 720,
                    centerY: 760,
                    enabled: true,
                    isSecure: false
                ))
                let tgCtx = DesktopObserver.buildPromptContext(
                    frontmostApp: VisibleAppInfo(name: "Telegram", bundleId: "ru.keepcoder.Telegram", pid: 888),
                    windowTitle: "Telegram",
                    windowFrame: CGRect(x: 0, y: 0, width: 1200, height: 820),
                    visibleApps: [],
                    elements: tgElements,
                    axAuthorized: true
                )
                let keyInputsRange = tgCtx.range(of: "KeyInputs (1):")
                let elementsRange = tgCtx.range(of: "Elements (110):")
                let hasCorrectOrder = keyInputsRange != nil && elementsRange != nil && keyInputsRange!.lowerBound < elementsRange!.lowerBound
                expect(hasCorrectOrder &&
                       tgCtx.contains("[e111] AXTextArea") &&
                       tgCtx.contains("消息输入框") &&
                       tgCtx.contains("...(truncated)"),
                       "CUA-11：110+ 长描述按钮触发 Elements 截断时，KeyInputs 仍置顶完整保留末尾 AXTextArea 及其 e111 编号")
            }

            // CUA-12: Vision-First（isSecure 纯黑打码、Retina/多屏负坐标映射、保护名单拦截）
            do {
                // 1. 多屏负坐标 + Retina 2x 映射精度校验
                let multiScreenSpace = ScreenshotCoordinateSpace(
                    originX: -1920,
                    originY: -200,
                    logicalWidth: 1920,
                    logicalHeight: 1080,
                    imageWidth: 1280,
                    imageHeight: 720
                )
                let topLeft = multiScreenSpace.toScreenPoint(imageX: 0, imageY: 0)
                let centerPt = multiScreenSpace.toScreenPoint(imageX: 640, imageY: 360)
                let bottomRight = multiScreenSpace.toScreenPoint(imageX: 1280, imageY: 720)
                expect(abs(topLeft.x - (-1920)) < 0.01 &&
                       abs(topLeft.y - (-200)) < 0.01 &&
                       abs(centerPt.x - (-960)) < 0.01 &&
                       abs(centerPt.y - 340) < 0.01 &&
                       abs(bottomRight.x - 0) < 0.01 &&
                       abs(bottomRight.y - 880) < 0.01,
                       "CUA-12：ScreenshotCoordinateSpace 在 Retina 2x 与多屏负坐标偏移下映射精确")

                // 2. 合成白底 CGImage + isSecure 密码框纯黑打码 + 最长边 <= 1280 缩放
                let rawW = 2000
                let rawH = 1200
                let rgb = CGColorSpaceCreateDeviceRGB()
                var whiteCtx: CGContext? = CGContext(
                    data: nil,
                    width: rawW,
                    height: rawH,
                    bitsPerComponent: 8,
                    bytesPerRow: rawW * 4,
                    space: rgb,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )
                whiteCtx?.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                whiteCtx?.fill(CGRect(x: 0, y: 0, width: rawW, height: rawH))
                let syntheticImg = whiteCtx?.makeImage()
                whiteCtx = nil

                let logicalBounds = CGRect(x: -1000, y: 0, width: 1000, height: 600)
                let secureEl = DesktopElement(
                    id: "e1",
                    role: "AXSecureTextField",
                    title: "密码",
                    description: "",
                    value: "<REDACTED>",
                    centerX: -500,
                    centerY: 300,
                    enabled: true,
                    isSecure: true,
                    frame: CGRect(x: -600, y: 260, width: 200, height: 80)
                )
                let normalBtn = DesktopElement(
                    id: "e2",
                    role: "AXButton",
                    title: "登录",
                    description: "",
                    value: "",
                    centerX: -500,
                    centerY: 450,
                    enabled: true,
                    isSecure: false,
                    frame: CGRect(x: -550, y: 430, width: 100, height: 40)
                )
                let normalApp = VisibleAppInfo(name: "Safari", bundleId: "com.apple.Safari", pid: 999)
                let processed = syntheticImg.flatMap {
                    ScreenCaptureHelper.processCapturedImage(
                        image: $0,
                        logicalBounds: logicalBounds,
                        frontmostApp: normalApp,
                        windowTitle: "登录页面",
                        elements: [secureEl, normalBtn]
                    )
                }

                var blackPixelOK = false
                if let jpeg = processed?.jpegData,
                   let dp = CGDataProvider(data: jpeg as CFData),
                   let decoded = CGImage(jpegDataProviderSource: dp, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
                   let dataPtr = decoded.dataProvider?.data,
                   let bytes = CFDataGetBytePtr(dataPtr) {
                    let bpp = decoded.bitsPerPixel / 8
                    let bpr = decoded.bytesPerRow
                    let cx = decoded.width / 2
                    let cy = decoded.height / 2
                    let offset = cy * bpr + cx * bpp
                    let r = bytes[offset]
                    let g = bytes[offset + 1]
                    let b = bytes[offset + 2]
                    blackPixelOK = (r == 0 && g == 0 && b == 0)
                }

                expect(processed != nil &&
                       processed?.coordinateSpace.imageWidth == 1280 &&
                       processed?.coordinateSpace.imageHeight == 768 &&
                       processed?.somElements.map(\.id) == ["e2"] &&
                       blackPixelOK,
                       "CUA-12：合成图像等比缩放至 1280x768、isSecure 区域打码后中心像素严格为 RGB(0,0,0) 且不进 SoM")

                // 3. 保护名单应用与系统隐私设置页前置拦截返回 nil
                let protected1 = VisibleAppInfo(name: "1Password", bundleId: "com.1password.1password", pid: 1001)
                let protected2 = VisibleAppInfo(name: "系统设置", bundleId: "com.apple.systempreferences", pid: 1002)
                let blockedBy1P = syntheticImg.flatMap {
                    ScreenCaptureHelper.processCapturedImage(
                        image: $0,
                        logicalBounds: logicalBounds,
                        frontmostApp: protected1,
                        windowTitle: "Vault",
                        elements: [normalBtn]
                    )
                }
                let blockedBySettings = syntheticImg.flatMap {
                    ScreenCaptureHelper.processCapturedImage(
                        image: $0,
                        logicalBounds: logicalBounds,
                        frontmostApp: protected2,
                        windowTitle: "隐私与安全性",
                        elements: [normalBtn]
                    )
                }
                let blockedNoPerm = ScreenCaptureHelper.captureFrontmostWindowIfAuthorized(
                    frontmostApp: normalApp,
                    windowTitle: "Demo",
                    windowFrame: logicalBounds,
                    elements: [normalBtn],
                    preflightCheck: { false }
                )
                expect(blockedBy1P == nil && blockedBySettings == nil && blockedNoPerm == nil,
                       "CUA-12：保护名单应用、隐私设置页与未授权状态均静默拦截返回 nil")

                // 4. 后台独立窗口图带 targetPid/windowId 坐标锚点，且 SoM 仍按相同逻辑生成
                let bgProcessed = syntheticImg.flatMap {
                    ScreenCaptureHelper.processCapturedImage(
                        image: $0,
                        logicalBounds: logicalBounds,
                        frontmostApp: normalApp,
                        windowTitle: "后台窗口",
                        elements: [normalBtn],
                        targetPid: 4242,
                        windowId: 77
                    )
                }
                expect(bgProcessed?.coordinateSpace.targetPid == 4242 &&
                       bgProcessed?.coordinateSpace.windowId == 77 &&
                       bgProcessed?.somElements.map(\.id) == ["e2"],
                       "CUA-12：后台窗口截图坐标空间锚定 targetPid=4242/windowId=77，SoM 脱敏不变")
            }

            // CUA-13: 输入聚焦防呆、CUAExecutor 原子动作解析、[focused] 透出、open_app 别名与 target 脱敏日志
            do {
                // 1) clickElement 输入控件聚焦策略
                expect(DesktopActuator.shouldForcePhysicalClickForFocus(role: "AXTextArea") &&
                       DesktopActuator.shouldForcePhysicalClickForFocus(role: "AXTextField") &&
                       DesktopActuator.shouldForcePhysicalClickForFocus(role: "AXSearchField") &&
                       DesktopActuator.shouldForcePhysicalClickForFocus(role: "AXComboBox") &&
                       DesktopActuator.shouldForcePhysicalClickForFocus(role: "AXWebArea") &&
                       !DesktopActuator.shouldForcePhysicalClickForFocus(role: "AXButton"),
                       "CUA-13：输入类控件强制走聚焦+真实点击，普通按钮保持 AXPress 优先")

                // 2) type_text / click(左/右键) / scroll(direction) / wait 原子参数解析 + isSecure 拦截
                let byId = try? CUAExecutor.parseAction(name: "type_text", args: ["text": "hello", "element_id": "e5", "submit": true])
                let byPoint = try? CUAExecutor.parseAction(name: "type_text", args: ["text": "world", "x": 640, "y": 920, "submit": "false"])
                let rightClick = try? CUAExecutor.parseAction(name: "click", args: ["x": 300, "y": 400, "button": "right", "clicks": 1])
                let scrollDown = try? CUAExecutor.parseAction(name: "scroll", args: ["direction": "down", "amount": 5])
                let waitClamped = try? CUAExecutor.parseAction(name: "wait", args: ["ms": 9999])
                expect(byId == .typeText(text: "hello", submit: true, elementId: "e5", x: nil, y: nil) &&
                       byPoint == .typeText(text: "world", submit: false, elementId: nil, x: 640, y: 920) &&
                       rightClick == .clickPoint(x: 300, y: 400, clicks: 1, button: "right") &&
                       scrollDown == .scroll(dx: 0, dy: -5) &&
                       waitClamped == .wait(ms: 3000),
                       "CUA-13：CUAExecutor.parseAction 正确解析 type_text、click(right)、scroll(direction) 与 wait 钳制")

                let secObs = makeObs(elements: [
                    DesktopElement(id: "e1", role: "AXSecureTextField", title: "密码", description: "", value: "", centerX: 100, centerY: 100, enabled: true, isSecure: true),
                    DesktopElement(id: "e2", role: "AXTextArea", title: "消息", description: "", value: "", centerX: 200, centerY: 200, enabled: true, isSecure: false, focused: true)
                ])
                expect(CUASafetyGuard.evaluate(action: .typeText(text: "123", submit: false, elementId: "e1"), observation: secObs).tier == .red &&
                       CUASafetyGuard.evaluate(action: .typeText(text: "hi", submit: true, elementId: "e2"), observation: secObs).tier == .green,
                       "CUA-13：type_text(element_id) 对 isSecure 控件红灯拦截、普通输入框绿灯放行")

                // 3) [focused] 状态透出
                let focusedCtx = DesktopObserver.buildPromptContext(
                    frontmostApp: secObs.frontmostApp,
                    windowTitle: "Chat",
                    windowFrame: secObs.windowFrame,
                    visibleApps: secObs.visibleApps,
                    elements: secObs.elements,
                    axAuthorized: true
                )
                expect(focusedCtx.contains("[e2] AXTextArea") && focusedCtx.contains("[focused]"),
                       "CUA-13：DesktopObserver 在 KeyInputs/Elements 中透出 [focused] 状态")

                // 4) open_app 别名映射与已运行应用模糊匹配
                let tgCandidates = DesktopActuator.resolveAppCandidates(for: "TG")
                let wxCandidates = DesktopActuator.resolveAppCandidates(for: "微信")
                expect(tgCandidates.contains("Telegram") &&
                       wxCandidates.contains("WeChat") &&
                       DesktopActuator.matchesRunningApp(candidateLower: "telegram", localizedName: "Telegram", bundleId: "ru.keepcoder.Telegram") &&
                       DesktopActuator.matchesRunningApp(candidateLower: "ru.keepcoder.telegram", localizedName: "Telegram", bundleId: "ru.keepcoder.Telegram"),
                       "CUA-13：open_app 支持 TG/微信等别名映射及已运行应用名称/bundleId 匹配")

                // 4b) 后台目标参数解析与 mode 路由
                let boundTarget = CUAExecutor.parseTarget(args: ["app": "TextEdit", "window_id": 77, "mode": "background"])
                let noModeTarget = CUAExecutor.parseTarget(args: ["window_id": 88])
                let fgTarget = CUAExecutor.parseTarget(args: ["app": "TextEdit", "mode": "foreground"])
                let bgSpaceSource = makeObs()
                let bgSpace = ScreenshotCoordinateSpace(
                    originX: 0, originY: 0, logicalWidth: 1200, logicalHeight: 800,
                    imageWidth: 1200, imageHeight: 800, targetPid: 4242, windowId: 77
                )
                let bgObsBound = DesktopObservation(
                    timestamp: Date(), frontmostApp: bgSpaceSource.frontmostApp, windowTitle: bgSpaceSource.windowTitle,
                    windowFrame: bgSpaceSource.windowFrame, visibleApps: bgSpaceSource.visibleApps, elements: bgSpaceSource.elements,
                    axAuthorized: true, promptContext: "", coordinateSpace: bgSpace,
                    targetApp: VisibleAppInfo(name: "TextEdit", bundleId: "com.apple.TextEdit", pid: 4242),
                    targetWindow: DesktopWindowInfo(windowId: 77, pid: 4242, app: "TextEdit",
                                                    bundleId: "com.apple.TextEdit", title: "后台", frame: CGRect(x: 0, y: 0, width: 1200, height: 800),
                                                    isFrontmost: false, onScreen: true)
                )
                let resolvedBg = DesktopActuator.resolveTarget(boundTarget, observation: bgObsBound)
                let noWindowTarget = CUAExecutor.parseTarget(args: ["app": "TextEdit"])
                let missingObs = makeObs()
                let resolvedNoWindow = DesktopActuator.resolveTarget(noWindowTarget, observation: missingObs)
                expect(boundTarget.app == "TextEdit" && boundTarget.windowId == 77 && boundTarget.mode == .background &&
                       fgTarget.mode == .foreground &&
                       resolvedBg.pid == 4242 && resolvedBg.mode == .background &&
                       DesktopActuator.resolveTarget(noModeTarget, observation: missingObs).windowId == 88 &&
                       DesktopActuator.resolveTarget(fgTarget, observation: bgObsBound).mode == .foreground &&
                       resolvedNoWindow.mode == .foreground,
                       "CUA-13：app/window_id/mode 解析正确，绑定目标默认 background 且 foreground 显式降级不被后台观察覆盖")

                // 5) CUAExecutor 步级审计日志脱敏（严禁写入 type_text 明文）
                let secretPlaintext = "SUPER_SECRET_CHAT_MESSAGE_98765"
                let stepAct = MockActuator()
                let targetLog = tempLog + ".target"
                defer { try? FileManager.default.removeItem(atPath: targetLog) }
                let stepExec = CUAExecutor(observer: MockObserver(secObs), actuator: stepAct, logPath: targetLog)
                let targetSem = DispatchSemaphore(value: 0)
                let respBox = OSAllocatedUnfairLock<[String: Any]?>(initialState: nil)
                stepExec.executeSingleAction(
                    actionName: "type_text",
                    args: ["text": secretPlaintext, "submit": true, "element_id": "e2"]
                ) { r in
                    respBox.withLock { $0 = r }
                    targetSem.signal()
                }
                _ = targetSem.wait(timeout: .now() + 5)
                let targetLogContent = (try? String(contentsOfFile: targetLog, encoding: .utf8)) ?? ""
                expect((respBox.withLock { $0 }?["ok"] as? Bool) == true &&
                       targetLogContent.contains("\"target\":\"text(target=e2,len=\(secretPlaintext.count),submit=true)\"") &&
                       !targetLogContent.contains(secretPlaintext),
                       "CUA-13：CUAExecutor 步级审计落盘 cua.jsonl 保留脱敏 target 且严禁写入 type_text 明文")
            }

            // CUA-14: ExternalAgentRunner（stream-json 解析、0600 临时 MCP 配置、mock 子进程执行与 cancel SIGTERM）
            do {
                let initEv = ExternalAgentRunner.parseStreamJSONLine(#"{"type":"system","subtype":"init","model":"claude-sonnet-5-5"}"#)
                let toolEv = ExternalAgentRunner.parseStreamJSONLine(#"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"mcp__desktop__desktop_observe","input":{"include_screenshot":true}}]}}"#)
                let txtEv = ExternalAgentRunner.parseStreamJSONLine(#"{"type":"assistant","message":{"content":[{"type":"text","text":"当前前台是 Finder"}]}}"#)
                let resEv = ExternalAgentRunner.parseStreamJSONLine(#"{"type":"result","is_error":false,"num_turns":2,"result":"当前前台是 Finder"}"#)
                expect(initEv == .initSession(model: "claude-sonnet-5-5") &&
                       toolEv == .toolUse(name: "mcp__desktop__desktop_observe", detail: "正在查看屏幕…") &&
                       txtEv == .assistantText("当前前台是 Finder") &&
                       resEv == .result(ok: true, text: "当前前台是 Finder", numTurns: 2),
                       "CUA-14：ExternalAgentRunner 精确解析 stream-json 各类事件")

                let mcpCfgPath = ExternalAgentRunner.writeTempMCPConfig(
                    pythonPath: "/usr/bin/python3",
                    scriptPath: "/tmp/cua_mcp_server.py",
                    socketPath: "/tmp/cua.sock"
                )
                var mcpPermOK = false
                if let mcpCfgPath {
                    defer { try? FileManager.default.removeItem(atPath: mcpCfgPath) }
                    var st = stat()
                    if stat(mcpCfgPath, &st) == 0 {
                        mcpPermOK = (st.st_mode & 0o777) == 0o600
                    }
                }
                expect(mcpPermOK, "CUA-14：临时 MCP 配置文件权限严格为 0600")

                // 用临时 mock 脚本验证 ExternalAgentRunner 进程拉起、进度事件与 result 提取
                let mockScript = NSTemporaryDirectory() + "mr-mock-agent-\(UUID().uuidString).sh"
                let runnerLog = tempLog + ".runner"
                defer {
                    try? FileManager.default.removeItem(atPath: mockScript)
                    try? FileManager.default.removeItem(atPath: runnerLog)
                }
                let scriptBody = """
                #!/bin/sh
                case "$*" in *synthetic-excerpt*) exit 4;; esac
                /usr/bin/grep -q 'synthetic-excerpt' || exit 5
                echo '{"type":"system","subtype":"init","model":"mock-claude"}'
                echo '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"mcp__desktop__desktop_observe","input":{}}]}}'
                echo '{"type":"result","is_error":false,"num_turns":1,"result":"桌面状态正常"}'
                """
                try? scriptBody.write(toFile: mockScript, atomically: true, encoding: .utf8)
                chmod(mockScript, 0o755)

                let runner = ExternalAgentRunner(socketPath: "/tmp/nonexistent.sock", logPath: runnerLog)
                let runnerCfg = DesktopAgentConfig(
                    enabled: true,
                    externalAgentCommand: mockScript,
                    externalAgentArgs: [],
                    externalAgentModel: "",
                    maxTurns: 10,
                    timeoutSeconds: 10
                )
                let progBox = OSAllocatedUnfairLock<[CUAProgressEvent]>(initialState: [])
                let runResBox = OSAllocatedUnfairLock<CUAExecutionResult?>(initialState: nil)
                let runSem = DispatchSemaphore(value: 0)
                runner.run(
                    prompt: "检查桌面\n\n[当前屏幕上下文]\n摘录: synthetic-excerpt",
                    config: runnerCfg,
                    onProgress: { ev in progBox.withLock { $0.append(ev) } },
                    completion: { res in runResBox.withLock { $0 = res }; runSem.signal() }
                )
                _ = runSem.wait(timeout: .now() + 5)
                let runRes = runResBox.withLock { $0 }
                let audit = try? String(contentsOfFile: runnerLog, encoding: .utf8)
                expect(runRes?.ok == true && audit?.contains("synthetic-excerpt") == false,
                       "L1：桌面助手经 stdin 接收，参数和审计不含摘录")
                let progEvents = progBox.withLock { $0 }
                let hasStep = progEvents.contains {
                    if case .step(1, 10, "正在查看屏幕…") = $0 { return true }
                    return false
                }
                expect(runRes?.ok == true &&
                       runRes?.status == "finished" &&
                       runRes?.model == "mock-claude" &&
                       runRes?.stepsCompleted == 1 &&
                       runRes?.message == "桌面状态正常" &&
                       hasStep,
                       "CUA-14：ExternalAgentRunner 拉起子进程流式解析进度与最终结果成功")

                // 验证 cancel() 向子进程发送 SIGTERM 立即终止
                let slowScript = NSTemporaryDirectory() + "mr-slow-agent-\(UUID().uuidString).sh"
                defer { try? FileManager.default.removeItem(atPath: slowScript) }
                let slowBody = "#!/bin/sh\nsleep 10\n"
                try? slowBody.write(toFile: slowScript, atomically: true, encoding: .utf8)
                chmod(slowScript, 0o755)

                let cancelRunner = ExternalAgentRunner(socketPath: "/tmp/nonexistent.sock", logPath: runnerLog)
                let cancelCfg = DesktopAgentConfig(enabled: true, externalAgentCommand: slowScript, maxTurns: 5, timeoutSeconds: 30)
                let cancelBox = OSAllocatedUnfairLock<CUAExecutionResult?>(initialState: nil)
                let cancelSem = DispatchSemaphore(value: 0)
                cancelRunner.run(prompt: "慢任务", config: cancelCfg) { res in
                    cancelBox.withLock { $0 = res }
                    cancelSem.signal()
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) {
                    cancelRunner.cancel()
                }
                _ = cancelSem.wait(timeout: .now() + 5)
                let cancelRes = cancelBox.withLock { $0 }
                expect(cancelRes?.ok == false && cancelRes?.status == "cancelled",
                       "CUA-14：ExternalAgentRunner.cancel() 发送 SIGTERM 立即取消子进程")
            }

            // PERM-1: PermissionManager 分层与老用户零弹窗静默启动策略
            do {
                expect(PermissionKind.accessibility.tier == .core &&
                       PermissionKind.inputMonitoring.tier == .core &&
                       PermissionKind.microphone.tier == .optional &&
                       PermissionKind.screenRecording.tier == .optional,
                       "PERM-1：四项权限分层正确（辅助功能/输入监听为核心，麦克风/屏幕录制为可选）")

                expect(PermissionManager.shouldPresentOnboardingOnLaunch(coreAllGranted: true, onboardingFlag: false, recentlySkipped: false) == false &&
                       PermissionManager.shouldPresentOnboardingOnLaunch(coreAllGranted: true, onboardingFlag: true, recentlySkipped: false) == true &&
                       PermissionManager.shouldPresentOnboardingOnLaunch(coreAllGranted: false, onboardingFlag: false, recentlySkipped: false) == true &&
                       PermissionManager.shouldPresentOnboardingOnLaunch(coreAllGranted: false, onboardingFlag: false, recentlySkipped: true) == false,
                       "PERM-1：核心权限就绪时严格静默（0 窗口），缺失或 --onboarding 时弹出引导")
            }
        }

        print(failures == 0 ? "SELF-TEST PASS" : "SELF-TEST FAIL (\(failures))")
        return failures == 0 ? 0 : 1
    }
}
