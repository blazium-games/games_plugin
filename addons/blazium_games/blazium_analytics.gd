extends RefCounted
## Consent, local device statistics, build manifest detection, and typed event builders
## shared by BlaziumGames analytics calls. Works on stock Godot 4.1+ and Blazium Engine.

const Queue := preload("res://addons/blazium_games/standard_event_queue.gd")

const SDK_VERSION := "godot-plugin/1.15.0"
const CONSENT_FILE := "user://blazium_consent.cfg"
const STATE_FILE := "user://blazium_analytics_state.cfg"
const SESSION_TIMEOUT_SEC := 1800
const MAX_EVENT_BYTES := 4096

## Blazium Engine keeps the answer of its own consent window here.
const ENGINE_CONSENT_FILE := "user://telemetry_consent.json"
## The first words of that window that name everything this addon sends. The engine writes down which
## words the player answered. An answer to older words does not start the addon.
const ENGINE_WINDOW_TEXT := 2
## The words of BlaziumConsentForm, with the number the engine gives to the same words.
const WINDOW_TEXT := 3
## The first words that name the play sessions and the random ID. Only a yes to these or to later ones
## makes a record of each play session.
const PLAY_SESSION_TEXT := 2
const CONSENT_CATEGORIES := ["crashes", "errors", "performance", "usage"]
const VALID_ERROR_SEVERITIES := ["debug", "info", "warning", "error", "critical"]

var _consent_loaded := false
var _consent_set := false
var _consent := {
	"crashes": false,
	"errors": false,
	"performance": false,
	"usage": false,
}
## Which words the player answered in each category. 0 is an answer that came without a window.
var _window_text := {"crashes": 0, "errors": 0, "performance": 0, "usage": 0}
## True when the player said yes to crash reports in a window that named no crash dump.
var _crashes_without_dump := false
## Categories the player accepted through set_consent() after the last answer in the engine's window,
## and the time of the engine's file at that moment. A later answer there changes the file.
var _newer_yes: Array = []
var _newer_yes_stamp := 0
## How often the player had answered in the window when the answer here was last changed. -1 is unknown.
var _window_answers_seen := -1

var _state_loaded := false
var _sessions := 0
var _total_playtime_seconds := 0
var _level_attempts := {}
var _level_started_msec := {}
var _active_session := {}

var _manifest_cache_loaded := false
var _manifest_cache := {}

# ---- Consent -------------------------------------------------------------------------------------

func load_consent() -> void:
	if _consent_loaded:
		return
	_consent_loaded = true
	if not FileAccess.file_exists(CONSENT_FILE):
		_consent_set = false
		return
	var cfg := ConfigFile.new()
	if cfg.load(CONSENT_FILE) != OK:
		_consent_set = false
		return
	if not bool(cfg.get_value("consent", "set", false)):
		_consent_set = false
		return
	_consent_set = true
	for cat in CONSENT_CATEGORIES:
		_consent[cat] = bool(cfg.get_value("consent", cat, false))
		_window_text[cat] = int(cfg.get_value("window_text", cat, 0))
	_crashes_without_dump = bool(cfg.get_value("window_text", "crashes_without_dump", false))
	var newer: Variant = cfg.get_value("engine", "newer_yes", [])
	_newer_yes = newer if typeof(newer) == TYPE_ARRAY else []
	_newer_yes_stamp = int(cfg.get_value("engine", "stamp", 0))
	_window_answers_seen = int(cfg.get_value("engine", "window_answers", -1))

func is_consent_set() -> bool:
	load_consent()
	return _consent_set

func get_consent() -> Dictionary:
	load_consent()
	return {
		"status": "set" if _consent_set else "unset",
		"crashes": bool(_consent["crashes"]),
		"errors": bool(_consent["errors"]),
		"performance": bool(_consent["performance"]),
		"usage": bool(_consent["usage"]),
	}

func has_consent(category: String, require_consent: bool) -> bool:
	load_consent()
	var cat := category.strip_edges().to_lower()
	if cat not in CONSENT_CATEGORIES:
		cat = "usage"
	if _consent_set:
		return bool(_consent.get(cat, false))
	return not require_consent

## Install/device identifier files are never created before explicit usage consent.
func can_create_install_id() -> bool:
	load_consent()
	return _consent_set and bool(_consent.get("usage", false))

