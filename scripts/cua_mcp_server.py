#!/usr/bin/env python3
"""
MiRemote CUA 本地 stdio MCP Server（纯 Python 3 标准库，零第三方依赖）。
仅做 MCP JSON-RPC 2.0 (stdio) <-> ~/Library/Application Support/MiRemote/cua.sock 转发，
不直接调用任何 macOS TCC 敏感 API，完全复用已授权的 MiRemote.app。
"""

import json
import os
import socket
import sys
from typing import Any, Dict, List, Optional

DEFAULT_SOCK_PATH = os.path.expanduser(
    "~/Library/Application Support/MiRemote/cua.sock"
)

TOOLS = [
    {
        "name": "desktop_list_windows",
        "description": (
            "枚举当前屏幕上的常规应用窗口，返回每个窗口的 window_id、pid、app、bundle_id、"
            "title、frame、is_frontmost、on_screen。后台操作前先调用本工具定位目标窗口，"
            "再把 window_id 传给 desktop_observe / desktop_click / desktop_type 等原子通道。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {},
            "additionalProperties": False,
        },
    },
    {
        "name": "desktop_observe",
        "description": (
            "观察当前 macOS 桌面状态。默认返回前台窗口 JPEG 截图（image content block）"
            "以及结构化辅助树、KeyInputs、SoM 元素坐标、聚焦状态与页面正文（text content block）。"
            "若未授权屏幕录制或 include_screenshot=false，自动优雅降级为纯 AX 文本感知。"
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "include_screenshot": {
                    "type": "boolean",
                    "default": True,
                    "description": "是否附带窗口截图（默认 true）",
                },
                "app": {
                    "type": "string",
                    "description": "可选：目标应用名称或 bundleId，后台按窗观察，绝不激活目标",
                },
                "window_id": {
                    "type": "integer",
                    "description": "可选：desktop_list_windows 返回的窗口号，优先于 app",
                },
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "desktop_click",
        "description": "原子点击桌面控件或截图像素坐标（支持 element_id 或 (x, y)，左/右键，单/双击）。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "element_id": {
                    "type": "string",
                    "description": "SoM / AX 元素 ID（如 e3），优先于坐标点击",
                },
                "x": {
                    "type": "number",
                    "description": "截图画布像素 X 坐标（原点左上）",
                },
                "y": {
                    "type": "number",
                    "description": "截图画布像素 Y 坐标（原点左上）",
                },
                "clicks": {
                    "type": "integer",
                    "enum": [1, 2],
                    "default": 1,
                    "description": "点击次数（1=单击，2=双击）",
                },
                "button": {
                    "type": "string",
                    "enum": ["left", "right"],
                    "default": "left",
                    "description": "鼠标按键（left 或 right）",
                },
                "app": {
                    "type": "string",
                    "description": "可选：目标应用名称或 bundleId，后台定向操作",
                },
                "window_id": {
                    "type": "integer",
                    "description": "可选：目标窗口号，后台定向操作",
                },
                "mode": {
                    "type": "string",
                    "enum": ["background", "foreground"],
                    "description": "执行模式：background 不抢键鼠/不切焦点；foreground 为前台降级路径",
                },
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "desktop_type",
        "description": "原子输入文本（可选先点击聚焦 element_id 或 (x, y)，可选完成后按回车 submit；密码框将被安全护栏拦截）。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "text": {
                    "type": "string",
                    "description": "要输入的文本内容",
                },
                "submit": {
                    "type": "boolean",
                    "default": False,
                    "description": "输入后是否按回车提交（默认 false）",
                },
                "element_id": {
                    "type": "string",
                    "description": "可选：先点击聚焦的输入控件 ID",
                },
                "x": {
                    "type": "number",
                    "description": "可选：先点击聚焦的截图像素 X 坐标",
                },
                "y": {
                    "type": "number",
                    "description": "可选：先点击聚焦的截图像素 Y 坐标",
                },
                "app": {
                    "type": "string",
                    "description": "可选：目标应用名称或 bundleId，后台定向输入",
                },
                "window_id": {
                    "type": "integer",
                    "description": "可选：目标窗口号，后台定向输入",
                },
                "mode": {
                    "type": "string",
                    "enum": ["background", "foreground"],
                    "description": "执行模式：background 直接 AX 写入/定向键盘事件，零剪贴板污染",
                },
            },
            "required": ["text"],
            "additionalProperties": False,
        },
    },
    {
        "name": "desktop_hotkey",
        "description": "触发快捷键组合（如 cmd+k、cmd+l、return、escape）。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "keys": {
                    "type": "string",
                    "minLength": 1,
                    "description": "快捷键组合（以 + 连接，如 cmd+k）",
                },
                "app": {"type": "string", "description": "可选：目标应用，后台定向投递"},
                "window_id": {"type": "integer", "description": "可选：目标窗口号"},
                "mode": {"type": "string", "enum": ["background", "foreground"]},
            },
            "required": ["keys"],
            "additionalProperties": False,
        },
    },
    {
        "name": "desktop_scroll",
        "description": "滚动当前焦点区域或页面（支持 direction+amount 或 dx/dy）。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "direction": {
                    "type": "string",
                    "enum": ["up", "down", "left", "right"],
                    "description": "滚动方向",
                },
                "amount": {
                    "type": "number",
                    "default": 5,
                    "description": "滚动步幅（默认 5）",
                },
                "dx": {
                    "type": "number",
                    "description": "水平滚动量（可选，与 dy 二选一）",
                },
                "dy": {
                    "type": "number",
                    "description": "垂直滚动量（可选，与 direction 二选一）",
                },
                "app": {"type": "string", "description": "可选：目标应用，后台定向投递"},
                "window_id": {"type": "integer", "description": "可选：目标窗口号"},
                "mode": {"type": "string", "enum": ["background", "foreground"]},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "desktop_open_app",
        "description": "按应用名称或常用中英文别名打开并激活应用（如 Safari、微信、Telegram、访达）。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "name": {
                    "type": "string",
                    "minLength": 1,
                    "description": "应用名称或别名",
                }
            },
            "required": ["name"],
            "additionalProperties": False,
        },
    },
    {
        "name": "desktop_wait",
        "description": "短暂等待界面动画或页面加载（100~3000 毫秒）。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "ms": {
                    "type": "integer",
                    "minimum": 100,
                    "maximum": 3000,
                    "default": 500,
                    "description": "等待毫秒数（100~3000）",
                }
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "desktop_status",
        "description": "查看四项系统权限（辅助功能/输入监听/麦克风/屏幕录制）、前台应用、可用工具与桌面助手运行态。",
        "inputSchema": {
            "type": "object",
            "properties": {},
            "additionalProperties": False,
        },
    },
]


