import ctypes
from ctypes import wintypes
import json
import os
import struct
import subprocess
import sys
import time

if sys.platform == "win32":
    import msvcrt

    msvcrt.setmode(sys.stdin.fileno(), os.O_BINARY)
    msvcrt.setmode(sys.stdout.fileno(), os.O_BINARY)

VERSION = "1.0.0"
MAX_MESSAGE_BYTES = 1024 * 1024
MAX_URL_LENGTH = 4096
PIPE_NAME = r"\\.\pipe\mpv-custom-web-ipc"

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
MPV_ROOT = os.path.abspath(os.path.join(SCRIPT_DIR, "..", ".."))
MPV_EXE = os.path.join(MPV_ROOT, "mpv.exe")

# Win32 constants
GENERIC_READ = 0x80000000
GENERIC_WRITE = 0x40000000
OPEN_EXISTING = 3
ERROR_PIPE_BUSY = 231
INVALID_HANDLE_VALUE = ctypes.c_void_p(-1).value

DETACHED_PROCESS = 0x00000008
CREATE_NEW_PROCESS_GROUP = 0x00000200
CREATE_NO_WINDOW = 0x08000000
SW_RESTORE = 9


def _read_exact(stream, n):
    chunks = []
    remaining = n
    while remaining > 0:
        chunk = stream.read(remaining)
        if not chunk:
            if not chunks:
                return b""
            raise EOFError("Unexpected EOF while reading native message")
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def read_message():
    raw_len = _read_exact(sys.stdin.buffer, 4)
    if not raw_len:
        return None
    msg_len = struct.unpack("<I", raw_len)[0]
    if msg_len == 0 or msg_len > MAX_MESSAGE_BYTES:
        raise ValueError(f"Invalid message size: {msg_len}")
    payload = _read_exact(sys.stdin.buffer, msg_len)
    return json.loads(payload.decode("utf-8"))


def send_message(obj):
    encoded = json.dumps(obj, ensure_ascii=False).encode("utf-8")
    sys.stdout.buffer.write(struct.pack("<I", len(encoded)))
    sys.stdout.buffer.write(encoded)
    sys.stdout.buffer.flush()


def validate_url(url):
    if not isinstance(url, str):
        raise ValueError("URL must be a string")
    if not url or len(url) > MAX_URL_LENGTH:
        raise ValueError("URL length out of range")
    if "\r" in url or "\n" in url or "\0" in url or any(ord(c) < 32 for c in url):
        raise ValueError("URL contains forbidden control characters")
    lower = url.lower()
    if not (lower.startswith("http://") or lower.startswith("https://")):
        raise ValueError("Only http:// and https:// URLs are allowed")
    return url


def _setup_kernel32():
    k32 = ctypes.WinDLL("kernel32", use_last_error=True)

    k32.CreateFileW.argtypes = [
        wintypes.LPCWSTR,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.LPVOID,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.HANDLE,
    ]
    k32.CreateFileW.restype = wintypes.HANDLE

    k32.WriteFile.argtypes = [
        wintypes.HANDLE,
        wintypes.LPCVOID,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
        wintypes.LPVOID,
    ]
    k32.WriteFile.restype = wintypes.BOOL

    k32.ReadFile.argtypes = [
        wintypes.HANDLE,
        wintypes.LPVOID,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
        wintypes.LPVOID,
    ]
    k32.ReadFile.restype = wintypes.BOOL

    k32.PeekNamedPipe.argtypes = [
        wintypes.HANDLE,
        wintypes.LPVOID,
        wintypes.DWORD,
        ctypes.POINTER(wintypes.DWORD),
        ctypes.POINTER(wintypes.DWORD),
        ctypes.POINTER(wintypes.DWORD),
    ]
    k32.PeekNamedPipe.restype = wintypes.BOOL

    k32.CloseHandle.argtypes = [wintypes.HANDLE]
    k32.CloseHandle.restype = wintypes.BOOL

    return k32


_KERNEL32 = _setup_kernel32() if sys.platform == "win32" else None


