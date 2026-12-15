import Foundation
import AppKit
import CoreGraphics
import Carbon

// M5：把原 main.swift 的接线逻辑抽成可复用的服务容器，
// CLI 模式与 GUI 模式共用同一套接线，不复制两份。

func ts() -> String {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f.string(from: Date())
}

func log(_ msg: String) {
    FileHandle.standardError.write("[\(ts())] \(msg)\n".data(using: .utf8)!)
}

// MARK: - 配置读写（ConfigStore：UI 与 CLI 共用，路径可注入便于自测）

enum ConfigStore {
    /// 默认配置文件 URL（~/Library/Application Support/MiRemote/config.json）
    static func defaultURL() -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OpenXiaomiRemote")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("config.json")
    }

    /// 读配置；解析失败返回 nil（调用方决定回退策略，原文件保留未动）。
    static func load(from url: URL) -> MappingConfig? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(MappingConfig.self, from: data)
    }

    /// 只读加载（文件不存在或解析失败返回 nil，绝不创建文件）。
    /// 启动早期读 settings（遥控器 VID/PID、声卡名等）用——语音-only 模式不应因此落盘配置。
    static func loadIfExists(at path: String?) -> MappingConfig? {
        load(from: path.map { URL(fileURLWithPath: $0) } ?? defaultURL())
    }

    /// 写配置（pretty + sortedKeys，便于用户手改与 diff）。
    @discardableResult
    static func save(_ config: MappingConfig, to url: URL) -> Bool {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(config) else { return false }
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            log("配置写入失败: \(error)")
            return false
        }
    }
}

func loadOrCreateConfig(at path: String? = nil) -> MappingConfig {
    let url = path.map { URL(fileURLWithPath: $0) } ?? ConfigStore.defaultURL()
    if FileManager.default.fileExists(atPath: url.path) {
        if let loaded = ConfigStore.load(from: url) {
            let cfg = migrateConfigIfNeeded(loaded)
            if cfg.version != loaded.version, ConfigStore.save(cfg, to: url) {
                log("配置已升级到 v\(cfg.version)，已补齐内置 Profile（用户已有绑定保持不变）")
            }
            log("配置已加载: \(url.path)")
            return cfg
        }
        // Action 严格解码：未知 type/缺字段会走到这里。明确告知回退，绝不静默。
        log("配置解析失败，使用默认配置（原文件保留未动）: \(url.path)")
        return defaultConfig()   // 不覆盖用户的问题文件，便于修复
    }
    let cfg = defaultConfig()
    if ConfigStore.save(cfg, to: url) {
        log("已生成默认配置: \(url.path)")
    }
    return cfg
}

/// 分阶段迁移；每一阶段只执行一次，用户日后主动删除的 Profile 不会被补回。
func migrateConfigIfNeeded(_ input: MappingConfig) -> MappingConfig {
    guard input.version < MappingConfig.currentVersion else { return input }
    var cfg = input
    if cfg.version < 2 {
        if cfg.profiles["global"] == nil { cfg.profiles["global"] = [:] }
        for preset in Presets.all { Presets.apply(preset, to: &cfg) }
        // 导航交互的明确入口：菜单键点按开关导航模式。
        var menu = cfg.profiles["global"]?["menu"] ?? KeyBinding()
        menu.tap = .layerToggle(3)
        cfg.profiles["global"]?["menu"] = menu
        if cfg.settings.doubleMs < 150 { cfg.settings.doubleMs = 250 }
        cfg.version = 2
    }
    if cfg.version < 3 {
        var rules = cfg.voiceProfiles ?? [:]
        if rules["global"] == nil { rules["global"] = VoiceTriggerRule() }
        cfg.voiceProfiles = rules
        cfg.version = 3
    }
    if cfg.version < 4 {
        migrateToMentalModelV2(&cfg)
        cfg.version = 4
    }
    if cfg.version < 5 {
        // Home 双击不能连续执行两次“显示桌面”（结果是一来一回）；
        // 为双击设置独立语义后，MappingEngine 会在双击窗口内决断单/双击。
        var g = cfg.profiles["global"] ?? [:]
        var home = g["home"] ?? KeyBinding()
        home.double = .system("mission_control")
        g["home"] = home
        cfg.profiles["global"] = g
        cfg.version = 5
    }
    if cfg.version < 6 {
        // 支持 App 的预设曾把 Home/菜单基础槽改成聚焦、地址栏、字幕等语义，
        // 造成同一实体键随 App 变义。将有用的 App 专属动作搬到 TV 控制模式（层2），
        // 基础态回归 global；只处理内置支持 App，不动用户自建 Profile。
        let supported = Set(Presets.all.compactMap(\.bundleID))
        for profileName in supported {
            guard var profile = cfg.profiles[profileName] else { continue }
            for key in ["home", "menu"] {
                guard var binding = profile[key] else { continue }
                var layers = binding.layers ?? [:]
                if layers["2"] == nil {
                    if key == "home", let tap = binding.tap {
                        layers["2"] = tap
                    } else if key == "menu" {
                        // 旧媒体/演示预设的真正功能放在 hold；tap=导航层开关丢弃。
                        if let hold = binding.hold {
                            layers["2"] = hold
                        } else if let tap = binding.tap, tap != .layerToggle(3) {
                            layers["2"] = tap
                        }
                    }
                }
                binding.tap = nil
                binding.hold = nil
                binding.double = nil
                binding.layers = layers.isEmpty ? nil : layers
                profile[key] = binding
            }
            cfg.profiles[profileName] = profile
        }
        cfg.version = 6
    }
    if cfg.version < 7 {
        // Home 单按直接进入调度中心；移除双击，保证松开即触发、没有双击等待。
        var g = cfg.profiles["global"] ?? [:]
        var home = g["home"] ?? KeyBinding()
        home.tap = .system("mission_control")
        home.double = nil
        g["home"] = home
        cfg.profiles["global"] = g
        cfg.version = 7
    }
    if cfg.version < 8 {
        // v8：飞书聊天与会议是同一个 App，旧「飞书会议」预设把 tv.tap 占成静音，
        // 槽级覆盖直接盖掉 global 的「TV=进/出 App 控制模式」——结果是飞书里
        // 按 TV 只发静音、进不了控制模式，连带控制模式 HUD/提示条也永远不出现。
        // 这里把 TV 归还给控制模式，静音搬进控制模式的菜单键。
        // 只回收「值仍等于老预设」的那一条，用户改成别的一律不动。
        let bundle = "com.electron.lark"
        let legacyMute = Action.keyStroke(key: "d", mods: ["left_option", "left_shift"])
        if var profile = cfg.profiles[bundle], profile["tv"]?.tap == legacyMute {
            var tv = profile["tv"] ?? KeyBinding()
            tv.tap = nil
            profile["tv"] = tv
            var menu = profile["menu"] ?? KeyBinding()
            var layers = menu.layers ?? [:]
            if layers["2"] == nil { layers["2"] = legacyMute }   // 用户已占用则不动
            menu.layers = layers
            profile["menu"] = menu
            cfg.profiles[bundle] = profile
        }
        // 合并后的飞书预设按 slot 级补齐（force=false，不覆盖用户已设的槽位）。
        Presets.apply(Presets.feishu, to: &cfg)
        cfg.version = 8
    }
    if cfg.version < 10 {
        var g = cfg.profiles["global"] ?? [:]
        var home = g["home"] ?? KeyBinding()
        if home.tap == .overlay("big_picture") {
            home.tap = .system("mission_control")
            g["home"] = home
        }
        var tv = g["tv"] ?? KeyBinding()
        if tv.tap == nil || tv.tap == .layerToggle(2) || tv.tap == .overlay("big_picture") {
            tv.tap = .overlay("system_menu")
            g["tv"] = tv
        }
        cfg.profiles["global"] = g
        cfg.version = 10
    }
    return cfg
}

