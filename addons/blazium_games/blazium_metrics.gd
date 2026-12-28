extends Node
## Adds up the numbers a game measures and sends them as windows to POST /api/v1/public/metrics.
## blazium_games.gd adds it. Use count(), gauge() and distribution() there.
##
## Follows the "performance" consent. Without it nothing is kept, stored or sent.

const Queue := preload("res://addons/blazium_games/standard_event_queue.gd")

const STORE := "user://blazium_metrics.json"
const WINDOW_SEC := 300.0
const MAX_LENGTH := 3600
const MAX_AGE := 7 * 24 * 3600
const MAX_SERIES := 200
const MAX_WAITING := 1000
const MAX_BATCH := 200
const MAX_ATTRIBUTES := 8
const MAX_VALUE := 1e15
const MAX_SAMPLES := 1000000000
const RETRY_SEC := 30.0
const RETRY_MAX_SEC := 1800.0

## Set by blazium_games.gd before the node enters the tree.
var game_uid := ""
var build_id := ""
var api := ""
var envelope := {}
## func(category: String) -> bool, and func() -> String for the install id, "" when it is not allowed.
var allowed: Callable
var install_id: Callable

var _lock := Mutex.new()
var _open := {}
var _kinds := {}
var _shared := {}
var _warned := {}
var _scene := ""
var _run := Queue.new_id()
var _waiting: Array = []
var _http: HTTPRequest
var _window := WINDOW_SEC
var _wait := 0.0
var _retry := RETRY_SEC
var _refused := false
var _name_rule := RegEx.create_from_string("^[a-z][a-z0-9_.]{0,63}$")
var _unit_rule := RegEx.create_from_string("^[a-z0-9%/_]{1,24}$")
var _key_rule := RegEx.create_from_string("^[a-z][a-z0-9_]{0,31}$")

func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_load()
	refresh_consent()

func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_PAUSED or what == NOTIFICATION_EXIT_TREE:
		_close_windows()
		_write()

func _process(delta: float) -> void:
	var scene := get_tree().current_scene
	_scene = scene.scene_file_path.get_file().get_basename() if scene != null else ""
	_window -= delta
	_wait -= delta
	if _window <= 0.0:
		_close_windows()
		_write()
	if _wait <= 0.0 and not _waiting.is_empty():
		_send_next()

func _may() -> bool:
	return not _refused and allowed.is_valid() and bool(allowed.call("performance"))

## These attributes go with every value from now on. A value's own attribute wins.
func set_shared(attributes: Dictionary) -> bool:
	var problem := _attribute_problem(attributes)
	if problem != "":
		_warn(problem)
		return false
	_lock.lock()
	_shared = attributes.duplicate()
	_lock.unlock()
	return true

## Adds one value. Works from any thread. Returns false when the value is not counted.
func add(metric: String, type: String, value: float, unit: String, attributes: Dictionary) -> bool:
	if not _may():
		return false
	var problem := ""
	if _name_rule.search(metric) == null:
		problem = "a name starts with a letter and has only a-z, 0-9, dots and _"
	elif _unit_rule.search(unit) == null:
		problem = "a unit has 1 to 24 characters such as ms, bytes or count"
	elif is_nan(value) or absf(value) > MAX_VALUE:
		problem = "the value is not an ordinary number"
	elif type != "gauge" and value < 0.0:
		problem = "only gauge() takes a value below zero"
	else:
		problem = _attribute_problem(attributes)
	if problem != "":
		_warn("%s: %s" % [metric, problem])
		return false
	_lock.lock()
	var kind := type + " in " + unit
	var labels := _shared.duplicate()
	labels.merge(attributes, true)
	var key := JSON.stringify([metric, _scene, labels])
	if _kinds.get(metric, kind) != kind:
		problem = "is already a %s, so it cannot be a %s" % [_kinds[metric], kind]
	elif labels.size() > MAX_ATTRIBUTES:
		problem = "has more than %d attributes" % MAX_ATTRIBUTES
	elif not _open.has(key) and _open.size() >= MAX_SERIES:
		problem = "has too many different attribute values, so some are left out"
	else:
		_kinds[metric] = kind
		_add_to(key, metric, type, value, unit, labels)
	_lock.unlock()
	if problem != "":
		_warn("%s %s" % [metric, problem])
	return problem == ""

func _add_to(key: String, metric: String, type: String, value: float, unit: String, labels: Dictionary) -> void:
	if not _open.has(key):
		_open[key] = {
			"id": Queue.new_id(), "session_id": _run, "name": metric, "type": type, "unit": unit, "scene": _scene,
			"attributes": labels, "start": int(Time.get_unix_time_from_system()), "count": 0, "sum": 0.0, "min": value, "max": value, "buckets": {},
		}
	var row: Dictionary = _open[key]
	if row["count"] >= MAX_SAMPLES or absf(row["sum"] + value) > MAX_VALUE:
		return
	row["count"] += 1
	row["sum"] += value
	row["min"] = minf(row["min"], value)
	row["max"] = maxf(row["max"], value)
	if type == "distribution":
		var bucket := bucket_of(value)
		row["buckets"][bucket] = int(row["buckets"].get(bucket, 0)) + 1

## The service uses the same buckets for every game, so that windows can be added together.
static func bucket_of(value: float) -> int:
	if value <= pow(2.0, -10.0):
		return 0
	if value > pow(2.0, 40.0):
		return 401
	var i := clampi(int(ceil(8.0 * log(value) / log(2.0))) + 80, 1, 400)
	# The logarithm can round a value on a bound to the wrong side.
	if value <= pow(2.0, (i - 81) / 8.0):
		return i - 1
	return i + 1 if value > pow(2.0, (i - 80) / 8.0) else i

