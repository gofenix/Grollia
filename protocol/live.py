"""Run live HTTP, Phoenix v2 and Home Lab interop with in-memory AX surfaces."""
import os
from pathlib import Path
import signal
import socket
import subprocess
import tempfile
import time
import urllib.request

repo = Path(__file__).resolve().parents[1]
# Build before either client starts its handshake deadline, even on a cold checkout.
subprocess.run(["swift", "build", "--build-tests", "--package-path", "Packages/LokiCore"],
               cwd=repo, check=True)
subprocess.run(["./gradlew", ":app:compileDebugUnitTestKotlin"], cwd=repo / "android", check=True)
with tempfile.TemporaryDirectory(dir="/tmp", prefix="loki-") as tmp:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    url = f"http://127.0.0.1:{port}"
    env = dict(os.environ, LOKI_E2E_DIR=tmp, LOKI_HUB_STATE_PATH=str(Path(tmp, "state.json")), LOKI_E2E_URL=url, PORT=str(port))
    processes = []

    def start(name, cwd, args):
        with open(Path(tmp, name), "w") as log:
            process = subprocess.Popen(args, cwd=repo / cwd, env=env, stdout=log,
                                       stderr=subprocess.STDOUT, start_new_session=True)
        processes.append(process)
        return process

    try:
        hub = start("hub", "loki-hub", ["mix", "phx.server"])
        for _ in range(200):
            if hub.poll() is not None:
                raise RuntimeError("Hub exited")
            try:
                with urllib.request.urlopen(url + "/healthz", timeout=1) as health:
                    print(url, hub.pid, health.read(), flush=True)
                    break
            except OSError:
                time.sleep(.1)
        else:
            raise TimeoutError("Hub startup")
        mac = start("mac", ".", ["swift", "test", "--package-path", "Packages/LokiCore",
                                 "--skip-build", "--filter", "liveDuplex"])
        phone = start("gradle", "android", ["./gradlew", ":app:testDebugUnitTest",
                                           "--tests", "*.LiveDuplexTest"])
        deadline = time.monotonic() + 120
        while mac.poll() is None or phone.poll() is None:
            if mac.poll() or phone.poll() or time.monotonic() > deadline:
                raise RuntimeError("Client failed or timed out")
            time.sleep(.2)
        if mac.returncode or phone.returncode or not Path(tmp, "done").exists():
            raise RuntimeError("Incomplete duplex run")
    finally:
        for p in reversed(processes):
            if p.poll() is None:
                os.killpg(p.pid, signal.SIGTERM)
                try:
                    p.wait(5)
                except subprocess.TimeoutExpired:
                    os.killpg(p.pid, signal.SIGKILL)
                    p.wait()
        for name in ("mac", "android.log", "gradle"):
            path = Path(tmp, name)
            if path.exists():
                print(path.read_text())
        print("Hub reaped", hub.pid, hub.returncode)
    print("PASS live duplex")