/// v4：按键心智模型 v2（DESIGN §3.1b）。系统导航键（Home/菜单/TV）的 base 槽位
/// 是心智模型的骨架，强制改写到 v2 语义；用户其余自定义（层内/手势/per-app）保留。
func migrateToMentalModelV2(_ cfg: inout MappingConfig) {
    var g = cfg.profiles["global"] ?? [:]

    var home = g["home"] ?? KeyBinding()
    home.tap = .system("mission_control")       // 单按立即进入调度中心
    home.hold = .overlay("tutorial")            // 当前 App 映射教程浮层
    home.double = nil
    g["home"] = home

    var menu = g["menu"] ?? KeyBinding()
    menu.tap = .overlay("window_picker")        // 窗口选择器浮层
    menu.hold = .overlay("system_menu")         // 完整系统功能菜单浮层
    menu.double = nil
    g["menu"] = menu

    var tv = g["tv"] ?? KeyBinding()
    tv.tap = .layerToggle(2)                    // 进/出 App 控制模式（层2 + HUD）
    tv.hold = .overlay("app_wheel")             // App 轮盘（停留式，DESIGN §3.1b）
    tv.double = nil                             // v2 双击不定义（TV 双击切层已被控制模式取代）
    // 层2 内 TV 不再直选数字：留空让 tap 回退 layerToggle(2)，保证「再按 TV 退出模式」。
    tv.layers?.removeValue(forKey: "2")
    g["tv"] = tv

    // 零同按原则（DESIGN §3.1b）：默认不再注入 OK hold=瞬时层；用户已设的 hold 保留。

    // 层2 音量± 由旧「数字 2/3 直选」改为「切 Agent（上一个/下一个标签）」。
    var volUp = g["volUp"] ?? KeyBinding()
    if volUp.tap == nil { volUp.tap = .system("volume_up") }
    if volUp.layers?["2"] == .keyStroke(key: "2", mods: []) {
        volUp.layers?["2"] = .tabJump(dir: 1, index: nil)
    }
    g["volUp"] = volUp
    var volDown = g["volDown"] ?? KeyBinding()
    if volDown.tap == nil { volDown.tap = .system("volume_down") }
    if volDown.layers?["2"] == .keyStroke(key: "3", mods: []) {
        volDown.layers?["2"] = .tabJump(dir: -1, index: nil)
    }
    g["volDown"] = volDown

    cfg.profiles["global"] = g

    // per-app 清理：旧预设的「TV 双击=layer_toggle(2)」与旧 TV tap 接线让位给控制模式。
    let staleTvTaps: [Action] = [
        .keyStroke(key: "return", mods: ["left_cmd", "left_shift"]),   // 旧 Ghostty 预设
        .keyStroke(key: "1", mods: []),                                 // 旧 Codex/Claude 桌面预设
    ]
    for (name, profile) in cfg.profiles where name != "global" {
        guard var tvB = profile["tv"] else { continue }
        if tvB.double == .layerToggle(2) { tvB.double = nil }
        if let tap = tvB.tap, staleTvTaps.contains(tap) { tvB.tap = nil }
        var p = profile
        p["tv"] = tvB
        cfg.profiles[name] = p
    }
}

func defaultConfig() -> MappingConfig {
    // 默认配置 = 按键心智模型 v2（DESIGN §3.1b，2026-07-19 定稿）：
    //   内容操作：方向/OK/返回原生直通（引擎保护）。
    //   同级切换：音量± = 系统音量（跟键帽一致）；控制模式内 = 切 Agent/标签。
    //   系统导航：Home 单击=调度中心（左右切桌面）、长按=映射教程浮层；
    //             菜单单击=窗口选择器浮层、长按=系统功能菜单浮层。
    //   大屏/App：TV 单击=呼出/退出大屏模式、长按=App 轮盘浮层（停留式）。
    //   零同按组合：单手拇指操作，「按住 A 再按 B」（OK+方向手势、OK 长按瞬时层）
    //   不进默认配置；引擎能力保留，供高级用户自配。层1 数据保留但默认无入口。
    var cfg = MappingConfig()
    cfg.voiceProfiles = ["global": VoiceTriggerRule()]
    cfg.profiles["global"] = [
        "up":      KeyBinding(tap: .keyStroke(key: "up_arrow", mods: []),
                              layers: ["1": .system("volume_up")]),
        "down":    KeyBinding(tap: .keyStroke(key: "down_arrow", mods: []),
                              layers: ["1": .system("volume_down")]),
        "left":    KeyBinding(tap: .keyStroke(key: "left_arrow", mods: [])),
        "right":   KeyBinding(tap: .keyStroke(key: "right_arrow", mods: [])),
        "ok":      KeyBinding(tap: .keyStroke(key: "return", mods: [])),
        "back":    KeyBinding(tap: .keyStroke(key: "delete", mods: []),
                              layers: ["1": .system("previous_app")]),
        "menu":    KeyBinding(tap: .overlay("window_picker"),
                              hold: .overlay("system_menu"),
                              layers: ["1": .system("next_app")]),
        "home":    KeyBinding(tap: .system("mission_control"),
                              hold: .overlay("tutorial"),
                              double: nil,
                              layers: ["1": .system("mission_control")]),
        // TV 单击 = 系统功能菜单浮层；
        // 长按 = App 轮盘浮层（停留式：弹出后可松手，方向选、OK/再按 TV 确认、
        // 返回取消、3s 超时自关；浮层打开期间按键走 uiCapture 路由，UI 侧实现）。
        "tv":      KeyBinding(tap: .overlay("system_menu"),
                              hold: .overlay("app_wheel"),
                              layers: ["1": .system("app_expose")]),
        // 电源长按 = 鼠标模式开关（P4：给 mouse_mode 一个开箱可达的默认入口；
        // 方向键移动指针、OK=左键。tap 保持键帽语义的显示器睡眠）。
        "power":   KeyBinding(tap: .system("display_sleep"), hold: .mouseMode),
        "volUp":   KeyBinding(tap: .system("volume_up")),
        "volDown": KeyBinding(tap: .system("volume_down")),
        "voice":   KeyBinding(tap: .voice),
    ]
    // 内置预设并入默认配置：App 控制模式绑定(层2)/多agent跳转 进 global，媒体/会议进 per-app overlay。
    // 不覆盖上面已设的槽位（apply 默认 force=false）。
    for p in Presets.all { Presets.apply(p, to: &cfg) }
    return cfg
}

// MARK: - 电平计（GUI 语音页实时电平表的数据源）

final class LevelMeterSink: PCMSink, @unchecked Sendable {
    /// 每批样本的 RMS（0…1），在 ATVV 队列上回调，消费方自行切主线程。
    var onLevel: ((Float) -> Void)?

    func streamStarted(sampleRate: Double) { onLevel?(0) }
    func write(_ samples: [Int16]) {
        guard !samples.isEmpty else { return }
        var acc = 0.0
        for s in samples { let d = Double(s); acc += d * d }
        let rms = (acc / Double(samples.count)).squareRoot() / 32768.0
        onLevel?(Float(min(1, rms)))
    }
    func streamStopped() { onLevel?(0) }
}

// MARK: - 语音链路（M1）

final class VoiceBridgeApp: ATVVBridgeDelegate {
    private let decoder = ADPCMDecoder()
    private let post: PCMPostprocessor
    private let sink: PCMSink
    private let verbose: Bool

    /// 配置位：GUI 主线程写、ATVV 队列读——锁保护（Bool 竞态读写是未定义行为，
    /// 且会话中途切换会导致 stop 侧清理判断错位，见下方会话锁存）。
    private let cfgLock = NSLock()
    private var _switchInput: Bool
    private var _doubao: Bool
    private var _standaloneASR: Bool
    /// GUI 语音页可切换（模式 A=true / 模式 B=false）。
    var switchInput: Bool {
        get { cfgLock.lock(); defer { cfgLock.unlock() }; return _switchInput }
        set { cfgLock.lock(); _switchInput = newValue; cfgLock.unlock() }
    }
    /// 是否触发豆包（模式 off=false）。
    var doubao: Bool {
        get { cfgLock.lock(); defer { cfgLock.unlock() }; return _doubao }
        set { cfgLock.lock(); _doubao = newValue; cfgLock.unlock() }
    }
    /// 是否使用自有独立 ASR 引擎（true=零 BlackHole/豆包；false=回滚 legacy_ime）。
    var standaloneASR: Bool {
        get { cfgLock.lock(); defer { cfgLock.unlock() }; return _standaloneASR }
        set { cfgLock.lock(); _standaloneASR = newValue; cfgLock.unlock() }
    }

    /// 会话锁存（cfgLock 保护）：一次语音会话实际执行过的操作。stop/结束只按锁存
    /// 状态对称清理——会话中把模式切到 off/macMic 不能跳过已做操作的回滚。
    private var sessionActive = false
    private var sessionSwitchedMic = false
    private var sessionDoubao = false
    private var sessionStandalone = false
    private(set) var remoteSpeechSession: UInt64?

    // ATVV serial queue: restart the codec, not the cumulative PCM or HUD session.
    func atvvVoiceResumed() {
        decoder.reset(predictor: 0, stepIndex: 0)
        post.reset()
    }

    func atvvVoiceCancelled() {
        guard let id = remoteSpeechSession else { return }
        remoteSpeechSession = nil
        cfgLock.withLock {
            sessionActive = false
            sessionStandalone = false
        }
        if standaloneSink?.activeSession == id { standaloneSink?.cancelStream() }
        extraOnlySink?.streamStopped()
        onVoiceActive?(false)
    }

