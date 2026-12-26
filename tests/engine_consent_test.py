"""A no in the consent window of Blazium Engine must stop the addon, whatever else is set.

python tests/engine_consent_test.py <Blazium Engine 0.9.125 or newer>

Every start is a process of its own. The server is in this file, so nothing is sent to a remote host.
"""
import http.server
import json
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import threading

REPO = pathlib.Path(__file__).resolve().parent.parent
engine = str(pathlib.Path(sys.argv[1]).resolve())
got = set()  # (case, tag, kind)
failures = []
ALL = {"event", "metric", "error"}
SCENE = """[gd_scene load_steps=2 format=3]
[ext_resource type="Script" path="res://main.gd" id="1"]
[node name="Main" type="Node"]
script = ExtResource("1")
"""


class Server(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        parts = self.path.strip("/").split("/")
        case, up = parts[0], parts[1] == "up"
        if up:
            for event in body.get("events", []):
                got.add((case, event.get("properties", {}).get("level", event["event"]), "event"))
            for window in body.get("windows", []):
                got.add((case, window["name"].removeprefix("m_"), "metric"))
            if parts[-1] == "errors":
                got.add((case, parts[2], "error"))
        answer = json.dumps({"ok": True, "count": 1, "inserted": 1, "rejected": []}).encode()
        self.send_response(202 if up else 503)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(answer)))
        self.end_headers()
        self.wfile.write(answer)

    def do_GET(self):
        self.send_error(404)

    def log_message(self, *args):
        pass


def check(ok, what):
    print("PASS" if ok else "FAIL", what)
    if not ok:
        failures.append(what)


