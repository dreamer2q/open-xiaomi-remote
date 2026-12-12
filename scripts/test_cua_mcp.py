#!/usr/bin/env python3
"""
离线单测 scripts/cua_mcp_server.py：
用临时 mock Unix Domain Socket 验证 MCP 握手、tools/list、tools/call
正常/红灯拦截/异常关闭全分支。
"""

import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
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
                    resp = {"ok": True, "running": False, "axAuthorized": True, "step": 0, "maxSteps": 8}
                elif cmd == "observe":
                    resp = {
                        "ok": True,
                        "observation": {
                            "windowTitle": "Mock Browser",
                            "elements": [{"id": "e1", "role": "AXLink", "title": "首页"}],
                        },
                    }
                elif cmd == "act":
                    action = req.get("action")
                    args = req.get("args", {})
                    if action == "open_url" and str(args.get("url", "")).startswith("file://"):
                        resp = {
                            "ok": False,
                            "tier": "red",
                            "action": "open_url",
                            "error": "安全护栏拦截：仅允许 http/https",
                        }
                    else:
                        resp = {
                            "ok": True,
                            "tier": "green",
                            "action": action,
                            "message": f"executed {action}",
                        }
                elif cmd == "run":
                    resp = {
                        "ok": True,
                        "status": "finished",
                        "message": f"done: {req.get('prompt')}",
                        "steps": 1,
                        "model": "gpt-4o-mini",
                        "latencyMs": 42,
                    }
                elif cmd == "cancel":
                    resp = {"ok": True, "cancelled": True}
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
            # 1. initialize + initialized notification + ping
            init_resp = rpc_call(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "initialize",
                    "params": {"protocolVersion": "2024-11-05", "capabilities": {}},
                },
            )
            assert init_resp["result"]["serverInfo"]["name"] == "miremote-cua"

            assert proc.stdin is not None
            proc.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}) + "\n")
            proc.stdin.flush()

            ping_resp = rpc_call(proc, {"jsonrpc": "2.0", "id": 2, "method": "ping"})
            assert ping_resp["result"] == {}
            print("  ok  MCP initialize + notifications/initialized + ping")

            # 2. tools/list
            list_resp = rpc_call(proc, {"jsonrpc": "2.0", "id": 3, "method": "tools/list"})
            tools = list_resp["result"]["tools"]
            names = [t["name"] for t in tools]
            assert names == [
                "desktop_status",
                "desktop_observe",
                "desktop_act",
                "desktop_run",
                "desktop_cancel",
            ], f"unexpected tools: {names}"
            act_schema = next(t["inputSchema"] for t in tools if t["name"] == "desktop_act")
            assert "open_app" in act_schema["properties"]["action"]["enum"]
            print("  ok  MCP tools/list 返回 5 个工具及完整 inputSchema")

            # 3. tools/call desktop_status & desktop_observe
            st_resp = rpc_call(
                proc,
                {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "desktop_status", "arguments": {}}},
            )
            assert st_resp["result"]["isError"] is False
            st_payload = json.loads(st_resp["result"]["content"][0]["text"])
            assert st_payload["ok"] is True and st_payload["maxSteps"] == 8

            obs_resp = rpc_call(
                proc,
                {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "desktop_observe", "arguments": {}}},
            )
            assert obs_resp["result"]["isError"] is False
            obs_payload = json.loads(obs_resp["result"]["content"][0]["text"])
            assert obs_payload["observation"]["windowTitle"] == "Mock Browser"
            print("  ok  MCP desktop_status & desktop_observe 正常往返")

            # 4. desktop_act 绿灯放行 & 红灯拦截
            act_ok = rpc_call(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 6,
                    "method": "tools/call",
                    "params": {"name": "desktop_act", "arguments": {"action": "open_app", "args": {"name": "Safari"}}},
                },
            )
            assert act_ok["result"]["isError"] is False
            act_ok_payload = json.loads(act_ok["result"]["content"][0]["text"])
            assert act_ok_payload["tier"] == "green"

            act_red = rpc_call(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 7,
                    "method": "tools/call",
                    "params": {"name": "desktop_act", "arguments": {"action": "open_url", "args": {"url": "file:///etc/passwd"}}},
                },
            )
            assert act_red["result"]["isError"] is True
            act_red_payload = json.loads(act_red["result"]["content"][0]["text"])
            assert act_red_payload["tier"] == "red"
            print("  ok  MCP desktop_act 绿灯放行与红灯拦截透传")

            # 5. desktop_run & desktop_cancel
            run_resp = rpc_call(
                proc,
                {
                    "jsonrpc": "2.0",
                    "id": 8,
                    "method": "tools/call",
                    "params": {"name": "desktop_run", "arguments": {"prompt": "查看当前窗口"}},
                },
            )
            assert run_resp["result"]["isError"] is False
            cancel_resp = rpc_call(
                proc,
                {"jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": {"name": "desktop_cancel", "arguments": {}}},
            )
            assert cancel_resp["result"]["isError"] is False
            print("  ok  MCP desktop_run & desktop_cancel 正常")

            # 6. socket 关闭后的异常分支（server 不崩溃，返回 isError=True）
            mock.stop()
            time.sleep(0.05)
            down_resp = rpc_call(
                proc,
                {"jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": {"name": "desktop_status", "arguments": {}}},
            )
            assert down_resp["result"]["isError"] is True
            down_payload = json.loads(down_resp["result"]["content"][0]["text"])
            assert down_payload["ok"] is False
            ping_after = rpc_call(proc, {"jsonrpc": "2.0", "id": 11, "method": "ping"})
            assert ping_after["result"] == {}
            print("  ok  MCP socket 断开后返回 isError=True 且服务进程存活")

        finally:
            mock.stop()
            if proc.stdin:
                proc.stdin.close()
            proc.wait(timeout=3)
            assert proc.returncode == 0, f"unexpected exit code: {proc.returncode}"

    print("MCP SELF-TEST PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
