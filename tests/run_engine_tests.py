"""Runs every tests/*_test.gd in the engine, each in its own project and user folder.

python tests/run_engine_tests.py <engine> [name ...]
"""
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time

TESTS = pathlib.Path(__file__).resolve().parent
engine = str(pathlib.Path(sys.argv[1]).resolve())
names = sys.argv[2:] or sorted(path.stem for path in TESTS.glob("*_test.gd"))
bad = []

for name in names:
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
        project = pathlib.Path(folder, "project")
        shutil.copytree(TESTS.parent / "addons", project / "addons")
        shutil.copytree(TESTS.parent / "examples", project / "examples")
        shutil.copytree(TESTS, project / "tests", ignore=shutil.ignore_patterns("*.py", "__pycache__"))
        (project / "project.godot").write_text('config_version=5\n[application]\nconfig/name="Addon tests"\n', encoding="utf-8")
        env = {**os.environ, **{key: folder for key in ("HOME", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "APPDATA", "LOCALAPPDATA")}}
        subprocess.run([engine, "--headless", "--path", str(project), "--import"], env=env, timeout=180, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        start = time.monotonic()
        try:
            done = subprocess.run([engine, "--headless", "--path", str(project), "--script", f"res://tests/{name}.gd"], env=env, timeout=180, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            text, end = done.stdout, f"exit {done.returncode}"
        except subprocess.TimeoutExpired as late:
            text, end = late.stdout or b"", "not finished"
        text = text.decode("utf-8", "replace")
        # A script error ends a test early, and the exit code can still be 0.
        ok = end == "exit 0" and "SCRIPT ERROR" not in text and "FAIL" not in text
        print(f"{'PASS' if ok else 'FAIL'} {name}: {end}, {time.monotonic() - start:.0f} s", flush=True)
        if not ok:
            bad.append(name)
            print(text[:3000] + "\n[...]\n" + text[-5000:] if len(text) > 8000 else text, flush=True)

if bad:
    sys.exit("failed: " + ", ".join(bad))