with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Server)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    host = f"http://127.0.0.1:{server.server_port}"

    projects = {}
    for required in (True, False):
        project = pathlib.Path(folder, "required" if required else "not_required")
        shutil.copytree(REPO / "addons", project / "addons")
        shutil.copy(REPO / "tests" / "engine_consent_start.gd", project / "main.gd")
        (project / "main.tscn").write_text(SCENE, encoding="utf-8")
        (project / "project.godot").write_text(f"""config_version=5
[application]
config/name="Engine consent"
run/main_scene="res://main.tscn"
analytics/enabled=true
analytics/app_id="11111111-1111-4111-8111-111111111111"
analytics/build_id="22222222-2222-4222-8222-222222222222"
analytics/endpoint="{host}/engine/up/v1/public/events"
analytics/require_user_consent={str(required).lower()}
[blazium]
game/game_uid="11111111-1111-4111-8111-111111111111"
game/build_id="22222222-2222-4222-8222-222222222222"
""", encoding="utf-8")
        # What the plugin does in this engine when somebody turns it on, see class_name_test.gd.
        main = project / "addons" / "blazium_games" / "blazium_games.gd"
        code = main.read_text(encoding="utf-8")
        assert code.startswith("class_name BlaziumGames\n")
        main.write_text("#" + code, encoding="utf-8")
        subprocess.run([engine, "--headless", "--path", str(project), "--import"], timeout=180, env={**os.environ, "HOME": folder, "APPDATA": folder}, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        projects[required] = project

    def play(name, required, starts, sender="addon"):
        """starts: [(up, [(step, what arrives)])]. Returns what each step printed."""
        case = f"{name}_{'required' if required else 'not_required'}"
        home = pathlib.Path(folder, "home_" + case)
        home.mkdir()
        printed = []
        for number, (up, steps) in enumerate(starts):
            letter = "abcdef"[number]
            env = {**os.environ, "BLAZIUM_TEST_API": f"{host}/{case}/{'up' if up else 'down'}", "BLAZIUM_TEST_START": letter,
                   "BLAZIUM_TEST_STEPS": ",".join(step for step, _ in steps), "BLAZIUM_TEST_SENDER": sender}
            for key in ("HOME", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "APPDATA", "LOCALAPPDATA"):
                env[key] = str(home)
            try:
                output = subprocess.run([engine, "--headless", "--path", str(projects[required])], env=env, timeout=90, stdout=subprocess.PIPE, stderr=subprocess.STDOUT).stdout
            except subprocess.TimeoutExpired as late:
                output = late.stdout or b""
            text = output.decode("utf-8", "replace")
            rows = [json.loads(line[5:]) for line in text.splitlines() if line.startswith("STEP ")]
            if "start ended" not in text or len(rows) != len(steps) or "SCRIPT ERROR" in text:
                sys.exit(f"{case}, start {letter} failed\n{text}")
            for i, (step, wanted) in enumerate(steps):
                arrived = {kind for c, tag, kind in got if c == case and tag == f"{letter}{i}"}
                if wanted is not None:
                    check(arrived == wanted, f"{case}, start {letter}, {step}: {sorted(arrived) or 'nothing'} arrived, {sorted(wanted) or 'nothing'} expected")
                if wanted == set():
                    check(not rows[i]["session"], f"{case}, start {letter}, {step}: no session")
                    check(rows[i]["waiting"] == [] and rows[i]["left"] == [], f"{case}, start {letter}, {step}: no files, found {rows[i]['waiting']} and {rows[i]['left']}")
            printed.append(rows)
        return printed

    for required in (True, False):
        unasked = set() if required else ALL
        rows = play("no", required, [(True, [("window_no", set())]), (True, [("start", set())])])
        # An engine whose window names everything the addon sends. A yes there also starts the addon.
        new_words = rows[0][0]["new_words"]
        if new_words:
            unasked = ALL
        play("yes_then_no", required, [(True, [("window_yes", unasked), ("window_no", set())]), (True, [("start", set())])])
        play("addon_yes_then_no", required, [(True, [("addon_yes", ALL), ("window_no", set())]), (True, [("start", set())])])
        # A yes through the addon is the newer answer, also after a restart. A second no counts again.
        rows = play("addon_yes_is_newer", required, [
            (True, [("window_no", set()), ("addon_yes", ALL)]),
            (True, [("start", ALL), ("window_no", set())]),
            (True, [("start", set()), ("addon_yes", ALL)]),
            (True, [("early_no", set())]),
            (True, [("start", set())]),
        ])
        check(rows[0][1]["engine"] == {"crashes": "declined", "errors": "declined", "performance": "declined", "usage": "accepted"},
              f"the engine only hears about usage: {rows[0][1]['engine']}")
        # What waits while the service is away is deleted, and does not go out later.
        rows = play("waiting", required, [(False, [("addon_yes", None), ("window_no", None)]), (True, [("start", set())])])
        check({"blazium_metrics.json", "blazium_errors.json", "blazium_runs", "blazium_device.cfg"} <= set(rows[0][0]["left"]), f"data waited: {rows[0][0]['left']}")
        check(rows[0][1]["waiting"] == [], f"the no deleted it: {rows[0][1]['waiting']}")
        case = f"waiting_{'required' if required else 'not_required'}"
        check(not [row for row in got if row[0] == case], f"{case}: nothing arrived later")
        play("one_category", required, [(True, [("addon_yes", ALL), ("performance_no", {"event", "error"})]), (True, [("start", {"event", "error"})])])
        # The newest answer counts. In an engine with the old words, a yes in the window starts nothing new.
        play("addon_no_then_yes", required, [(True, [("addon_no", set()), ("window_yes", ALL if new_words else set())]), (True, [("start", ALL if new_words else set()), ("addon_no", set())]), (True, [("start", set())])])
        if new_words:
            rows = play("window_yes", required, [(True, [("window_yes", ALL)]), (True, [("start", ALL), ("addon_no", set())]), (True, [("start", set())])])
            check(rows[0][0]["consent"] == {"status": "set", "crashes": True, "errors": True, "performance": True, "usage": True}, f"one answer: {rows[0][0]['consent']}")
        # The engine sends the events here. The addon's own metrics and errors must stop too.
        play("engine_sends", required, [(True, [("addon_yes", {"metric", "error"}), ("window_no", set())]), (True, [("start", set())])], "engine")
    server.shutdown()

if failures:
    sys.exit(f"engine consent test: {len(failures)} failures\n" + "\n".join(failures))
print("engine consent test: ok")