def get_socket_path() -> str:
    # MIREMOTE_CUA_SOCKET 与 Swift 端同名（--cua-only / 临时测试 socket）；
    # MIREMOTE_CUA_SOCK 为历史别名，保持兼容。
    for key in ("MIREMOTE_CUA_SOCKET", "MIREMOTE_CUA_SOCK"):
        env_path = os.environ.get(key, "").strip()
        if env_path:
            return os.path.expanduser(env_path)
    return DEFAULT_SOCK_PATH


def query_cua_socket(
    payload: Dict[str, Any], timeout_seconds: float = 15.0
) -> Dict[str, Any]:
    sock_path = get_socket_path()
    if not os.path.exists(sock_path):
        return {
            "ok": False,
            "error": f"cua.sock 不存在（{sock_path}），请确认 MiRemote.app 已启动",
        }

    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout_seconds)
    try:
        sock.connect(sock_path)
        req_line = json.dumps(payload, ensure_ascii=False) + "\n"
        sock.sendall(req_line.encode("utf-8"))

        chunks = []
        total_bytes = 0
        max_bytes = 4 * 1024 * 1024
        while total_bytes < max_bytes:
            data = sock.recv(16384)
            if not data:
                break
            chunks.append(data)
            total_bytes += len(data)
            if b"\n" in data:
                break

        raw = b"".join(chunks).decode("utf-8", errors="replace").strip()
        if not raw:
            return {"ok": False, "error": "cua.sock 返回空响应"}
        first_line = raw.splitlines()[0]
        obj = json.loads(first_line)
        if not isinstance(obj, dict):
            return {"ok": False, "error": "cua.sock 返回非对象 JSON"}
        return obj
    except socket.timeout:
        return {"ok": False, "error": f"cua.sock 响应超时（>{timeout_seconds}s）"}
    except OSError as exc:
        return {"ok": False, "error": f"cua.sock 连接失败: {exc}"}
    except json.JSONDecodeError as exc:
        return {"ok": False, "error": f"cua.sock 响应 JSON 解析失败: {exc}"}
    finally:
        try:
            sock.close()
        except OSError:
            pass


def make_tool_result(
    payload: Dict[str, Any], force_error: Optional[bool] = None
) -> Dict[str, Any]:
    is_err = (
        (not bool(payload.get("ok", False)))
        if force_error is None
        else force_error
    )
    return {
        "content": [
            {
                "type": "text",
                "text": json.dumps(payload, ensure_ascii=False, indent=2),
            }
        ],
        "isError": is_err,
    }


def make_observe_result(resp: Dict[str, Any]) -> Dict[str, Any]:
    if not resp.get("ok", False):
        return make_tool_result(resp, force_error=True)

    content: List[Dict[str, Any]] = []
    b64 = resp.get("screenshotBase64")
    if isinstance(b64, str) and b64:
        mime = str(resp.get("screenshotMimeType") or "image/jpeg")
        content.append(
            {
                "type": "image",
                "data": b64,
                "mimeType": mime,
            }
        )

    text_payload: Dict[str, Any] = {
        "ok": True,
        "screenCaptureAuthorized": resp.get("screenCaptureAuthorized", bool(b64)),
        "observation": resp.get("observation", {}),
    }
    if resp.get("promptContext"):
        text_payload["promptContext"] = resp["promptContext"]
    if resp.get("degradedReason"):
        text_payload["degradedReason"] = resp["degradedReason"]

    content.append(
        {
            "type": "text",
            "text": json.dumps(text_payload, ensure_ascii=False, indent=2),
        }
    )
    return {"content": content, "isError": False}