    /// GUI 状态反馈钩子（ATVV 队列回调）。
    var onConnection: ((Bool, String?) -> Void)?
    var onVoiceActive: ((Bool) -> Void)?
    /// GUI 注入：在一次语音会话开始时，按最近的前台 App 解析快捷键。
    var resolveTriggerConfig: (() -> VoiceTriggerConfig)?

    /// 语音会话期间默认麦克风的切换目标（前缀匹配；默认 BlackHole，配置可换）。
    private let micDeviceName: String
    /// 独立 ASR 内存 PCM 收集器（standalone_asr 模式启用，零声卡依赖）。
    let standaloneSink: StandaloneSpeechSink?
    private let extraOnlySink: PCMSink?

    init(outputName: String?, wavPath: String?, gainDB: Double, verbose: Bool,
         switchInput: Bool, doubao: Bool, micDeviceName: String = "BlackHole",
         standaloneASR: Bool = true,
         standaloneSink: StandaloneSpeechSink? = nil,
         extraSink: PCMSink? = nil) {
        self.post = PCMPostprocessor(gainDB: gainDB)
        self.verbose = verbose
        self._switchInput = switchInput
        self._doubao = doubao
        self._standaloneASR = standaloneASR
        self.micDeviceName = micDeviceName
        self.standaloneSink = standaloneSink
        self.extraOnlySink = extraSink
        var sinks: [PCMSink] = [AudioBridge(deviceName: outputName)]
        if let wavPath {
            sinks.append(WAVSink(url: URL(fileURLWithPath: wavPath)))
        }
        if let extraSink { sinks.append(extraSink) }
        self.sink = sinks.count == 1 ? sinks[0] : TeeSink(sinks)
    }

    func atvvLog(_ message: String) {
        if verbose { log(message) }
    }

    func atvvConnected(deviceName: String) {
        log("已连接: \(deviceName)")
        print("READY")
        onConnection?(true, deviceName)
    }

    func atvvDisconnected(error: String?) {
        log("断开连接\(error.map { ": \($0)" } ?? "")（自动重连中）")
        onConnection?(false, nil)
    }

    func atvvVoiceStarted() {
        log("语音开始")
        onVoiceActive?(true)
        restoreWork?.cancel()
        restoreWork = nil
        // 会话锁存：本会话按此刻的配置执行并记录实际做过的操作，
        // 结束/stop 只按锁存值对称回滚（会话中途改配置不影响本会话清理）。
        let (wantSwitch, wantDoubao, wantStandalone): (Bool, Bool, Bool) = {
            cfgLock.lock(); defer { cfgLock.unlock() }
            sessionActive = true
            sessionSwitchedMic = false   // 真正切换后才置位，见 atvvAudioFrame 的 pendingMicSwitch 分支
            let useStandalone = _standaloneASR && standaloneSink != nil && _switchInput
            sessionStandalone = useStandalone
            sessionDoubao = useStandalone ? false : _doubao
            return (useStandalone ? false : _switchInput, sessionDoubao, useStandalone)
        }()
        // 抖动幽灵会话（有 START/STOP 但零音频帧）不做任何有副作用的操作：
        // 麦克风切换和豆包触发一样，等第一个真实音频帧到达再执行——否则遥控器
        // BLE START/STOP 每次抖动都会拿系统默认输入设备开刀一次，Bluetooth 耳机
        // 据此重新协商音频 profile，每次都炸出一下可闻的杂音。
        pendingMicSwitch = wantSwitch
        pendingTrigger = wantDoubao
        cfgLock.lock(); triggered = false; cfgLock.unlock()
        decoder.reset(predictor: 0, stepIndex: 0)
        post.reset()
        if wantStandalone {
            standaloneSink?.streamStarted(sampleRate: 16000)
            remoteSpeechSession = standaloneSink?.activeSession
            extraOnlySink?.streamStarted(sampleRate: 16000)
        } else {
            sink.streamStarted(sampleRate: 16000)
        }
    }

    private var restoreWork: DispatchWorkItem?
    private var pendingMicSwitch = false
    private var pendingTrigger = false
    private var triggered = false

    func atvvVoiceStopped() {
        log("语音结束")
        onVoiceActive?(false)
        pendingMicSwitch = false
        pendingTrigger = false
        let (didSwitch, didDoubao, didTrigger, didStandalone): (Bool, Bool, Bool, Bool) = {
            cfgLock.lock(); defer { cfgLock.unlock() }
            let r = (sessionSwitchedMic, sessionDoubao, triggered, sessionStandalone)
            sessionActive = false
            sessionSwitchedMic = false
            sessionDoubao = false
            sessionStandalone = false
            return r
        }()
        if didStandalone {
            if let id = remoteSpeechSession, standaloneSink?.activeSession == id { standaloneSink?.streamStopped() }
            remoteSpeechSession = nil
            extraOnlySink?.streamStopped()
            return
        }
        if didDoubao && didTrigger { VoiceTrigger.end() } // 只有真正触发过才停
        if didSwitch {
            // 延迟还原麦克风：给识别收尾留 1.2s，期间听到的是 BlackHole 静音而非环境音
            let work = DispatchWorkItem {
                DefaultInput.restore()
                log("默认麦克风已还原")
            }
            restoreWork = work
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.2, execute: work)
        }
        sink.streamStopped()
    }

    /// 服务停止兜底：语音会话仍在进行时按锁存状态强制收尾
    ///（松开触发键、还原默认麦克风），防止 stop 后修饰键粘住/麦克风停在 BlackHole。
    func forceEndSessionIfActive() {
        let hadPendingMicRestore = restoreWork != nil
        restoreWork?.cancel()
        restoreWork = nil
        pendingMicSwitch = false
        pendingTrigger = false
        let (active, didSwitch, didStandalone): (Bool, Bool, Bool) = {
            cfgLock.lock(); defer { cfgLock.unlock() }
            let r = (sessionActive, sessionSwitchedMic, sessionStandalone)
            sessionActive = false
            sessionSwitchedMic = false
            sessionDoubao = false
            sessionStandalone = false
            return r
        }()
        if active {
            log("服务停止：语音会话仍在进行，强制收尾")
            onVoiceActive?(false)
            if didStandalone {
                if let id = remoteSpeechSession, standaloneSink?.activeSession == id { standaloneSink?.cancelStream() }
                remoteSpeechSession = nil
                extraOnlySink?.streamStopped()
            } else {
                sink.streamStopped()
            }
        }
        // 即使 ATVV 已先发 VoiceStopped，普通 end 仍可能在等待最短按住/去抖；
        // 服务停止必须无条件取消延迟并同步补 keyUp/恢复输入法。
        if !didStandalone {
            VoiceTrigger.shutdown()
        }
        if didSwitch || hadPendingMicRestore {
            DefaultInput.restore()
        }
    }

    func atvvAudioFrame(_ frame: Data, sync: (predictor: Int16, stepIndex: Int)?) {
        let isStandalone: Bool = {
            cfgLock.lock(); defer { cfgLock.unlock() }
            return sessionStandalone
        }()
        if !isStandalone {
            if pendingMicSwitch {
                pendingMicSwitch = false
                let engaged = DefaultInput.engage(deviceName: micDeviceName)
                cfgLock.lock(); sessionSwitchedMic = engaged; cfgLock.unlock()
                log(engaged
                    ? "默认麦克风 → \(micDeviceName)"
                    : "切换默认麦克风失败（未找到 \(micDeviceName)*，未装虚拟声卡？语音出字不可用，按键功能不受影响）")
            }
            if pendingTrigger {
                pendingTrigger = false
                cfgLock.lock(); triggered = true; cfgLock.unlock()
                VoiceTrigger.begin(config: resolveTriggerConfig?())
            }
        }
        if let sync {
            decoder.reset(predictor: sync.predictor, stepIndex: sync.stepIndex)
        }
        let pcm = post.process(decoder.decode(frame))
        if isStandalone {
            guard let id = remoteSpeechSession, standaloneSink?.activeSession == id else { return }
            standaloneSink?.write(pcm)
            extraOnlySink?.write(pcm)
        } else {
            sink.write(pcm)
        }
    }
}

// MARK: - M2 按键映射接线

final class KeyMapperApp: HIDEngineDelegate, MappingEngineDelegate {
    let runner = ActionRunner()
    var engine: MappingEngine!
    let verbose: Bool

    /// GUI 状态反馈钩子。
    var onLayerChanged: ((Int) -> Void)?
    var onSeizeState: ((Bool) -> Void)?
    /// 引擎路径上的每个按键事件（GUI「按下即亮」）。回调线程=事件来源线程。
    var onButtonEvent: ((ButtonEvent) -> Void)?
    var onActiveApplication: ((String?) -> Void)?

    /// 最近一个「非本进程」的前台应用（防止本 App 自己的设置窗口污染 per-app profile）。
    private(set) var lastExternalApplication: NSRunningApplication?

