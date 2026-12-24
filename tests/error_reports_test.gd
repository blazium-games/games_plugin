extends SceneTree

## Run this from an imported test project with the addon installed, with its own user directory.
## The service is a stub in this process. Nothing is sent to a remote host.

const Games = preload("res://addons/blazium_games/blazium_games.gd")
const Errors = preload("res://addons/blazium_games/blazium_errors.gd")
const GAME := "11111111-1111-4111-8111-111111111111"

var failures := 0
var server := TCPServer.new()
var received: Array = []
var status := 202

func _check(ok: bool, what: String) -> void:
	if not ok:
		failures += 1
		printerr("FAIL: " + what)

func _serve() -> void:
	while true:
		await process_frame
		if not server.is_connection_available():
			continue
		var peer := server.take_connection()
		var text := ""
		for i in 600:
			peer.poll()
			if peer.get_available_bytes() > 0:
				text += peer.get_utf8_string(peer.get_available_bytes())
			var split := text.find("\r\n\r\n")
			if split > 0:
				var size := 0
				for line in text.left(split).split("\r\n"):
					if line.to_lower().begins_with("content-length:"):
						size = int(line.get_slice(":", 1))
				if text.substr(split + 4).to_utf8_buffer().size() >= size:
					received.append({"head": text.left(split), "body": JSON.parse_string(text.substr(split + 4))})
					break
			await process_frame
		var answer := "{\"ok\":true}"
		peer.put_data(("HTTP/1.1 %d X\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" % [status, answer.length(), answer]).to_utf8_buffer())
		await create_timer(0.05).timeout
		peer.disconnect_from_host()

func _reporter(consent: Dictionary, set_by_player := true) -> Node:
	var e: Node = Errors.new()
	e.game_uid = GAME
	e.build_id = "1.0"
	e.api = "http://127.0.0.1:%d" % server.get_local_port()
	e.envelope = {"os": "windows"}
	e.engine_version = "4.5.0-stable"
	e.allowed = func(category: String) -> bool: return bool(consent.get(category, false))
	e.answered = func() -> bool: return set_by_player
	root.add_child(e)
	return e

func _drop(e: Node) -> void:
	root.remove_child(e)
	e.free()

func _sent(e: Node) -> void:
	var before := received.size()
	e.send()
	for i in 200:
		await create_timer(0.02).timeout
		if received.size() > before and not is_instance_valid(e._http):
			return