## window_text names the words the player answered for each category. Leave it out when they were not
## those of the consent window.
func set_consent(choice: Variant, window_text: Dictionary = {}) -> Dictionary:
	load_consent()
	if typeof(choice) == TYPE_BOOL:
		var accepted := bool(choice)
		for cat in CONSENT_CATEGORIES:
			_answer(cat, accepted, 0)
	elif typeof(choice) == TYPE_DICTIONARY:
		for cat in CONSENT_CATEGORIES:
			if choice.has(cat):
				_answer(cat, bool(choice[cat]), int(window_text.get(cat, 0)))
	else:
		return get_consent()
	_consent_set = true
	_window_answers_seen = int(_engine_file().get("window_answers", 0))
	_save_consent()
	return get_consent()

## The same yes again, without a window, does not take back which words the player had read.
func _answer(category: String, yes: bool, words: int) -> void:
	if words > 0 or bool(_consent[category]) != yes or not _consent_set:
		_window_text[category] = words
		if category == "crashes":
			_crashes_without_dump = false
	if category == "crashes" and not yes:
		_crashes_without_dump = false # A no stays a no, whatever its words named.
	_consent[category] = yes

## Call it after a yes in a window that named no crash dump.
func mark_crashes_without_dump() -> void:
	_crashes_without_dump = true
	_save_consent()

func is_crashes_without_dump() -> bool:
	load_consent()
	return _consent_set and _crashes_without_dump

## A yes to words without a crash dump does not count for one. Returns true when it was taken back.
func withdraw_short_crash_yes() -> bool:
	if not is_crashes_without_dump() or not bool(_consent["crashes"]):
		return false
	_consent["crashes"] = false
	_save_consent()
	return true

func get_window_text(category: String) -> int:
	load_consent()
	return int(_window_text.get(category, 0)) if _consent_set else 0

func _save_consent() -> void:
	var cfg := ConfigFile.new()
	cfg.set_value("consent", "set", true)
	for cat in CONSENT_CATEGORIES:
		cfg.set_value("consent", cat, bool(_consent[cat]))
		if int(_window_text[cat]) > 0:
			cfg.set_value("window_text", cat, int(_window_text[cat]))
	if _crashes_without_dump:
		cfg.set_value("window_text", "crashes_without_dump", true)
	if not _newer_yes.is_empty():
		cfg.set_value("engine", "newer_yes", _newer_yes)
		cfg.set_value("engine", "stamp", _newer_yes_stamp)
	if _window_answers_seen >= 0:
		cfg.set_value("engine", "window_answers", _window_answers_seen)
	cfg.save(CONSENT_FILE)

static func _engine_file() -> Dictionary:
	if not FileAccess.file_exists(ENGINE_CONSENT_FILE):
		return {}
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(ENGINE_CONSENT_FILE))
	return parsed if typeof(parsed) == TYPE_DICTIONARY else {}

## Makes the player's answer in the engine's window the answer of the addon, when it is newer than the
## one here. Returns true when it did.
func take_window_answer() -> bool:
	load_consent()
	var file := _engine_file()
	var answers := int(file.get("window_answers", 0))
	if answers <= 0 or answers == _window_answers_seen:
		return false
	if _consent_set and _window_answers_seen < 0:
		# An addon before 1.8.0 saved the answer here, so nobody knows which one is newer.
		_window_answers_seen = answers
		_save_consent()
		return false
	var words: Variant = file.get("window_text")
	if typeof(words) != TYPE_DICTIONARY:
		return false
	var choice := {}
	for cat in CONSENT_CATEGORIES:
		if int(words.get(cat, 0)) >= ENGINE_WINDOW_TEXT:
			choice[cat] = str(file.get(cat, "")) == "accepted"
	if choice.is_empty():
		return false
	set_consent(choice, words)
	return true

static func _engine_stamp() -> int:
	return int(FileAccess.get_modified_time(ENGINE_CONSENT_FILE)) if FileAccess.file_exists(ENGINE_CONSENT_FILE) else 0

## True when the player said yes to this category through set_consent() after the engine's last answer.
func is_yes_newer_than_engine(category: String) -> bool:
	load_consent()
	return _consent_set and bool(_consent.get(category, false)) and category in _newer_yes and _newer_yes_stamp == _engine_stamp()

## Call it after the engine has saved what set_consent() told it.
func mark_yes_newer_than_engine(categories: Array) -> void:
	_newer_yes = categories
	_newer_yes_stamp = _engine_stamp()
	_save_consent()

