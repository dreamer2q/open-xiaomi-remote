# OpenXiaomiRemote

> 本项目基于 [godarrenw/mi_remote_control](https://github.com/godarrenw/mi_remote_control) 衍生开发（MIT 协议）。

> **macOS AI 遥控器与后台安全 Computer Use MCP 通道** —— 将小米蓝牙语音遥控器变成 macOS 原生遥控器，同时为外部 AI Agent（Claude Code、Codex 等）提供**原子化、后台安全的电脑操作工具通道**。零第三方 Swift 依赖、本地优先、隐私加固。本仓刻意**不内置规划器 / 循环**：规划与决策完全交给外部 Agent，仓库只提供可复用系统权限的底层通道。

[English README](README.md) · [开源致谢 (ACKNOWLEDGMENTS.md)](ACKNOWLEDGMENTS.md) · [开源协议 (MIT)](LICENSE)

---

## 四大核心能力

1. **macOS 原生小米蓝牙遥控器驱动与多层快捷键映射**
   - 纯 Swift 6 实现（`CoreBluetooth` + `IOHIDManager` + `CGEventTap` + `hidutil` 内核重映射）。
   - 支持短按 / 长按 / 双击、多层切换、按应用（per-app）配置、防误触、`launchd` 静默后台托管与 `--doctor` 一键体检。
2. **独立实时语音输入 + LLM 文本润色（ASR Refine）**
   - 支持可配置的 OpenAI / HTTP 兼容 ASR 接口，不可达或未配置时自动无感降级到 **macOS 原生离线 `SFSpeechRecognizer`**。
   - 实时滑窗出字预览、非抢焦点悬浮草稿编辑（支持键盘直接编辑、IME 输入法组合态保护、遥控器左右键切换发送目标）、剪贴板快照保护无痕上屏。
   - 异步 Fail-Open **LLM 语音润色**（`ASRRefiner`），支持遥控器 Menu 键在润色稿与原文间一键切换。
   - 语音发送出口简洁通用：**当前窗口**（`window`）、**桌面助手 / CUA**（`desktopAgent`），以及可选的**自定义 AI Webhook**（`customWebhook`，默认关闭，按需配置 URL + Bearer Token）。
3. **原子化 Computer Use 通道 —— 后台安全、不抢键鼠**
   - **方案 A 纯底层通道**：不内置手写 CUA 循环与规划器；由外部 Agent（如 Claude Code / Codex）经 MCP 驱动工具调用，应用只执行原子化、受护栏约束的操作。外部 Agent 驱动（`ExternalAgentRunner`）只是轻量 CLI 透传。
   - **路线 2 后台不抢键鼠**：`desktop_list_windows` + ScreenCaptureKit 单窗后台抓图，可定位指定窗口而不激活、不置顶、不动鼠标；AX 语义动作 + `CGEvent.postToPid` 实现后台定向点击 / Unicode 输字 / 快捷键 / 滚动，**零剪贴板污染、不切前台、不动光标**；密码框在图像层涂黑脱敏（绝不读取或记录明文）。
   - **首次权限引导**：`PermissionManager` + 引导窗口区分核心权限（辅助功能、输入监听）与可选权限（麦克风、屏幕录制），支持系统设置直达、实时轮询；老用户 / 已授权用户**零窗口静默启动**。
   - 代码级**三档安全护栏**（Red 硬拒 / Yellow 遥控器确认 / Green 放行）、非抢焦点 HUD 与遥控器 `Back` 一键急停。
   - 单一签名进程复用一套 TCC 授权，覆盖遥控、语音与 MCP 通道，无额外权限弹窗。
4. **本地 `0600` Unix Socket + 即插即用 MCP Server（`scripts/cua_mcp_server.py`）**
   - 零第三方依赖的 Python 3 stdio MCP Server，桥接外部 AI Agent 与 `~/Library/Application Support/OpenXiaomiRemote/cua.sock`。
   - 暴露 **9 个原子工具**（`desktop_list_windows`、`desktop_observe`、`desktop_click`、`desktop_type`、`desktop_hotkey`、`desktop_scroll`、`desktop_open_app`、`desktop_wait`、`desktop_status`），**无 `desktop_run`**：规划交给外部 Agent。所有调用强制继承应用 TCC 权限并过三档安全护栏，零额外系统权限弹窗。


---

## 架构概览

```
+-------------------------------------------------------------------+
|  小米蓝牙语音遥控器 2 Pro                                          |
|   ├── 标准 HID 按键 ──> hidutil + CGEventTap ──> MappingEngine     |
|   └── ATVV BLE GATT ──> ADPCMDecoder ──> StandaloneSpeechSink     |
+-------------------------------------------------------------------+
                                 │
          ┌──────────────────────┼──────────────────────┐
          ▼                      ▼                      ▼
     [当前窗口]          [桌面助手原子通道]          [语音出口]
   剪贴板快照保护上屏    DesktopObserver(AX+SCK)   外部 Agent 经
   TextInjector         CUASafetyGuard(红/黄/绿)   MCP/CLI 驱动决策
                        CUAExecutor(postToPid)
                                 ▲
                                 │ 0600 Unix Socket (cua.sock)
                                 │
                    [scripts/cua_mcp_server.py]
                    (stdio MCP JSON-RPC 2.0 → 由外部 Agent 决定规划)
```

---

## 安全三档模型与系统权限

| 档位 | 行为 | 典型拦截 / 确认项 |
| :--- | :--- | :--- |
| **Red（硬拒）** | 代码层直接拦截，零执行 | 密码框（`AXSecureTextField`）、`SecurityAgent`、`file://` / `javascript:` URL、危险命令（`rm -rf`、`sudo` 等） |
| **Yellow（确认）** | 弹出 HUD 等待遥控器 `OK` 放行或 `Back` 取消 | 点击发送/提交/删除/支付按钮、高危快捷键（`⌘Q`、`⌘W`、`⌘Delete`） |
| **Green（放行）** | 直接执行并在 HUD 实时展示进度 | 打开应用、`http(s)://` 跳转、滚动、读取非敏感控件树 |

所需 macOS 系统权限：**蓝牙**、**输入监控**、**辅助功能**为核心；**麦克风**与**屏幕录制**为可选，首次引导一次性授权、实时轮询、直达系统设置；已授权老用户零窗口静默启动。

---

## 快速上手

### 1. 编译与全量离线单测

```bash
./build.sh
.build/open-xiaomi-remote --self-test
python3 scripts/test_cua_mcp.py
```

### 2. 配置接口与 Token

遥控器独立语音模式下，`settings.voiceReleaseTailMs` 控制松键后继续接收蓝牙尾帧的时长（默认 `1500` 毫秒，限制在 `0…3000`，设 `0` 即松即停）。热重载后下次松键生效。显示「收尾中…」时重按可续录，返回 / Esc 可丢弃。本机只能补收遥控器实际传来的音频。

参考 `config.example.json` 写入 `~/Library/Application Support/OpenXiaomiRemote/config.json`，并将密钥以 `0600` 权限存放在 `~/.config/open-xiaomi-remote/` 下：

```bash
mkdir -p ~/.config/open-xiaomi-remote
# 按需创建（仅在启用自定义 HTTP ASR / LLM 润色接口时需要）
printf '%s\n' 'YOUR_API_KEY' > ~/.config/open-xiaomi-remote/asr-api.token
chmod 600 ~/.config/open-xiaomi-remote/asr-api.token
```

### 3. 打包 `.app`

```bash
# ad-hoc 预览打包（CI / 本地验证用）：
./scripts/package.sh --unsigned
./scripts/package-lint.sh

# 或创建固定自签证书（让 macOS TCC 权限跨重编译存活）：
./scripts/setup-signing.sh
./scripts/package.sh
```

---

## 接入本地 MCP Server

将 `scripts/cua_mcp_server.py` 配置到任意支持 stdio MCP 的客户端（如 Claude Code、Claude Desktop、Cursor）：

```json
{
  "mcpServers": {
    "open-xiaomi-remote": {
      "command": "python3",
      "args": ["/path/to/open-xiaomi-remote/scripts/cua_mcp_server.py"]
    }
  }
}
```

如需自定义 socket 路径，可设置环境变量 `MIREMOTE_CUA_SOCKET`（MCP 脚本仍兼容旧别名 `MIREMOTE_CUA_SOCK`）。

### 在任意无遥控器的 Mac 上运行后台 Computer Use（`--cua-only`）

这台 Mac 没有遥控器？只启动后台 Computer Use 通道：不接管蓝牙 / HID、不做 `hidutil` 映射、不含语音 / ASR 与浮层 HUD：

```bash
.build/open-xiaomi-remote --cua-only        # 或：MIREMOTE_CUA_ONLY=1 .build/open-xiaomi-remote
# 可选：MIREMOTE_CUA_SOCKET=/path/to/test.sock 使用隔离的 socket
```

提供同样的 `0600` `cua.sock`（ScreenCaptureKit 单窗截图、AX、`CGEvent.postToPid`、隐私打码、三档安全护栏）。黄灯动作没有 HUD 可确认，一律拒绝（Fail-Closed）；目标 socket 已有存活监听者时拒绝启动，收到 `SIGTERM`/`SIGINT` 会清理 socket。请给实际运行的二进制或 `.app` 授予辅助功能 / 屏幕录制（`--cua-request-screen-recording`）。

随后在 Claude Code / T3 Code 的 `~/.claude.json` 顶层 `mcpServers` 注册为 `macos-desktop`：

```json
{
  "mcpServers": {
    "macos-desktop": {
      "type": "stdio",
      "command": "/usr/bin/python3",
      "args": ["/path/to/open-xiaomi-remote/scripts/cua_mcp_server.py"]
    }
  }
}
```

共 9 个 `desktop_*` 工具（`desktop_status` 为只读连通性自检）。

---

## 保留既有签名与 Bundle ID 无痛升级（免重新授权 TCC）

macOS 的**辅助功能**与**输入监控**授权绑定在应用的 **Bundle Identifier** 与 **Designated Requirement（签名证书）** 上。  
如果你从旧版或自定义证书环境升级，可通过环境变量覆盖 `scripts/package.sh` 与 `scripts/install-silent.sh` 的默认标识，保持既有身份不变，避免触发 macOS TCC 重新授权：

```bash
BUNDLE_ID="com.example.your-existing-id" \
SIGN_IDENTITY="Your Existing Code Signing Cert" \
APP_NAME="OpenXiaomiRemote" \
./scripts/package.sh
```
