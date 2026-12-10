#!/usr/bin/env python3
"""ECO-2103 websocket end-to-end update canary (stdlib only).

Connects to the public websocket-api, subscribes to ONE topic and waits for an `update` push. A
pass proves the whole path: node -> BPS -> Redis PUBLISH -> websocket-api -> Caddy/TLS -> client.
Writes node_exporter textfile metrics (default /var/lib/node_exporter/textfile/ws_canary.prom):

  dcc_ws_canary_last_run_timestamp_seconds   every run
  dcc_ws_canary_last_success_timestamp_seconds   only when an `update` arrived (kept across failed runs)
  dcc_ws_canary_success                      1/0 for the latest run

Config (env): WS_CANARY_URL (default wss://testnet-ws.decentralchain.io/ws), WS_CANARY_TOPIC
(REQUIRED, e.g. topic://state/<address>/<key> of a key that changes at least every few minutes),
WS_CANARY_TIMEOUT (seconds, default 90). Run from a systemd timer every 5 min (see
runbooks/vps-maintenance.md, "Websocket update canary"). No credential is used or printed.
"""
import base64
import json
import os
import socket
import ssl
import struct
import sys
import time
import urllib.parse


def encode_frame(payload: bytes, opcode: int = 1) -> bytes:
    """Client frames must be masked (RFC 6455 5.3)."""
    mask = os.urandom(4)
    n = len(payload)
    head = bytes([0x80 | opcode])
    if n < 126:
        head += bytes([0x80 | n])
    elif n < 65536:
        head += bytes([0x80 | 126]) + struct.pack(">H", n)
    else:
        head += bytes([0x80 | 127]) + struct.pack(">Q", n)
    return head + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload))


def read_exact(sock, n):
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("closed")
        buf += chunk
    return buf


def read_frame(sock):
    """Return (opcode, payload) of one (unfragmented, server->client) frame."""
    b0, b1 = read_exact(sock, 2)
    n = b1 & 0x7F
    if n == 126:
        n = struct.unpack(">H", read_exact(sock, 2))[0]
    elif n == 127:
        n = struct.unpack(">Q", read_exact(sock, 8))[0]
    if n > 1 << 20:
        raise ValueError("frame too large")
    return b0 & 0x0F, read_exact(sock, n)


def run(url, topic, timeout, now=time.time):
    """True when an `update` for the topic arrives within `timeout` seconds."""
    u = urllib.parse.urlparse(url)
    port = u.port or (443 if u.scheme == "wss" else 80)
    deadline = now() + timeout
    raw = socket.create_connection((u.hostname, port), timeout=15)
    sock = ssl.create_default_context().wrap_socket(raw, server_hostname=u.hostname) if u.scheme == "wss" else raw
    try:
        key = base64.b64encode(os.urandom(16)).decode()
        sock.sendall((f"GET {u.path or '/'} HTTP/1.1\r\nHost: {u.hostname}\r\nConnection: Upgrade\r\n"
                      f"Upgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {key}\r\n\r\n").encode())
        resp = b""
        while b"\r\n\r\n" not in resp:
            resp += read_exact(sock, 1)
        if b" 101 " not in resp.split(b"\r\n", 1)[0]:
            return False
        sock.sendall(encode_frame(json.dumps({"type": "subscribe", "topic": topic}).encode()))
        while now() < deadline:
            sock.settimeout(max(1.0, deadline - now()))
            op, data = read_frame(sock)
            if op == 9:                                   # ping -> pong
                sock.sendall(encode_frame(data, 10))
            elif op == 1:
                msg = json.loads(data)
                if msg.get("type") == "ping":
                    sock.sendall(encode_frame(json.dumps({"type": "pong", "message_number": msg.get("message_number", 0)}).encode()))
                elif msg.get("type") == "update" and msg.get("topic") == topic:
                    return True
            elif op == 8:
                return False
        return False
    except (OSError, ValueError, ConnectionError):
        return False
    finally:
        try:
            sock.close()
        except OSError:
            pass


def render(ok, ts, prev_success):
    last_ok = ts if ok else prev_success
    lines = ["# TYPE dcc_ws_canary_success gauge", f"dcc_ws_canary_success {1 if ok else 0}",
             "# TYPE dcc_ws_canary_last_run_timestamp_seconds gauge", f"dcc_ws_canary_last_run_timestamp_seconds {int(ts)}"]
    if last_ok:
        lines += ["# TYPE dcc_ws_canary_last_success_timestamp_seconds gauge",
                  f"dcc_ws_canary_last_success_timestamp_seconds {int(last_ok)}"]
    return "\n".join(lines) + "\n"


def prev_success_ts(path):
    try:
        for line in open(path):
            if line.startswith("dcc_ws_canary_last_success_timestamp_seconds "):
                return float(line.split()[1])
    except (OSError, ValueError):
        pass
    return 0.0


def main():
    topic = os.environ.get("WS_CANARY_TOPIC")
    if not topic:
        print("WS_CANARY_TOPIC is required", file=sys.stderr)
        return 2
    out = os.environ.get("WS_CANARY_OUT", "/var/lib/node_exporter/textfile/ws_canary.prom")
    ok = run(os.environ.get("WS_CANARY_URL", "wss://testnet-ws.decentralchain.io/ws"), topic,
             float(os.environ.get("WS_CANARY_TIMEOUT", "90")))
    body = render(ok, time.time(), prev_success_ts(out))
    tmp = out + ".tmp"
    with open(tmp, "w") as f:
        f.write(body)
    os.replace(tmp, out)
    print("ws canary:", "OK" if ok else "FAILED")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