func _attribute_problem(attributes: Dictionary) -> String:
	for key in attributes:
		if _key_rule.search(str(key)) == null:
			return "an attribute name starts with a letter and has only a-z, 0-9 and _"
		var value: Variant = attributes[key]
		if not typeof(value) in [TYPE_BOOL, TYPE_INT, TYPE_FLOAT, TYPE_STRING, TYPE_STRING_NAME] or typeof(value) == TYPE_FLOAT and not is_finite(value):
			return "an attribute is text, a number, true or false"
	return ""

## Says each problem once, because a value can come in every frame.
func _warn(text: String) -> void:
	_lock.lock()
	var known := _warned.has(text) or _warned.size() >= 50
	_warned[text] = true
	_lock.unlock()
	if not known:
		push_warning("blazium_games metric " + text + ".")

## Turns what was added up so far into windows that wait to be sent.
func _close_windows() -> void:
	_window = WINDOW_SEC
	_lock.lock()
	var rows: Array = _open.values()
	_open = {}
	_lock.unlock()
	if not _may():
		return
	var now := int(Time.get_unix_time_from_system())
	for row in rows:
		if row["count"] < 1:
			continue
		# The clock can jump, and a computer can sleep.
		row["end"] = clampi(now, row["start"], row["start"] + MAX_LENGTH)
		var pairs: Array = []
		for bucket in row["buckets"]:
			pairs.append([bucket, row["buckets"][bucket]])
		row["buckets"] = pairs
		# Kept as text: JSON would turn the whole numbers into fractions when it is read again.
		_waiting.append({"game_uid": game_uid, "build_id": build_id, "saved": now, "window": JSON.stringify(row)})
	while _waiting.size() > MAX_WAITING:
		_waiting.pop_front()

func _load() -> void:
	if not FileAccess.file_exists(STORE):
		return
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(STORE))
	if typeof(parsed) != TYPE_ARRAY:
		return
	var oldest := int(Time.get_unix_time_from_system()) - MAX_AGE
	for row in parsed:
		if typeof(row) == TYPE_DICTIONARY and str(row.get("game_uid", "")) == game_uid and int(row.get("saved", 0)) > oldest \
				and typeof(row.get("window")) == TYPE_STRING and Queue.valid_build_id(row.get("build_id")) and _waiting.size() < MAX_WAITING:
			_waiting.append(row)

func _write() -> void:
	if _waiting.is_empty():
		delete_files()
		return
	var file := FileAccess.open(STORE, FileAccess.WRITE)
	if file != null:
		file.store_string(JSON.stringify(_waiting))

static func delete_files() -> void:
	if FileAccess.file_exists(STORE):
		DirAccess.remove_absolute(STORE)

## Reads the player's choice again. Without consent everything that waits is deleted.
func refresh_consent() -> void:
	if _may():
		return
	_lock.lock()
	_open = {}
	_lock.unlock()
	_waiting = []
	if is_instance_valid(_http):
		_http.cancel_request()
		_http.queue_free()
	_http = null
	delete_files()

## Sends what was measured until now, without waiting for the end of the window.
func flush() -> void:
	_close_windows()
	_write()
	_wait = 0.0
	_send_next()

func _send_next() -> void:
	refresh_consent()
	if _waiting.is_empty() or is_instance_valid(_http) or not is_inside_tree():
		return
	var build := str(_waiting[0]["build_id"])
	var rows: Array = _waiting.filter(func(row: Dictionary) -> bool: return str(row["build_id"]) == build).slice(0, MAX_BATCH)
	var head := envelope.duplicate()
	var install := str(install_id.call()) if install_id.is_valid() else ""
	if install != "":
		head["install_id"] = install
	head["windows"] = []
	var windows := PackedStringArray()
	for row in rows:
		windows.append(row["window"])
	var body := JSON.stringify(head).trim_suffix("[]}") + "[" + ",".join(windows) + "]}"
	var http := HTTPRequest.new()
	_http = http
	http.timeout = 15.0
	http.max_redirects = 0
	http.body_size_limit = 262144
	add_child(http)
	http.request_completed.connect(func(result: int, code: int, _headers: PackedStringArray, raw: PackedByteArray) -> void:
		http.queue_free()
		if _http == http:
			_http = null
			_finish(rows, code if result == HTTPRequest.RESULT_SUCCESS else 0, raw)
	)
	var headers := PackedStringArray(["Content-Type: application/json", "X-App-Id: " + game_uid, "X-Build-Id: " + build])
	if http.request(api + "/public/metrics", headers, HTTPClient.METHOD_POST, body) != OK:
		http.queue_free()
		_http = null
		_finish(rows, 0, PackedByteArray())

func _finish(rows: Array, code: int, raw: PackedByteArray) -> void:
	if code == 0 or code == 408 or code == 425 or code == 429 or code >= 500:
		_wait = _retry * randf_range(0.8, 1.2)
		_retry = minf(_retry * 2.0, RETRY_MAX_SEC)
		return
	if code == 403:
		# School projects and child sessions are never measured. Stop for this run.
		_refused = true
		refresh_consent()
		return
	# 202, or an answer that will not change.
	for row in rows:
		_waiting.erase(row)
	_write()
	_retry = RETRY_SEC
	_wait = 1.0
	if OS.is_debug_build():
		var parser := JSON.new()
		var parsed: Variant = parser.data if parser.parse(raw.get_string_from_utf8()) == OK else null
		if typeof(parsed) == TYPE_DICTIONARY:
			if code != 202:
				_warn("was refused with %d: %s" % [code, str(parsed.get("message", parsed.get("error", "")))])
			elif typeof(parsed.get("rejected")) == TYPE_ARRAY:
				for refused in parsed["rejected"]:
					_warn("was refused: " + str(refused.get("message", "")))
