"""Exercise the real Windows console and Unicode clipboard with stdout redirected."""

import http.server, os, socket, subprocess, sys, threading, time
from pathlib import Path

start = time.monotonic()
sys.stdout.reconfigure(encoding="utf-8", errors="replace")
subprocess.run([sys.executable, "-m", "pip", "install", "-q", "pywinpty", "pyte"], check=True)
import pyte
from winpty import PtyProcess

home = os.path.join(os.environ["RUNNER_TEMP"], "tui-home")
os.makedirs(home, exist_ok=True)
env = dict(os.environ, GORI_HOME=home)
for key in ("SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "TMUX"):
    env.pop(key, None)
redirected = Path(home, "stdout.txt")
launch = Path(home, "launch.cmd")
exe = Path("bin", "gori.exe").resolve()
db = Path(home, "t.db")
launch.write_text(f'@echo off\n"{exe}" --db "{db}" --port 18094 >"{redirected}"\n', encoding="ascii")
p = PtyProcess.spawn([os.environ["COMSPEC"], "/d", "/c", str(launch)],
                     dimensions=(40, 120), env=env)
# The renderer redraws only the cells that changed, so the raw stream is not text to
# search: replay it into a VT screen and read the screen.
screen = pyte.Screen(120, 40)
stream = pyte.Stream(screen)
lock = threading.Lock()

def pump():
    while True:
        try:
            chunk = p.read(4096)
        except EOFError:
            return
        with lock:
            stream.feed(chunk)

threading.Thread(target=pump, daemon=True).start()

def shown():
    with lock:
        return "\n".join(screen.display)

def wait_for(text, timeout=60):
    end = time.time() + timeout
    while time.time() < end:
        if text in shown():
            print(f"saw {text!r}")
            return
        time.sleep(0.2)
    print(shown())
    sys.exit(f"the TUI never showed {text!r}")

wait_for("setup wizard")
p.write("\x1b")
time.sleep(1)
p.write("\x1b")
wait_for("waiting for traffic")
class Origin(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(204)
        self.end_headers()

marker = "console-copy-한글-😀"
with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Origin) as origin:
    threading.Thread(target=origin.serve_forever, daemon=True).start()
    host = f"127.0.0.1:{origin.server_port}"
    request = (f"GET http://{host}/clipboard-check HTTP/1.1\r\n"
               f"Host: {host}\r\nX-Gori-Test: {marker}\r\nConnection: close\r\n\r\n")
    with socket.create_connection(("127.0.0.1", 18094), timeout=20) as client:
        client.sendall(request.encode("utf-8"))
        while client.recv(4096):
            pass
    origin.shutdown()
wait_for("clipboard-check")
p.write("\r")  # Leave the tab bar and focus the History list.
time.sleep(0.3)
p.write("y")
wait_for("copied GET /clipboard-check")
# Starting PowerShell takes a few seconds here, and once took more than ten.
clipboard = subprocess.run(
    ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command",
     "[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false); Get-Clipboard -Raw"],
    check=True, stdout=subprocess.PIPE, encoding="utf-8", timeout=60,
).stdout
if marker not in clipboard:
    sys.exit("the Windows clipboard did not contain the copied Unicode request")
p.write("\x03")
time.sleep(1)
p.write("\x03")
end = time.time() + 20
while p.isalive() and time.time() < end:
    time.sleep(0.2)
if p.isalive():
    p.terminate(force=True)
    sys.exit("the TUI did not quit on ^C ^C")
if b"\x1b[?1002" in redirected.read_bytes():
    sys.exit("mouse mode escapes leaked into redirected stdout")
print(f"TUI smoke finished in {time.monotonic() - start:.1f}s with exit status {p.exitstatus}")
sys.exit(0 if p.exitstatus == 0 else 1)
