"""One-off verification of gori in a new native Windows console."""
from contextlib import contextmanager, nullcontext, suppress
import ctypes as ct
from ctypes import wintypes as wt
import http.client
import http.server
import json
import os
import shutil
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time
import winreg

from PIL import ImageGrab


kernel = ct.WinDLL("kernel32", use_last_error=True)
user = ct.WinDLL("user32", use_last_error=True)
kernel.GetConsoleWindow.restype = wt.HWND
kernel.CreateFileW.argtypes = (wt.LPCWSTR, wt.DWORD, wt.DWORD, wt.LPVOID,
                              wt.DWORD, wt.DWORD, wt.HANDLE)
kernel.CreateFileW.restype = wt.HANDLE
kernel.CloseHandle.argtypes = (wt.HANDLE,)
user.IsWindowVisible.argtypes = (wt.HWND,)
user.GetClassNameW.argtypes = (wt.HWND, wt.LPWSTR, ct.c_int)
user.OpenClipboard.argtypes = (wt.HWND,)
user.GetClipboardData.argtypes = (wt.UINT,)
user.GetClipboardData.restype = wt.HANDLE
kernel.GlobalLock.argtypes = (wt.HANDLE,)
kernel.GlobalLock.restype = wt.LPVOID
kernel.GlobalUnlock.argtypes = (wt.HANDLE,)


class Coord(ct.Structure):
    _fields_ = [("x", wt.SHORT), ("y", wt.SHORT)]


class ScreenRect(ct.Structure):
    _fields_ = [(name, wt.SHORT) for name in ("left", "top", "right", "bottom")]


class ScreenInfo(ct.Structure):
    _fields_ = [
        ("size", Coord), ("cursor", Coord), ("attributes", wt.WORD),
        ("window", ScreenRect), ("maximum", Coord),
    ]


class Cell(ct.Structure):
    _fields_ = [("letter", wt.WCHAR), ("attributes", wt.WORD)]


class KeyEvent(ct.Structure):
    _fields_ = [
        ("down", wt.BOOL), ("repeat", wt.WORD), ("virtual_key", wt.WORD),
        ("scan", wt.WORD), ("character", wt.WCHAR), ("modifiers", wt.DWORD),
    ]


class InputRecord(ct.Structure):
    _fields_ = [("kind", wt.WORD), ("key", KeyEvent)]


kernel.WriteConsoleInputW.argtypes = (
    wt.HANDLE, ct.POINTER(InputRecord), wt.DWORD, ct.POINTER(wt.DWORD),
)


class Font(ct.Structure):
    _fields_ = [
        ("size", wt.ULONG), ("index", wt.DWORD), ("dimensions", Coord),
        ("family", wt.UINT), ("weight", wt.UINT), ("face", wt.WCHAR * 32),
    ]


kernel.GetConsoleScreenBufferInfo.argtypes = (wt.HANDLE, ct.POINTER(ScreenInfo))
kernel.GetCurrentConsoleFontEx.argtypes = (wt.HANDLE, wt.BOOL, ct.POINTER(Font))
kernel.SetCurrentConsoleFontEx.argtypes = kernel.GetCurrentConsoleFontEx.argtypes
kernel.ReadConsoleOutputW.argtypes = (
    wt.HANDLE, ct.POINTER(Cell), Coord, Coord, ct.POINTER(ScreenRect),
)


@contextmanager
def console_device(name="CONOUT$"):
    read_write = 0xC0000000  # GENERIC_READ | GENERIC_WRITE
    share_read_write = 3    # FILE_SHARE_READ | FILE_SHARE_WRITE
    open_existing = 3
    handle = kernel.CreateFileW(name, read_write, share_read_write, None, open_existing, 0, None)
    if handle == ct.c_void_p(-1).value:
        raise ct.WinError(ct.get_last_error())
    try:
        yield handle
    finally:
        kernel.CloseHandle(handle)


def set_cjk_font(handle):
    for code_page, names, label in (
        (949, ("GulimChe", "D2Coding"), "한글"),
        (932, ("MS Gothic", "ＭＳ ゴシック"), "日本"),
        (936, ("NSimSun", "新宋体"), "中文"),
    ):
        if not (kernel.SetConsoleCP(code_page) and kernel.SetConsoleOutputCP(code_page)):
            continue
        for name in names:
            requested = Font(size=ct.sizeof(Font), dimensions=Coord(0, 16),
                             family=54, weight=400, face=name)
            if not kernel.SetCurrentConsoleFontEx(handle, False, ct.byref(requested)):
                continue
            actual = Font(size=ct.sizeof(Font))
            if kernel.GetCurrentConsoleFontEx(handle, False, ct.byref(actual)) and actual.face in names:
                return actual.face, code_page, label
    kernel.SetConsoleCP(65001)
    kernel.SetConsoleOutputCP(65001)
    actual = Font(size=ct.sizeof(Font))
    kernel.GetCurrentConsoleFontEx(handle, False, ct.byref(actual))
    return actual.face, 65001, "한글"