## The engine got an answer from somewhere else, so it is the newer one again.
func forget_newer_yes() -> void:
	load_consent()
	if not _newer_yes.is_empty():
		_newer_yes = []
		_save_consent()

func reset_consent_file() -> void:
	_consent_loaded = true
	_consent_set = false
	_newer_yes = []
	_window_answers_seen = -1
	_crashes_without_dump = false
	for cat in CONSENT_CATEGORIES:
		_consent[cat] = false
		_window_text[cat] = 0
	if FileAccess.file_exists(CONSENT_FILE):
		DirAccess.remove_absolute(CONSENT_FILE)

# ---- Device-local stats and session checkpoint ---------------------------------------------------

func load_state() -> void:
	if _state_loaded:
		return
	_state_loaded = true
	if not FileAccess.file_exists(STATE_FILE):
		return
	var cfg := ConfigFile.new()
	if cfg.load(STATE_FILE) != OK:
		return
	_sessions = maxi(0, int(cfg.get_value("stats", "sessions", 0)))
	_total_playtime_seconds = maxi(0, int(cfg.get_value("stats", "total_playtime_seconds", 0)))
	_level_attempts.clear()
	if cfg.has_section("levels"):
		for key in cfg.get_section_keys("levels"):
			_level_attempts[str(key)] = maxi(0, int(cfg.get_value("levels", key, 0)))
	_active_session.clear()
	if cfg.has_section("active_session") and bool(cfg.get_value("active_session", "open", false)):
		_active_session = {
			"open": true,
			"session_id": str(cfg.get_value("active_session", "session_id", "")),
			"build_id": str(cfg.get_value("active_session", "build_id", "")),
			"started_unix": int(cfg.get_value("active_session", "started_unix", 0)),
			"last_seen_unix": int(cfg.get_value("active_session", "last_seen_unix", 0)),
			"anonymous": bool(cfg.get_value("active_session", "anonymous", true)),
			"agreed": bool(cfg.get_value("active_session", "agreed", false)),
		}

func _save_state() -> void:
	var cfg := ConfigFile.new()
	cfg.set_value("stats", "sessions", _sessions)
	cfg.set_value("stats", "total_playtime_seconds", _total_playtime_seconds)
	for key in _level_attempts.keys():
		cfg.set_value("levels", str(key), int(_level_attempts[key]))
	if not _active_session.is_empty():
		for key in _active_session.keys():
			cfg.set_value("active_session", str(key), _active_session[key])
	else:
		cfg.set_value("active_session", "open", false)
	cfg.save(STATE_FILE)

func clear_state() -> bool:
	_state_loaded = true
	_sessions = 0
	_total_playtime_seconds = 0
	_level_attempts.clear()
	_level_started_msec.clear()
	_active_session.clear()
	return not FileAccess.file_exists(STATE_FILE) or DirAccess.remove_absolute(STATE_FILE) == OK

func get_device_stats() -> Dictionary:
	load_state()
	return {
		"sessions": _sessions,
		"total_playtime_seconds": _total_playtime_seconds,
		"level_attempts": _level_attempts.duplicate(),
	}

func pop_unclosed_session(can_persist: bool) -> Dictionary:
	load_state()
	if _active_session.is_empty() or not bool(_active_session.get("open", false)):
		return {}
	var sid := str(_active_session.get("session_id", ""))
	var bid := str(_active_session.get("build_id", ""))
	var started := int(_active_session.get("started_unix", 0))
	var last_seen := int(_active_session.get("last_seen_unix", started))
	var anon := bool(_active_session.get("anonymous", true))
	var agreed := bool(_active_session.get("agreed", false))
	_active_session.clear()
	if can_persist:
		_save_state()
	if not Queue.valid_hex32(sid) or not Queue.valid_build_id(bid) or last_seen <= 0:
		return {}
	var now := int(Time.get_unix_time_from_system())
	if last_seen < now - Queue.MAX_AGE or last_seen > now + 300:
		return {}
	return {
		"session_id": sid,
		"build_id": bid,
		"seconds": clampi(last_seen - started, 0, 86400),
		"client_time": last_seen,
		"anonymous": anon,
		"agreed": agreed,
	}

func mark_session_open(session_id: String, build_id: String, started_unix: int, anonymous: bool, can_persist: bool, agreed: bool = false) -> void:
	load_state()
	_sessions += 1
	_active_session = {
		"open": true,
		"session_id": session_id,
		"build_id": build_id,
		"started_unix": started_unix,
		"last_seen_unix": started_unix,
		"anonymous": anonymous,
		"agreed": agreed,
	}
	if can_persist:
		_save_state()

