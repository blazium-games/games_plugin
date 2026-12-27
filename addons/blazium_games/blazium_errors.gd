extends Node
## Counts script errors and runs that ended without a clean exit, and sends them in batches to
## POST /api/v1/public/errors. blazium_games.gd adds it when report_errors is on.
##
## The same place in the code is one entry with a count. Error texts are sent only after the player
## accepted "errors" with set_consent(). Nothing here names a player, a device or a session.

const Queue := preload("res://addons/blazium_games/standard_event_queue.gd")

const STORE := "user://blazium_errors.json"
const RUNS := "user://blazium_runs"
const MAX_PLACES := 50
const MAX_SEEN := 100
const MAX_FRAMES := 16
const MAX_BATCHES := 5
const MAX_AGE := 7 * 24 * 3600
const SEND_SEC := 60.0
const RETRY_SEC := 30.0
const RETRY_MAX_SEC := 1800.0
## A running game writes its marker this often. An older marker belongs to a run that is gone.
const HEARTBEAT_SEC := 20.0
const RUN_GONE_SEC := 50

## Godot 4.5 added Logger. The class is built at run time because a script that extends it does not
## load in 4.3 and 4.4.
const LOGGER_SOURCE := """extends Logger
var target: Callable
func _log_error(function: String, file: String, line: int, code: String, rationale: String, _editor_notify: bool, error_type: int, backtraces: Array) -> void:
	target.call(function, file, line, code, rationale, error_type, backtraces)
"""

## Set by blazium_games.gd before the node enters the tree.
var game_uid := ""
var build_id := ""
var api := ""
var envelope := {}
var engine_version := ""
## func(category: String) -> bool, and func() -> bool for an answer the player really gave.
var allowed: Callable
var answered: Callable
var watch_exits := true

var _logger: Object
var _lock := Mutex.new()
var _places := {}
var _seen := {}
## Every error since the start, for the play session.
var total := 0
var _scene := ""
var _batches: Array = []
var _http: HTTPRequest
var _run := Queue.new_id()
var _run_open := false
var _wait := SEND_SEC
var _retry := RETRY_SEC
var _beat := 0
var _text := false

func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_load_batches()
	refresh_consent()
	if ClassDB.class_exists("Logger") and OS.has_method("add_logger"):
		var script := GDScript.new()
		script.source_code = LOGGER_SOURCE
		if script.reload() == OK:
			_logger = script.new()
			_logger.set("target", _on_error)
			OS.call("add_logger", _logger)
	if watch_exits:
		_check_old_runs()
	_open_run()
	if not _batches.is_empty():
		_wait = 2.0

func _notification(what: int) -> void:
	match what:
		NOTIFICATION_APPLICATION_PAUSED:
			# A phone ends paused apps without a word. That is not a failure.
			_save_batches()
			_close_run()
		NOTIFICATION_APPLICATION_RESUMED:
			_open_run()
		NOTIFICATION_EXIT_TREE:
			_stop()

func _stop() -> void:
	if _logger != null:
		OS.call("remove_logger", _logger)
		_logger = null
	_save_batches()
	_close_run()

func _process(delta: float) -> void:
	# Real time, because a slowed or paused game still runs.
	if Time.get_ticks_msec() - _beat >= int(HEARTBEAT_SEC * 1000.0):
		_open_run()
	_wait -= delta
	if _wait <= 0.0:
		_wait = SEND_SEC
		send()

## Called by the engine from any thread, so it only counts.
func _on_error(function: String, file: String, line: int, code: String, rationale: String, error_type: int, backtraces: Array) -> void:
	# 1 is a warning and 3 a shader error, in Logger.ErrorType.
	if error_type == 1 or error_type == 3:
		return
	var stack: Array = []
	for trace in backtraces:
		for i in mini(trace.get_frame_count(), MAX_FRAMES - stack.size()):
			stack.append({"file": trace.get_frame_file(i), "line": trace.get_frame_line(i), "function": trace.get_frame_function(i), "language": trace.get_language_name()})
	if error_type == 2 and stack.is_empty():
		stack.append({"file": file, "line": line, "function": function})
	# An error inside the engine, with no script of the game involved.
	if stack.is_empty() or not str(stack[0]["file"]).begins_with("res://"):
		return
	count_error("SCRIPT_ERROR" if error_type == 2 else "ERROR", stack, rationale if rationale != "" else code)

