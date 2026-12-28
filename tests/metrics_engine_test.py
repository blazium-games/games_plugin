"""Runs the addon in a real engine: python tests/metrics_engine_test.py <path to the engine>

Every start is a process of its own with its own user folder. The server is in this file, so nothing
is sent to a remote host.
"""
import http.server
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import threading

REPO = pathlib.Path(__file__).resolve().parent.parent
engine = str(pathlib.Path(sys.argv[1]).resolve())
requests = []


class Server(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        requests.append((self.path, self.headers, json.loads(body)))
        answer = b'{"ok":true,"rejected":[]}'
        self.send_response(202)
        self.send_header("Content-Length", str(len(answer)))
        self.end_headers()
        self.wfile.write(answer)

    def log_message(self, *args):
        pass


def run(project, home, *args, **extra):
    env = {**os.environ, "HOME": str(home), "XDG_DATA_HOME": str(home), "XDG_CONFIG_HOME": str(home), "XDG_CACHE_HOME": str(home),
           "APPDATA": str(home), "LOCALAPPDATA": str(home), **extra}
    done = subprocess.run([engine, "--headless", "--path", str(project), *args], env=env, timeout=180, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    text = done.stdout.decode("utf-8", "replace")
    print(text)
    if done.returncode or re.search(r"SCRIPT ERROR|Parse Error|Failed to load script|FAIL:", text):
        sys.exit(f"failed: {' '.join(args)} {extra.get('BLAZIUM_TEST_STEP', '')}, exit code {done.returncode}")
    return text


with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
    project, home = pathlib.Path(folder, "project"), pathlib.Path(folder, "home")
    home.mkdir()
    shutil.copytree(REPO / "addons", project / "addons")
    shutil.copytree(REPO / "tests", project / "tests")
    settings = (REPO / "project.godot").read_text(encoding="utf-8")
    settings += '\n[editor_plugins]\n\nenabled=PackedStringArray("res://addons/blazium_games/plugin.cfg")\n'
    (project / "project.godot").write_text(settings, encoding="utf-8")

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Server)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    api = f"http://127.0.0.1:{server.server_port}"

    def start(step):
        text = run(project, home, "--script", "res://tests/metrics_start.gd", BLAZIUM_TEST_STEP=step, BLAZIUM_TEST_API=api)
        assert f"metrics start: {step} ok" in text, step

    # The editor opens the project with the addon turned on.
    run(project, home, "--editor", "--quit")
    assert "metrics test: 0 failures" in run(project, home, "--script", "res://tests/metrics_test.gd")

    start("first")
    assert requests == [], "the first start only stores"
    start("second")
    assert len(requests) == 1, f"{len(requests)} requests from the second start"
    path, headers, body = requests[0]
    assert path == "/public/metrics" and headers["X-App-Id"] == "11111111-1111-4111-8111-111111111111"
    windows = {window["name"]: window for window in body["windows"]}
    assert len(body["windows"]) == 3 and "install_id" not in body
    sums = {name: (w["type"], w["count"], w["sum"], w["min"], w["max"]) for name, w in windows.items()}
    assert sums == {"shots": ("counter", 3, 6, 2, 2), "enemies": ("gauge", 2, 6.5, -4, 10.5), "load_time": ("distribution", 4, 66, 12, 21)}, sums
    assert windows["shots"]["attributes"] == {"weapon": "bow"}
    assert sorted(windows["load_time"]["buckets"]) == [[109, 1], [112, 1], [114, 1], [116, 1]]

    start("refuse")
    assert not list(home.rglob("blazium_metrics.json")), "the refusal deleted the file"
    server.shutdown()

print("metrics engine test: ok")