class MpvIpcPipe:
    def __init__(self, handle):
        self.handle = handle
        self._buf = bytearray()
        self._req_id = 0

    @classmethod
    def connect(cls, pipe_name=PIPE_NAME, timeout=0.4):
        if _KERNEL32 is None:
            return None
        deadline = time.monotonic() + timeout
        while True:
            handle = _KERNEL32.CreateFileW(
                pipe_name,
                GENERIC_READ | GENERIC_WRITE,
                0,
                None,
                OPEN_EXISTING,
                0,
                None,
            )
            if handle is not None and handle != INVALID_HANDLE_VALUE:
                return cls(handle)
            err = ctypes.get_last_error()
            if err == ERROR_PIPE_BUSY and time.monotonic() < deadline:
                time.sleep(0.025)
                continue
            return None

    def close(self):
        if self.handle is not None and self.handle != INVALID_HANDLE_VALUE:
            try:
                _KERNEL32.CloseHandle(self.handle)
            except Exception:
                pass
            self.handle = None

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        self.close()
        return False

    def _write_all(self, data):
        view = memoryview(data)
        total = 0
        length = len(data)
        while total < length:
            chunk = bytes(view[total:])
            written = wintypes.DWORD(0)
            ok = _KERNEL32.WriteFile(
                self.handle,
                chunk,
                len(chunk),
                ctypes.byref(written),
                None,
            )
            if not ok:
                raise OSError(f"WriteFile failed (err={ctypes.get_last_error()})")
            if written.value == 0:
                raise OSError("WriteFile wrote 0 bytes")
            total += written.value

    def _pop_matching_response(self, rid):
        while True:
            nl = self._buf.find(b"\n")
            if nl == -1:
                return None
            line = bytes(self._buf[:nl]).strip()
            del self._buf[: nl + 1]
            if not line:
                continue
            try:
                msg = json.loads(line.decode("utf-8", errors="replace"))
            except json.JSONDecodeError:
                continue
            if isinstance(msg, dict) and msg.get("request_id") == rid:
                return msg

    def ipc_request(self, cmd, timeout=1.5):
        self._req_id += 1
        rid = self._req_id
        payload = (json.dumps({"command": cmd, "request_id": rid}, ensure_ascii=False) + "\n").encode("utf-8")
        self._write_all(payload)

        deadline = time.monotonic() + timeout
        while True:
            found = self._pop_matching_response(rid)
            if found is not None:
                return found

            if time.monotonic() >= deadline:
                raise TimeoutError(f"mpv IPC request timed out: {cmd[0] if cmd else ''}")

            avail = wintypes.DWORD(0)
            ok = _KERNEL32.PeekNamedPipe(
                self.handle,
                None,
                0,
                None,
                ctypes.byref(avail),
                None,
            )
            if not ok:
                raise OSError(f"PeekNamedPipe failed (err={ctypes.get_last_error()})")

            if avail.value > 0:
                to_read = min(avail.value, 65536)
                buf = ctypes.create_string_buffer(to_read)
                read_bytes = wintypes.DWORD(0)
                ok = _KERNEL32.ReadFile(
                    self.handle,
                    buf,
                    to_read,
                    ctypes.byref(read_bytes),
                    None,
                )
                if not ok:
                    raise OSError(f"ReadFile failed (err={ctypes.get_last_error()})")
                if read_bytes.value > 0:
                    self._buf.extend(buf.raw[: read_bytes.value])
            else:
                time.sleep(0.01)


def is_web_window_safe_to_reuse(pipe):
    try:
        idle_resp = pipe.ipc_request(["get_property", "idle-active"])
        if idle_resp.get("error") == "success" and idle_resp.get("data") is True:
            return True

        path_resp = pipe.ipc_request(["get_property", "path"])
        err = path_resp.get("error")
        if err == "property unavailable":
            return True
        if err != "success":
            return False

        current_path = path_resp.get("data")
        if not current_path:
            return True
        if isinstance(current_path, str):
            lower = current_path.strip().lower()
            if not lower or lower.startswith(("http://", "https://", "ytdl://")):
                return True
        return False
    except Exception:
        return False


def focus_mpv_pid(pid):
    if sys.platform != "win32" or not isinstance(pid, int) or pid <= 0:
        return
    try:
        user32 = ctypes.WinDLL("user32", use_last_error=True)

        enum_proc_type = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
        user32.EnumWindows.argtypes = [enum_proc_type, wintypes.LPARAM]
        user32.EnumWindows.restype = wintypes.BOOL
        user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
        user32.GetWindowThreadProcessId.restype = wintypes.DWORD
        user32.IsWindowVisible.argtypes = [wintypes.HWND]
        user32.IsWindowVisible.restype = wintypes.BOOL
        user32.IsIconic.argtypes = [wintypes.HWND]
        user32.IsIconic.restype = wintypes.BOOL
        user32.ShowWindow.argtypes = [wintypes.HWND, ctypes.c_int]
        user32.ShowWindow.restype = wintypes.BOOL
        user32.SetForegroundWindow.argtypes = [wintypes.HWND]
        user32.SetForegroundWindow.restype = wintypes.BOOL

        target_hwnd = [None]

        def _enum_cb(hwnd, _lparam):
            if not user32.IsWindowVisible(hwnd):
                return True
            win_pid = wintypes.DWORD(0)
            user32.GetWindowThreadProcessId(hwnd, ctypes.byref(win_pid))
            if win_pid.value == pid:
                target_hwnd[0] = hwnd
                return False
            return True

        cb = enum_proc_type(_enum_cb)
        user32.EnumWindows(cb, 0)

        hwnd = target_hwnd[0]
        if hwnd:
            if user32.IsIconic(hwnd):
                user32.ShowWindow(hwnd, SW_RESTORE)
            user32.SetForegroundWindow(hwnd)
    except Exception:
        pass


