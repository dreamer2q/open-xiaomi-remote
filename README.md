# OpenXiaomiRemote

> Forked from and built upon [godarrenw/mi_remote_control](https://github.com/godarrenw/mi_remote_control) (MIT License).

> **macOS AI Remote & Background-Safe Computer Use MCP Channel** — turn a Xiaomi Bluetooth voice remote into a native macOS remote plus an **atomic, background-safe computer-use tool channel** for external AI agents (Claude Code, Codex, etc.). Zero third-party Swift dependencies, local-first, privacy-hardened. The app deliberately provides **no built-in planner/loop**: all planning and decision-making lives in the external agent; this repo only ships the low-level, permission-reusing channel.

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
3. **Atomic Computer-Use Channel — Background-Safe, No Keyboard/Mouse Hijack**
   - **Plan A: pure low-level channel.** No built-in handwritten CUA loop or planner: an external agent (e.g. Claude Code / Codex) drives the tools over MCP; the app only executes atomic, sandboxed operations. The external agent runner (`ExternalAgentRunner`) is a thin pass-through CLI driver.
   - **Route 2: background-safe interaction.** `desktop_list_windows` + ScreenCaptureKit single-window capture target a specific window without activating it, raising it, or moving the mouse; AX semantic actions and `CGEvent.postToPid` deliver targeted clicks, Unicode text, hotkeys and scrolling **without touching the clipboard, the frontmost app, or the cursor**. Password fields are blacked out at image level (zero plaintext capture or logging).
   - **First-run permission onboarding.** `PermissionManager` + onboarding window separate core (Accessibility, Input Monitoring) from optional (Microphone, Screen Recording) grants, deep-link to System Settings, poll live state, and stay **completely silent (zero windows) for already-authorized / returning users**.
   - Code-enforced **3-tier safety guardrails** (Red hard-deny / Yellow remote-key confirmation / Green auto-allow), non-activating HUD, and `Back` emergency stop on the remote.
   - One signed process reuses a single set of TCC grants across remote control, voice input and the MCP channel — no extra permission prompts.
4. **Local `0600` Unix Socket + Plug-and-Play MCP Server (`scripts/cua_mcp_server.py`)**
   - Zero-dependency Python 3 stdio MCP server bridging external AI agents to `~/Library/Application Support/OpenXiaomiRemote/cua.sock`.
   - Exposes **9 atomic tools** (`desktop_list_windows`, `desktop_observe`, `desktop_click`, `desktop_type`, `desktop_hotkey`, `desktop_scroll`, `desktop_open_app`, `desktop_wait`, `desktop_status`) — **no `desktop_run`**: planning belongs to the external agent. Every call inherits the app's TCC permissions and the 3-tier safety guardrails, with zero additional permission prompts.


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
   [Active Window]        [Desktop Agent Channel]  [Voice Targets]
   Clipboard-safe         DesktopObserver (AX + SCK) External agents
   TextInjector           CUASafetyGuard (R/Y/G)   drive via MCP/CLI
                          CUAExecutor (postToPid)
                                 ▲
                                 │ 0600 Unix Socket (cua.sock)
                                 │
                    [scripts/cua_mcp_server.py]
                    (stdio MCP JSON-RPC 2.0 → external agent decides)
```

---

## Safety & Permission Model

| Tier | Behavior | Examples |
| :--- | :--- | :--- |
| **Red (Hard Deny)** | Blocked in code before execution | Password fields (`AXSecureTextField`), `SecurityAgent`, `file://` / `javascript:` URLs, destructive shell patterns (`rm -rf`, `sudo`, etc.) |
| **Yellow (Confirm)** | Requires explicit remote `OK` / `Back` confirmation in HUD | Clicking Submit/Send/Delete/Pay buttons, sensitive shortcuts (`⌘Q`, `⌘W`, `⌘Delete`) |
| **Green (Allow)** | Executed directly with HUD progress | Opening apps, `http(s)://` navigation, scrolling, reading non-sensitive AX trees |

Required macOS TCC permissions: **Bluetooth**, **Input Monitoring**, **Accessibility** (core); **Microphone** and **Screen Recording** are optional — granted once via first-run onboarding, with live polling and direct System Settings links. Already-authorized users see zero onboarding windows.

---

## Quick Start

### 1. Build & Run Offline Self-Tests

```bash
./build.sh
.build/open-xiaomi-remote --self-test
python3 scripts/test_cua_mcp.py
```

### 2. Configure Endpoints & Tokens

`settings.voiceReleaseTailMs` keeps the remote standalone ASR stream open for late Bluetooth frames after release (default `1500` ms, clamped to `0…3000`; `0` stops immediately). Changes apply on the next release. Press again to continue, or Back / Esc to discard. This cannot recover audio the remote never transmitted.

Copy `config.example.json` to `~/Library/Application Support/OpenXiaomiRemote/config.json` and store your API tokens in `0600` files under `~/.config/open-xiaomi-remote/`:

```bash
mkdir -p ~/.config/open-xiaomi-remote
# Optional: only needed if using a custom HTTP ASR / LLM refinement endpoint
printf '%s\n' 'YOUR_API_KEY' > ~/.config/open-xiaomi-remote/asr-api.token
chmod 600 ~/.config/open-xiaomi-remote/asr-api.token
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

Override the socket path via `MIREMOTE_CUA_SOCKET` if needed (`MIREMOTE_CUA_SOCK` is kept as a legacy alias for the MCP script).

### Headless Computer Use on any Mac (`--cua-only`)

No remote on this Mac? Run only the background Computer Use channel — no Bluetooth/HID takeover, no `hidutil` remapping, no voice/ASR, no overlay HUD:

```bash
.build/open-xiaomi-remote --cua-only        # or: MIREMOTE_CUA_ONLY=1 .build/open-xiaomi-remote
# optional: MIREMOTE_CUA_SOCKET=/path/to/test.sock to use an isolated socket
```

It serves the same `0600` `cua.sock` (single-window ScreenCaptureKit capture, AX, `CGEvent.postToPid`, privacy masking, three-tier safety guard). Yellow-tier actions have no HUD to confirm them, so they are denied (fail-closed). It refuses to start if the socket already has a live listener, and removes the socket on `SIGTERM`/`SIGINT`. Grant Accessibility / Screen Recording to the binary or `.app` you run (`--cua-request-screen-recording`).

Then register the MCP server as `macos-desktop` in Claude Code / T3 Code (`~/.claude.json`, top-level `mcpServers`):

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

It exposes 9 `desktop_*` tools (`desktop_status` is a safe read-only connectivity check).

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