def handle_tool_call(name: str, args: Any) -> Dict[str, Any]:
    if not isinstance(args, dict):
        args = {}

    if name == "desktop_status":
        return make_tool_result(query_cua_socket({"cmd": "status"}, timeout_seconds=5.0))

    if name == "desktop_list_windows":
        return make_tool_result(query_cua_socket({"cmd": "list_windows"}, timeout_seconds=10.0))

    if name == "desktop_observe":
        include_ss = args.get("include_screenshot", True)
        if not isinstance(include_ss, bool):
            include_ss = True
        observe_payload: Dict[str, Any] = {"cmd": "observe", "include_screenshot": include_ss}
        for key in ("app", "window_id"):
            if key in args and args[key] not in (None, ""):
                observe_payload[key] = args[key]
        resp = query_cua_socket(observe_payload, timeout_seconds=15.0)
        return make_observe_result(resp)

    target_keys = ("app", "window_id", "windowId", "mode")
    target_args = {k: args[k] for k in target_keys if k in args}

    act_map = {
        "desktop_click": "click",
        "desktop_type": "type_text",
        "desktop_hotkey": "press_hotkey",
        "desktop_scroll": "scroll",
        "desktop_open_app": "open_app",
        "desktop_wait": "wait",
    }
    if name in act_map:
        resp = query_cua_socket(
            {"cmd": "act", "action": act_map[name], "args": {**args, **target_args}},
            timeout_seconds=45.0,
        )
        return make_tool_result(resp)

    return make_tool_result({"ok": False, "error": f"未知工具: {name}"}, force_error=True)


def handle_request(req: Dict[str, Any]) -> Optional[Dict[str, Any]]:
    req_id = req.get("id")
    method = req.get("method")
    params = req.get("params") if isinstance(req.get("params"), dict) else {}

    # 通知消息无 id，不回包
    if req_id is None:
        return None

    if method == "initialize":
        proto = params.get("protocolVersion") or "2024-11-05"
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": proto,
                "capabilities": {
                    "tools": {"listChanged": False},
                },
                "serverInfo": {
                    "name": "miremote-cua",
                    "version": "2.0.0",
                },
            },
        }

    if method == "ping":
        return {"jsonrpc": "2.0", "id": req_id, "result": {}}

    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS}}

    if method == "tools/call":
        tool_name = str(params.get("name", "")).strip()
        tool_args = params.get("arguments", {})
        result = handle_tool_call(tool_name, tool_args)
        return {"jsonrpc": "2.0", "id": req_id, "result": result}

    return {
        "jsonrpc": "2.0",
        "id": req_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }


def write_response(resp: Dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def run_self_test() -> int:
    init_resp = handle_request({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
    assert init_resp is not None and init_resp["result"]["serverInfo"]["name"] == "miremote-cua"

    list_resp = handle_request({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
    assert list_resp is not None
    names = [t["name"] for t in list_resp["result"]["tools"]]
    expected = [
        "desktop_list_windows",
        "desktop_observe",
        "desktop_click",
        "desktop_type",
        "desktop_hotkey",
        "desktop_scroll",
        "desktop_open_app",
        "desktop_wait",
        "desktop_status",
    ]
    assert names == expected, f"unexpected tools: {names}"
    assert "desktop_run" not in names

    obs_img = make_observe_result(
        {
            "ok": True,
            "screenCaptureAuthorized": True,
            "screenshotBase64": "AQID",
            "screenshotMimeType": "image/jpeg",
            "observation": {"windowTitle": "Test"},
            "promptContext": "FrontmostApp: Test",
        }
    )
    assert not obs_img["isError"]
    assert obs_img["content"][0]["type"] == "image"
    assert obs_img["content"][0]["mimeType"] == "image/jpeg"
    assert obs_img["content"][0]["data"] == "AQID"
    assert obs_img["content"][1]["type"] == "text"

    obs_ax = make_observe_result(
        {
            "ok": True,
            "screenCaptureAuthorized": False,
            "observation": {"windowTitle": "Test"},
            "degradedReason": "未授权屏幕录制权限",
        }
    )
    assert not obs_ax["isError"]
    assert len(obs_ax["content"]) == 1
    assert obs_ax["content"][0]["type"] == "text"

    print("SELF-TEST PASS (cua_mcp_server.py)")
    return 0


def main() -> int:
    if len(sys.argv) > 1 and sys.argv[1] == "--self-test":
        return run_self_test()

    for line in sys.stdin:
        stripped = line.strip()
        if not stripped:
            continue
        try:
            req = json.loads(stripped)
        except json.JSONDecodeError as exc:
            write_response(
                {
                    "jsonrpc": "2.0",
                    "id": None,
                    "error": {"code": -32700, "message": f"Parse error: {exc}"},
                }
            )
            continue

        if not isinstance(req, dict):
            write_response(
                {
                    "jsonrpc": "2.0",
                    "id": None,
                    "error": {"code": -32600, "message": "Invalid Request"},
                }
            )
            continue

        resp = handle_request(req)
        if resp is not None:
            write_response(resp)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