    /// 外部 App 的 MRU 栈（最新在前，最多 3 个；[0]=当前前台，[1]=上一个）。
    /// 主线程维护（NSWorkspace 通知在主线程投递）；App 轮盘 UI 直接读，
    /// `app_mru_back` 动作经主线程走 activateMRUBack()。
    private(set) var mruExternalApplications: [NSRunningApplication] = []
    private static let mruCapacity = 5   // App 轮盘容量（五大 App 目标，DESIGN §3.1b）

    /// MRU 压栈纯逻辑（自测覆盖）：去重后插到栈顶，截断到 cap。
    static func mruPush(_ stack: [String], _ id: String, cap: Int = mruCapacity) -> [String] {
        var next = stack.filter { $0 != id }
        next.insert(id, at: 0)
        if next.count > cap { next.removeLast(next.count - cap) }
        return next
    }

    /// MRU 回切目标纯逻辑（自测覆盖）：栈顶是当前前台，目标 = 第一个非当前项。
    static func mruBackTarget(_ stack: [String], current: String?) -> String? {
        stack.first { $0 != current }
    }

    private func pushMRU(_ app: NSRunningApplication) {
        mruExternalApplications.removeAll {
            $0.processIdentifier == app.processIdentifier || $0.isTerminated
        }
        mruExternalApplications.insert(app, at: 0)
        if mruExternalApplications.count > Self.mruCapacity {
            mruExternalApplications.removeLast(mruExternalApplications.count - Self.mruCapacity)
        }
    }

    /// `app_mru_back`：切到上一个外部 App（栈里第一个非当前前台且仍存活的）。主线程调用。
    func activateMRUBack() {
        let currentPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard let target = mruExternalApplications.first(where: {
            !$0.isTerminated && $0.processIdentifier != currentPid
        }) else {
            log("app_mru_back：无可回切的上一个 App")
            return
        }
        WindowSwitcher.activateApplication(target)
    }

    /// 前台切换 observer token：stop/deinit 时移除，防旧服务泄漏与回调叠加。
    private var activateObserver: NSObjectProtocol?

    init(config: MappingConfig, verbose: Bool) {
        self.verbose = verbose
        engine = MappingEngine(config: config, runner: runner, delegate: self)
        // 启动时用当前前台 app seed（忽略自己）。
        let myPid = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != myPid {
            lastExternalApplication = front
            pushMRU(front)
            engine.setActiveProfile(front.bundleIdentifier)
            onActiveApplication?(front.bundleIdentifier)
        }
        // 前台 app 变化 → 自动切 profile。忽略本进程（设置窗口拿到前台不改 profile）。
        activateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != myPid else { return }
            self.lastExternalApplication = app
            self.pushMRU(app)
            self.engine.setActiveProfile(app.bundleIdentifier)
            self.onActiveApplication?(app.bundleIdentifier)
        }
    }

    /// 服务停止时显式解除通知订阅（closure observer 强持有直至 remove）。
    func invalidate() {
        if let activateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activateObserver)
        }
        activateObserver = nil
    }

    deinit { invalidate() }

    func hidLog(_ message: String) { if verbose { log("HID \(message)") } }
    func hidButton(_ event: ButtonEvent) {
        if verbose { log("KEY \(event.key.rawValue) \(event.isDown ? "↓" : "↑")") }
        onButtonEvent?(event)
        // M5 v2：Home 长按教程浮层改走引擎的 hold=.overlay("tutorial") 常规路径，
        // 浮层打开后由 uiCapture 捕获后续按键（含再按 Home 关闭）。
        engine.handle(event)
    }

    func hidSeizeState(_ exclusive: Bool) {
        log(exclusive ? "按键已独占接管" : "按键降级为监听模式（系统仍会响应原始按键）")
        onSeizeState?(exclusive)
    }
    func mappingLog(_ message: String) { if verbose { log("MAP \(message)") } }
    private let layerLock = NSLock()
    private var _activeLayer = 0
    var activeLayer: Int {
        layerLock.lock(); defer { layerLock.unlock() }
        return _activeLayer
    }
    func layerChanged(_ layer: Int) {
        layerLock.lock(); _activeLayer = layer; layerLock.unlock()
        log("层 → \(layer)")
        onLayerChanged?(layer)
    }
}

/// 主线程写配置/前台 App，蓝牙队列读；用锁隔离跨线程状态。
private final class VoiceRuleStore: @unchecked Sendable {
    private let lock = NSLock()
    private var rules: [String: VoiceTriggerRule]?
    private var bundleID: String?

    func update(config: MappingConfig) {
        lock.lock(); rules = config.voiceProfiles; lock.unlock()
    }

    func update(bundleID: String?) {
        lock.lock(); self.bundleID = bundleID; lock.unlock()
    }

    func resolve() -> VoiceTriggerConfig {
        lock.lock()
        let snapshotRules = rules
        let snapshotBundle = bundleID
        lock.unlock()
        return VoiceTriggerRouting.resolve(snapshotRules, bundleID: snapshotBundle)
    }
}

/// IOHID 监听通道的过滤器：只放行"系统天然忽略"的键（如 back 0xF1），
/// 其余键由 hidutil 中转 + CGEventTap 处理，这里放行会造成双触发。
final class IOHIDOnlyFilter: HIDEngineDelegate {
    let target: KeyMapperApp
    let allowed: Set<RemoteKey> = [.back]
    /// 所有原始按键事件（含被过滤不进引擎的），GUI「识别按键」学习模式用。
    var onRawButton: ((ButtonEvent) -> Void)?
    init(_ target: KeyMapperApp) { self.target = target }
    func hidLog(_ message: String) { target.hidLog(message) }
    func hidButton(_ event: ButtonEvent) {
        target.hidLog("IOHID读到 \(event.key.rawValue) \(event.isDown ? "↓" : "↑")")
        onRawButton?(event)
        if allowed.contains(event.key) { target.hidButton(event) }
    }
    func hidSeizeState(_ exclusive: Bool) {} // 监听模式，无独占概念
}

// MARK: - 服务容器（CLI/GUI 共用的接线）

/// 一次性组装语音链路 + 按键映射链路，start/stop 生命周期成对。
/// GUI 与 CLI 共用；差异只在 Options 与事件钩子。
final class AppServices: @unchecked Sendable {

    struct Options {
        var outputName: String? = "BlackHole 2ch"
        /// CLI --output 显式给过（显式值优先于 config settings.voiceOutputDevice）。
        var outputExplicit = false
        /// CLI --trigger-key/--trigger-mode/--ime 的覆盖记录（nil=未给 → 用配置或内置默认）。
        var cliTriggerKey: String?
        var cliTriggerMode: String?
        var cliIMEGiven = false
        var cliIME: String?
        var wavPath: String?
        var gainDB: Double = 0
        var verbose = false
        var switchInput = true
        var doubao = false
        var keys = false
        /// GUI 开启；CLI 保留 --trigger-key/--trigger-mode/--ime 的全局覆盖行为。
        var perAppVoiceRouting = false
        var configPath: String?
        /// GUI 附加：电平表 sink
        var levelSink: PCMSink?
        /// CLI 显式指定 --voice-mode standalone_asr|legacy_ime（nil = 读 config.json 默认 standalone_asr）
        var voiceModeOverride: String?
        /// 可注入 UserDefaults，供自测隔离测试持久化逻辑而不污染宿主偏好。
        var userDefaults: UserDefaults = .standard
    }

    let options: Options
    let voiceApp: VoiceBridgeApp
    let bridge: ATVVBridge
    let health = HealthMonitor()
    /// 等待批准提醒：本地 socket 收 Claude Code hook 事件（GUI/CLI 服务模式都监听）。
    let eventListener = EventListener()
    let cuaObserver = DesktopObserver()
    let cuaExecutor = CUAExecutor()
    let externalAgentRunner = ExternalAgentRunner()
    let executionHistory = ExecutionHistory()
    let cuaSocketServer = CUASocketServer()
    @MainActor let cuaHUD = CUAHUDController()
    let standaloneSink = StandaloneSpeechSink()
    private(set) var localMicCapture: LocalMicCapture?
    @MainActor private var globalHotkey: GlobalVoiceHotkey?
    @MainActor var voiceHUD: VoiceHUDController? {
        didSet {
            voiceHUD?.defaultTargetProvider = { [weak self] in
                self?.resolvedDefaultVoiceTarget() ?? .friday
            }
            voiceHUD?.confirmBeforeSendProvider = { [weak self] in
                self?.currentASRSettings().loop.confirmBeforeSend ?? true
            }
            voiceHUD?.refineConfigProvider = { [weak self] in
                self?.currentRefineConfig() ?? ASRRefineConfig()
            }
            voiceHUD?.visibleTargetsProvider = { [weak self] in
                VoiceTarget.visibleTargets(
                    webhookEnabled: self?.currentASRSettings().loop.customWebhook.enabled ?? false)
            }
            voiceHUD?.onCancelRecording = { [weak self] session in
                self?.bridge.cancelRemoteRecording(session: session)
            }
            voiceHUD?.onCaptureChanged = { [weak self] _ in
                self?.updateOverlayCapture()
            }
            voiceHUD?.onSendToAgent = { [weak self] run, payload, token in
                self?.dispatchAgentSend(run, payload: payload, token: token)
            }
            voiceHUD?.onInjectWindow = { [weak self] run in
                self?.dispatchWindowInject(run)
            }
            voiceHUD?.onDidSendToTarget = { [weak self] target in
                self?.recordLastVoiceTarget(target)
            }
            voiceHUD?.syncTargetFromConfig(resolvedDefaultVoiceTarget())
        }
    }