def launch_mpv(url, start=0, use_web_pipe=True):
    if not os.path.isfile(MPV_EXE):
        raise FileNotFoundError(f"找不到 mpv.exe：{MPV_EXE}")

    args = [MPV_EXE, "--force-window=immediate"]
    if use_web_pipe:
        args.append(f"--input-ipc-server={PIPE_NAME}")
    if start > 0:
        args.append(f"--start={start}")
    args.extend(["--", url])

    creationflags = 0
    if sys.platform == "win32":
        creationflags = DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP | CREATE_NO_WINDOW

    subprocess.Popen(
        args,
        cwd=MPV_ROOT,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        close_fds=True,
        creationflags=creationflags,
    )


def _parse_start(raw_start):
    try:
        val = int(float(raw_start))
        return val if val > 0 else 0
    except (TypeError, ValueError):
        return 0


def handle_ping():
    mpv_exists = os.path.isfile(MPV_EXE)
    web_window_alive = False
    pipe = MpvIpcPipe.connect(PIPE_NAME, timeout=0.2)
    if pipe is not None:
        with pipe:
            try:
                resp = pipe.ipc_request(["get_property", "pid"], timeout=0.6)
                web_window_alive = resp.get("error") == "success"
            except Exception:
                web_window_alive = False
    return {
        "ok": True,
        "version": VERSION,
        "mpv_path": MPV_EXE,
        "mpv_exists": mpv_exists,
        "web_window_alive": web_window_alive,
    }


def handle_play(msg):
    url = validate_url(msg.get("url"))
    start = _parse_start(msg.get("start", 0))
    reuse = bool(msg.get("reuse", True))

    if reuse:
        pipe = MpvIpcPipe.connect(PIPE_NAME, timeout=0.25)
        if pipe is not None:
            with pipe:
                if is_web_window_safe_to_reuse(pipe):
                    if start > 0:
                        resp = pipe.ipc_request(
                            ["loadfile", url, "replace", -1, {"start": str(start)}]
                        )
                        if resp.get("error") != "success":
                            resp = pipe.ipc_request(["loadfile", url, "replace"])
                    else:
                        resp = pipe.ipc_request(["loadfile", url, "replace"])

                    if resp.get("error") == "success":
                        try:
                            pipe.ipc_request(["set_property", "pause", False])
                        except Exception:
                            pass
                        try:
                            pipe.ipc_request(["show-text", "已切換網頁影片", 2000])
                        except Exception:
                            pass
                        try:
                            pid_resp = pipe.ipc_request(["get_property", "pid"], timeout=0.5)
                            if pid_resp.get("error") == "success":
                                focus_mpv_pid(pid_resp.get("data"))
                        except Exception:
                            pass
                        return {"ok": True, "mode": "reused"}
                else:
                    launch_mpv(url, start=start, use_web_pipe=False)
                    return {"ok": True, "mode": "new_window_protected_local"}

    launch_mpv(url, start=start, use_web_pipe=reuse)
    return {"ok": True, "mode": "launched"}


def handle_append(msg):
    url = validate_url(msg.get("url"))
    pipe = MpvIpcPipe.connect(PIPE_NAME, timeout=0.25)
    pipe_existed = False

    if pipe is not None:
        pipe_existed = True
        with pipe:
            if is_web_window_safe_to_reuse(pipe):
                resp = pipe.ipc_request(["loadfile", url, "append-play"])
                if resp.get("error") == "success":
                    try:
                        pipe.ipc_request(["show-text", "已加入待播清單", 2000])
                    except Exception:
                        pass
                    return {"ok": True, "mode": "appended"}

    launch_mpv(url, start=0, use_web_pipe=(not pipe_existed))
    return {"ok": True, "mode": "launched"}


def handle_new_window(msg):
    url = validate_url(msg.get("url"))
    start = _parse_start(msg.get("start", 0))
    launch_mpv(url, start=start, use_web_pipe=False)
    return {"ok": True, "mode": "new_window"}


def handle_request(msg):
    if not isinstance(msg, dict):
        return {"ok": False, "error": "Invalid request payload"}
    action = msg.get("action")
    if action == "ping":
        return handle_ping()
    if action == "play":
        return handle_play(msg)
    if action == "append":
        return handle_append(msg)
    if action == "new_window":
        return handle_new_window(msg)
    return {"ok": False, "error": f"Unknown action: {action}"}


def main():
    try:
        msg = read_message()
        if msg is None:
            return
        result = handle_request(msg)
        send_message(result)
    except Exception as exc:
        try:
            send_message({"ok": False, "error": str(exc)})
        except Exception:
            pass


if __name__ == "__main__":
    main()
