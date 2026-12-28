extends SceneTree

## Run this from an imported test project with the addon installed, with its own user directory.
## The service is a stub in this process. Nothing is sent to a remote host.
## Set BLAZIUM_METRICS_OUT to a file to keep the first request for a check against the service.

const Games = preload("res://addons/blazium_games/blazium_games.gd")
const Metrics = preload("res://addons/blazium_games/blazium_metrics.gd")
const GAME := "11111111-1111-4111-8111-111111111111"
const INSTALL := "0123456789abcdef0123456789abcdef"

var failures := 0
var server := TCPServer.new()
var received: Array = []
var status := 202
var answer := "{\"ok\":true,\"rejected\":[]}"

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
					received.append({"head": text.left(split), "raw": text.substr(split + 4), "body": JSON.parse_string(text.substr(split + 4))})
					break
			await process_frame
		peer.put_data(("HTTP/1.1 %d X\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" % [status, answer.length(), answer]).to_utf8_buffer())
		await create_timer(0.05).timeout
		peer.disconnect_from_host()

func _collector(consent: Dictionary) -> Node:
	var m: Node = Metrics.new()
	m.game_uid = GAME
	m.build_id = "1.0"
	m.api = "http://127.0.0.1:%d" % server.get_local_port()
	m.envelope = {"os": "windows", "arch": "x86_64", "channel": "stable"}
	m.allowed = func(category: String) -> bool: return bool(consent.get(category, false))
	m.install_id = func() -> String: return INSTALL if bool(consent.get("usage", false)) else ""
	root.add_child(m)
	return m

func _drop(m: Node) -> void:
	root.remove_child(m)
	m.free()

func _sent(m: Node) -> void:
	var before := received.size()
	m.flush()
	for i in 200:
		await create_timer(0.02).timeout
		if received.size() > before and not is_instance_valid(m._http):
			return

func _window(request: Dictionary, metric: String) -> Dictionary:
	for window in request["body"]["windows"]:
		if window["name"] == metric:
			return window
	return {}