    @MainActor
    private func updateOverlayCapture() {
        if let hud = voiceHUD, hud.isCapturingRemoteKeys {
            keyMapper?.engine.setOverlayCapture { [weak hud] event in
                MainActor.assumeIsolated { hud?.handleRemoteKey(event) }
            }
        } else if cuaHUD.isConfirming {
            keyMapper?.engine.setOverlayCapture { [weak cuaHUD] event in
                MainActor.assumeIsolated { cuaHUD?.handleRemoteKey(event) }
            }
        } else if cuaHUD.isShowingReport {
            keyMapper?.engine.setOverlayCapture { [weak cuaHUD] event in
                MainActor.assumeIsolated { cuaHUD?.handleRemoteKey(event) }
            }
        } else if cuaHUD.isRunning {
            keyMapper?.engine.setOverlayCapture { [weak cuaHUD] event in
                MainActor.assumeIsolated { cuaHUD?.handleRemoteKey(event) }
            }
        } else {
            keyMapper?.engine.setOverlayCapture(nil)
        }
    }
    private let asrLock = NSLock()
    private var asrConfig = StandaloneASRConfig()
    private var refineConfig = ASRRefineConfig()
    private var desktopAgentConfig = DesktopAgentConfig()
    private var loopSettings = VoiceLoopSettings()
    private var lastConfigDefaultTarget: VoiceTarget = .friday
    private var agentTriggerMode = "layer2_voice"
    private var globalHotkeyName: String? = nil
    private(set) var keyMapper: KeyMapperApp?
    private(set) var tapEngine: TapEngine?
    private(set) var hidFilter: IOHIDOnlyFilter?
    private(set) var hidEngine: HIDEngine?
    private(set) var started = false
    private let voiceRuleStore = VoiceRuleStore()
    private var configWatcher: ConfigWatcher?
    var onExternalConfigReloaded: ((MappingConfig) -> Void)?
    /// 睡眠/唤醒/设备事件的 observer tokens：stop 时逐个移除（否则旧服务无法释放、
    /// 重新 start 会叠加回调；闭包内一律弱捕获 tap/km 作为第二道防线）。
    private var workspaceObservers: [NSObjectProtocol] = []

    /// 启动期语音触发三级合并（纯函数，供自测）：内置默认 ← 配置 global 规则 ← CLI 标志。
    /// cliIME 双层 Optional：nil=CLI 未给；.some(nil)=--ime none（不切输入法）；.some(v)=指定前缀。
    static func startupVoiceTriggerConfig(globalRule: VoiceTriggerRule?,
                                          cliKey: String?, cliMode: String?,
                                          cliIME: String??) -> VoiceTriggerConfig {
        var cfg = VoiceTriggerRouting.resolve(globalRule.map { ["global": $0] }, bundleID: nil)
        if let cliKey, VoiceTriggerConfig.keyTable[cliKey] != nil { cfg.keyName = cliKey }
        if let cliMode, let mode = VoiceTriggerConfig.Mode(rawValue: cliMode) { cfg.mode = mode }
        if let cliIME { cfg.imeBundlePrefix = cliIME }
        return cfg
    }

    init(options: Options) {
        // 启动早期只读预载配置：settings 覆盖项（VID/PID、声卡名、终端白名单）
        // 与 voiceProfiles.global 需要在各引擎构建前生效。文件缺失/坏损 → 全部内置默认。
        let preloaded = ConfigStore.loadIfExists(at: options.configPath)
        let settings = preloaded?.settings ?? MappingConfig.Settings()
        RemoteIdentity.configure(vendorID: settings.remoteVendorID,
                                 productID: settings.remoteProductID)
        FocusInput.extraTerminalBundles = Set(settings.terminalApps ?? [])
        var options = options
        if !options.outputExplicit, let dev = settings.voiceOutputDevice {
            options.outputName = dev
        }
        VoiceTrigger.config = Self.startupVoiceTriggerConfig(
            globalRule: preloaded?.voiceProfiles?["global"],
            cliKey: options.cliTriggerKey,
            cliMode: options.cliTriggerMode,
            cliIME: options.cliIMEGiven ? .some(options.cliIME) : nil)
        self.options = options
        let resolvedVoiceMode = options.voiceModeOverride
            ?? (options.doubao ? "legacy_ime" : nil)
            ?? settings.voiceMode
            ?? "standalone_asr"
        let useStandalone = resolvedVoiceMode != "legacy_ime"
        self.asrConfig = StandaloneASRConfig.from(settings: settings)
        self.refineConfig = ASRRefineConfig.from(settings: settings)
        ScreenContext.configure(settings: settings)
        self.desktopAgentConfig = DesktopAgentConfig.from(settings: settings)
        let initialLoop = VoiceLoopSettings.from(settings: settings)
        self.loopSettings = initialLoop
        self.lastConfigDefaultTarget = initialLoop.defaultTarget
        self.agentTriggerMode = settings.agentVoiceTrigger ?? "layer2_voice"
        self.globalHotkeyName = settings.globalVoiceHotkey

        voiceApp = VoiceBridgeApp(outputName: options.outputName,
                                  wavPath: options.wavPath,
                                  gainDB: options.gainDB,
                                  verbose: options.verbose,
                                  switchInput: options.switchInput,
                                  doubao: options.doubao,
                                  micDeviceName: settings.voiceOutputDevice ?? "BlackHole",
                                  standaloneASR: useStandalone,
                                  standaloneSink: standaloneSink,
                                  extraSink: options.levelSink)
        bridge = ATVVBridge(delegate: voiceApp)
        bridge.configureReleaseTail(settings)
        bridge.onReleaseTail = { [weak self] session, active in
            guard let self, self.standaloneSink.activeSession == session else { return }
            self.standaloneSink.setFinishing(active)
            DispatchQueue.main.async { [weak self] in
                guard let hud = self?.voiceHUD, hud.speechSession == session else { return }
                hud.setReleaseTail(active)
            }
        }
        bridge.onRemoteCancel = { [weak self] session in
            DispatchQueue.main.async {
                guard let hud = self?.voiceHUD, hud.speechSession == session else { return }
                hud.hide()
            }
        }
        health.log = { log("健康 \($0)") }
        voiceApp.onConnection = { [weak health] connected, _ in
            health?.setBLEConnected(connected)
        }
        wireStandaloneSpeech()
    }

    private func currentASRSettings() -> (asr: StandaloneASRConfig, loop: VoiceLoopSettings, triggerMode: String) {
        asrLock.lock(); defer { asrLock.unlock() }
        return (asrConfig, loopSettings, agentTriggerMode)
    }

    func currentRefineConfig() -> ASRRefineConfig {
        asrLock.lock(); defer { asrLock.unlock() }
        return refineConfig
    }

    func currentDesktopAgentConfig() -> DesktopAgentConfig {
        asrLock.lock(); defer { asrLock.unlock() }
        return desktopAgentConfig
    }

    private func dispatchDesktopAgent(
        _ run: ExecutionRun, payload: String,
        completion: @escaping @Sendable (CUAExecutionResult) -> Void
    ) {
        let cfg = currentDesktopAgentConfig()
        let save = historyWriter(for: run)
        log("CUA 启动外部 Agent 任务（model=\(cfg.model), maxTurns=\(cfg.maxTurns), timeout=\(Int(cfg.timeoutSeconds))s）")
        externalAgentRunner.run(
            prompt: payload,
            config: cfg,
            onProgress: { [weak self] event in
                // The completion callback saves the final report before showing it.
                switch event {
                case .finished, .failed, .cancelled: return
                default: break
                }
                DispatchQueue.main.async {
                    self?.cuaHUD.handleProgress(event)
                }
            },
            completion: { [weak self] result in
                save(result.message, result.ok ? nil : result.message, result.totalDurationMs)
                log("CUA 完成：status=\(result.status), toolCalls=\(result.stepsCompleted), ms=\(result.totalDurationMs)")
                DispatchQueue.main.async {
                    self?.cuaHUD.showReport(result)
                }
                completion(result)
            }
        )
    }

