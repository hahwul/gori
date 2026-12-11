"""One-off verification of gori in a new native Windows console."""
from contextlib import contextmanager, nullcontext, suppress
import ctypes as ct
from ctypes import wintypes as wt
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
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
def console_output():
    read_write = 0xC0000000  # GENERIC_READ | GENERIC_WRITE
    share_read_write = 3    # FILE_SHARE_READ | FILE_SHARE_WRITE
    open_existing = 3
    handle = kernel.CreateFileW("CONOUT$", read_write, share_read_write, None, open_existing, 0, None)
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
    with console_output() as handle:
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
        with console_output() as handle:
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
        env.pop("GORI_ASCII", None)
        with (output / "gori.log").open("wb") as log:
            gori = subprocess.Popen(
                [str(Path("bin/gori.exe").resolve()), "--db", str(home / f"{project}.db"),
                 "-l", "127.0.0.1", "--port", "18094"],
                env=env, stdout=log, stderr=log,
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

                with console_output() as handle:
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
            finally:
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
    if "--console" in sys.argv:
        inspect_console(classic)
    else:
        output = Path("classic-console-evidence" if classic else "delegated-console-evidence")
        output.mkdir(exist_ok=True)
        startup = subprocess.STARTUPINFO(dwFlags=subprocess.STARTF_USESHOWWINDOW, wShowWindow=1)
        child = [sys.executable, "-X", "utf8", __file__, "--console"]
        if not classic:
            child.append("--delegated")
        launch_context = use_classic_console_on_runner() if classic else nullcontext()
        with launch_context, (output / "probe.log").open("wb") as log:
            result = subprocess.run(
                child,
                creationflags=subprocess.CREATE_NEW_CONSOLE,
                startupinfo=startup,
                stdout=log,
                stderr=log,
                timeout=80,
            )
        for file in ("result.json", "probe.log"):
            path = output / file
            if path.exists():
                print(path.read_text(encoding="utf-8", errors="replace"))
        sys.exit(result.returncode)
