#!/usr/bin/env python3
"""
OpenXiaomiRemote CUA 本地 stdio MCP Server（纯 Python 3 标准库，零第三方依赖）。
仅做 MCP JSON-RPC 2.0 (stdio) <-> ~/Library/Application Support/OpenXiaomiRemote/cua.sock 转发，
不直接调用任何 macOS TCC 敏感 API，完全复用已授权的 OpenXiaomiRemote.app。
"""

import json
import os
import socket
import sys
from typing import Any, Dict, Optional

DEFAULT_SOCK_PATH = os.path.expanduser(
    "~/Library/Application Support/OpenXiaomiRemote/cua.sock"
)

ACT_ENUM = [
    "open_app",
    "open_url",
    "click_element",
    "click_point",
    "type_text",
    "press_hotkey",
    "scroll",
    "wait",
    "ask_confirm",
    "finish",
    "fail",
]

TOOLS = [
    {
        "name": "desktop_status",
        "description": "查询桌面助手运行状态、当前步数与辅助功能授权状态。",
        "inputSchema": {
            "type": "object",
            "properties": {},
            "additionalProperties": False,
        },
    },
    {
        "name": "desktop_observe",
        "description": "获取当前前台应用、窗口标题/坐标与语义控件树（密码框已脱敏）。",
        "inputSchema": {
            "type": "object",
            "properties": {},
            "additionalProperties": False,
        },
    },
    {
        "name": "desktop_act",
        "description": "原子执行单条桌面动作（必经实时观察与红/黄/绿三档安全护栏校验）。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {
                    "type": "string",
                    "enum": ACT_ENUM,
                    "description": "要执行的原子动作名",
                },
                "args": {
                    "type": "object",
                    "description": "动作参数对象（如 open_app 的 {\"name\":\"Safari\"}）",
                    "additionalProperties": True,
                },
            },
            "required": ["action"],
            "additionalProperties": False,
        },
    },
    {
        "name": "desktop_run",
        "description": "下发自然语言目标，运行内置 CUA 闭环并返回最终反馈与步骤。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "prompt": {
                    "type": "string",
                    "minLength": 1,
                    "description": "自然语言桌面任务指令",
                }
            },
            "required": ["prompt"],
            "additionalProperties": False,
        },
    },
    {
        "name": "desktop_cancel",
        "description": "立即急停当前正在运行的桌面助手任务。",
        "inputSchema": {
            "type": "object",
            "properties": {},
            "additionalProperties": False,
        },
    },
]


def get_socket_path() -> str:
    for key in ("OPEN_XIAOMI_REMOTE_CUA_SOCK", "MIREMOTE_CUA_SOCK"):
        env_path = os.environ.get(key, "").strip()
        if env_path:
            return env_path
    return DEFAULT_SOCK_PATH


def query_cua_socket(
    payload: Dict[str, Any], timeout_seconds: float = 10.0
) -> Dict[str, Any]:
    sock_path = get_socket_path()
    if not os.path.exists(sock_path):
        return {
            "ok": False,
            "error": f"cua.sock 不存在（{sock_path}），请确认 OpenXiaomiRemote.app 已启动",
        }

    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout_seconds)
    try:
        sock.connect(sock_path)
        req_line = json.dumps(payload, ensure_ascii=False) + "\n"
        sock.sendall(req_line.encode("utf-8"))

        chunks = []
        total_bytes = 0
        while total_bytes < 1024 * 1024:
            data = sock.recv(8192)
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


def make_tool_result(payload: Dict[str, Any], force_error: Optional[bool] = None) -> Dict[str, Any]:
    is_err = (not bool(payload.get("ok", False))) if force_error is None else force_error
    return {
        "content": [
            {
                "type": "text",
                "text": json.dumps(payload, ensure_ascii=False),
            }
        ],
        "isError": is_err,
    }


def handle_tool_call(name: str, arguments: Any) -> Dict[str, Any]:
    args = arguments if isinstance(arguments, dict) else {}
    if name == "desktop_status":
        return make_tool_result(query_cua_socket({"cmd": "status"}, timeout_seconds=5.0))

    if name == "desktop_observe":
        return make_tool_result(query_cua_socket({"cmd": "observe"}, timeout_seconds=10.0))

    if name == "desktop_act":
        action = str(args.get("action", "")).strip()
        if not action:
            return make_tool_result({"ok": False, "error": "缺少 action 参数"}, force_error=True)
        act_args = args.get("args")
        if act_args is None:
            act_args = {}
        if not isinstance(act_args, dict):
            return make_tool_result({"ok": False, "error": "args 必须为对象"}, force_error=True)
        resp = query_cua_socket(
            {"cmd": "act", "action": action, "args": act_args},
            timeout_seconds=45.0,
        )
        return make_tool_result(resp)

    if name == "desktop_run":
        prompt = str(args.get("prompt", "")).strip()
        if not prompt:
            return make_tool_result({"ok": False, "error": "缺少 prompt 参数"}, force_error=True)
        resp = query_cua_socket(
            {"cmd": "run", "prompt": prompt},
            timeout_seconds=70.0,
        )
        return make_tool_result(resp)

    if name == "desktop_cancel":
        return make_tool_result(query_cua_socket({"cmd": "cancel"}, timeout_seconds=5.0))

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
                    "version": "1.0.0",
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


def main() -> int:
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