    /// 优先返回最近一次发送并记住的目标；从未发送过时回退到 config.defaultVoiceTarget。
    func resolvedDefaultVoiceTarget() -> VoiceTarget {
        if let raw = options.userDefaults.string(forKey: Prefs.lastVoiceTarget),
           let saved = VoiceTarget(rawValue: raw) {
            return saved
        }
        return currentASRSettings().loop.defaultTarget
    }

    func recordLastVoiceTarget(_ target: VoiceTarget) {
        options.userDefaults.set(target.rawValue, forKey: Prefs.lastVoiceTarget)
    }

    /// 供自测读取当前热重载后的语音设置。
    var debugASRSettings: (asr: StandaloneASRConfig, loop: VoiceLoopSettings, triggerMode: String) {
        currentASRSettings()
    }

    private func wireStandaloneSpeech() {
        standaloneSink.partialConfigProvider = { [weak self] in
            self?.currentASRSettings().asr ?? StandaloneASRConfig()
        }
        standaloneSink.onPartialResult = { [weak self] text, engine in
            DispatchQueue.main.async {
                self?.voiceHUD?.updatePartialResult(text: text, engine: engine)
            }
        }
        standaloneSink.resolveAgentMode = { [weak self] in
            guard let self else { return false }
            let (_, _, mode) = self.currentASRSettings()
            switch mode {
            case "always_agent":
                return true
            case "prefix_only":
                return false
            default: // "layer2_voice"：控制模式（层2）下按语音键直接直通 AI
                return self.keyMapper?.activeLayer == 2
            }
        }
        standaloneSink.onStarted = { [weak self] _, session in
            log("独立 ASR 开始聆听")
            DispatchQueue.main.async {
                self?.voiceHUD?.showListening(session: session)
            }
        }
        standaloneSink.onLevel = { [weak self] rms, elapsed in
            DispatchQueue.main.async {
                self?.voiceHUD?.updateLevel(rms: rms, elapsed: elapsed)
            }
        }
        standaloneSink.onDiscardedShort = { [weak self] session in
            log("语音过短（<0.25s），已忽略误触")
            DispatchQueue.main.async {
                guard self?.voiceHUD?.speechSession == session else { return }
                self?.voiceHUD?.handleShortOrEmptyAudio()
            }
        }
        standaloneSink.onCompletedPCM = { [weak self] pcmData, sampleRate, _, _, session in
            guard let self else { return }
            let (asrCfg, _, _) = self.currentASRSettings()
            DispatchQueue.main.async {
                guard self.voiceHUD?.speechSession == session else { return }
                self.voiceHUD?.showRecognizing(engineHint: "HTTP ASR")
            }
            StandaloneSpeechEngine.transcribe(
                pcmData: pcmData,
                sampleRate: sampleRate,
                config: asrCfg,
                onPartial: { [weak self] text, engine in
                    DispatchQueue.main.async {
                        guard self?.voiceHUD?.speechSession == session else { return }
                        self?.voiceHUD?.updatePartialResult(text: text, engine: engine)
                    }
                },
                onFallbackToOffline: { [weak self] in
                    log("HTTP ASR 不可达或未配置，自动降级 Apple 离线语音兜底")
                    DispatchQueue.main.async {
                        guard self?.voiceHUD?.speechSession == session else { return }
                        self?.voiceHUD?.showRecognizing(engineHint: "Apple 离线兜底")
                    }
                },
                completion: { [weak self] result in
                    guard let self else { return }
                    switch result {
                    case .success(let res):
                        log("ASR[\(res.engine.rawValue) \(res.latencyMs)ms]")
                        DispatchQueue.main.async {
                            self.voiceHUD?.handleASRResult(text: res.text, engine: res.engine, latencyMs: res.latencyMs, session: session)
                        }
                    case .failure(let err):
                        log("ASR 识别失败: \(err.localizedDescription)")
                        DispatchQueue.main.async {
                            self.voiceHUD?.handleASRFailed(err.localizedDescription, session: session)
                        }
                    }
                }
            )
        }
    }

    private func historyWriter(for run: ExecutionRun) -> @Sendable (String, String?, Int?) -> Void {
        let (asr, loop, _) = currentASRSettings()
        let tokenPaths = Set([asr.tokenPath, currentRefineConfig().tokenPath, loop.customWebhook.tokenPath])
        let secrets = tokenPaths.compactMap { CustomWebhookBridge.loadToken(from: $0) }
            + ExecutionHistory.environmentSecrets()
        return { [history = executionHistory] result, error, elapsed in
            do { try history.append(run, result: result, error: error, elapsedMs: elapsed, secrets: secrets) }
            catch { log("执行历史写入失败（\((error as NSError).code)）") }
        }
    }

