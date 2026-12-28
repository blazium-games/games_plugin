import re
from pathlib import Path

games = Path("addons/blazium_games/blazium_games.gd").read_text(encoding="utf-8")
queue = Path("addons/blazium_games/standard_event_queue.gd").read_text(encoding="utf-8")
analytics = Path("addons/blazium_games/blazium_analytics.gd").read_text(encoding="utf-8")
plugin = Path("addons/blazium_games/plugin.gd").read_text(encoding="utf-8")
cfg = Path("addons/blazium_games/plugin.cfg").read_text(encoding="utf-8")
readme = Path("README.md").read_text(encoding="utf-8")
demo_gd = Path("examples/analytics_demo.gd").read_text(encoding="utf-8")
demo_tscn = Path("examples/analytics_demo.tscn").read_text(encoding="utf-8")

# ---- Version ----
major, minor, _patch = re.search(r'(?m)^version="(\d+)\.(\d+)\.(\d+)"$', cfg).groups()
assert (int(major), int(minor)) >= (1, 3), "plugin.cfg must be 1.3.0 or newer"

# ---- Required public analytics, session and consent methods ----
required_methods = [
    "track",
    "level_start",
    "level_complete",
    "level_fail",
    "currency_earned",
    "currency_spent",
    "item_acquired",
    "item_used",
    "purchase",
    "ad_event",
    "error_event",
    "screen",
    "ui_action",
    "match_start",
    "match_end",
    "tutorial_step",
    "set_global_fields",
    "set_player_group",
    "set_config_version",
    "start_session",
    "end_session",
    "get_session_id",
    "get_device_stats",
    "resolve_build_id",
    "set_consent",
    "get_consent",
    "has_consent",
    "is_consent_set",
    "is_play_session_agreed",
    "flush_events",
    "reset_install_id",
    "delete_my_data",
    "is_using_engine_analytics",
    # Backward-compatible legacy helpers
    "record_event",
    "queue_event",
    "record_standard_events",
    "record_standard_batch",
    "flush_standard_events",
    "clear_standard_events",
]
for fn in required_methods:
    assert f"func {fn}(" in games, f"missing method func {fn}( in blazium_games.gd"

# Deprecation notes on legacy functions
for legacy in ("record_event", "queue_event", "record_standard_events"):
    idx = games.index(f"func {legacy}(")
    window = games[max(0, idx - 320):idx]
    assert "@deprecated" in window, f"missing @deprecated note on {legacy}"

# ---- Unified disk queue limits, priority eviction, partial delivery & backoff ----
assert "const BYTE_LIMIT := 5 * 1024 * 1024" in queue
assert "const BATCH_LIMIT := 256 * 1024" in queue
assert "const MAX_BATCH_EVENTS := 100" in queue
assert "const AUTO_FLUSH_COUNT := 50" in queue
assert "const MAX_AGE := 7 * 24 * 3600" in queue
assert "const INTERVAL_MS := 30000" in queue
assert '"purchase"' in queue.split("const PROTECTED_EVENTS", 1)[1].split("\n", 1)[0]
assert '"session_start"' in queue.split("const PROTECTED_EVENTS", 1)[1].split("\n", 1)[0]
assert '"device_uid"' in queue.split("const FORBIDDEN_DISK_KEYS", 1)[1].split("\n", 1)[0]
assert '"install_id"' in queue.split("const FORBIDDEN_DISK_KEYS", 1)[1].split("\n", 1)[0]
assert '"partial": true' in queue
assert "retry_after_sec" in queue
assert "retry-after" in games

# ---- Default public /public/events route without sign-in + optional signed-in route ----
assert "var use_signed_in_events := false" in games
assert '"/public/events"' in games
assert '"X-App-Id: " + game_uid' in games
assert '"X-Build-Id: "' in games
# Signed-in retry reuses stable request_id instead of generating a new one on retry
assert "_signed_in_retry_request_id" in games
assert "SIGNED_IN_BATCH_LIMIT" in games

# ---- Consent gate & zero hardware identifiers ----
for cat in ("crashes", "errors", "performance", "usage"):
    assert f'"{cat}"' in analytics, f"missing consent category {cat}"
dev_fn = games.split("func device_uid()", 1)[1].split("\nfunc ", 1)[0]
assert "can_create_install_id()" in dev_fn, "device_uid() must gate file creation on consent"
assert dev_fn.index("can_create_install_id()") < dev_fn.index("cfg.save(DEVICE_FILE)")
for path in Path("addons").rglob("*.gd"):
    src = path.read_text(encoding="utf-8")
    assert "get_unique_id" not in src, f"hardware ID read forbidden in {path}"