## Adds one error. stack holds {file, line, function} with the newest call first.
func count_error(type: String, stack: Array, message: String = "") -> void:
	var top: Dictionary = stack[0]
	var key := "%s|%s|%s|%s" % [type, top.get("file", ""), top.get("line", 0), top.get("function", "")]
	_lock.lock()
	total += 1
	if _places.has(key):
		_places[key]["count"] = mini(int(_places[key]["count"]) + 1, 1000000)
		_places[key]["time"] = int(Time.get_unix_time_from_system())
		if _text:
			_places[key]["message"] = message.left(500)
	elif _places.size() < MAX_PLACES and (_seen.has(key) or _seen.size() < MAX_SEEN):
		_places[key] = {
			"type": type, "file": top.get("file", ""), "line": top.get("line", 0), "function": top.get("function", ""),
			"stack": stack, "scene": _scene, "count": 1, "first_in_run": not _seen.has(key),
			"time": int(Time.get_unix_time_from_system()),
		}
		if _text:
			_places[key]["message"] = message.left(500)
		_seen[key] = true
	_lock.unlock()

func _may(category: String) -> bool:
	return allowed.is_valid() and bool(allowed.call(category))

## Moves the counted errors into a batch. A batch keeps its id until the service answered.
func _take_batch() -> void:
	_lock.lock()
	var entries: Array = _places.values()
	_places = {}
	_lock.unlock()
	if entries.is_empty() or not _may("errors"):
		return
	_add_batch(entries, build_id, "errors")

func _add_batch(entries: Array, build: String, category: String) -> void:
	var batch := envelope.duplicate()
	batch.merge({"id": Queue.new_id(), "engine_version": engine_version, "errors": entries}, true)
	_batches.append({"category": category, "build_id": build, "game_uid": game_uid, "saved": int(Time.get_unix_time_from_system()), "body": batch})
	while _batches.size() > MAX_BATCHES:
		_batches.pop_front()

func _load_batches() -> void:
	if not FileAccess.file_exists(STORE):
		return
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(STORE))
	if typeof(parsed) == TYPE_ARRAY:
		var oldest := int(Time.get_unix_time_from_system()) - MAX_AGE
		for row in parsed:
			if typeof(row) == TYPE_DICTIONARY and str(row.get("game_uid", "")) == game_uid and int(row.get("saved", 0)) > oldest \
					and typeof(row.get("body")) == TYPE_DICTIONARY and Queue.valid_build_id(row.get("build_id")) and _batches.size() < MAX_BATCHES:
				_batches.append(row)

func _save_batches() -> void:
	_take_batch()
	_write_batches()

func _write_batches() -> void:
	if _batches.is_empty():
		if FileAccess.file_exists(STORE):
			DirAccess.remove_absolute(STORE)
		return
	var file := FileAccess.open(STORE, FileAccess.WRITE)
	if file != null:
		file.store_string(JSON.stringify(_batches))

## Deletes what earlier runs left on the device. Also works when reports are off now.
static func delete_files() -> void:
	if FileAccess.file_exists(STORE):
		DirAccess.remove_absolute(STORE)
	if DirAccess.dir_exists_absolute(RUNS):
		for name in DirAccess.get_files_at(RUNS):
			DirAccess.remove_absolute(RUNS + "/" + name)

## Reads the player's choice again. What waits in a category without consent is deleted. The text of an
## error is kept only from here on, so a yes never covers a text from before it.
func refresh_consent() -> void:
	_text = _may("errors") and answered.is_valid() and bool(answered.call())
	if not _may("errors"):
		_lock.lock()
		_places = {}
		_lock.unlock()
	var kept: Array = _batches.filter(func(row: Dictionary) -> bool: return _may(str(row.get("category", "errors"))))
	if kept.size() == _batches.size():
		_open_run()
		return
	_batches = kept
	if is_instance_valid(_http):
		_http.cancel_request()
		_http.queue_free()
	_http = null
	_write_batches()
	_open_run() # removes the marker when "crashes" was refused

