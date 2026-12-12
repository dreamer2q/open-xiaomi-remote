# OpenXiaomiRemote

> Turn a Xiaomi Bluetooth Voice Remote into a native macOS AI Voice & Computer Use Controller — zero third-party Swift dependencies, local-first, privacy-hardened.

[中文文档 (README_ZH.md)](README_ZH.md) · [Acknowledgments](ACKNOWLEDGMENTS.md) · [License (MIT)](LICENSE)

---

## Core Capabilities

1. **Native macOS Xiaomi Bluetooth Remote Driver & Multi-Layer Key Mapping**
   - Pure Swift 6 (`CoreBluetooth` + `IOHIDManager` + `CGEventTap` + `hidutil` remapping).
   - Supports tap / hold / double-tap, multi-layer switching, per-app profiles, anti-accidental-press guards, `launchd` silent background daemon, and `--doctor` diagnostics.
2. **Standalone Real-Time Voice Input + LLM Text Refinement (ASR Refine)**
   - Configurable OpenAI/HTTP-compatible ASR endpoint with seamless fallback to **macOS offline `SFSpeechRecognizer`**.
   - Sliding-window live transcript preview, non-activating floating draft HUD (with keyboard editing, IME composition protection, and remote-key target switching), and clipboard-snapshot-safe text injection.
   - Asynchronous fail-open **LLM ASR Refinement** (`ASRRefiner`) with one-key toggle back to raw transcript.
   - Three universal voice targets out of the box: **Active Window** (`window`), **Desktop Agent / CUA** (`desktopAgent`), and optional **Custom AI Webhook** (`customWebhook`, disabled by default).
3. **Closed-Loop Computer Use Agent (Desktop Assistant)**
   - Deep macOS Accessibility observer (`DesktopObserver`) with Chromium/Electron DOM wake-up, empty-container pass-through, and strict `AXSecureTextField` zero-read redaction.
   - OpenAI Function Calling (`tools`) planner with state-machine JSON extraction fallback and single-step self-repair.
   - Code-enforced **3-tier safety guardrails** (Red hard-deny / Yellow remote-key confirmation / Green auto-allow), non-activating top HUD, `Back` emergency stop, and `0600` redacted audit logs (`cua.jsonl`).
4. **Local `0600` Unix Socket + Plug-and-Play MCP Server (`scripts/cua_mcp_server.py`)**
   - Zero-dependency Python 3 stdio MCP server bridging external AI agents to `~/Library/Application Support/OpenXiaomiRemote/cua.sock`.
   - Exposes 5 standard MCP tools (`desktop_status`, `desktop_observe`, `desktop_act`, `desktop_run`, `desktop_cancel`), inheriting the app's TCC permissions and 3-tier safety guardrails with zero extra permission prompts.

---

## Architecture

```
+-------------------------------------------------------------------+
|  Xiaomi Bluetooth Remote 2 Pro                                    |
|   ├── Standard HID Keys ──> hidutil + CGEventTap ──> MappingEngine|
|   └── ATVV BLE GATT     ──> ADPCMDecoder ──> StandaloneSpeechSink |
+-------------------------------------------------------------------+
                                 │
          ┌──────────────────────┼──────────────────────┐
          ▼                      ▼                      ▼
   [Active Window]        [Desktop Agent (CUA)]   [Custom Webhook]
   Clipboard-safe         DesktopObserver (AX)    POST + Bearer Token
   TextInjector           CUAPlanner (tools)      (Disabled by default)
                          CUASafetyGuard (R/Y/G)
                          DesktopActuator
                                 ▲
                                 │ 0600 Unix Socket (cua.sock)
                                 │
                    [scripts/cua_mcp_server.py]
                    (stdio MCP JSON-RPC 2.0)
```

---

## Safety & Permission Model

| Tier | Behavior | Examples |
| :--- | :--- | :--- |
| **Red (Hard Deny)** | Blocked in code before execution | Password fields (`AXSecureTextField`), `SecurityAgent`, `file://` / `javascript:` URLs, destructive shell patterns (`rm -rf`, `sudo`, etc.) |
| **Yellow (Confirm)** | Requires explicit remote `OK` / `Back` confirmation in HUD | Clicking Submit/Send/Delete/Pay buttons, sensitive shortcuts (`⌘Q`, `⌘W`, `⌘Delete`) |
| **Green (Allow)** | Executed directly with HUD progress | Opening apps, `http(s)://` navigation, scrolling, reading non-sensitive AX trees |

Required macOS TCC permissions: **Bluetooth**, **Input Monitoring**, **Accessibility** (plus **Speech Recognition** / **Microphone** for offline fallback and Mac mic hotkey).

---

## Quick Start

### 1. Build & Run Offline Self-Tests

```bash
./build.sh
.build/open-xiaomi-remote --self-test
python3 scripts/test_cua_mcp.py
```

### 2. Configure Endpoints & Tokens

Copy `config.example.json` to `~/Library/Application Support/OpenXiaomiRemote/config.json` and store your API tokens in `0600` files under `~/.config/open-xiaomi-remote/`:

```bash
mkdir -p ~/.config/open-xiaomi-remote
# Optional: only needed if using HTTP ASR / LLM Refinement / CUA / Custom Webhook
printf '%s\n' 'YOUR_API_KEY' > ~/.config/open-xiaomi-remote/cua-llm.token
chmod 600 ~/.config/open-xiaomi-remote/cua-llm.token
```

### 3. Package `.app` (Dry-Run / Local Distribution)

```bash
# Ad-hoc signed preview build (for CI / testing):
./scripts/package.sh --unsigned
./scripts/package-lint.sh

# Or create a persistent self-signed cert so macOS TCC survives rebuilds:
./scripts/setup-signing.sh
./scripts/package.sh
```

---

## MCP Server Setup

Add `scripts/cua_mcp_server.py` to any MCP-compatible client (e.g. Claude Desktop, Cursor, Claude Code):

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

Override the socket path via `OPEN_XIAOMI_REMOTE_CUA_SOCK` if needed.

---

## Upgrading Without Losing macOS TCC Permissions

macOS ties **Accessibility** and **Input Monitoring** grants to the app's **Bundle Identifier** and **Designated Requirement (signing certificate)**.  
If you are upgrading from an older build or using your own signing identity, pass these environment variables to `scripts/package.sh` and `scripts/install-silent.sh` to preserve your existing identity and avoid re-granting TCC permissions:

```bash
BUNDLE_ID="com.example.your-existing-id" \
SIGN_IDENTITY="Your Existing Code Signing Cert" \
APP_NAME="OpenXiaomiRemote" \
./scripts/package.sh
```
