"""Unit tests for scripts/ws-update-canary.py (framing, metric rendering). No network."""
import importlib.util
import pathlib
import socket
import threading
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("ws_canary", ROOT / "scripts" / "ws-update-canary.py")
wc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wc)


class Frames(unittest.TestCase):
    def test_client_frame_is_masked_and_roundtrips(self):
        f = wc.encode_frame(b'{"type":"pong"}')
        self.assertEqual(f[0], 0x81)
        self.assertTrue(f[1] & 0x80)                       # mask bit set
        mask, body = f[2:6], f[6:]
        self.assertEqual(bytes(b ^ mask[i % 4] for i, b in enumerate(body)), b'{"type":"pong"}')

    def test_read_server_frame_all_length_forms(self):
        for n in (5, 300, 70000):
            a, b = socket.socketpair()
            payload = b"x" * n
            head = bytes([0x81, n]) if n < 126 else (bytes([0x81, 126]) + n.to_bytes(2, "big") if n < 65536
                                                    else bytes([0x81, 127]) + n.to_bytes(8, "big"))
            threading.Thread(target=a.sendall, args=(head + payload,), daemon=True).start()
            self.assertEqual(wc.read_frame(b), (1, payload))
            a.close(); b.close()


class Render(unittest.TestCase):
    def test_success_and_failure_keep_last_success(self):
        ok = wc.render(True, 1000, 0)
        self.assertIn("dcc_ws_canary_success 1", ok)
        self.assertIn("dcc_ws_canary_last_success_timestamp_seconds 1000", ok)
        bad = wc.render(False, 2000, 1000)
        self.assertIn("dcc_ws_canary_success 0", bad)
        self.assertIn("dcc_ws_canary_last_success_timestamp_seconds 1000", bad)
        self.assertNotIn("last_success", wc.render(False, 2000, 0))


if __name__ == "__main__":
    unittest.main()
