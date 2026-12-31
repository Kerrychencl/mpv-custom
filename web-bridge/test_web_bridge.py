"""Regression tests for web-bridge host, URL cleanup, and local-video protection."""
import json
import os
import struct
import subprocess
import sys
import time
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
HOST_DIR = os.path.join(ROOT, "web-bridge", "host")
sys.path.insert(0, HOST_DIR)
import mpv_web_bridge as bridge  # noqa: E402


class FakePipe:
    def __init__(self, idle_active, path_resp):
        self.idle_active = idle_active
        self.path_resp = path_resp

    def ipc_request(self, cmd, timeout=1.5):
        if cmd == ["get_property", "idle-active"]:
            return {"error": "success", "data": self.idle_active}
        if cmd == ["get_property", "path"]:
            return self.path_resp
        return {"error": "unsupported"}


class WebBridgeHostTests(unittest.TestCase):
    def test_validate_url(self):
        self.assertEqual(
            bridge.validate_url("https://www.bilibili.com/video/BV1xx411c7mD?p=2"),
            "https://www.bilibili.com/video/BV1xx411c7mD?p=2",
        )
        for bad in ("file:///C:/a.mp4", "javascript:alert(1)", "https://a.com/x\n--evil", ""):
            with self.assertRaises(ValueError):
                bridge.validate_url(bad)

    def test_local_video_protection(self):
        # Idle or web URL -> safe to reuse
        self.assertTrue(bridge.is_web_window_safe_to_reuse(FakePipe(True, {"error": "property unavailable"})))
        self.assertTrue(
            bridge.is_web_window_safe_to_reuse(FakePipe(False, {"error": "success", "data": "https://youtu.be/abc"}))
        )
        # Local file or non-web source -> must NOT overwrite
        self.assertFalse(
            bridge.is_web_window_safe_to_reuse(FakePipe(False, {"error": "success", "data": r"D:\Videos\movie.mkv"}))
        )
        self.assertFalse(
            bridge.is_web_window_safe_to_reuse(FakePipe(False, {"error": "success", "data": "av://lavfi:color"}))
        )

    def test_native_messaging_ping_via_bat(self):
        payload = json.dumps({"action": "ping"}).encode("utf-8")
        framed = struct.pack("<I", len(payload)) + payload
        proc = subprocess.run(
            ["cmd.exe", "/c", os.path.join(HOST_DIR, "mpv_web_bridge.bat")],
            input=framed,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=10,
            check=True,
        )
        n = struct.unpack("<I", proc.stdout[:4])[0]
        self.assertEqual(len(proc.stdout), 4 + n)
        resp = json.loads(proc.stdout[4 : 4 + n].decode("utf-8"))
        self.assertTrue(resp["ok"])
        self.assertTrue(resp["mpv_exists"])

    def test_background_clean_url_rules(self):
        deno = os.path.join(ROOT, "deno.exe")
        if not os.path.isfile(deno):
            self.skipTest("deno.exe not available")
        bg_path = os.path.join(ROOT, "web-bridge", "extension", "background.js").replace("\\", "/")
        js_test = f"""
const src = await Deno.readTextFile("{bg_path}");
const fn = new Function(
  src.slice(0, src.indexOf("async function inspectAndPauseTab")) +
  "\\nreturn cleanUrl;"
)();
const assertEq = (a, b) => {{ if (a !== b) throw new Error(a + " !== " + b); }};
assertEq(
  fn("https://www.youtube.com/watch?v=abc&list=PL123&index=2&t=120s", true, true),
  "https://www.youtube.com/watch?v=abc"
);
assertEq(
  fn("https://www.youtube.com/watch?v=abc&t=120s", true, false),
  "https://www.youtube.com/watch?v=abc&t=120s"
);
assertEq(
  fn("https://www.youtube.com/playlist?list=PL123", true, false),
  "https://www.youtube.com/playlist?list=PL123"
);
assertEq(
  fn("https://www.bilibili.com/video/BV1xx?p=3&spm_id_from=333.1007&vd_source=xyz&t=60", true, true),
  "https://www.bilibili.com/video/BV1xx?p=3"
);
assertEq(fn("chrome://extensions", true, false), null);
console.log("CLEAN_URL_OK");
"""
        proc = subprocess.run([deno, "eval", js_test], capture_output=True, text=True, timeout=10)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("CLEAN_URL_OK", proc.stdout)

    def test_live_mpv_ipc_loadfile_and_local_guard(self):
        mpv_exe = os.path.join(ROOT, "mpv.exe")
        if not os.path.isfile(mpv_exe):
            self.skipTest("mpv.exe not available")
        pipe_name = r"\\.\pipe\mpv-custom-unit-test"
        proc = subprocess.Popen(
            [mpv_exe, "--no-config", "--vo=null", "--ao=null", "--idle=yes", f"--input-ipc-server={pipe_name}"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            conn = None
            for _ in range(25):
                time.sleep(0.15)
                conn = bridge.MpvIpcPipe.connect(pipe_name, timeout=0.2)
                if conn:
                    break
            self.assertIsNotNone(conn)
            with conn:
                self.assertTrue(bridge.is_web_window_safe_to_reuse(conn))
                r = conn.ipc_request(["loadfile", "av://lavfi:color=c=black:s=320x240:d=15", "replace", -1, {"start": "7"}])
                self.assertEqual(r.get("error"), "success")
                time.sleep(0.25)
                pos = conn.ipc_request(["get_property", "time-pos"]).get("data", 0)
                self.assertGreaterEqual(pos, 6.5)
                self.assertFalse(bridge.is_web_window_safe_to_reuse(conn))
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except Exception:
                proc.kill()


if __name__ == "__main__":
    unittest.main()
