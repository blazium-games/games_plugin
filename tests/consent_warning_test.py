"""The hint for developers when an event is dropped because the player was never asked.

python tests/consent_warning_test.py <engine> [<release template>]

A release template must be a program for this computer. It is copied beside the project and started
like a released game. Nothing is sent to a remote host.
"""
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

REPO = pathlib.Path(__file__).resolve().parent.parent
TEXT = "Blazium Games: this event was not sent, because the player was not asked for consent yet. See https://docs.blazium.games/docs/analytics/consent"
SETTINGS = """config_version=5
[application]
config/name="Consent warning"
run/main_scene="res://main.tscn"
[editor_plugins]
enabled=PackedStringArray("res://addons/blazium_games/plugin.cfg")
"""
SCENE = """[gd_scene load_steps=2 format=3]
[ext_resource type="Script" path="res://main.gd" id="1"]
[node name="Main" type="Node"]
script = ExtResource("1")
"""


def run(command, project, home, step=""):
    env = {**os.environ, "BLAZIUM_TEST_STEP": step}
    for name in ("HOME", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "APPDATA", "LOCALAPPDATA"):
        env[name] = str(home)
    done = subprocess.run(command, cwd=project, env=env, timeout=180, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    return done.stdout.decode("utf-8", "replace")


with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
    project = pathlib.Path(folder, "project")
    shutil.copytree(REPO / "addons", project / "addons")
    shutil.copy(REPO / "tests" / "consent_warning_start.gd", project / "main.gd")
    (project / "project.godot").write_text(SETTINGS, encoding="utf-8")
    (project / "main.tscn").write_text(SCENE, encoding="utf-8")
    engine = str(pathlib.Path(sys.argv[1]).resolve())
    # The editor opens the project with the addon turned on.
    run([engine, "--headless", "--path", str(project), "--editor", "--quit"], project, folder)

    def check(kind, command, debug, wanted):
        for step, count in wanted.items():
            home = pathlib.Path(folder, f"{kind}_{step}")
            home.mkdir()
            text = run(command, project, home, step)
            assert f"consent warning: {step} debug={debug}" in text, text
            assert "SCRIPT ERROR" not in text, text
            assert text.count(TEXT) == count, f"{kind}, {step}: {text.count(TEXT)} warnings instead of {count}\n{text}"
            print(f"{kind}, {step}: {count} warnings")

    check("editor", [engine, "--headless", "--path", str(project)], "true", {"not_asked": 1, "yes": 0, "no": 0, "not_required": 0})
    if len(sys.argv) > 2:
        game = project / ("game.exe" if os.name == "nt" else "game")
        shutil.copy(sys.argv[2], game)
        check("release", [str(game), "--headless"], "false", {"not_asked": 0, "yes": 0, "no": 0, "test_mode": 1})

print("consent warning test: ok")
