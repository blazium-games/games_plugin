extends RefCounted
## Durable analytics and launch event queue for one project.
## Player tokens, user IDs, device IDs and installation IDs are never written to disk.
## Acknowledgements refer strictly to the sent snapshot so concurrent appends are preserved.

const BYTE_LIMIT := 5 * 1024 * 1024
const BATCH_LIMIT := 256 * 1024
# The authenticated play relay adds its own envelope under a 64 KiB cap.
const WEB_BATCH_LIMIT := 48 * 1024
# Browser fetch(..., { keepalive: true }) enforces a 64 KiB body limit.
const KEEPALIVE_BATCH_LIMIT := 56 * 1024
const MAX_EVENT_BYTES := 4096
const MAX_EVENT_FIELDS := 32
const MAX_OBJECT_DEPTH := 2
const MAX_BATCH_EVENTS := 100
const AUTO_FLUSH_COUNT := 50
const MAX_AGE := 7 * 24 * 3600
const INTERVAL_MS := 30000

const LAUNCH_EVENTS := ["session_start", "boot_ok", "first_input", "session_end", "quit"]
const PROTECTED_EVENTS := ["session_start", "boot_ok", "first_input", "session_end", "quit", "purchase"]
## Marks a row of a play session the player agreed to have recorded. It is never sent.
const AGREED := "_sessions_agreed"
const FORBIDDEN_DISK_KEYS := ["device_uid", "install_id", "user_id"]

var path := ""
var pending: Array = []
var busy := false
var next_send := 0
var attempts := 0
var session := _random_hex16()
## Launch events recorded by this queue object for the current session. Rows read back from disk are
## never in here, because nobody knows which player they belong to.
var fresh := {}
## Set by the owner: a player is signed in and has agreed to analytics.
var provable := false
## Set by the owner: the player agreed to a record of this play session, in words that named it.
var agreed := false
var _jitter := RandomNumberGenerator.new()
var _bytes := 0
var _web_build := ""
var _waiting_for_web_build := false

static var _build_pattern := RegEx.create_from_string("^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}\\z")

static func _random_hex16() -> String:
	var id := Crypto.new().generate_random_bytes(16).hex_encode().to_lower()
	if id == "0".repeat(32):
		id = "1" + id.substr(1)
	return id

static func new_id(avoid: String = "") -> String:
	var id := _random_hex16()
	while id == avoid:
		id = _random_hex16()
	return id

static func valid_build_id(value: Variant) -> bool:
	return typeof(value) == TYPE_STRING and _build_pattern.search(value) != null

static func valid_hex32(value: Variant) -> bool:
	if typeof(value) != TYPE_STRING:
		return false
	var text: String = value
	return text.length() == 32 and text == text.to_lower() and text != "0".repeat(32) and text.is_valid_hex_number(false)

static func is_launch_event(name: String) -> bool:
	return name in LAUNCH_EVENTS

static func is_protected_event(row: Dictionary) -> bool:
	return str(row.get("event", "")) in PROTECTED_EVENTS

static func is_launch_only(batch: Array) -> bool:
	if batch.is_empty():
		return false
	for item in batch:
		if typeof(item) != TYPE_DICTIONARY or not is_launch_event(str(item.get("event", ""))):
			return false
	return true

static func _contains_nul(value: Variant) -> bool:
	match typeof(value):
		TYPE_STRING, TYPE_STRING_NAME:
			return str(value).to_utf8_buffer().has(0)
		TYPE_DICTIONARY:
			for k in value.keys():
				if _contains_nul(k) or _contains_nul(value[k]):
					return true
		TYPE_ARRAY:
			for item in value:
				if _contains_nul(item):
					return true
	return false

static func _has_forbidden_disk_key(value: Variant) -> bool:
	if typeof(value) == TYPE_DICTIONARY:
		for k in value.keys():
			var key := str(k).strip_edges().to_lower()
			if key in FORBIDDEN_DISK_KEYS:
				return true
			if _has_forbidden_disk_key(value[k]):
				return true
	elif typeof(value) == TYPE_ARRAY:
		for item in value:
			if _has_forbidden_disk_key(item):
				return true
	return false

static func _max_depth(value: Variant, depth: int) -> int:
	if typeof(value) == TYPE_DICTIONARY:
		var best := depth + 1
		for child in value.values():
			var d := _max_depth(child, depth + 1)
			if d > best:
				best = d
		return best
	if typeof(value) == TYPE_ARRAY:
		var best := depth + 1
		for child in value:
			var d := _max_depth(child, depth + 1)
			if d > best:
				best = d
		return best
	return depth

func _line_bytes(row: Dictionary) -> int:
	return JSON.stringify(row).to_utf8_buffer().size() + 1

func _integer(value: Variant, minimum: int, maximum: int) -> bool:
	return typeof(value) in [TYPE_INT, TYPE_FLOAT] and value >= minimum and value <= maximum and value == int(value)