def screen_rows():
    # Open CONOUT$ after the child switches buffers so this read sees its active frame.
    with console_device() as handle:
        info = ScreenInfo()
        if not kernel.GetConsoleScreenBufferInfo(handle, ct.byref(info)):
            raise ct.WinError(ct.get_last_error())
        window = info.window
        cols, rows = window.right - window.left + 1, window.bottom - window.top + 1
        cells = (Cell * (cols * rows))()
        if not kernel.ReadConsoleOutputW(handle, cells, Coord(cols, rows), Coord(0, 0),
                                         ct.byref(window)):
            raise ct.WinError(ct.get_last_error())
        trailing_byte = 0x0200
        lines = []
        for row in range(rows):
            line = "".join(c.letter for c in cells[row * cols:(row + 1) * cols]
                           if not c.attributes & trailing_byte).rstrip(" \0")
            lines.append(line.encode("utf-16-le", "surrogatepass").decode("utf-16-le", "replace"))
        return lines


def send_key(character, code):
    record = InputRecord(1, KeyEvent(True, 1, code, 0, character, 0))
    written = wt.DWORD()
    with console_device("CONIN$") as handle:
        if not kernel.WriteConsoleInputW(handle, ct.byref(record), 1, ct.byref(written)):
            raise ct.WinError(ct.get_last_error())
    if written.value != 1:
        raise RuntimeError("The console did not accept the key event")


def clipboard_has_marker(marker):
    if not user.OpenClipboard(None):
        return False
    try:
        text = user.GetClipboardData(13)  # CF_UNICODETEXT
        if not text:
            return False
        memory = kernel.GlobalLock(text)
        if not memory:
            return False
        try:
            return marker in ct.wstring_at(memory)
        finally:
            kernel.GlobalUnlock(text)
    finally:
        user.CloseClipboard()


def wait_for_text(expected, timeout=12):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        rows = screen_rows()
        if expected in "\n".join(rows):
            return rows
        time.sleep(0.15)
    raise RuntimeError(f"The console did not show {expected!r}")


def verify_classic_clipboard(output, window):
    class LoopbackOrigin(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(204)
            self.end_headers()

        def log_message(self, *args):
            pass

    path = "/classic-clipboard-check"
    marker = "classic-console-copy-한글-😀"
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), LoopbackOrigin) as origin:
        threading.Thread(target=origin.serve_forever, daemon=True).start()
        try:
            host = f"127.0.0.1:{origin.server_port}"
            request = (f"GET http://{host}{path} HTTP/1.1\r\nHost: {host}\r\n"
                       f"X-Gori-Test: {marker}\r\nConnection: close\r\n\r\n")
            with socket.create_connection(("127.0.0.1", 18094), timeout=8) as connection:
                connection.sendall(request.encode("utf-8"))
                with http.client.HTTPResponse(connection) as response:
                    response.begin()
                    if response.status != 204:
                        raise RuntimeError("gori did not record the expected loopback response")
        finally:
            origin.shutdown()

    wait_for_text(path)
    # Gori initially focuses the tab strip. Enter hands focus to History.
    send_key("\r", 0x0D)
    time.sleep(0.3)
    send_key("y", 0x59)
    copied_rows = wait_for_text(f"copied GET {path} to clipboard")

    deadline = time.monotonic() + 8
    while not clipboard_has_marker(marker):
        if time.monotonic() >= deadline:
            raise RuntimeError("The Windows clipboard did not contain the test Unicode marker")
        time.sleep(0.1)

    (output / "clipboard-screen.txt").write_text("\n".join(copied_rows), encoding="utf-8")
    ImageGrab.grab(window=window).save(output / "clipboard-console.png")

    stdout = (output / "gori-stdout.log").read_bytes()
    if any(sequence in stdout for sequence in (b"\x1b[?1002", b"\x1b]52", b"\x07")):
        raise RuntimeError("Terminal escape output leaked to redirected stdout")


