extends RefCounted
## Local persistent cache, typed getters, and request helpers for Blazium Remote Config.
## Works on Windows, Linux, macOS, Web, Android, and iOS (stock Godot 4.1+ and Blazium Engine).
## Remote config is not analytics: it never requires analytics consent and never writes
## user tokens, user IDs, device IDs, or install IDs to disk.

const CACHE_PREFIX := "user://blazium_remote_config_"
const MAX_CACHE_BYTES := 512 * 1024

var _game_uid := ""
var _path := ""
var _loaded := false
var _version := ""
var _etag := ""
var _channel := "stable"
var _values := {}
var _experiment_id := ""
var _experiment_variant := ""
var _experiments := {}
var _updated_at := 0
var _personal := false
var _groups := false

func open_cache(game_uid: String) -> bool:
	var uid := game_uid.strip_edges()
	if uid == "":
		return false
	var target := "%s%s.json" % [CACHE_PREFIX, uid.sha256_text()]
	if _loaded and _path == target:
		return true
	_game_uid = uid
	_path = target
	_loaded = true
	_version = ""
	_etag = ""
	_channel = "stable"
	_values = {}
	_experiment_id = ""
	_experiment_variant = ""
	_experiments = {}
	_updated_at = 0
	_personal = false
	_groups = false
	if not FileAccess.file_exists(_path):
		return true
	var file := FileAccess.open(_path, FileAccess.READ)
	if file == null:
		return false
	if file.get_length() > MAX_CACHE_BYTES:
		file.close()
		return false
	var text := file.get_as_text()
	file.close()
	var parsed = JSON.parse_string(text)
	if typeof(parsed) != TYPE_DICTIONARY:
		return false
	var vals = parsed.get("values", {})
	if typeof(vals) != TYPE_DICTIONARY:
		return false
	_version = str(parsed.get("version", "")).strip_edges()
	_etag = str(parsed.get("etag", "")).strip_edges()
	_channel = str(parsed.get("channel", "stable")).strip_edges()
	if _channel == "":
		_channel = "stable"
	_values = vals.duplicate(true)
	# The server answers 304 when nothing changed, so the names of the tests are kept here.
	var tests = parsed.get("experiments", {})
	if typeof(tests) == TYPE_DICTIONARY and not tests.is_empty():
		_experiments = tests.duplicate(true)
		_experiment_id = str(parsed.get("experiment_id", ""))
		_experiment_variant = str(_experiments.get(_experiment_id, ""))
	_updated_at = int(parsed.get("updated_at", 0))
	_groups = parsed.get("player_groups") == true
	return true

func _save_cache() -> bool:
	if _path == "":
		return false
	if _personal:
		# At the next start, without the internet, somebody else may play. The normal values stay saved.
		return true
	var payload := {
		"version": _version,
		"etag": _etag,
		"channel": _channel,
		"values": _values,
		"updated_at": _updated_at,
	}
	if not _experiments.is_empty():
		payload["experiment_id"] = _experiment_id
		payload["experiments"] = _experiments
	if _groups:
		payload["player_groups"] = true
	var encoded := JSON.stringify(payload)
	if encoded.to_utf8_buffer().size() > MAX_CACHE_BYTES:
		return false
	var tmp := _path + ".new"
	var file := FileAccess.open(tmp, FileAccess.WRITE)
	if file == null:
		return false
	file.store_string(encoded)
	file.flush()
	var status := file.get_error()
	file.close()
	if status != OK or DirAccess.rename_absolute(tmp, _path) != OK:
		DirAccess.remove_absolute(tmp)
		return false
	return true

func clear_cache() -> bool:
	_version = ""
	_etag = ""
	_channel = "stable"
	_values = {}
	_experiment_id = ""
	_experiment_variant = ""
	_experiments = {}
	_updated_at = 0
	_personal = false
	_groups = false
	if _path == "":
		return true
	return not FileAccess.file_exists(_path) or DirAccess.remove_absolute(_path) == OK

func get_version() -> String:
	return _version

func get_etag() -> String:
	return _etag

## True when the values were chosen for the player who was signed in.
func is_personal() -> bool:
	return _personal

## True when the last answer said that the game has values for a group of players.
func uses_groups() -> bool:
	return _groups

static func names_groups(body: Dictionary) -> bool:
	var data = body.get("data", body)
	return typeof(data) == TYPE_DICTIONARY and data.get("player_groups") == true

func get_channel() -> String:
	return _channel

func get_all() -> Dictionary:
	return _values.duplicate(true)

func clear_experiments() -> void:
	_experiment_id = ""
	_experiment_variant = ""
	_experiments = {}

func get_experiment_id() -> String:
	return _experiment_id

func get_experiment_variant(experiment_id: String = "") -> String:
	var target := experiment_id.strip_edges()
	if target != "":
		return str(_experiments.get(target, ""))
	return _experiment_variant

func get_experiments() -> Dictionary:
	return _experiments.duplicate(true)

func has_key(key: String) -> bool:
	return _values.has(key)

func get_string(key: String, default_value: String = "") -> String:
	if not _values.has(key):
		return default_value
	var v: Variant = _values[key]
	if typeof(v) == TYPE_STRING:
		return str(v)
	return default_value

func get_number(key: String, default_value: float = 0.0) -> float:
	if not _values.has(key):
		return default_value
	var v: Variant = _values[key]
	if typeof(v) == TYPE_FLOAT or typeof(v) == TYPE_INT:
		var f := float(v)
		if not is_nan(f) and not is_inf(f):
			return f
	return default_value