func touch_session(now_unix: int, added_seconds: int, can_persist: bool) -> void:
	load_state()
	if added_seconds > 0:
		_total_playtime_seconds += added_seconds
	if not _active_session.is_empty() and bool(_active_session.get("open", false)):
		_active_session["last_seen_unix"] = maxi(int(_active_session.get("last_seen_unix", 0)), now_unix)
	if can_persist:
		_save_state()

func mark_session_closed(added_seconds: int, can_persist: bool) -> void:
	load_state()
	if added_seconds > 0:
		_total_playtime_seconds += added_seconds
	_active_session.clear()
	if can_persist:
		_save_state()

func begin_level(level: String, can_persist: bool) -> int:
	load_state()
	var key := level.strip_edges()
	var count := int(_level_attempts.get(key, 0)) + 1
	_level_attempts[key] = count
	_level_started_msec[key] = Time.get_ticks_msec()
	if can_persist:
		_save_state()
	return count

func finish_level(level: String, completed: bool, can_persist: bool) -> Dictionary:
	load_state()
	var key := level.strip_edges()
	var attempt := maxi(1, int(_level_attempts.get(key, 1)))
	var seconds := -1
	if _level_started_msec.has(key):
		seconds = maxi(0, int((Time.get_ticks_msec() - int(_level_started_msec[key])) / 1000))
		_level_started_msec.erase(key)
	if completed:
		_level_attempts[key] = 0
		if can_persist:
			_save_state()
	return {"attempt": attempt, "seconds": seconds}

# ---- Build manifest (.blazium-build.yml) and build ID auto-resolution ----------------------------

static func _unquote_yaml(raw: String) -> String:
	var text := raw.strip_edges()
	if text == "":
		return ""
	if text.length() >= 2 and ((text.begins_with("\"") and text.ends_with("\"")) or (text.begins_with("'") and text.ends_with("'"))):
		var quote := text[0]
		var inner := text.substr(1, text.length() - 2)
		if quote == "\"":
			var parsed = JSON.parse_string(text)
			if typeof(parsed) == TYPE_STRING:
				return parsed
		return inner
	var hash_pos := text.find(" #")
	if hash_pos >= 0:
		text = text.substr(0, hash_pos).strip_edges()
	return text

static func parse_build_manifest_text(text: String) -> Dictionary:
	var out := {}
	var explicit_build := ""
	var external_id := ""
	var asset_version := ""
	var in_asset := false
	for raw_line in text.split("\n"):
		var stripped := raw_line.strip_edges()
		if stripped == "" or stripped.begins_with("#"):
			continue
		var indent := 0
		while indent < raw_line.length() and (raw_line[indent] == " " or raw_line[indent] == "\t"):
			indent += 1
		if indent == 0:
			in_asset = stripped == "asset:"
		var clean := stripped
		if clean.begins_with("- "):
			clean = clean.substr(2).strip_edges()
		var colon := clean.find(":")
		if colon <= 0:
			continue
		var key := clean.substr(0, colon).strip_edges().to_lower()
		var val := _unquote_yaml(clean.substr(colon + 1))
		if val == "":
			continue
		match key:
			"build_id":
				if explicit_build == "" and Queue.valid_build_id(val):
					explicit_build = val
			"external_id":
				if external_id == "" and Queue.valid_build_id(val):
					external_id = val
			"version":
				if in_asset and asset_version == "" and Queue.valid_build_id(val):
					asset_version = val
			"os":
				if not out.has("os"):
					out["os"] = val.to_lower()
			"arch":
				if not out.has("arch"):
					out["arch"] = val.to_lower()
			"channel":
				if not out.has("channel"):
					out["channel"] = val.to_lower()
	var chosen := explicit_build if explicit_build != "" else (external_id if external_id != "" else asset_version)
	if chosen != "":
		out["build_id"] = chosen
	return out