def inspect_console(classic):
    output = Path.cwd() / ("classic-console-evidence" if classic else "delegated-console-evidence")
    window = kernel.GetConsoleWindow()
    deadline = time.monotonic() + 3
    while window and not user.IsWindowVisible(window) and time.monotonic() < deadline:
        time.sleep(0.1)
    name = ct.create_unicode_buffer(128)
    if window:
        user.GetClassNameW(window, name, len(name))
    report = {"window_class": name.value, "visible": bool(window and user.IsWindowVisible(window))}
    report_path = output / "result.json"
    report_path.write_text(json.dumps(report, indent=2), encoding="utf-8")
    expected_class = "ConsoleWindowClass" if classic else "PseudoConsoleWindow"
    if name.value != expected_class or not report["visible"]:
        raise RuntimeError(f"Expected a visible {expected_class}: {report}")

    if classic:
        with console_device() as handle:
            face, code_page, project = set_cjk_font(handle)
        report.update(font=face, code_page=code_page, project=project)
    else:
        project = "한글"

    line = "-----" if classic else "─────"
    report_path.write_text(json.dumps(report, indent=2), encoding="utf-8")

    with tempfile.TemporaryDirectory(prefix="gori-classic-") as home:
        home = Path(home)
        config = home / "settings.json"
        config.write_text("{}", encoding="utf-8")
        env = dict(os.environ, GORI_HOME=str(home), GORI_CONFIG=str(config))
        for name in ("GORI_ASCII", "SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "TMUX"):
            env.pop(name, None)
        with (output / "gori-stdout.log").open("wb") as stdout, (output / "gori-stderr.log").open("wb") as stderr:
            gori = subprocess.Popen(
                [str(Path("bin/gori.exe").resolve()), "--db", str(home / f"{project}.db"),
                 "-l", "127.0.0.1", "--port", "18094"],
                env=env, stdout=stdout, stderr=stderr,
            )
            try:
                deadline = time.monotonic() + 45
                while time.monotonic() < deadline and gori.poll() is None:
                    rows = screen_rows()
                    if any(
                        project in row and (not classic or "gori" in row) and
                        any(line in border for border in rows[index + 1:index + 4])
                        for index, row in enumerate(rows[:4])
                    ):
                        break
                    time.sleep(0.3)
                else:
                    raise RuntimeError(f"Native console did not show the expected frame: {screen_rows()[:5]!r}")

                (output / "screen.txt").write_text("\n".join(rows), encoding="utf-8")
                if not classic:
                    report.update(unicode_screen=True)
                    report_path.write_text(json.dumps(report, indent=2), encoding="utf-8")
                    return

                with console_device() as handle:
                    effective_font = Font(size=ct.sizeof(Font))
                    if not kernel.GetCurrentConsoleFontEx(handle, False, ct.byref(effective_font)):
                        raise ct.WinError(ct.get_last_error())
                report.update(effective_font=effective_font.face, effective_code_page=kernel.GetConsoleOutputCP(),
                              ascii_screen=True)
                report_path.write_text(json.dumps(report, indent=2), encoding="utf-8")
                shot = ImageGrab.grab(window=window).convert("RGB")
                shot.save(output / "classic-console.png")
                if all(lo == hi for lo, hi in shot.getextrema()):
                    raise RuntimeError("The window image contains no rendered detail")
                report.update(size=shot.size, screenshot=True)
                report_path.write_text(json.dumps(report, indent=2), encoding="utf-8")
                if code_page == 65001 or effective_font.face != face:
                    raise RuntimeError(f"Could not confirm the CJK font in gori's active buffer: {report}")
                verify_classic_clipboard(output, window)
                report.update(unicode_clipboard=True, redirected_stdout_clean=True)
                report_path.write_text(json.dumps(report, indent=2), encoding="utf-8")
            finally:
                gori.terminate()
                gori.wait(timeout=10)


def inspect_notepad_handoff(output):
    with tempfile.TemporaryDirectory(prefix="gori-notepad-handoff-") as tmp:
        home = Path(tmp)
        executable = Path("bin/notepad-handoff.exe").resolve()
        mock = home / "notepad.exe"
        shutil.copy2(executable, mock)
        ready = home / "editor-path.txt"
        outcome = home / "outcome.json"
        env = dict(os.environ, GORI_HOME=str(home), TEMP=str(home), TMP=str(home),
                   GORI_EDITOR_FIXTURE_PROGRAM=str(mock),
                   GORI_EDITOR_FIXTURE_READY=str(ready),
                   GORI_EDITOR_FIXTURE_OUTCOME=str(outcome))
        transcript = output / "confirmation.txt"
        with open("CONIN$", "rb") as console_input, transcript.open("wb") as log:
            gori = subprocess.Popen([str(executable)], env=env, stdin=console_input, stderr=log, stdout=log)
            try:
                prompt = "After saving in Notepad, return here and press Enter."
                deadline = time.monotonic() + 20
                while time.monotonic() < deadline and gori.poll() is None:
                    if ready.exists() and prompt in transcript.read_text(encoding="utf-8"):
                        break
                    time.sleep(0.15)
                else:
                    observation = {
                        "launcher_reported_file": ready.exists(),
                        "fixture_exit_status": gori.poll(),
                        "result": json.loads(outcome.read_text(encoding="utf-8")) if outcome.exists() else None,
                    }
                    (output / "result.json").write_text(json.dumps(observation, indent=2), encoding="utf-8")
                    raise RuntimeError("gori did not wait for save confirmation after the launcher exited")

                edit_path = Path(ready.read_text(encoding="utf-8"))
                if edit_path.read_text(encoding="utf-8") != "original note" or outcome.exists():
                    raise RuntimeError("The note was read back before confirmation")
                text = "저장된 메모"
                edit_path.write_text(text + "\n", encoding="utf-8")
                send_key("\r", 0x0D)
                if gori.wait(timeout=15):
                    raise RuntimeError("The external editor fixture failed after Enter")
                result = json.loads(outcome.read_text(encoding="utf-8"))
                if result != {"outcome": "Changed", "text": text, "error": None} or edit_path.exists():
                    raise RuntimeError("The confirmed edit was not applied and cleaned up")
                (output / "result.json").write_text(json.dumps({
                    "launcher_exited_before_save": True,
                    "waited_for_enter": True,
                    "unicode_edit_applied": True,
                    "temporary_file_removed": True,
                }, indent=2), encoding="utf-8")
            finally:
                if gori.poll() is None:
                    gori.terminate()
                    gori.wait(timeout=10)


@contextmanager
def use_classic_console_on_runner():
    # The runner delegates new consoles to Windows Terminal by default. Select
    # Windows Console Host for the new fixture and restore the prior preferences.
    classic = "{B23D10C0-E52E-411E-9D5B-C09FDF709C7D}"
    with winreg.CreateKeyEx(winreg.HKEY_CURRENT_USER, r"Console\%%Startup",
                            access=winreg.KEY_QUERY_VALUE | winreg.KEY_SET_VALUE) as key:
        previous = {}
        try:
            for name in ("DelegationConsole", "DelegationTerminal"):
                try:
                    previous[name] = winreg.QueryValueEx(key, name)
                except FileNotFoundError:
                    previous[name] = None
                winreg.SetValueEx(key, name, 0, winreg.REG_SZ, classic)
            yield
        finally:
            for name, original in previous.items():
                if original is None:
                    with suppress(FileNotFoundError):
                        winreg.DeleteValue(key, name)
                else:
                    value, kind = original
                    winreg.SetValueEx(key, name, 0, kind, value)


if __name__ == "__main__":
    classic = "--delegated" not in sys.argv
    notepad = "--notepad" in sys.argv
    evidence_dir = "classic-console-evidence" if classic else "delegated-console-evidence"
    output = Path("notepad-handoff-evidence" if notepad else evidence_dir)
    if "--console" in sys.argv:
        if notepad:
            inspect_notepad_handoff(output)
        else:
            inspect_console(classic)
    else:
        output.mkdir(exist_ok=True)
        startup = subprocess.STARTUPINFO(dwFlags=subprocess.STARTF_USESHOWWINDOW, wShowWindow=1)
        child = [sys.executable, "-X", "utf8", __file__, "--console"]
        if not classic:
            child.append("--delegated")
        if notepad:
            child.append("--notepad")
        launch_context = use_classic_console_on_runner() if classic else nullcontext()
        with launch_context, (output / "probe.log").open("wb") as log:
            result = subprocess.run(
                child,
                creationflags=subprocess.CREATE_NEW_CONSOLE,
                startupinfo=startup,
                stdout=log,
                stderr=log,
                timeout=100,
            )
        for file in ("result.json", "probe.log"):
            path = output / file
            if path.exists():
                print(path.read_text(encoding="utf-8", errors="replace"))
        sys.exit(result.returncode)
