#!/usr/bin/env python3
"""
离线单测 scripts/cua_mcp_server.py：
用临时 mock Unix Domain Socket 验证 MCP 握手、tools/list（8 个原子工具，不含 desktop_run）、
desktop_observe 返回标准 image + text content block、各原子工具转发与红灯拦截。
"""

import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
from pathlib import Path


class MockCUAServer:
    def __init__(self, sock_path: str) -> None:
        self.sock_path = sock_path
        self.stop_event = threading.Event()
        self.server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server.bind(sock_path)
        os.chmod(sock_path, 0o600)
        self.server.listen(8)
        self.server.settimeout(0.2)
        self.thread = threading.Thread(target=self._serve, daemon=True)
        self.requests = []

    def start(self) -> None:
        self.thread.start()

    def stop(self) -> None:
        self.stop_event.set()
        self.thread.join(timeout=2.0)
        try:
            self.server.close()
        except OSError:
            pass
        if os.path.exists(self.sock_path):
            os.unlink(self.sock_path)

    def _serve(self) -> None:
        while not self.stop_event.is_set():
            try:
                conn, _ = self.server.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                data = conn.recv(65536).decode("utf-8", errors="replace").strip()
                if not data:
                    continue
                req = json.loads(data.splitlines()[0])
                self.requests.append(req)
                cmd = req.get("cmd")
                if cmd == "status":
                    resp = {
                        "ok": True,
                        "running": False,
                        "axAuthorized": True,
                        "inputMonitoringAuthorized": True,
                        "microphoneAuthorized": True,
                        "screenCaptureAuthorized": True,
                        "availableTools": [
                            "desktop_observe",
                            "desktop_click",
                            "desktop_type",
                            "desktop_hotkey",
                            "desktop_scroll",
                            "desktop_open_app",
                            "desktop_wait",
                            "desktop_status",
                        ],
                    }
                elif cmd == "observe":
                    include_ss = req.get("include_screenshot", True)
                    resp = {
                        "ok": True,
                        "screenCaptureAuthorized": bool(include_ss),
                        "observation": {
                            "windowTitle": "Mock Browser",
                            "elements": [{"id": "e1", "role": "AXLink", "title": "首页"}],
                        },
                        "promptContext": "FrontmostApp: Mock Browser",
                    }
                    if include_ss:
                        resp["screenshotBase64"] = "/9j/4AAQSkZJRg=="
                        resp["screenshotMimeType"] = "image/jpeg"
                    else:
                        resp["degradedReason"] = "跳过截图，仅返回 AX 文本感知"
                elif cmd == "act":
                    action = req.get("action")
                    args = req.get("args", {})
                    if action == "type_text" and str(args.get("element_id", "")) == "sec1":
                        resp = {
                            "ok": False,
                            "tier": "red",
                            "action": "type_text",
                            "error": "安全护栏拦截：禁止向密码输入框输入内容",
                        }
                    else:
                        resp = {
                            "ok": True,
                            "tier": "green",
                            "action": action,
                            "message": f"executed {action}",
                        }
                else:
                    resp = {"ok": False, "error": f"unknown cmd: {cmd}"}
                conn.sendall((json.dumps(resp, ensure_ascii=False) + "\n").encode("utf-8"))


def rpc_call(proc: subprocess.Popen, payload: dict) -> dict:
    assert proc.stdin is not None and proc.stdout is not None
    proc.stdin.write(json.dumps(payload, ensure_ascii=False) + "\n")
    proc.stdin.flush()
    line = proc.stdout.readline()
    assert line, "MCP server stdout closed unexpectedly"
    return json.loads(line)