func _eligible(row: Dictionary, now: int) -> bool:
	if not _integer(row.get("client_time"), now - MAX_AGE, now + 300):
		return false
	var ev_id: Variant = row.get("event_id")
	var sess_id: Variant = row.get("session_id")
	if not valid_hex32(ev_id) or not valid_hex32(sess_id) or str(ev_id) == str(sess_id):
		return false
	var build: Variant = row.get("build_id")
	if not valid_build_id(build):
		return false
	if typeof(row.get("anonymous")) != TYPE_BOOL or typeof(row.get("event")) != TYPE_STRING:
		return false
	var kind: String = str(row["event"]).strip_edges()
	if kind == "" or kind.length() > 128 or kind == "crash":
		return false
	if _has_forbidden_disk_key(row) or _contains_nul(row):
		return false
	if row.has(AGREED) and typeof(row[AGREED]) != TYPE_BOOL:
		return false
	var fields := row.size() - int(row.has(AGREED))
	# Launch rows keep the strict six-or-seven field shape so a damaged queue
	# never forwards unexpected fields from disk.
	if kind in LAUNCH_EVENTS:
		match kind:
			"session_start", "quit":
				return fields == 6
			"session_end":
				# A run that did not end by itself says so.
				return fields - int(row.get("ending") == "recovered") == 7 and _integer(row.get("seconds"), 0, 86400)
			"boot_ok", "first_input":
				return fields == 7 and _integer(row.get("ms"), 0, 600000)
		return false
	if fields > MAX_EVENT_FIELDS:
		return false
	if _max_depth(row, 0) > MAX_OBJECT_DEPTH:
		return false
	if row.has("properties") and typeof(row["properties"]) != TYPE_DICTIONARY:
		return false
	if _line_bytes(row) - 1 > MAX_EVENT_BYTES:
		return false
	return true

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

func _evict_to_budget(combined: Array, now: int) -> Array:
	var kept: Array = []
	var sizes := PackedInt32Array()
	var total := 0
	for row in combined:
		if typeof(row) != TYPE_DICTIONARY or not _eligible(row, now):
			continue
		var sz := _line_bytes(row)
		kept.append(row)
		sizes.append(sz)
		total += sz
	if total <= BYTE_LIMIT:
		return kept
	# Drop free/ordinary events oldest-first before dropping sessions and purchases.
	var drop_mark: Dictionary = {}
	for i in kept.size():
		if total <= BYTE_LIMIT:
			break
		if not is_protected_event(kept[i]):
			drop_mark[i] = true
			total -= sizes[i]
	if total > BYTE_LIMIT:
		for i in kept.size():
			if total <= BYTE_LIMIT:
				break
			if not drop_mark.has(i):
				drop_mark[i] = true
				total -= sizes[i]
	if drop_mark.is_empty():
		return kept
	var trimmed: Array = []
	for i in kept.size():
		if not drop_mark.has(i):
			trimmed.append(kept[i])
	return trimmed

func append(rows: Array, web: bool = false) -> bool:
	if path == "" or rows.is_empty():
		return false
	var now := int(Time.get_unix_time_from_system())
	var prepared: Array = []
	var added_bytes := 0
	for item in rows:
		if typeof(item) != TYPE_DICTIONARY:
			return false
		var row: Dictionary = item.duplicate(true)
		var row_session := str(row.get("session_id", ""))
		if not valid_hex32(row_session):
			row_session = session
		row["session_id"] = row_session
		if not valid_hex32(row.get("event_id", "")) or str(row.get("event_id", "")) == row_session:
			row["event_id"] = new_id(row_session)
		if not row.has("client_time"):
			row["client_time"] = now
		if agreed and not row.has(AGREED):
			row[AGREED] = true
		if not _eligible(row, now):
			return false
		added_bytes += _line_bytes(row)
		prepared.append(row)
	var total := _bytes + added_bytes
	var needs_rewrite := total > BYTE_LIMIT
	if not needs_rewrite and not pending.is_empty() and not _eligible(pending[0], now):
		needs_rewrite = true
	for row in prepared:
		if provable and row["session_id"] == session and not row["anonymous"] and is_launch_event(str(row["event"])):
			fresh[row["event_id"]] = true
	if needs_rewrite:
		var combined: Array = pending.duplicate()
		combined.append_array(prepared)
		var trimmed := _evict_to_budget(combined, now)
		if trimmed.is_empty():
			return false
		if not _replace(trimmed):
			return false
		if web:
			_note_web_build(str(prepared[0]["build_id"]))
		return true
	var file := FileAccess.open(path, FileAccess.READ_WRITE if FileAccess.file_exists(path) else FileAccess.WRITE)
	if file == null:
		return false
	file.seek_end()
	for row in prepared:
		file.store_line(JSON.stringify(row))
	file.flush()
	var status := file.get_error()
	file.close()
	if status != OK:
		path = ""
		return false
	_bytes = total
	if web:
		_note_web_build(str(prepared[0]["build_id"]))
	pending.append_array(prepared)
	return true

func _note_web_build(active: String) -> void:
	if _web_build != active and not pending.is_empty():
		attempts = 0
		next_send = 0
	_web_build = active
	_waiting_for_web_build = false

