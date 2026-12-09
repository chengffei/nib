#!/usr/bin/env python3
"""Smoke test for Nib's Claude Code editor connection (Nib/IDEServer.swift), playing the part of the claude CLI.
Run with Nib open:  python3 scripts/ide/smoke.py
Reads Nib's lock file in ~/.claude/ide, connects with its token, and checks the handshake, the tool list, the reading
tools, that a wrong token is refused and that openDiff is declined. Re-run after a Claude Code upgrade: the protocol is
reverse-engineered (coder/claudecode.nvim PROTOCOL.md), so this is how a breaking change would show."""
import base64, json, os, socket, struct, sys

def lock():
    folder = os.path.join(os.environ.get("CLAUDE_CONFIG_DIR", os.path.expanduser("~/.claude")), "ide")
    for name in sorted(os.listdir(folder)) if os.path.isdir(folder) else []:
        if name.endswith(".lock"):
            data = json.load(open(os.path.join(folder, name)))
            if data.get("ideName") == "Nib":
                return int(name[:-5]), data
    sys.exit("no Nib lock file: is Nib running?")

def connect(port, token):
    s = socket.create_connection(("127.0.0.1", port), timeout=3)
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall((f"GET / HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
               f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\nX-Claude-Code-Ide-Authorization: {token}\r\n\r\n").encode())
    head = b""
    while b"\r\n\r\n" not in head:
        chunk = s.recv(1024)
        if not chunk: break
        head += chunk
    return s, head.split(b"\r\n")[0].decode(errors="replace")

def send(s, obj):
    data = json.dumps(obj).encode()
    mask = os.urandom(4)
    header = bytes([0x81])
    header += bytes([0x80 | len(data)]) if len(data) < 126 else bytes([0x80 | 126]) + struct.pack(">H", len(data))
    s.sendall(header + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

def recv(s):
    b1, b2 = s.recv(2)
    length = b2 & 0x7F
    if length == 126: length = struct.unpack(">H", s.recv(2))[0]
    elif length == 127: length = struct.unpack(">Q", s.recv(8))[0]
    data = b""
    while len(data) < length: data += s.recv(length - len(data))
    return json.loads(data)

def call(s, id, method, params=None):
    send(s, {"jsonrpc": "2.0", "id": id, "method": method, "params": params or {}})
    while True:
        message = recv(s)
        if message.get("id") == id: return message

failures = []
def check(label, ok):
    print(("ok   " if ok else "FAIL ") + label)
    if not ok: failures.append(label)

port, data = lock()
check("lock file has pid, ws transport and a token", data.get("transport") == "ws" and data.get("pid") and len(data.get("authToken", "")) >= 32)
bad, status = connect(port, "wrong-token")
check("wrong token refused", "101" not in status)
bad.close()
s, status = connect(port, data["authToken"])
check("handshake with token accepted", "101" in status)
init = call(s, 1, "initialize", {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "claude-code", "version": "smoke"}})
check("initialize returns serverInfo Nib", init.get("result", {}).get("serverInfo", {}).get("name") == "Nib")
send(s, {"jsonrpc": "2.0", "method": "notifications/initialized"})
tools = [t["name"] for t in call(s, 2, "tools/list").get("result", {}).get("tools", [])]
for name in ["getCurrentSelection", "getLatestSelection", "getOpenEditors", "getWorkspaceFolders", "openFile", "close_tab"]:
    check(f"tools/list has {name}", name in tools)
check("openDiff not offered", "openDiff" not in tools)
folders = json.loads(call(s, 3, "tools/call", {"name": "getWorkspaceFolders", "arguments": {}})["result"]["content"][0]["text"])
check("getWorkspaceFolders answers", folders.get("success") is True)
editors = json.loads(call(s, 4, "tools/call", {"name": "getOpenEditors", "arguments": {}})["result"]["content"][0]["text"])
check("getOpenEditors answers", "tabs" in editors)
selection = call(s, 5, "tools/call", {"name": "getCurrentSelection", "arguments": {}})
check("getCurrentSelection answers", "result" in selection)
diff = call(s, 6, "tools/call", {"name": "openDiff", "arguments": {}})
check("openDiff declined with an error", "error" in diff)
unknown = call(s, 7, "no/such/method")
check("unknown method -> -32601", unknown.get("error", {}).get("code") == -32601)
s.close()
print("\n" + ("all passed" if not failures else f"{len(failures)} failed"))
sys.exit(1 if failures else 0)