    @MainActor
    private func dispatchWindowInject(_ run: ExecutionRun) {
        var record = run
        if IsSecureEventInputEnabled() {
            record.finalInput = "[安全输入，不记录内容]"
            record.voice.rawTranscript = nil
            record.voice.refinedTranscript = nil
        }
        let save = historyWriter(for: record)
        let injected = TextInjector.inject(run.finalInput)
        save(injected ? "已向当前窗口提交输入" : "", injected ? nil : "未能提交输入", nil)
        let autoReturn = currentASRSettings().loop.windowAutoReturn
        if injected && autoReturn {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60)) {
                TextInjector.postReturn()
            }
        }
    }

    private func dispatchAgentSend(_ run: ExecutionRun, payload: String, token: UUID) {
        let target = run.target
        if target == .desktopAgent {
            dispatchDesktopAgent(run, payload: payload) { _ in }
            return
        }
        let (_, loopCfg, _) = currentASRSettings()
        if target.isTwinBridgeTarget {
            sendViaTwinBridge(run, payload: payload, agentCfg: loopCfg.config(for: target), loopCfg: loopCfg, token: token)
            return
        }
        let save = historyWriter(for: run)
        CustomWebhookBridge.send(text: payload, config: loopCfg.customWebhook, dryRun: false) { [weak self] res in
            save(res.replyText ?? (res.ok ? "已投递，未返回正文" : ""),
                 res.ok ? nil : (res.errorMessage ?? "发送失败"), nil)
            guard let self else { return }
            if res.ok {
                DispatchQueue.main.async {
                    if let reply = res.replyText, !reply.isEmpty {
                        log("收到自定义 Webhook 回复")
                        self.voiceHUD?.handleAgentReply(token: token, replyText: reply)
                    } else {
                        log("已投递给自定义 Webhook")
                        self.voiceHUD?.handleAgentSentAsync(token: token, target: target)
                    }
                }
            } else {
                let err = res.errorMessage ?? "发送失败"
                log("自定义 Webhook 投递失败: \(err)")
                DispatchQueue.main.async {
                    self.voiceHUD?.handleAgentFailed(token: token, error: err)
                }
            }
        }
    }

    /// Friday / 数字分身：SSH → 已配置主机的 `t3-user-send`，stdin 投递文本。
    private func sendViaTwinBridge(_ run: ExecutionRun, payload: String,
                                   agentCfg: TwinConfig,
                                   loopCfg: VoiceLoopSettings,
                                   token: UUID) {
        let target = run.target
        let save = historyWriter(for: run)
        TwinBridge.send(
            text: payload,
            config: agentCfg,
            captureBaseline: loopCfg.waitForReply,
            dryRun: false
        ) { [weak self] res in
            if res.ok {
                if !loopCfg.waitForReply {
                    save("已异步投递（未等待回复）", nil, nil)
                    log("已异步投递给 \(target.displayName)")
                    DispatchQueue.main.async {
                        self?.voiceHUD?.handleAgentSentAsync(token: token, target: target)
                    }
                    return
                }
                log("已直通 \(target.displayName)")
                TwinBridge.pollReply(
                    baseline: res.baseline,
                    config: agentCfg,
                    maxSeconds: 90,
                    intervalSeconds: 2.0,
                    onProgress: { [weak self] elapsed in
                        DispatchQueue.main.async {
                            self?.voiceHUD?.updateSendingProgress(token: token, elapsedSeconds: elapsed)
                        }
                    },
                    onReply: { [weak self] reply in
                        save(reply?.text ?? "", reply == nil ? "已投递，等待回复超时" : nil, nil)
                        DispatchQueue.main.async {
                            if let reply {
                                self?.voiceHUD?.handleAgentReply(token: token, replyText: reply.text)
                            } else {
                                self?.voiceHUD?.handleAgentTimeout(token: token)
                            }
                        }
                    }
                )
            } else {
                let err = res.errorMessage ?? "发送失败"
                save("", err, nil)
                log("直通 \(target.displayName) 失败")
                DispatchQueue.main.async {
                    self?.voiceHUD?.handleAgentFailed(token: token, error: err)
                }
            }
        }
    }

    /// 启动全部服务（幂等）。keys 链路仅在 options.keys 时启动。
    func start() {
        guard !started else { return }
        started = true
        KeyRemapper.log = { log("HIDUTIL \($0)") }
        switch KeyRemapper.cleanResidualMapping() {
        case .cleaned(let count):
            log("检测到上次异常退出残留（\(count) 条 hidutil 中转映射），已清理")
        case .cleanFailed:
            log("检测到上次异常退出残留，但清理失败（可运行 --doctor 重试）")
        case .none, .queryFailed:
            break
        }
        if options.keys {
            let config = loadOrCreateConfig(at: options.configPath)
            voiceRuleStore.update(config: config)
            let km = KeyMapperApp(config: config, verbose: options.verbose)
            voiceRuleStore.update(bundleID: km.lastExternalApplication?.bundleIdentifier)
            km.onActiveApplication = { [weak voiceRuleStore] bundleID in
                voiceRuleStore?.update(bundleID: bundleID)
            }
            if options.perAppVoiceRouting {
                voiceApp.resolveTriggerConfig = { [weak voiceRuleStore] in
                    voiceRuleStore?.resolve() ?? VoiceTriggerConfig()
                }
            }
            // app_mru_back 动作出口：切到 MRU 栈里的上一个外部 App（P6 核心侧）。
            ActionRunner.onAppMRUBack = { [weak km] in km?.activateMRUBack() }
            let tap = TapEngine(delegate: km)
            tap.router = km.engine  // 方向键三态分流的快照来源
            let filter = IOHIDOnlyFilter(km)
            let hid = HIDEngine(delegate: filter)
            keyMapper = km
            tapEngine = tap
            hidFilter = filter
            hidEngine = hid
            health.setKeysEnabled(true)
            km.onSeizeState = { [weak health] alive in health?.setTapAlive(alive) }
            // tap 与映射是两个独立健康源：映射在位状态由 TapEngine 的安装结果直接上报。
            tap.onMappingState = { [weak health] installed in
                health?.setMappingInstalled(installed)
            }
            health.reinstallMapping = { [weak tap] in
                tap?.reinstallMapping(reason: "周期健康检查发现映射缺失")
            }
            // 暂停遥控：引擎是唯一事实源，联动 TapEngine（卸/装 hidutil 映射）
            // 与 HealthMonitor（暂停位让健康判定/自动重装豁免）。
            km.engine.onSuspendChanged = { [weak tap, weak health] suspended in
                health?.setSuspended(suspended)
                tap?.setSuspended(suspended)
            }
            // 映射生命周期：蓝牙重连后设备服务重建，hidutil 映射可能失效 → 幂等重装；
            // 设备移除 / 系统睡眠可能丢 keyUp → 复位引擎与 tap 的按压状态。
            hid.onDeviceMatched = { [weak tap] in tap?.reinstallMapping(reason: "设备重连") }
            hid.onDeviceRemoved = { [weak km, weak tap] in
                km?.engine.resetInputState(reason: "设备移除")
                tap?.resetPressState()
            }
            let wsnc = NSWorkspace.shared.notificationCenter
            workspaceObservers.append(wsnc.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak tap] _ in
                tap?.reinstallMapping(reason: "系统唤醒")
            })
            workspaceObservers.append(wsnc.addObserver(
                forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak km, weak tap] _ in
                km?.engine.resetInputState(reason: "系统睡眠")
                tap?.resetPressState()
            })
            tap.start()
            hid.start()
            log("按键映射已启用（hidutil 中转 + CGEventTap + IOHID 监听兜底）")
        }
        eventListener.log = { log("EVENT \($0)") }
        eventListener.onEvent = { event in
            AgentNotifier.notify(event) { log("EVENT \($0)") }
        }
        eventListener.start()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.cuaHUD.onCancelRequested = { [weak self] in
                self?.externalAgentRunner.cancel()
            }
            self.cuaHUD.onCaptureChanged = { [weak self] in
                self?.updateOverlayCapture()
            }
        }
        cuaSocketServer.log = { log("CUA \($0)") }
        cuaSocketServer.onStatus = { [weak self] in
            let snap = self?.externalAgentRunner.statusSnapshot ?? (running: false, step: 0, maxSteps: DesktopAgentConfig.defaultMaxTurns, statusText: "")
            let cfg = self?.currentDesktopAgentConfig() ?? DesktopAgentConfig()
            let perms = PermissionManager.snapshot()
            let front = NSWorkspace.shared.frontmostApplication
            return [
                "ok": true,
                "running": snap.running,
                "axAuthorized": perms.status(for: .accessibility) == .granted,
                "inputMonitoringAuthorized": perms.status(for: .inputMonitoring) == .granted,
                "microphoneAuthorized": perms.status(for: .microphone) == .granted,
                "screenCaptureAuthorized": perms.status(for: .screenRecording) == .granted,
                "frontmostApp": [
                    "name": front?.localizedName ?? "",
                    "bundleId": front?.bundleIdentifier ?? "",
                    "pid": front?.processIdentifier ?? 0
                ],
                "availableTools": [
                    "desktop_list_windows",
                    "desktop_observe",
                    "desktop_click",
                    "desktop_type",
                    "desktop_hotkey",
                    "desktop_scroll",
                    "desktop_open_app",
                    "desktop_wait",
                    "desktop_status"
                ],
                "externalAgentCommand": ExternalAgentRunner.resolveExecutable(configured: cfg.externalAgentCommand) ?? "",
                "step": snap.step,
                "maxTurns": snap.running ? snap.maxSteps : cfg.maxTurns,
                "timeoutSeconds": cfg.timeoutSeconds,
                "statusText": snap.statusText
            ]
        }
        cuaSocketServer.onRequestScreenRecording = {
            let granted = CGRequestScreenCaptureAccess()
            if !granted,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                DispatchQueue.main.async {
                    NSWorkspace.shared.open(url)
                }
            }
            return [
                "ok": true,
                "screenCaptureAuthorized": granted,
                "openedSettings": !granted,
                "message": granted
                    ? "屏幕录制权限已授权"
                    : "已触发屏幕录制授权并打开系统设置（隐私与安全性 → 录屏与系统录音），请勾选 MiRemote"
            ]
        }
        func observationResponse(_ obs: DesktopObservation, includeScreenshot: Bool) -> [String: Any] {
            let scAuthorized = CGPreflightScreenCaptureAccess()
            var resp: [String: Any] = [
                "ok": true,
                "observation": obs.toJSONObject(),
                "promptContext": obs.visionPromptContext ?? obs.promptContext,
                "screenCaptureAuthorized": scAuthorized
            ]
            if let jpeg = obs.screenshotJPEGData {
                resp["screenshotBase64"] = jpeg.base64EncodedString()
                resp["screenshotMimeType"] = "image/jpeg"
            } else if includeScreenshot && !scAuthorized {
                resp["degradedReason"] = "未授权屏幕录制权限，已自动降级为纯 AX 文本感知"
            }
            return resp
        }
        cuaSocketServer.onObserve = { [weak self] includeScreenshot in
            guard let self else { return ["ok": false, "error": "unavailable"] }
            let (obs, _) = self.cuaObserver.observe(includeScreenshot: includeScreenshot)
            return observationResponse(obs, includeScreenshot: includeScreenshot)
        }
        cuaSocketServer.onObserveTarget = { [weak self] app, windowId, includeScreenshot in
            guard let self else { return ["ok": false, "error": "unavailable"] }
            let (obs, _) = self.cuaObserver.observe(app: app, windowId: windowId, includeScreenshot: includeScreenshot)
            return observationResponse(obs, includeScreenshot: includeScreenshot)
        }
        cuaSocketServer.onListWindows = { [weak self] in
            guard let self else { return ["ok": false, "error": "unavailable"] }
            let windows = self.cuaObserver.listWindows()
            return [
                "ok": true,
                "windows": windows.map { $0.toJSONObject() },
                "count": windows.count
            ]
        }
        cuaSocketServer.onCancel = { [weak self] in
            self?.externalAgentRunner.cancel()
        }
        cuaSocketServer.onRun = { [weak self] prompt, completion in
            guard let self else {
                completion(CUAExecutionResult(ok: false, status: "failed", message: "服务不可用", stepsCompleted: 0, model: DesktopAgentConfig.defaultModel, totalDurationMs: 0, steps: []))
                return
            }
            self.dispatchDesktopAgent(ExecutionRun(target: .desktopAgent, finalInput: prompt), payload: prompt, completion: completion)
        }
        cuaSocketServer.onAct = { [weak self] actionName, args, completion in
            guard let self else {
                completion(["ok": false, "error": "服务不可用"])
                return
            }
            self.cuaExecutor.executeSingleAction(
                actionName: actionName,
                args: args,
                onConfirm: { [weak self] reason, respond in
                    DispatchQueue.main.async {
                        self?.cuaHUD.requestConfirm(reason: reason, respond: respond)
                    }
                },
                completion: completion
            )
        }
        cuaSocketServer.start()
        health.startPeriodicChecks()
        let micCapture = LocalMicCapture(sink: standaloneSink)
        localMicCapture = micCapture
        let hotkeyName: String? = {
            asrLock.lock(); defer { asrLock.unlock() }
            return globalHotkeyName
        }()
        DispatchQueue.main.async { [weak self, weak micCapture] in
            guard let self else { return }
            let hk = self.globalHotkey ?? GlobalVoiceHotkey()
            hk.onToggle = { [weak micCapture] active in
                if active {
                    if micCapture?.start() == false {
                        hk.resetState()
                        self.voiceHUD?.showError("无法启动本机麦克风采集")
                    }
                } else {
                    micCapture?.stop()
                }
            }
            hk.configure(hotkeyName: hotkeyName)
            self.globalHotkey = hk
        }
        let configURL = options.configPath.map { URL(fileURLWithPath: $0) } ?? ConfigStore.defaultURL()
        let watcher = ConfigWatcher(url: configURL) { [weak self] reloaded in
            guard let self else { return }
            nonisolated(unsafe) let migrated = migrateConfigIfNeeded(reloaded)
            self.applyConfig(migrated)
            log("检测到 config.json 变更，已热重载（零重启生效）")
            DispatchQueue.main.async {
                self.onExternalConfigReloaded?(migrated)
            }
        }
        watcher.start()
        self.configWatcher = watcher

        log("启动，语音模式: \(voiceApp.standaloneASR ? "standalone_asr (HTTP ASR + Apple 离线兜底)" : "legacy_ime (\(options.outputName ?? "系统默认"))")\(options.wavPath.map { "，WAV: \($0)" } ?? "")")
        bridge.start()
    }

    /// 停止并恢复系统状态（hidutil 中转恢复、语音断开、shell 进程组清扫）。幂等。
    func stop() {
        guard started else { return }
        started = false
        configWatcher?.stop()
        configWatcher = nil
        eventListener.stop()
        externalAgentRunner.cancel()
        cuaSocketServer.stop()
        health.stop()
        // 先同步排空 ATVV 队列，再从生命周期线程收尾 VoiceBridgeApp；否则首帧回调
        // 可在 forceEnd 之后重新 begin，CLI 紧接 exit 时还会截断 BLE teardown。
        bridge.stopAndWait()
        localMicCapture?.stop()
        localMicCapture = nil
        DispatchQueue.main.async { [weak self] in
            self?.globalHotkey?.stop()
            self?.voiceHUD?.hide()
        }
        voiceApp.forceEndSessionIfActive()   // 同步松触发键、还原输入法/麦克风
        tapEngine?.stop() // 恢复 hidutil 映射
        hidEngine?.stop()
        // observer / 回调解除：旧服务对象可释放，重新 start 不叠加回调。
        let wsnc = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { wsnc.removeObserver($0) }
        workspaceObservers.removeAll()
        keyMapper?.invalidate()
        ActionRunner.onAppMRUBack = nil
        // shell 动作派生的活动进程组：TERM→KILL 清扫，超时承诺随服务生命周期兑现。
        ShellProcessRegistry.shared.terminateAll()
        log("服务已停止，hidutil 中转已恢复")
    }

    /// 热加载映射配置（UI 写回 config.json 后调用）。
    /// settings 里的 VID/PID、声卡名改动需重启进程生效（引擎构建期绑定）；终端白名单即刻生效。
    func applyConfig(_ config: MappingConfig) {
        FocusInput.extraTerminalBundles = Set(config.settings.terminalApps ?? [])
        voiceRuleStore.update(config: config)
        keyMapper?.engine.setConfig(config)

        let newASR = StandaloneASRConfig.from(settings: config.settings)
        let newRefine = ASRRefineConfig.from(settings: config.settings)
        ScreenContext.configure(settings: config.settings)
        let newDesktopAgent = DesktopAgentConfig.from(settings: config.settings)
        let newLoop = VoiceLoopSettings.from(settings: config.settings)
        let newTrigger = config.settings.agentVoiceTrigger ?? "layer2_voice"
        let newHotkey = config.settings.globalVoiceHotkey
        let useStandalone = (options.voiceModeOverride ?? config.settings.voiceMode ?? "standalone_asr") != "legacy_ime"
        asrLock.lock()
        let configTargetChanged = newLoop.defaultTarget != lastConfigDefaultTarget
        if configTargetChanged {
            lastConfigDefaultTarget = newLoop.defaultTarget
        }
        asrConfig = newASR
        refineConfig = newRefine
        desktopAgentConfig = newDesktopAgent
        loopSettings = newLoop
        agentTriggerMode = newTrigger
        globalHotkeyName = newHotkey
        asrLock.unlock()
        if configTargetChanged {
            options.userDefaults.set(newLoop.defaultTarget.rawValue, forKey: Prefs.lastVoiceTarget)
            DispatchQueue.main.async { [weak self] in
                self?.voiceHUD?.syncTargetFromConfig(newLoop.defaultTarget)
            }
        }
        bridge.configureReleaseTail(config.settings)
        voiceApp.standaloneASR = useStandalone
        DispatchQueue.main.async { [weak self] in
            self?.globalHotkey?.configure(hotkeyName: newHotkey)
        }
    }

    /// 体检「重建通道」：重装 hidutil 映射（TapEngine 内部含 tap 健康自愈）。
    /// 暂停/恢复遥控（UI 菜单栏面板的暂停 toggle 入口）。幂等。
    func setRemoteSuspended(_ suspended: Bool) {
        keyMapper?.engine.setSuspended(suspended)
    }

    /// 只读：遥控是否处于暂停态（按键服务未启动时视为未暂停）。
    var isRemoteSuspended: Bool { keyMapper?.engine.isSuspended ?? false }

    func reinstallMapping() {
        tapEngine?.reinstallMapping(reason: "体检修复")
    }

    func runRepair() -> RepairReport {
        HealthMonitor.runRepair(runtime: health.sourcesSnapshot) { [weak self] in
            self?.reinstallMapping()
        }
    }
}

