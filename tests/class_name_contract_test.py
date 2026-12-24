"""Blazium Engine 0.9 and newer has a native class BlaziumGames, so only the first line of
blazium_games.gd may declare that name and no other addon file may use it in code."""
import pathlib
import re

ADDON = pathlib.Path(__file__).resolve().parents[1] / "addons" / "blazium_games"

games = (ADDON / "blazium_games.gd").read_text(encoding="utf-8")
assert games.startswith("class_name BlaziumGames\n"), "the plugin comments out exactly this first line"

for path in sorted(ADDON.glob("*.gd")):
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if path.name == "blazium_games.gd" and number == 1:
            continue
        code = re.sub(r'"(?:\\.|[^"\\])*"', '""', line).split("#", 1)[0]
        assert not re.search(r"\bBlaziumGames\b", code), f"{path.name}:{number} uses the global name: load the script by path"

print("PASS class name contract")