# ---- The words of the consent window are approved ----
form = Path("addons/blazium_games/blazium_consent_form.gd").read_text(encoding="utf-8")
for words in (
    "Diagnostic & Usage Data",
    "Choose what optional data this game may send to help improve stability and performance. You can change these choices anytime in Settings.",
    "If the game crashed or did not close properly, report it with the last scene, the time, your system and the versions of the game and the engine.",
    "Send script errors: the error text, where in the game's code it happened, the scene, how often and when, your system and the versions of the game and the engine.",
    "After a crash or a freeze, send the crash dump, cleaned log lines and details about your computer: processor, graphics card and driver. Also report when the game did not close properly.",
    "After a crash or a freeze, send the crash dump, cleaned log lines and details about your computer: language, window size and whether the window was in front, processor, graphics card and driver. Also report when the game did not close properly.",
    "Send script error reports with the recent scene. They can include the same details about your computer.",
    "Send summaries of what the game measures, such as loading times or frame rate, with the scene, the time, your system, the build of the game and a random number for this run, to help find slowdowns. If you also allow usage and launch health, the summaries carry the random ID of this installation.",
    "Send play sessions, launch health, and gameplay events with a random ID for this installation. Crash reports you send get the same ID, so a crash can be matched to its play session. If you are signed in, the game can also count your launch for its store page.",
):
    assert f'"{words}"' in form, f"changed text in the consent window: {words}"
# Nothing else may say that the player read these words.
assert games.count("AnalyticsHelper.WINDOW_TEXT") == 1
assert "_set_consent_from_window(" in form

# ---- Blazium Engine Analytics singleton delegation ----
assert 'Engine.has_singleton("Analytics")' in games
assert 'Engine.get_singleton("Analytics")' in games
assert "is_using_engine_analytics()" in games

# ---- Build ID auto-reading & developer run markers ----
assert ".blazium-build.yml" in analytics
assert "blazium/game/build_id" in analytics
assert "application/analytics/build_id" in analytics
assert "application/config/version" in analytics
assert '"editor":' in analytics and '"debug_build":' in analytics and '"editor_test":' in analytics
assert "blazium/game/build_id" in plugin
assert "blazium/analytics/require_user_consent" in plugin

# ---- Web keepalive / sendBeacon, signed-out /public/events fallback & visibility/pagehide hooks ----
assert "keepalive:true" in games
assert "sendBeacon" in games
assert "visibilitychange" in games and "pagehide" in games
assert "_is_web_signed_in()" in games
assert 'err_code != "AUTH_REQUIRED"' in games
assert "blazium-build-id" in games
assert "blazium-app-id" in games

# ---- Stock Godot 4.1+ compatibility across addons/ and examples/ ----
forbidden_newer = [
    (re.compile(r"\.containsn\("), "String.containsn requires Godot 4.3+"),
    (re.compile(r"\.get_or_add\("), "Dictionary.get_or_add requires Godot 4.3+"),
    (re.compile(r"\bOS\.(?:execute_with_pipe|get_process_exit_code)\("), "call it through OS.call after OS.has_method, it requires Godot 4.3+"),
    (re.compile(r"\bEditorInterface\."), "the EditorInterface singleton requires Godot 4.2+, use get_editor_interface()"),
    (re.compile(r"\bDictionary\s*\["), "typed Dictionary[K, V] requires Godot 4.4+"),
    (re.compile(r"@export_tool_button\b"), "@export_tool_button requires Godot 4.4+"),
    (re.compile(r"\bOS\.add_logger\b"), "OS.add_logger requires Godot 4.5+"),
    # A string that is compiled at run time, after a check for the class, is fine.
    (re.compile(r"(?m)^\s*(?:class(?:_name)?\s+\w+\s+)?extends\s+Logger\b"), "Logger class requires Godot 4.5+"),
]
for root in (Path("addons"), Path("examples")):
    for path in root.rglob("*.gd"):
        text = path.read_text(encoding="utf-8")
        for pat, reason in forbidden_newer:
            assert pat.search(text) is None, f"{path}: {reason}"

# ---- Example scene covers every typed call ----
assert "format=3" in demo_tscn
assert "res://examples/analytics_demo.gd" in demo_tscn
assert "res://addons/blazium_games/blazium_games.gd" in demo_tscn
for call in (
    "set_consent(",
    "start_session(",
    "end_session(",
    "set_global_fields(",
    "set_player_group(",
    "level_start(",
    "level_complete(",
    "level_fail(",
    "currency_earned(",
    "currency_spent(",
    "item_acquired(",
    "item_used(",
    "purchase(",
    "ad_event(",
    "error_event(",
    "screen(",
    "ui_action(",
    "match_start(",
    "match_end(",
    "tutorial_step(",
    "track(",
    "flush_events(",
    "reset_install_id(",
    "delete_my_data(",
):
    assert call in demo_gd, f"examples/analytics_demo.gd missing {call}"

# ---- README accuracy ----
assert "posts six launch events in one request" not in readme
assert "examples/analytics_demo.tscn" in readme
assert "Godot 4.1 and newer" in readme
assert ".blazium-build.yml" in readme

print("analytics contract ok")