// MARK: - config.json 运行期热重载监听

/// 监听 config.json 所在目录的写入/重命名事件，并辅以轻量 mtime 轮询兜底，
/// 确保外部编辑器或脚本修改配置后零重启立即热重载。
final class ConfigWatcher: @unchecked Sendable {
    private let url: URL
    private let onReload: @Sendable (MappingConfig) -> Void
    private let queue = DispatchQueue(label: "com.miremote.config.watcher", qos: .utility)
    private let lock = NSLock()
    private var dirFD: Int32 = -1
    private var dirSource: DispatchSourceFileSystemObject?
    private var pollTimer: DispatchSourceTimer?
    private var debounceWork: DispatchWorkItem?
    private var lastSnapshot: Data?

    init(url: URL, onReload: @escaping @Sendable (MappingConfig) -> Void) {
        self.url = url
        self.onReload = onReload
        self.lastSnapshot = try? Data(contentsOf: url)
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            let dirURL = self.url.deletingLastPathComponent()
            let fd = open(dirURL.path, O_EVTONLY)
            if fd >= 0 {
                let src = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: fd,
                    eventMask: [.write, .rename, .delete, .attrib],
                    queue: self.queue
                )
                src.setEventHandler { [weak self] in
                    self?.scheduleCheck()
                }
                src.setCancelHandler {
                    close(fd)
                }
                self.lock.lock()
                self.dirFD = fd
                self.dirSource = src
                self.lock.unlock()
                src.resume()
            }

            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
            timer.setEventHandler { [weak self] in
                _ = self?.checkForChanges()
            }
            self.lock.lock()
            self.pollTimer = timer
            self.lock.unlock()
            timer.resume()
        }
    }

    func stop() {
        lock.lock()
        debounceWork?.cancel()
        debounceWork = nil
        pollTimer?.cancel()
        pollTimer = nil
        dirSource?.cancel()
        dirSource = nil
        dirFD = -1
        lock.unlock()
    }

    private func scheduleCheck() {
        lock.lock()
        debounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            _ = self?.checkForChanges()
        }
        debounceWork = work
        lock.unlock()
        queue.asyncAfter(deadline: .now() + .milliseconds(150), execute: work)
    }

    /// 同步检查磁盘 config.json 是否有变更，若有有效新配置则触发回调（供测试直接调用）。
    @discardableResult
    func checkForChanges() -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        lock.lock()
        let changed = (data != lastSnapshot)
        lock.unlock()
        guard changed, let parsed = ConfigStore.load(from: url) else { return false }
        lock.lock()
        lastSnapshot = data
        lock.unlock()
        onReload(parsed)
        return true
    }
}