func read_build_manifest(custom_paths: PackedStringArray = PackedStringArray()) -> Dictionary:
	if custom_paths.is_empty() and _manifest_cache_loaded:
		return _manifest_cache.duplicate()
	var candidates := PackedStringArray()
	if not custom_paths.is_empty():
		candidates = custom_paths
	else:
		var exe := OS.get_executable_path()
		if exe != "":
			candidates.append(exe + ".blazium-build.yml")
			candidates.append(exe.get_base_dir().path_join(".blazium-build.yml"))
		candidates.append("res://.blazium-build.yml")
	var parsed := {}
	for candidate in candidates:
		if candidate != "" and FileAccess.file_exists(candidate):
			var file := FileAccess.open(candidate, FileAccess.READ)
			if file != null:
				parsed = parse_build_manifest_text(file.get_as_text())
				file.close()
				if not parsed.is_empty():
					break
	if custom_paths.is_empty():
		_manifest_cache_loaded = true
		_manifest_cache = parsed.duplicate()
	return parsed

func clear_manifest_cache() -> void:
	_manifest_cache_loaded = false
	_manifest_cache.clear()

func resolve_build_id(explicit: String, node_build_id: String, engine_analytics: Object = null, manifest_paths: PackedStringArray = PackedStringArray(), web_build_id: String = "") -> String:
	var direct := explicit.strip_edges()
	if direct != "":
		return direct
	var prop := node_build_id.strip_edges()
	if prop != "" and Queue.valid_build_id(prop):
		return prop
	var from_web := web_build_id.strip_edges()
	if from_web != "" and Queue.valid_build_id(from_web):
		return from_web
	var manifest := read_build_manifest(manifest_paths)
	var from_manifest := str(manifest.get("build_id", "")).strip_edges()
	if from_manifest != "" and Queue.valid_build_id(from_manifest):
		return from_manifest
	for setting in [
		"blazium/game/build_id",
		"application/analytics/build_id",
		"application/crash_reporter/build_id",
		"application/config/version",
	]:
		var val := str(ProjectSettings.get_setting(setting, "")).strip_edges()
		if val != "" and Queue.valid_build_id(val):
			return val
	if engine_analytics != null and engine_analytics.has_method("get_build_id"):
		var eng_build := str(engine_analytics.call("get_build_id")).strip_edges()
		if eng_build != "" and Queue.valid_build_id(eng_build):
			return eng_build
	return "dev"

# ---- Runtime metadata, normalization and payload sanitization ------------------------------------

static func normalized_os() -> String:
	var name := OS.get_name().to_lower()
	match name:
		"windows", "uwp":
			return "windows"
		"macos", "osx":
			return "macos"
		"linux", "freebsd", "netbsd", "openbsd", "bsd":
			return "linux"
		"android":
			return "android"
		"ios":
			return "ios"
		"web":
			return "web"
	return name

static func normalized_arch() -> String:
	if OS.get_name() == "Web":
		return "wasm32"
	var arch := Engine.get_architecture_name().to_lower()
	if arch == "x86_32":
		return "x86"
	return arch if arch != "" else "x86_64"

static func normalized_channel(manifest_channel: String = "") -> String:
	var ch := manifest_channel.strip_edges().to_lower()
	if ch == "":
		ch = str(ProjectSettings.get_setting("blazium/sapi/channel", "")).strip_edges().to_lower()
	if ch == "":
		ch = str(ProjectSettings.get_setting("application/analytics/build_channel", "")).strip_edges().to_lower()
	if ch == "release" or ch == "":
		return "stable"
	if ch == "prerelease":
		return "beta"
	return ch

static func engine_version_string() -> String:
	var info := Engine.get_version_info()
	var ver := "%d.%d.%d" % [int(info.get("major", 4)), int(info.get("minor", 3)), int(info.get("patch", 0))]
	var status := str(info.get("status", "")).strip_edges()
	if status != "":
		ver += "-" + status
	return ver

func envelope_hints(test_mode: bool = false, manifest_paths: PackedStringArray = PackedStringArray()) -> Dictionary:
	var manifest := read_build_manifest(manifest_paths)
	return {
		"editor": Engine.is_editor_hint() or OS.has_feature("editor"),
		"debug_build": OS.is_debug_build(),
		"editor_test": test_mode,
		"os": str(manifest.get("os", normalized_os())),
		"arch": str(manifest.get("arch", normalized_arch())),
		"channel": normalized_channel(str(manifest.get("channel", ""))),
	}

static func clean_text(text: String) -> String:
	var bytes := text.to_utf8_buffer()
	if not bytes.has(0):
		return text
	var cleaned := PackedByteArray()
	for b in bytes:
		if b != 0:
			cleaned.append(b)
	return cleaned.get_string_from_utf8()