func get_int(key: String, default_value: int = 0) -> int:
	if not _values.has(key):
		return default_value
	var v: Variant = _values[key]
	if typeof(v) == TYPE_INT:
		return int(v)
	if typeof(v) == TYPE_FLOAT and not is_nan(v) and not is_inf(v):
		return int(round(float(v)))
	return default_value

func get_bool(key: String, default_value: bool = false) -> bool:
	if not _values.has(key):
		return default_value
	var v: Variant = _values[key]
	if typeof(v) == TYPE_BOOL:
		return bool(v)
	return default_value

func get_json(key: String, default_value: Variant = {}) -> Variant:
	if not _values.has(key):
		if typeof(default_value) == TYPE_DICTIONARY or typeof(default_value) == TYPE_ARRAY:
			return default_value.duplicate(true)
		return default_value
	var v: Variant = _values[key]
	if typeof(v) == TYPE_DICTIONARY or typeof(v) == TYPE_ARRAY:
		return v.duplicate(true)
	if typeof(v) == TYPE_STRING:
		var parsed = JSON.parse_string(str(v))
		if typeof(parsed) == TYPE_DICTIONARY or typeof(parsed) == TYPE_ARRAY:
			return parsed
	if typeof(default_value) == TYPE_DICTIONARY or typeof(default_value) == TYPE_ARRAY:
		return default_value.duplicate(true)
	return default_value

## Applies a decoded HTTP 200 payload from GET /api/v1/public/config and persists
## the new snapshot to disk. Experiment assignments are accepted only when
## allow_experiments is true (analytics consent granted). Returns true when
## values, version, or experiment assignments changed.
## personal marks values that the service chose for the signed-in player.
func apply_response(body: Dictionary, etag: String = "", allow_experiments: bool = false, personal: bool = false) -> bool:
	var data: Dictionary = body
	if typeof(body.get("data", null)) == TYPE_DICTIONARY:
		data = body["data"]
	var raw_values = data.get("values", data.get("config", null))
	if typeof(raw_values) != TYPE_DICTIONARY:
		return false
	var next_values: Dictionary = raw_values.duplicate(true)
	var next_version := str(data.get("version", "")).strip_edges()
	var next_channel := str(data.get("channel", _channel)).strip_edges()
	if next_channel == "":
		next_channel = "stable"
	var next_etag := etag.strip_edges()
	var next_exp_id := ""
	var next_exp_var := ""
	var next_exps := {}
	if allow_experiments:
		var raw_exps = data.get("experiments", null)
		if typeof(raw_exps) == TYPE_ARRAY:
			for item in raw_exps:
				if next_exps.size() >= 5:
					break
				if typeof(item) == TYPE_DICTIONARY:
					var eid := str(item.get("experiment_id", "")).strip_edges()
					var evar := str(item.get("experiment_variant", "")).strip_edges()
					if eid != "" and evar != "":
						next_exps[eid] = evar
		elif typeof(raw_exps) == TYPE_DICTIONARY:
			for k in raw_exps.keys():
				if next_exps.size() >= 5:
					break
				var eid := str(k).strip_edges()
				var evar := str(raw_exps[k]).strip_edges()
				if eid != "" and evar != "":
					next_exps[eid] = evar
		next_exp_id = str(data.get("experiment_id", "")).strip_edges()
		next_exp_var = str(data.get("experiment_variant", "")).strip_edges()
		if next_exp_id != "" and next_exp_var != "" and not next_exps.has(next_exp_id) and next_exps.size() < 5:
			next_exps[next_exp_id] = next_exp_var
		if (next_exp_id == "" or next_exp_var == "") and not next_exps.is_empty():
			var keys := next_exps.keys()
			keys.sort()
			next_exp_id = str(keys[0])
			next_exp_var = str(next_exps[next_exp_id])
	var prev_json := JSON.stringify(_values)
	var next_json := JSON.stringify(next_values)
	var changed := (
		prev_json != next_json
		or _version != next_version
		or _experiment_id != next_exp_id
		or _experiment_variant != next_exp_var
	)
	_values = next_values
	_version = next_version
	_channel = next_channel
	_experiment_id = next_exp_id
	_experiment_variant = next_exp_var
	_experiments = next_exps
	if next_etag != "":
		_etag = next_etag
	_updated_at = int(Time.get_unix_time_from_system())
	_personal = personal
	_groups = names_groups(body)
	_save_cache()
	return changed

static func build_request_url(
	api_base: String,
	game_uid: String,
	build_id: String,
	platform: String = "",
	channel: String = "",
	language: String = "",
	has_new_player: bool = false,
	new_player: bool = false,
	rollout_key: String = ""
) -> String:
	var parts := PackedStringArray([
		"app_id=" + game_uid.uri_encode(),
		"build_id=" + build_id.uri_encode(),
	])
	if platform.strip_edges() != "":
		parts.append("platform=" + platform.strip_edges().to_lower().uri_encode())
	if channel.strip_edges() != "":
		parts.append("channel=" + channel.strip_edges().to_lower().uri_encode())
	if language.strip_edges() != "":
		parts.append("language=" + language.strip_edges().replace("_", "-").to_lower().uri_encode())
	if has_new_player:
		parts.append("new_player=" + ("true" if new_player else "false"))
	if rollout_key.strip_edges() != "":
		parts.append("rollout_key=" + rollout_key.strip_edges().uri_encode())
	return api_base.trim_suffix("/") + "/public/config?" + "&".join(parts)

static func extract_header(headers: PackedStringArray, name: String) -> String:
	var want := name.to_lower()
	for h in headers:
		var idx := h.find(":")
		if idx > 0 and h.substr(0, idx).strip_edges().to_lower() == want:
			return h.substr(idx + 1).strip_edges()
	return ""