func _initialize() -> void:
	Metrics.delete_files()
	_check(server.listen(0, "127.0.0.1") == OK, "stub server")
	_serve()
	await process_frame
	var yes := {"performance": true}

	for pair in [[0.0, 0], [0.0009, 0], [1.0, 80], [12.0, 109], [15.0, 112], [18.0, 114], [21.0, 116], [2.0e12, 401]]:
		_check(Metrics.bucket_of(pair[0]) == pair[1], "bucket of %s" % pair[0])

	for i in range(1, 401):
		var bound := pow(2.0, (i - 80) / 8.0)
		_check(Metrics.bucket_of(bound) == i and Metrics.bucket_of(bound * 1.0001) == i + 1, "bound of bucket %d" % i)

	# One value of each kind, summed up, with the attributes of the game and of the value.
	var m := _collector(yes)
	_check(m.set_shared({"difficulty": "hard", "level": 1}), "shared attributes")
	for i in 3:
		m.add("shots", "counter", 2.0, "count", {"level": 7})
	m.add("enemies", "gauge", -4.0, "count", {})
	m.add("enemies", "gauge", 10.5, "count", {})
	for value in [12.0, 15.0, 18.0, 21.0]:
		m.add("load_time", "distribution", value, "ms", {})
	status = 503
	await _sent(m)
	_check(received.size() == 1 and received[0]["head"].begins_with("POST /public/metrics "), "one request")
	_check(received[0]["head"].contains("X-App-Id: " + GAME) and received[0]["head"].contains("X-Build-Id: 1.0"), "headers")
	_check(not received[0]["body"].has("install_id") and received[0]["body"]["os"] == "windows", "envelope without an install id")
	_check(received[0]["body"]["windows"].size() == 3, "one window for each metric")
	var shots := _window(received[0], "shots")
	_check(shots["type"] == "counter" and shots["count"] == 3 and shots["sum"] == 6 and shots["min"] == 2 and shots["max"] == 2, "counter")
	_check(shots["attributes"] == {"difficulty": "hard", "level": 7.0}, "the attribute of the value wins")
	var enemies := _window(received[0], "enemies")
	_check(enemies["count"] == 2 and enemies["sum"] == 6.5 and enemies["min"] == -4 and enemies["max"] == 10.5, "gauge")
	var load_time := _window(received[0], "load_time")
	_check(load_time["unit"] == "ms" and load_time["sum"] == 66 and load_time["buckets"].size() == 4, "distribution")
	_check(shots["id"] != enemies["id"] and shots["session_id"] == enemies["session_id"], "ids")
	_drop(m)
	var out := OS.get_environment("BLAZIUM_METRICS_OUT")

	# What was not accepted outlives the run, with the same ids and whole numbers.
	m = _collector(yes)
	status = 202
	await _sent(m)
	_check(received.size() == 2 and _window(received[1], "shots")["id"] == shots["id"], "same id after a restart")
	_check(received[1]["raw"].contains("\"count\":3,") and not received[1]["raw"].contains(".0,1.0]"), "whole numbers stay whole after a restart")
	_check(not FileAccess.file_exists(Metrics.STORE) and m._waiting.is_empty(), "accepted windows are forgotten")
	if out != "":
		FileAccess.open(out, FileAccess.WRITE).store_string(received[1]["raw"])

	# Wrong values are refused here, not by the service. The Output panel names each reason once.
	for bad in [["Shots", "counter", 1.0, "count", {}], ["a", "counter", 1.0, "", {}], ["a", "counter", -1.0, "count", {}], ["a", "distribution", -1.0, "ms", {}],
			["a", "gauge", NAN, "count", {}], ["a", "gauge", INF, "count", {}], ["a", "gauge", 1.0, "count", {"Bad Key": 1}], ["a", "gauge", 1.0, "count", {"k": []}]]:
		_check(not m.add(bad[0], bad[1], bad[2], bad[3], bad[4]), "refused: %s" % str(bad))
	_check(m.add("a", "gauge", 1.0, "count", {}) and not m.add("a", "counter", 1.0, "count", {}) and not m.add("a", "gauge", 1.0, "ms", {}), "a metric keeps its type and unit")
	var many := {}
	for i in 9:
		many["k%d" % i] = i
	_check(not m.add("b", "gauge", 1.0, "count", many), "too many attributes")
	for i in 250:
		m.add("c", "gauge", 1.0, "count", {"player": i})
	_check(m._open.size() == Metrics.MAX_SERIES, "a limit for different attribute values")

	# A final refusal is not repeated.
	status = 400
	await _sent(m)
	_check(m._waiting.is_empty(), "refused windows are dropped")

	# With usage consent the service can count devices.
	yes["usage"] = true
	status = 202
	m.add("a", "gauge", 1.0, "count", {})
	await _sent(m)
	_check(received[received.size() - 1]["body"]["install_id"] == INSTALL, "install id with usage consent")

	# More than one batch.
	for i in 3:
		for n in 150:
			m.add("c", "gauge", 1.0, "count", {"n": n})
		m._close_windows()
	await _sent(m)
	_check(received[received.size() - 1]["body"]["windows"].size() == Metrics.MAX_BATCH and m._waiting.size() == 250, "at most 200 windows in one batch")

	# Consent withdrawn while something waits.
	m._write()
	yes["performance"] = false
	m.refresh_consent()
	_check(m._waiting.is_empty() and not FileAccess.file_exists(Metrics.STORE), "withdrawn consent deletes everything")
	var before := received.size()
	_check(not m.add("a", "gauge", 1.0, "count", {}), "no consent, no value")
	m.flush()
	await create_timer(0.2).timeout
	_check(received.size() == before, "no consent, no request")
	_drop(m)

	# A school project or a child: stop for this run.
	yes["performance"] = true
	m = _collector(yes)
	status = 403
	m.add("a", "gauge", 1.0, "count", {})
	await _sent(m)
	_check(not m.add("a", "gauge", 1.0, "count", {}) and not FileAccess.file_exists(Metrics.STORE), "403 stops the metrics")
	_drop(m)

	# The calls of the plugin node.
	status = 202
	var games: Node = Games.new()
	games.game_uid = GAME
	games.auto_refresh_config = false
	games.require_analytics_consent = true
	root.add_child(games)
	games._metrics.api = "http://127.0.0.1:%d" % server.get_local_port()
	games._analytics.reset_consent_file()
	_check(not games.count("jumps"), "nothing before the player answered")
	games.set_consent({"performance": true})
	_check(games.set_metric_attributes({"difficulty": "easy"}) and games.count("jumps") and games.gauge("lives", 3) and games.distribution("aim", 0.4, "seconds"), "the three calls")
	before = received.size()
	games.flush_metrics()
	for i in 100:
		await create_timer(0.02).timeout
		if received.size() > before:
			break
	_check(received.size() > before and received[received.size() - 1]["body"]["windows"].size() == 3 and not received[received.size() - 1]["body"].has("install_id"), "sent by the plugin node")
	# The consent window names what is sent. A new key here needs new words there.
	var sent: Dictionary = received[received.size() - 1]["body"]
	var known := ["editor", "debug_build", "editor_test", "os", "arch", "channel", "game_uid", "build_id", "windows"]
	_check(sent.keys().all(func(key): return key in known), "nothing about the computer but its system: %s" % [sent.keys()])
	_check(sent["windows"][0].keys().all(func(key): return key in ["id", "session_id", "name", "type", "unit", "scene", "attributes", "start", "end", "count", "sum", "min", "max", "buckets"]), "a window holds only the measurement: %s" % [sent["windows"][0].keys()])
	var second: Node = Games.new()
	second.game_uid = GAME
	second.auto_refresh_config = false
	root.add_child(second)
	_check(second._metrics == games._metrics, "two nodes share one collector")
	games.count("jumps")
	games.delete_my_data()
	_check(games._metrics._open.is_empty() and not games.count("jumps"), "delete_my_data ends it")
	games._analytics.reset_consent_file()
	for node in [second, games]:
		root.remove_child(node)
		node.free()

	print("metrics test: %d failures" % failures)
	quit(1 if failures > 0 else 0)