## Sends the oldest batch. The next one follows after its answer.
func send() -> void:
	var tree := get_tree()
	if tree != null and tree.current_scene != null:
		_scene = tree.current_scene.scene_file_path
	_take_batch()
	refresh_consent()
	if _batches.is_empty() or is_instance_valid(_http):
		return
	_write_batches()
	var row: Dictionary = _batches[0]
	var http := HTTPRequest.new()
	_http = http
	http.timeout = 15.0
	http.max_redirects = 0
	http.body_size_limit = 65536
	add_child(http)
	http.request_completed.connect(func(result: int, code: int, _headers: PackedStringArray, _raw: PackedByteArray) -> void:
		http.queue_free()
		if _http == http:
			_http = null
			_finish(row, code if result == HTTPRequest.RESULT_SUCCESS else 0)
	)
	var headers := PackedStringArray(["Content-Type: application/json", "X-App-Id: " + game_uid, "X-Build-Id: " + str(row["build_id"])])
	if http.request(api + "/public/errors", headers, HTTPClient.METHOD_POST, JSON.stringify(row["body"])) != OK:
		http.queue_free()
		_http = null
		_finish(row, 0)

func _finish(row: Dictionary, code: int) -> void:
	if code == 0 or code == 429 or code >= 500:
		_wait = _retry * randf_range(0.8, 1.2)
		_retry = minf(_retry * 2.0, RETRY_MAX_SEC)
		return
	# 202, or an answer that will not change.
	_batches.erase(row)
	_write_batches()
	_retry = RETRY_SEC
	if not _batches.is_empty():
		_wait = 1.0

# ---- Runs that ended without a clean exit ----

func _open_run() -> void:
	_beat = Time.get_ticks_msec()
	if not watch_exits or not _may("crashes"):
		_close_run()
		return
	var tree := get_tree() if is_inside_tree() else null
	if tree != null and tree.current_scene != null:
		_scene = tree.current_scene.scene_file_path
	DirAccess.make_dir_recursive_absolute(RUNS)
	var file := FileAccess.open(RUNS + "/" + _run + ".json", FileAccess.WRITE)
	if file != null:
		file.store_string(JSON.stringify({"game_uid": game_uid, "build_id": build_id, "scene": _scene, "seen": int(Time.get_unix_time_from_system())}))
		_run_open = true

func _close_run() -> void:
	if _run_open:
		DirAccess.remove_absolute(RUNS + "/" + _run + ".json")
	_run_open = false

## A marker that is left over and no longer renewed is a run that crashed, was ended from outside or
## lost power. A marker that is still fresh can be a second window of the game, so it is read again.
func _check_old_runs() -> void:
	var now := int(Time.get_unix_time_from_system())
	var again := false
	var found: Array = []
	if not DirAccess.dir_exists_absolute(RUNS):
		return
	for name in DirAccess.get_files_at(RUNS):
		var path := RUNS + "/" + name
		if name == _run + ".json":
			continue
		var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(path))
		var run: Dictionary = parsed if typeof(parsed) == TYPE_DICTIONARY else {}
		var seen := int(run.get("seen", 0))
		if seen <= now and now - seen < RUN_GONE_SEC:
			again = true
			continue
		DirAccess.remove_absolute(path)
		if now - seen < MAX_AGE and seen <= now and str(run.get("game_uid", "")) == game_uid and Queue.valid_build_id(run.get("build_id")):
			found.append(run)
	if _may("crashes"):
		for run in found.slice(0, MAX_BATCHES):
			_add_batch([{
				"type": "UNCLEAN_EXIT", "function": "(no clean exit)", "scene": str(run.get("scene", "")),
				"count": 1, "first_in_run": true, "time": int(run["seen"]),
			}], str(run["build_id"]), "crashes")
	if not found.is_empty():
		_write_batches()
		_wait = minf(_wait, 2.0)
	if again and is_inside_tree():
		get_tree().create_timer(RUN_GONE_SEC + 5.0).timeout.connect(_check_old_runs)
