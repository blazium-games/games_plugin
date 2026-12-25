extends RefCounted
## Local persistent cache, typed getters, and request helpers for Blazium Remote Config.
## Works on Windows, Linux, macOS, Web, Android, and iOS (stock Godot 4.3+ and Blazium Engine).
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
var _updated_at := 0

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
	_updated_at = 0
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
	_updated_at = int(parsed.get("updated_at", 0))
	return true

func _save_cache() -> bool:
	if _path == "":
		return false
	var payload := {
		"version": _version,
		"etag": _etag,
		"channel": _channel,
		"values": _values,
		"updated_at": _updated_at,
	}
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
	_updated_at = 0
	if _path == "":
		return true
	return not FileAccess.file_exists(_path) or DirAccess.remove_absolute(_path) == OK

func get_version() -> String:
	return _version

func get_etag() -> String:
	return _etag

func get_channel() -> String:
	return _channel

func get_all() -> Dictionary:
	return _values.duplicate(true)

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
## the new snapshot to disk. Returns true when values or version changed.
func apply_response(body: Dictionary, etag: String = "") -> bool:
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
	var prev_json := JSON.stringify(_values)
	var next_json := JSON.stringify(next_values)
	var changed := prev_json != next_json or _version != next_version
	_values = next_values
	_version = next_version
	_channel = next_channel
	if next_etag != "":
		_etag = next_etag
	_updated_at = int(Time.get_unix_time_from_system())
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
