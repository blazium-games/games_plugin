"""Runs every tests/*_test.gd in the engine, each in its own project and user folder.

python tests/run_engine_tests.py <engine> [name ...]
"""
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import time

TESTS = pathlib.Path(__file__).resolve().parent
engine = str(pathlib.Path(sys.argv[1]).resolve())
# Blazium Engine gives its own number here, such as 0.9. It is newer than Godot 4.4.
version = tuple(int(part) for part in re.match(r"(\d+)\.(\d+)", subprocess.run([engine, "--version"], stdout=subprocess.PIPE, timeout=60, text=True).stdout).groups())
names = sys.argv[2:] or sorted(path.stem for path in TESTS.glob("*_test.gd"))
bad = []
if not sys.argv[2:] and (4, 0) < version < (4, 4) and "mods_test" in names:
    names.remove("mods_test")
    print("SKIP mods_test: before Godot 4.4, a project that is not exported loses sight of its own files when it loads a mod", flush=True)
# Godot 4.1 and 4.2 have no --import. Their editor imports the project when it opens.
IMPORT = ["--editor", "--quit-after", "200"] if (4, 0) < version < (4, 3) else ["--import"]

for name in names:
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
        project = pathlib.Path(folder, "project")
        shutil.copytree(TESTS.parent / "addons", project / "addons")
        shutil.copytree(TESTS.parent / "examples", project / "examples")
        shutil.copytree(TESTS, project / "tests", ignore=shutil.ignore_patterns("*.py", "__pycache__"))
        if version < (4, 0):
            # What the plugin does in Blazium Engine when somebody turns it on, see class_name_test.gd.
            main = project / "addons" / "blazium_games" / "blazium_games.gd"
            main.write_text("#" + main.read_text(encoding="utf-8"), encoding="utf-8")
        (project / "project.godot").write_text('config_version=5\n[application]\nconfig/name="Addon tests"\n', encoding="utf-8")
        env = {**os.environ, **{key: folder for key in ("HOME", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "APPDATA", "LOCALAPPDATA")}}
        subprocess.run([engine, "--headless", "--path", str(project), *IMPORT], env=env, timeout=180, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        start = time.monotonic()
        try:
            done = subprocess.run([engine, "--headless", "--path", str(project), "--script", f"res://tests/{name}.gd"], env=env, timeout=180, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            text, end = done.stdout, f"exit {done.returncode}"
        except subprocess.TimeoutExpired as late:
            text, end = late.stdout or b"", "not finished"
        text = text.decode("utf-8", "replace")
        # A script error ends a test early, and the exit code can still be 0.
        ok = end == "exit 0" and "SCRIPT ERROR" not in text and "FAIL" not in text and not (name == "sapi_retry_test" and "Parse JSON failed" in text)
        print(f"{'PASS' if ok else 'FAIL'} {name}: {end}, {time.monotonic() - start:.0f} s", flush=True)
        if not ok:
            bad.append(name)
            print(text[:3000] + "\n[...]\n" + text[-5000:] if len(text) > 8000 else text, flush=True)

if bad:
    sys.exit("failed: " + ", ".join(bad))