static func sanitize_properties(raw: Dictionary) -> Dictionary:
	var out := {}
	for raw_key in raw.keys():
		var key := clean_text(str(raw_key)).strip_edges()
		if key == "" or key.length() > 64:
			continue
		var lower := key.to_lower()
		if lower in Queue.FORBIDDEN_DISK_KEYS:
			continue
		var val: Variant = raw[raw_key]
		match typeof(val):
			TYPE_NIL:
				continue
			TYPE_BOOL, TYPE_INT:
				out[key] = val
			TYPE_FLOAT:
				if not is_nan(val) and not is_inf(val):
					out[key] = val
			TYPE_STRING, TYPE_STRING_NAME:
				out[key] = clean_text(str(val))
			TYPE_DICTIONARY, TYPE_ARRAY:
				# Flatten nested containers to JSON strings so event nesting stays <= 2.
				out[key] = clean_text(JSON.stringify(val))
			_:
				out[key] = clean_text(str(val))
	return out

static func _trim_row_to_budget(row: Dictionary) -> Dictionary:
	# Leave headroom for event_id, client_time, and optional device_uid added at send time.
	var budget := MAX_EVENT_BYTES - 160
	if JSON.stringify(row).to_utf8_buffer().size() <= budget:
		return row
	if not row.has("properties") or typeof(row["properties"]) != TYPE_DICTIONARY:
		return row
	var props: Dictionary = row["properties"]
	for _round in 32:
		var current := JSON.stringify(row).to_utf8_buffer().size()
		if current <= budget:
			return row
		var longest_key := ""
		var longest_len := 0
		for k in props.keys():
			if typeof(props[k]) == TYPE_STRING:
				var s: String = props[k]
				if s.length() > longest_len:
					longest_len = s.length()
					longest_key = str(k)
		if longest_key == "" or longest_len <= 16:
			break
		var excess := current - budget
		var s: String = props[longest_key]
		var drop := maxi(16, int(ceil(float(excess) / 2.0))) if excess >= s.length() else maxi(16, excess)
		var cut := maxi(16, s.length() - drop)
		# String.substr cuts by Unicode code points, never splitting multi-byte UTF-8 sequences.
		props[longest_key] = s.substr(0, cut)
	while JSON.stringify(row).to_utf8_buffer().size() > budget and not props.is_empty():
		var keys := props.keys()
		props.erase(keys[keys.size() - 1])
	return row

static func build_event_row(
	event_name: String,
	props: Dictionary,
	build_id: String,
	session_id: String,
	anonymous: bool,
	global_fields: Dictionary,
	config_version: String,
	test_version: String,
	client_time: int = 0
) -> Dictionary:
	var merged := {}
	for k in global_fields.keys():
		merged[k] = global_fields[k]
	for k in props.keys():
		merged[k] = props[k]
	var clean_props := sanitize_properties(merged)
	var row := {
		"event": clean_text(event_name).strip_edges(),
		"session_id": session_id,
		"build_id": build_id,
		"anonymous": anonymous,
		"platform": normalized_os(),
		"sdk_version": SDK_VERSION,
		"engine_version": engine_version_string(),
	}
	if client_time > 0:
		row["client_time"] = client_time
	var app_ver := clean_text(str(ProjectSettings.get_setting("application/config/version", ""))).strip_edges()
	if app_ver != "":
		row["app_version"] = app_ver
	var os_ver := clean_text(OS.get_version()).strip_edges()
	if os_ver != "":
		row["os_version"] = os_ver
	var lang := clean_text(OS.get_locale()).strip_edges()
	if lang != "":
		row["language"] = lang
	var cfg_ver := clean_text(config_version).strip_edges()
	if cfg_ver != "":
		row["config_version"] = cfg_ver
	var tst_ver := clean_text(test_version).strip_edges()
	if tst_ver != "":
		row["test_version"] = tst_ver
	if not clean_props.is_empty():
		row["properties"] = clean_props
	return _trim_row_to_budget(row)

# ---- Typed event validators ----------------------------------------------------------------------

static func valid_iso_currency(code: String) -> String:
	var upper := code.strip_edges().to_upper()
	if upper.length() != 3:
		return ""
	for i in 3:
		var c := upper.unicode_at(i)
		if c < 65 or c > 90:
			return ""
	return upper

static func valid_severity(severity: String) -> String:
	var lower := severity.strip_edges().to_lower()
	return lower if lower in VALID_ERROR_SEVERITIES else ""
