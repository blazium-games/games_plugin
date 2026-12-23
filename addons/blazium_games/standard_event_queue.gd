extends RefCounted
## Durable launch events for one project. Player tokens, user IDs and installation
## IDs are never written here. Acknowledgements refer only to the sent snapshot.

const BYTE_LIMIT := 5 * 1024 * 1024
const BATCH_LIMIT := 256 * 1024
# The authenticated play relay adds its own envelope under a 64 KiB cap.
const WEB_BATCH_LIMIT := 48 * 1024
const MAX_AGE := 7 * 24 * 3600
const INTERVAL_MS := 30000

var path := ""
var pending: Array = []
var busy := false
var next_send := 0
var attempts := 0
var session := Crypto.new().generate_random_bytes(16).hex_encode()
var _jitter := RandomNumberGenerator.new()
var _bytes := 0
var _web_build := ""
var _waiting_for_web_build := false

static var _build_pattern := RegEx.create_from_string("^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}\\z")

static func valid_build_id(value: Variant) -> bool:
	return typeof(value) == TYPE_STRING and _build_pattern.search(value) != null

func _line_bytes(row: Dictionary) -> int:
	return JSON.stringify(row).to_utf8_buffer().size() + 1

func _integer(value: Variant, minimum: int, maximum: int) -> bool:
	return typeof(value) in [TYPE_INT, TYPE_FLOAT] and value >= minimum and value <= maximum and value == int(value)

func _eligible(row: Dictionary, now: int) -> bool:
	if not _integer(row.get("client_time"), now - MAX_AGE, now + 300):
		return false
	for key in ["event_id", "session_id"]:
		var value: Variant = row.get(key)
		if typeof(value) != TYPE_STRING or value.length() != 32 or not value.is_valid_hex_number(false):
			return false
	var build: Variant = row.get("build_id")
	if not valid_build_id(build):
		return false
	if typeof(row.get("anonymous")) != TYPE_BOOL or typeof(row.get("event")) != TYPE_STRING:
		return false
	# Only send the six standard fields and the duration, when applicable.
	# A damaged queue must not forward other fields from disk.
	match row["event"]:
		"session_start", "quit":
			return row.size() == 6
		"session_end":
			return row.size() == 7 and _integer(row.get("seconds"), 0, 86400)
		"boot_ok", "first_input":
			return row.size() == 7 and _integer(row.get("ms"), 0, 600000)
	return false

func open_queue(game_uid: String) -> bool:
	var target := "user://blazium_launch_%s.jsonl" % game_uid.sha256_text()
	if path == target:
		return true
	pending.clear()
	_web_build = ""
	_waiting_for_web_build = false
	_bytes = 0
	busy = false
	attempts = 0
	next_send = Time.get_ticks_msec() + INTERVAL_MS
	path = target
	if not FileAccess.file_exists(path):
		return true
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		path = ""
		return false
	if file.get_length() > BYTE_LIMIT:
		file.seek(file.get_length() - BYTE_LIMIT - 1)
		file.get_line()
	var now := int(Time.get_unix_time_from_system())
	while file.get_position() < file.get_length():
		var parser := JSON.new()
		if parser.parse(file.get_line()) == OK and typeof(parser.data) == TYPE_DICTIONARY and _eligible(parser.data, now):
			pending.append(parser.data)
			_bytes += _line_bytes(parser.data)
	file.close()
	if not pending.is_empty():
		next_send = 0
	return _replace(pending)

func _replace(rows: Array) -> bool:
	var next := path + ".new"
	var file := FileAccess.open(next, FileAccess.WRITE)
	if file == null:
		return false
	var total := 0
	for row in rows:
		file.store_line(JSON.stringify(row))
		total += _line_bytes(row)
	file.flush()
	var status := file.get_error()
	file.close()
	if status != OK or DirAccess.rename_absolute(next, path) != OK:
		DirAccess.remove_absolute(next)
		return false
	pending = rows
	_bytes = total
	return true