func ready() -> bool:
	return not busy and not pending.is_empty() and (Time.get_ticks_msec() >= next_send or (not _waiting_for_web_build and attempts == 0 and pending.size() >= AUTO_FLUSH_COUNT))

func has_fresh() -> bool:
	return pending.any(func(row): return fresh.has(row["event_id"]))

func snapshot(device: String, web: bool = false, envelope_extra: Dictionary = {}, max_bytes: int = 0, fresh_only: bool = false, sessions_agreed: bool = false) -> Dictionary:
	if busy or pending.is_empty():
		return {}
	var now := int(Time.get_unix_time_from_system())
	if not _eligible(pending[0], now):
		if not _replace(pending.filter(func(row): return _eligible(row, now))) or pending.is_empty():
			return {}
	var rows := pending.filter(func(row): return fresh.has(row["event_id"])) if fresh_only else pending
	if rows.is_empty():
		return {}
	# The play host accepts only its pinned release. Preserve older Web
	# launches under their original build until it is played again or expires.
	var build := _web_build if web and _web_build != "" else str(rows[0]["build_id"])
	var limit := max_bytes if max_bytes > 0 else (WEB_BATCH_LIMIT if web else BATCH_LIMIT)
	var envelope := _envelope(envelope_extra)
	var size := JSON.stringify(envelope).to_utf8_buffer().size()
	var batch: Array = []
	var want_launch := -1
	var batch_agreed := false
	for item in rows:
		if batch.size() >= MAX_BATCH_EVENTS:
			break
		if str(item["build_id"]) != build:
			if web:
				continue
			break
		if web:
			var item_is_launch := 1 if is_launch_event(str(item["event"])) else 0
			if want_launch == -1:
				want_launch = item_is_launch
			elif item_is_launch != want_launch:
				continue
		# One request says for all its events whether the player agreed to the record.
		var row_agreed: bool = sessions_agreed and item.get(AGREED) == true
		if batch.is_empty():
			batch_agreed = row_agreed
		elif row_agreed != batch_agreed:
			break
		var copy: Dictionary = item.duplicate(true)
		copy.erase(AGREED)
		if web:
			copy["anonymous"] = true
		elif device != "":
			# The service keeps only a hash of either one, and a different hash for anonymous rows.
			copy["install_id" if bool(copy.get("anonymous", true)) else "device_uid"] = device
		var row_bytes := JSON.stringify(copy).to_utf8_buffer().size() + (1 if not batch.is_empty() else 0)
		if size + row_bytes > limit:
			break
		size += row_bytes
		batch.append(copy)
	if batch.is_empty():
		if web:
			_waiting_for_web_build = true
			next_send = Time.get_ticks_msec() + INTERVAL_MS
		return {}
	busy = true
	envelope["events"] = batch
	if batch_agreed:
		envelope["sessions_agreed"] = true
	return envelope

func _envelope(extra: Dictionary) -> Dictionary:
	# The service corrects the event times when this clock is wrong. A retry gets a new value.
	var envelope := {"sent_at": int(Time.get_unix_time_from_system()), "partial": true, "events": []}
	for k in extra.keys():
		if not k in ["sent_at", "partial", "events"]:
			envelope[k] = extra[k]
	return envelope

## Adds the sign of life of a play session to the last waiting events, or sends it alone. It is made
## when it is sent and never waits on the disk. Returns false when older events have to go first.
func add_alive(envelope: Dictionary, alive: Dictionary, build: String, extra: Dictionary) -> bool:
	if envelope.is_empty():
		if busy or not pending.is_empty():
			return false
		busy = true
		envelope.merge(_envelope(extra))
		envelope["sessions_agreed"] = true
	else:
		var rows: Array = envelope["events"]
		if envelope.get("sessions_agreed") != true or rows.size() != pending.size() or rows.size() >= MAX_BATCH_EVENTS or str(rows[0]["build_id"]) != build:
			return false
	envelope["events"].append(alive)
	return true

static func bridge_request(batch: Array) -> Dictionary:
	return {"launch_batch": true, "events": batch, "build_id": batch[0]["build_id"], "partial": true}

func retry(retry_after_sec: float = 0.0) -> void:
	busy = false
	var wait_ms := 1000 << mini(attempts, 8)
	attempts = mini(attempts + 1, 8)
	var delay_ms := wait_ms + _jitter.randi_range(0, wait_ms / 2)
	if retry_after_sec > 0.0:
		delay_ms = maxi(delay_ms, int(clampf(retry_after_sec, 0.0, 3600.0) * 1000.0))
	next_send = Time.get_ticks_msec() + delay_ms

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
		if row.has("event_id"): # A sign of life has none.
			sent[row["event_id"]] = true
			fresh.erase(row["event_id"])
	if not sent.is_empty() and not _replace(pending.filter(func(row): return not sent.has(row["event_id"]))):
		return false
	busy = false
	attempts = 0
	next_send = 0 if not pending.is_empty() else Time.get_ticks_msec() + INTERVAL_MS
	return true