func _initialize() -> void:
	for name in DirAccess.get_files_at(Errors.RUNS):
		DirAccess.remove_absolute(Errors.RUNS + "/" + name)
	DirAccess.remove_absolute(Errors.STORE)
	_check(server.listen(0, "127.0.0.1") == OK, "stub server")
	_serve()
	await process_frame
	var place := [{"file": "res://player.gd", "line": 42, "function": "_process"}]
	var yes := {"errors": true, "crashes": true}

	# One place, many times, and a retry with the same id.
	var e := _reporter(yes)
	for i in 600:
		e.count_error("SCRIPT_ERROR", place, "secret text")
	status = 503
	await _sent(e)
	_check(received.size() == 1 and received[0]["head"].contains("X-App-Id: " + GAME) and received[0]["head"].contains("X-Build-Id: 1.0"), "one request with its headers")
	var entry: Dictionary = received[0]["body"]["errors"][0]
	_check(received[0]["body"]["errors"].size() == 1 and int(entry["count"]) == 600 and bool(entry["first_in_run"]), "counted once with 600")
	_check(received[0]["head"].begins_with("POST /public/errors "), "route")
	_drop(e)

	# The batch outlives the run and keeps its id.
	e = _reporter(yes)
	status = 202
	await _sent(e)
	_check(received.size() == 2 and received[1]["body"]["id"] == received[0]["body"]["id"], "same id after a restart")
	_check(not FileAccess.file_exists(Errors.STORE), "an accepted batch is forgotten")

	# A final refusal is not repeated.
	status = 400
	e.count_error("SCRIPT_ERROR", place)
	await _sent(e)
	_check(e._batches.is_empty(), "a refused batch is dropped")
	status = 202

	# Real errors of the engine, on 4.5 and newer.
	if e._logger != null:
		push_error("from a script")
		push_warning("only a warning")
		await _sent(e)
		var body: Dictionary = received[received.size() - 1]["body"]
		_check(body["errors"].size() == 1 and body["errors"][0]["type"] == "ERROR" and str(body["errors"][0]["file"]).begins_with("res://"), "push_error is counted with its script")
		_check(body["errors"][0]["message"] == "from a script", "the text is sent after a real yes")
	_check(DirAccess.get_files_at(Errors.RUNS).size() == 1, "a running game has a marker")
	_drop(e)
	_check(DirAccess.get_files_at(Errors.RUNS).is_empty(), "a clean exit leaves no marker")

	# Without an answer from the player there is no error text.
	e = _reporter(yes, false)
	e.count_error("SCRIPT_ERROR", place, "secret text")
	await _sent(e)
	_check(not received[received.size() - 1]["body"]["errors"][0].has("message"), "no text without an answer")
	_drop(e)

	# No consent: nothing is kept or sent.
	var before := received.size()
	e = _reporter({})
	e.count_error("SCRIPT_ERROR", place)
	e.send()
	await create_timer(0.2).timeout
	_drop(e)
	_check(received.size() == before and not FileAccess.file_exists(Errors.STORE) and DirAccess.get_files_at(Errors.RUNS).is_empty(), "no consent, no files and no request")

	# Consent withdrawn while something waits.
	e = _reporter(yes)
	e.count_error("SCRIPT_ERROR", place)
	e._save_batches()
	_check(FileAccess.file_exists(Errors.STORE), "waiting batch on disk")
	yes["errors"] = false
	e.refresh_consent()
	_check(not FileAccess.file_exists(Errors.STORE), "withdrawn consent deletes it")
	_drop(e)

	# A yes does not cover a text from before it.
	yes["errors"] = true
	e = _reporter(yes, false)
	e.count_error("SCRIPT_ERROR", place, "secret text")
	e.answered = func() -> bool: return true
	e.refresh_consent()
	await _sent(e)
	_check(not received[received.size() - 1]["body"]["errors"][0].has("message"), "no text from before the yes")

	# A batch from an earlier run is not sent after the player said no in between.
	e.count_error("SCRIPT_ERROR", place)
	_drop(e)
	before = received.size()
	e = _reporter({"crashes": true})
	e.send()
	await create_timer(0.2).timeout
	_drop(e)
	_check(received.size() == before and not FileAccess.file_exists(Errors.STORE), "an old batch follows the new choice")

	# A run that never closed is reported once, for its own build. A fresh marker is left alone.
	var now := int(Time.get_unix_time_from_system())
	DirAccess.make_dir_recursive_absolute(Errors.RUNS)
	for run in [["old", 300], ["live", 5]]:
		var file := FileAccess.open(Errors.RUNS + "/" + run[0] + ".json", FileAccess.WRITE)
		file.store_string(JSON.stringify({"game_uid": GAME, "build_id": "0.9", "scene": "res://harbor.tscn", "seen": now - int(run[1])}))
		file.close()
	e = _reporter(yes)
	await _sent(e)
	var last: Dictionary = received[received.size() - 1]
	_check(last["head"].contains("X-Build-Id: 0.9") and last["body"]["errors"][0]["type"] == "UNCLEAN_EXIT" and last["body"]["errors"][0]["scene"] == "res://harbor.tscn", "unclean exit with its build and scene")
	_check(FileAccess.file_exists(Errors.RUNS + "/live.json") and not FileAccess.file_exists(Errors.RUNS + "/old.json"), "a second window is not a crash")
	_drop(e)
	DirAccess.remove_absolute(Errors.RUNS + "/live.json")

	# The plugin node starts it only when asked.
	var games: Node = Games.new()
	games.game_uid = GAME
	games.analytics_test_mode = true
	root.add_child(games)
	_check(not is_instance_valid(games._errors), "off by default")
	_check(games.start_error_reports() and is_instance_valid(games._errors), "on when asked")
	games._errors.api = "http://127.0.0.1:%d" % server.get_local_port()
	root.remove_child(games)
	games.free()
	var stale := FileAccess.open(Errors.STORE, FileAccess.WRITE)
	stale.store_string("[]")
	stale.close()
	var off: Node = Games.new()
	off.game_uid = GAME
	root.add_child(off)
	off.delete_my_data()
	_check(not FileAccess.file_exists(Errors.STORE), "delete_my_data works with reports off")
	off._analytics.reset_consent_file()
	root.remove_child(off)
	off.free()

	print("error reports: %d requests, logger %s, %d failures" % [received.size(), ClassDB.class_exists("Logger"), failures])
	quit(1 if failures > 0 else 0)