func append(rows: Array, web: bool = false) -> bool:
	var now := int(Time.get_unix_time_from_system())
	var total := _bytes
	for row in rows:
		row["event_id"] = Crypto.new().generate_random_bytes(16).hex_encode()
		row["session_id"] = session
		row["client_time"] = now
		total += _line_bytes(row)
	var offset := 0
	while offset < pending.size() and (total > BYTE_LIMIT or not _eligible(pending[offset], now)):
		total -= _line_bytes(pending[offset])
		offset += 1
	if total > BYTE_LIMIT:
		return false
	if offset:
		return _replace(pending.slice(offset) + rows)
	var file := FileAccess.open(path, FileAccess.READ_WRITE if FileAccess.file_exists(path) else FileAccess.WRITE)
	if file == null:
		return false
	file.seek_end()
	for row in rows:
		file.store_line(JSON.stringify(row))
	file.flush()
	var status := file.get_error()
	file.close()
	if status != OK:
		path = ""
		return false
	_bytes = total
	if web and not rows.is_empty():
		var active := str(rows[0]["build_id"])
		if _web_build != active and not pending.is_empty():
			attempts = 0
			next_send = 0
		_web_build = active
		_waiting_for_web_build = false
	pending.append_array(rows)
	return true

func ready() -> bool:
	return not busy and not pending.is_empty() and (Time.get_ticks_msec() >= next_send or (not _waiting_for_web_build and attempts == 0 and pending.size() >= 50))

func snapshot(device: String, web: bool = false) -> Dictionary:
	if busy or pending.is_empty():
		return {}
	var now := int(Time.get_unix_time_from_system())
	if not _eligible(pending[0], now):
		if not _replace(pending.filter(func(row): return _eligible(row, now))) or pending.is_empty():
			return {}
	# The play host accepts only its pinned release. Preserve older Web
	# launches under their original build until it is played again or expires.
	var build := _web_build if web and _web_build != "" else str(pending[0]["build_id"])
	var batch: Array = []
	var size := 26
	for item in pending:
		if batch.size() >= 100:
			break
		if str(item["build_id"]) != build:
			if web:
				continue
			break
		var copy: Dictionary = item.duplicate()
		if web:
			copy["anonymous"] = true
		elif not bool(copy.get("anonymous", true)) and device != "":
			copy["device_uid"] = device
		var row_bytes := _line_bytes(copy)
		if size + row_bytes > (WEB_BATCH_LIMIT if web else BATCH_LIMIT):
			break
		size += row_bytes
		batch.append(copy)
	if batch.is_empty():
		if web:
			_waiting_for_web_build = true
			next_send = Time.get_ticks_msec() + INTERVAL_MS
		return {}
	busy = true
	return {"partial": true, "events": batch}

static func bridge_request(batch: Array) -> Dictionary:
	return {"launch_batch": true, "events": batch, "build_id": batch[0]["build_id"], "partial": true}

func retry() -> void:
	busy = false
	var wait_ms := 1000 << mini(attempts, 8)
	attempts = mini(attempts + 1, 8)
	next_send = Time.get_ticks_msec() + wait_ms + _jitter.randi_range(0, wait_ms / 2)

func acknowledge(batch: Array, reply: Dictionary) -> bool:
	if reply.get("ok") != true or typeof(reply.get("rejected")) != TYPE_ARRAY:
		return false
	var rejected: Array = reply["rejected"]
	if typeof(reply.get("count")) not in [TYPE_FLOAT, TYPE_INT] or reply["count"] != batch.size() - rejected.size():
		return false
	var indexes := {}
	for bad in rejected:
		if typeof(bad) != TYPE_DICTIONARY or typeof(bad.get("index")) not in [TYPE_FLOAT, TYPE_INT] or not bad.has("code") or not bad.has("message"):
			return false
		var index := int(bad["index"])
		if bad["index"] != index or index < 0 or index >= batch.size() or indexes.has(index):
			return false
		indexes[index] = true
	var sent := {}
	for row in batch:
		sent[row["event_id"]] = true
	if not _replace(pending.filter(func(row): return not sent.has(row["event_id"]))):
		return false
	busy = false
	attempts = 0
	next_send = 0 if not pending.is_empty() else Time.get_ticks_msec() + INTERVAL_MS
	return true
