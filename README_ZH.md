# OpenXiaomiRemote

> 将小米蓝牙语音遥控器变成 macOS 原生 AI 语音与桌面控制（Computer Use）中枢 —— 零第三方 Swift 依赖、本地优先、隐私安全加固。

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
3. **闭环 Computer Use Agent（桌面助手）**
   - 深层 macOS Accessibility 感知（`DesktopObserver`），支持 Chromium / Electron DOM 唤醒（`AXEnhancedUserInterface`）、空容器穿透，以及 `AXSecureTextField` 零读取脱敏。
   - 标准 OpenAI Function Calling（`tools`）规划器，内置状态机 JSON 抽取降级与单步 Self-Repair。
   - 代码级**三档安全护栏**（Red 硬拒 / Yellow 遥控器确认 / Green 放行）、顶部非抢焦点 HUD、`Back` 一键急停与 `0600` 脱敏审计日志（`cua.jsonl`）。
4. **本地 `0600` Unix Socket + 即插即用 MCP Server（`scripts/cua_mcp_server.py`）**
   - 零第三方依赖的 Python 3 stdio MCP Server，桥接外部 AI Agent 与 `~/Library/Application Support/OpenXiaomiRemote/cua.sock`。
   - 暴露 5 个标准 MCP 工具（`desktop_status`、`desktop_observe`、`desktop_act`、`desktop_run`、`desktop_cancel`），所有调用强制过三档安全护栏且零额外系统权限弹窗。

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
     [当前窗口]             [桌面助手 (CUA)]        [自定义 Webhook]
   剪贴板快照保护上屏      DesktopObserver (AX)    POST + Bearer Token
   TextInjector           CUAPlanner (tools)      （默认关闭，按需启用）
                          CUASafetyGuard (红/黄/绿)
                          DesktopActuator
                                 ▲
                                 │ 0600 Unix Socket (cua.sock)
                                 │
                    [scripts/cua_mcp_server.py]
                    (stdio MCP JSON-RPC 2.0)
```

---

## 安全三档模型与系统权限

| 档位 | 行为 | 典型拦截 / 确认项 |
| :--- | :--- | :--- |
| **Red（硬拒）** | 代码层直接拦截，零执行 | 密码框（`AXSecureTextField`）、`SecurityAgent`、`file://` / `javascript:` URL、危险命令（`rm -rf`、`sudo` 等） |
| **Yellow（确认）** | 弹出 HUD 等待遥控器 `OK` 放行或 `Back` 取消 | 点击发送/提交/删除/支付按钮、高危快捷键（`⌘Q`、`⌘W`、`⌘Delete`） |
| **Green（放行）** | 直接执行并在 HUD 实时展示进度 | 打开应用、`http(s)://` 跳转、滚动、读取非敏感控件树 |

所需 macOS 系统权限：**蓝牙**、**输入监控**、**辅助功能**（使用离线语音兜底与 Mac 麦克风快捷键时还需**语音识别**与**麦克风**）。

---

## 快速上手

### 1. 编译与全量离线单测

```bash
./build.sh
.build/open-xiaomi-remote --self-test
python3 scripts/test_cua_mcp.py
```

### 2. 配置接口与 Token

参考 `config.example.json` 写入 `~/Library/Application Support/OpenXiaomiRemote/config.json`，并将密钥以 `0600` 权限存放在 `~/.config/open-xiaomi-remote/` 下：

```bash
mkdir -p ~/.config/open-xiaomi-remote
# 按需创建（仅在启用 HTTP ASR / LLM 润色 / 桌面助手 / Webhook 时需要）
printf '%s\n' 'YOUR_API_KEY' > ~/.config/open-xiaomi-remote/cua-llm.token
chmod 600 ~/.config/open-xiaomi-remote/cua-llm.token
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

如需自定义 socket 路径，可设置环境变量 `OPEN_XIAOMI_REMOTE_CUA_SOCK`。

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
