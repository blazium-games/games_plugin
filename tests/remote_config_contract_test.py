import re
from pathlib import Path

games = Path("addons/blazium_games/blazium_games.gd").read_text(encoding="utf-8")
rc = Path("addons/blazium_games/blazium_remote_config.gd").read_text(encoding="utf-8")
sapi = Path("addons/blazium_games/blazium_sapi.gd").read_text(encoding="utf-8")
plugin = Path("addons/blazium_games/plugin.gd").read_text(encoding="utf-8")

# ---- Signal and typed getters ----
assert "signal config_updated(values: Dictionary, version: String)" in games
for fn in (
    "refresh_config",
    "get_config_string",
    "get_config_number",
    "get_config_int",
    "get_config_bool",
    "get_config_json",
    "get_config_version",
    "get_all_config",
    "has_config_key",
    "clear_config_cache",
):
    assert f"func {fn}(" in games, f"missing func {fn}( in blazium_games.gd"

# ---- Unified on top of SAPI public config ----
assert "func get_public_config()" in sapi
for fn in (
    "refresh_config",
    "get_config_string",
    "get_config_number",
    "get_config_int",
    "get_config_bool",
    "get_config_json",
    "get_config_version",
):
    assert f"func {fn}(" in sapi, f"missing func {fn}( in blazium_sapi.gd"

# ---- Public endpoint, ETag / 304, non-blocking startup, periodic refresh ----
assert '"/public/config?"' in rc
assert '"If-None-Match: " + etag' in games
assert "code == 304" in games
assert '"X-App-Id: " + game_uid' in games
assert '"X-Build-Id: " + resolved_build' in games
assert 'call_deferred("refresh_config")' in games
assert "_tick_remote_config(delta)" in games
assert "blazium/config/auto_refresh" in plugin

# ---- Local disk cache with atomic replace and zero secret/install ID storage ----
assert 'const CACHE_PREFIX := "user://blazium_remote_config_"' in rc
assert 'var tmp := _path + ".new"' in rc
assert "DirAccess.rename_absolute(tmp, _path)" in rc
for forbidden in ("install_id", "device_uid", "jwt", "steam_token"):
    assert forbidden not in rc, f"remote config helper must never reference {forbidden}"

# ---- Works when analytics consent is declined, without sending an install ID ----
refresh_body = games.split("func refresh_config(", 1)[1].split("func get_config_string(", 1)[0]
assert "if not has_consent(" not in refresh_body, "refresh_config must work when analytics consent is declined"
rollout_body = games.split("func _config_rollout_key()", 1)[1].split("func refresh_config(", 1)[0]
assert 'not has_consent("usage")' in rollout_body
assert "can_create_install_id()" in rollout_body
assert "sha256_text()" in rollout_body

# ---- Config version & A/B experiments attached ONLY when analytics consent is granted ----
assert 'hints["config_version"] = _config_version' in games
assert "_config_version = ver" in refresh_body
assert 'hints["experiment_id"] = _experiment_id' in games
assert 'hints["experiment_variant"] = _experiment_variant' in games
assert 'row["experiment_id"] = _experiment_id' in games
assert 'row["experiment_variant"] = _experiment_variant' in games
assert "func get_experiment_variant(" in games
assert "func get_active_experiments(" in games
assert "_clear_active_experiments()" in games
assert "allow_experiments: bool = false" in rc

# ---- JSON values work on all platforms (Dictionary / Array deep copy) ----
get_json_body = rc.split("func get_json(", 1)[1].split("func apply_response(", 1)[0]
assert "TYPE_DICTIONARY" in get_json_body and "TYPE_ARRAY" in get_json_body
assert "duplicate(true)" in get_json_body

# ---- Stock Godot 4.3+ compatibility ----
for pat in (r"\bDictionary\s*\[", r"@export_tool_button\b", r"\bOS\.add_logger\b", r"\bextends\s+Logger\b"):
    assert re.search(pat, rc) is None, f"Godot 4.4+ syntax in blazium_remote_config.gd: {pat}"

print("remote config contract ok")