def main() -> int:
    repo_root = Path(__file__).resolve().parent.parent
    server_script = repo_root / "scripts" / "cua_mcp_server.py"
    assert server_script.exists(), f"missing {server_script}"

    with tempfile.TemporaryDirectory() as tmpdir:
        sock_path = os.path.join(tmpdir, "cua.sock")
        mock = MockCUAServer(sock_path)
        mock.start()

        env = os.environ.copy()
        env["MIREMOTE_CUA_SOCK"] = sock_path
        proc = subprocess.Popen(
            [sys.executable, str(server_script)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        try:
            # 1. initialize
            init_resp = rpc_call(
                proc,
                {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}},
            )
            assert init_resp["result"]["serverInfo"]["name"] == "miremote-cua"

            # 2. tools/list
            list_resp = rpc_call(proc, {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
            tools = list_resp["result"]["tools"]
            tool_names = [t["name"] for t in tools]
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
            assert tool_names == expected, f"unexpected tools: {tool_names}"
            assert "desktop_run" not in tool_names
            print("  ok  MCP initialize & tools/list 9 个原子工具校验通过（无 desktop_run）")

            # 3. desktop_observe (带截图 -> image + text content block)
            obs_resp = rpc_call(
                proc,
                {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "desktop_observe", "arguments": {}}},
            )
            obs_res = obs_resp["result"]
            assert not obs_res["isError"]
            assert len(obs_res["content"]) == 2
            assert obs_res["content"][0]["type"] == "image"
            assert obs_res["content"][0]["mimeType"] == "image/jpeg"
            assert obs_res["content"][0]["data"] == "/9j/4AAQSkZJRg=="
            assert obs_res["content"][1]["type"] == "text"
            obs_text = json.loads(obs_res["content"][1]["text"])
            assert obs_text["observation"]["windowTitle"] == "Mock Browser"

            # 3b. desktop_observe(include_screenshot=false -> 纯 text content block)
            obs_no_img = rpc_call(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 4,
                    "method": "tools/call",
                    "params": {"name": "desktop_observe", "arguments": {"include_screenshot": False}},
                },
            )
            assert len(obs_no_img["result"]["content"]) == 1
            assert obs_no_img["result"]["content"][0]["type"] == "text"
            print("  ok  MCP desktop_observe 标准 image+text block 与纯 AX 降级校验通过")

            # 4. desktop_status & 原子动作转发
            status_resp = rpc_call(
                proc,
                {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "desktop_status", "arguments": {}}},
            )
            assert not status_resp["result"]["isError"]
            status_data = json.loads(status_resp["result"]["content"][0]["text"])
            assert status_data["axAuthorized"] and status_data["screenCaptureAuthorized"]

            for req_id, tool_name, args in [
                (6, "desktop_open_app", {"name": "Safari"}),
                (7, "desktop_click", {"x": 320, "y": 240, "clicks": 1, "button": "right"}),
                (8, "desktop_type", {"text": "hello", "submit": True, "element_id": "e1"}),
                (9, "desktop_hotkey", {"keys": "cmd+k"}),
                (10, "desktop_scroll", {"direction": "down", "amount": 5}),
                (11, "desktop_wait", {"ms": 200}),
            ]:
                call_resp = rpc_call(
                    proc,
                    {"jsonrpc": "2.0", "id": req_id, "method": "tools/call", "params": {"name": tool_name, "arguments": args}},
                )
                assert not call_resp["result"]["isError"], f"{tool_name} failed: {call_resp}"

            # 5. 红灯拦截透传
            deny_resp = rpc_call(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 12,
                    "method": "tools/call",
                    "params": {"name": "desktop_type", "arguments": {"text": "secret", "element_id": "sec1"}},
                },
            )
            assert deny_resp["result"]["isError"] is True
            deny_data = json.loads(deny_resp["result"]["content"][0]["text"])
            assert deny_data["tier"] == "red"
            print("  ok  MCP 原子控制工具转发与红灯拦截透传校验通过")

            assert proc.stdin is not None
            proc.stdin.close()
            rc = proc.wait(timeout=3.0)
            assert rc == 0, f"expected exit 0, got {rc}"
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=2.0)
            mock.stop()

    print("ALL MCP TESTS PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
