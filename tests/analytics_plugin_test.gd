extends SceneTree

## End-to-end headless verification of BlaziumGames analytics, persistent disk queue,
## typed events, sessions, consent gating, Blazium Engine Analytics delegation,
## build manifest auto-detection, and stock Godot 4.3+ compatibility.

const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")
const Queue := preload("res://addons/blazium_games/standard_event_queue.gd")
const AnalyticsHelper := preload("res://addons/blazium_games/blazium_analytics.gd")

const GAME_UID := "22222222-2222-4222-8222-222222222222"
const TEST_BUILD := "1.3.0-test"

class LocalGames extends GamesScript:
	var api_base := "http://127.0.0.1:9"
	var mock_engine_analytics: Object = null
	var mock_web := false
	var mock_web_metas := {}
	var mock_web_host := ""
	var mock_web_bridged := false
	var mock_web_signed_in := false
	var mock_bridge_calls: Array = []
	var mock_bridge_reply := {"ok": false, "error": {"code": "AUTH_REQUIRED", "message": "Sign in to use online features", "retryable": false}}

	# These tests run in an editor build but check what a player's game sends.
	func _init() -> void:
		test_events_in_editor = false

	func _api() -> String:
		return api_base

	func _engine_analytics_singleton() -> Object:
		return mock_engine_analytics

	func _is_web_platform() -> bool:
		return mock_web or OS.get_name() == "Web"

	func _web_meta(meta_name: String) -> String:
		if mock_web:
			return str(mock_web_metas.get(meta_name, "")).strip_edges()
		return super._web_meta(meta_name)

	func _web_hostname() -> String:
		if mock_web:
			return mock_web_host.strip_edges().to_lower()
		return super._web_hostname()

	func _has_web_bridge() -> bool:
		if mock_web:
			return mock_web_bridged
		return super._has_web_bridge()

	func _is_web_signed_in() -> bool:
		if mock_web:
			return mock_web_bridged and mock_web_signed_in
		return super._is_web_signed_in()

	func _bridge_call(method: String, params: Dictionary = {}) -> Dictionary:
		if mock_web:
			mock_bridge_calls.append({"method": method, "params": params.duplicate(true)})
			return mock_bridge_reply.duplicate(true)
		return await super._bridge_call(method, params)

class MockEngineAnalytics extends RefCounted:
	var enabled := true
	var tracked: Array = []
	var consents: Array = []
	var flushes := 0
	var resets := 0

	func is_available() -> bool:
		return true

	func is_enabled() -> bool:
		return enabled

	func track(event_name: String, props: Dictionary = {}) -> void:
		tracked.append({"event": event_name, "properties": props.duplicate(true)})

	func set_consent(accepted: bool) -> void:
		consents.append(accepted)

	func flush() -> void:
		flushes += 1

	func reset_install_id() -> int:
		resets += 1
		return OK

	func get_build_id() -> String:
		return "eng-build-9"

	func get_resolved_config() -> Dictionary:
		return {"session_id": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "enabled": enabled}

var failures := 0
var _server := TCPServer.new()
var _port := 0
var _conns: Array = []

func _check(cond: bool, what: String) -> void:
	if cond:
		print("PASS: " + what)
	else:
		failures += 1
		printerr("FAIL: " + what)

func _queue_path(uid: String = GAME_UID) -> String:
	return "user://blazium_launch_%s.jsonl" % uid.sha256_text()

func _clean_user_files(uid: String = GAME_UID) -> void:
	for p in [
		GamesScript.DEVICE_FILE,
		AnalyticsHelper.CONSENT_FILE,
		AnalyticsHelper.STATE_FILE,
		_queue_path(uid),
		_queue_path(uid) + ".new",
	]:
		if FileAccess.file_exists(p):
			DirAccess.remove_absolute(p)

func _new_games(use_live_server: bool = true) -> LocalGames:
	var g := LocalGames.new()
	g.api_base = ("http://127.0.0.1:%d/api/v1" % _port) if use_live_server else "http://127.0.0.1:9/api/v1"
	g.game_uid = GAME_UID
	g.analytics_build_id = TEST_BUILD
	g.event_flush_seconds = 0.0
	g.persist_session = false
	root.add_child(g)
	return g

func _dispose(node: Node) -> void:
	if is_instance_valid(node):
		node.queue_free()
	for _i in 3:
		await process_frame

func _poll_net() -> void:
	while _server.is_connection_available():
		_conns.append({"peer": _server.take_connection(), "buf": PackedByteArray(), "req": null, "replied": false})
	for c in _conns:
		if c["replied"] or c["req"] != null:
			continue
		var peer: StreamPeerTCP = c["peer"]
		peer.poll()
		if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			continue
		var avail := peer.get_available_bytes()
		if avail <= 0:
			continue
		var got: Array = peer.get_data(avail)
		if int(got[0]) != OK:
			continue
		var buf: PackedByteArray = c["buf"]
		buf.append_array(got[1])
		c["buf"] = buf
		c["req"] = _parse_http(buf)

func _parse_http(buf: PackedByteArray):
	var text := buf.get_string_from_utf8()
	var sep := text.find("\r\n\r\n")
	if sep < 0:
		return null
	var head := text.substr(0, sep)
	var lines := head.split("\r\n")
	var first := lines[0].split(" ")
	if first.size() < 2:
		return null
	var headers := {}
	var length := 0
	for i in range(1, lines.size()):
		var colon := lines[i].find(":")
		if colon > 0:
			var k := lines[i].substr(0, colon).strip_edges().to_lower()
			var v := lines[i].substr(colon + 1).strip_edges()
			headers[k] = v
			if k == "content-length":
				length = v.to_int()
	var header_bytes := (head + "\r\n\r\n").to_utf8_buffer().size()
	if buf.size() < header_bytes + length:
		return null
	var body := buf.slice(header_bytes, header_bytes + length).get_string_from_utf8()
	return {"method": first[0], "path": first[1], "headers": headers, "body": body}

func _wait_req(path_suffix: String, timeout_ms: int = 2000) -> Variant:
	var start := Time.get_ticks_msec()
	while Time.get_ticks_msec() - start < timeout_ms:
		_poll_net()
		for c in _conns:
			if c["replied"] or c["req"] == null:
				continue
			if str(c["req"]["path"]).ends_with(path_suffix):
				return c
		await process_frame
	return null

func _reply_http(conn, status_code: int, body_json: String, extra_headers: PackedStringArray = PackedStringArray()) -> void:
	var reason := "Accepted" if status_code == 202 else ("OK" if status_code == 200 else "Error")
	var payload := body_json.to_utf8_buffer()
	var head := "HTTP/1.1 %d %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n" % [status_code, reason, payload.size()]
	for h in extra_headers:
		head += h + "\r\n"
	head += "\r\n"
	var bytes := head.to_utf8_buffer()
	bytes.append_array(payload)
	var peer: StreamPeerTCP = conn["peer"]
	peer.poll()
	peer.put_data(bytes)
	peer.disconnect_from_host()
	conn["replied"] = true

# The remote config is read without an identifier, so it needs no consent.
## The answer of the service holds the token in "data". The page of a browser game gives it out without that.
func _token_answer(ask, token: String) -> String:
	var data := {"ok": true, "token": token, "expires_in": 600}
	return JSON.stringify({"success": true, "data": data} if str(ask["req"]["path"]).contains("/private/") else data)

func _sent_without_config() -> Array:
	return _conns.filter(func(c): return not c["buf"].get_string_from_utf8().begins_with("GET /api/v1/public/config?"))

func _clear_conns() -> void:
	for c in _conns:
		var peer: StreamPeerTCP = c["peer"]
		peer.disconnect_from_host()
	_conns.clear()

func _wait_frames(n: int = 6) -> void:
	for _i in n:
		_poll_net()
		await process_frame

## A slow computer needs more frames than a fast one.
func _wait_until(done: Callable) -> void:
	for _i in 600:
		if done.call():
			return
		await _wait_frames(1)

func _init() -> void:
	call_deferred("_main")

func _main() -> void:
	var err := _server.listen(0, "127.0.0.1")
	if err != OK:
		printerr("FAIL: local HTTP test server failed to bind")
		quit(1)
		return
	_port = _server.get_local_port()
	await _test_consent_zero_files_before_choice()
	await _test_consent_four_choices_and_decline_wipe()
	_test_window_answer_is_shared()
	await _test_free_game_no_signin_level_complete()
	await _test_offline_restart_retry_and_dedup()
	await _test_partial_rejection_and_concurrent_append()
	await _test_queue_survives_account_switch()
	await _test_priority_eviction_keeps_sessions_and_purchases()
	await _test_engine_analytics_delegation()
	await _test_auto_build_id_manifest_and_settings()
	await _test_sessions_unclosed_recovery_and_pause_rollover()
	await _test_all_typed_helpers_and_utf8_sanitization()
	await _test_signed_in_retry_reuses_request_id()
	await _test_legacy_record_event_public_route()
	await _test_signed_out_and_embedded_web_launches()
	await _test_dead_network_never_stalls_frame()
	await _test_example_scene_runs_all_calls()
	_clean_user_files()
	_server.stop()
	if failures == 0:
		print("analytics plugin tests ok")
	else:
		printerr("analytics plugin tests failed: %d" % failures)
	quit(1 if failures > 0 else 0)

func _test_consent_zero_files_before_choice() -> void:
	print("-- consent gate: zero files before choice")
	_clean_user_files()
	_clear_conns()
	ProjectSettings.set_setting("blazium/analytics/require_user_consent", false)
	var g := LocalGames.new()
	g.api_base = "http://127.0.0.1:%d/api/v1" % _port
	g.game_uid = GAME_UID
	g.analytics_build_id = TEST_BUILD
	g.event_flush_seconds = 0.0
	g.persist_session = false
	g.require_analytics_consent = true
	root.add_child(g)
	_check(g.require_analytics_consent, "require_analytics_consent=true set before add_child is preserved by _ready")
	_check(g.device_uid() == "", "device_uid returns empty before consent")
	_check(g.start_session() == "", "start_session blocked before consent")
	g.level_start("forest_1")
	g.level_complete("forest_1", 100)
	g.track("custom_pre", {"a": 1})
	g.error_event("error", "boom")
	g.flush_events()
	await _wait_frames(15)
	_check(not FileAccess.file_exists(GamesScript.DEVICE_FILE), "no blazium_device.cfg before consent")
	_check(not FileAccess.file_exists(AnalyticsHelper.CONSENT_FILE), "no blazium_consent.cfg before choice")
	_check(not FileAccess.file_exists(AnalyticsHelper.STATE_FILE), "no blazium_analytics_state.cfg before consent")
	_check(not FileAccess.file_exists(_queue_path()), "no queue file before consent")
	# A connection has no text yet right after it opens, so nobody can tell what it asks for.
	await _wait_until(func() -> bool: return _conns.all(func(c: Dictionary) -> bool: return not c["buf"].is_empty()))
	_check(_sent_without_config().is_empty(), "zero HTTP traffic before consent, besides the game settings")
	# Even when require_analytics_consent is false, device_uid file must never be created without explicit consent.
	g.require_analytics_consent = false
	_check(g.device_uid() == "", "device_uid still empty without explicit usage consent")
	_check(not FileAccess.file_exists(GamesScript.DEVICE_FILE), "no blazium_device.cfg created without asking")
	await _dispose(g)

## What Blazium Engine writes down when the player answers in its window.
func _write_window_answer(answers: int, state: String, words: int, usage: String = "") -> void:
	var data := {"version": 1, "decided": true, "window_answers": answers, "window_text": {}}
	for cat in AnalyticsHelper.CONSENT_CATEGORIES:
		data[cat] = usage if cat == "usage" and usage != "" else state
		data["window_text"][cat] = words
	if answers == 0: # An older engine.
		data.erase("window_answers")
		data.erase("window_text")
	var file := FileAccess.open(AnalyticsHelper.ENGINE_CONSENT_FILE, FileAccess.WRITE)
	file.store_string(JSON.stringify(data))

func _test_window_answer_is_shared() -> void:
	print("-- one answer for the engine's window and the addon")
	_clean_user_files()
	var start := func() -> AnalyticsHelper: return AnalyticsHelper.new() # Reads the files like a new run.
	_check(not start.call().take_window_answer(), "no file, no answer")
	_write_window_answer(0, "accepted", 0)
	_check(not start.call().take_window_answer() and not start.call().is_consent_set(), "a yes in an older engine starts nothing")
	_write_window_answer(1, "accepted", 1)
	_check(not start.call().take_window_answer() and not start.call().is_consent_set(), "a yes to older words starts nothing")
	_write_window_answer(2, "accepted", 2)
	_check(start.call().take_window_answer(), "a yes to the new words counts")
	var next: AnalyticsHelper = start.call()
	_check(next.can_create_install_id() and next.has_consent("crashes", true), "it counts after a restart, for every choice")
	_check(not next.take_window_answer(), "the same answer is taken once")
	next.set_consent(false)
	next = start.call()
	_check(not next.take_window_answer() and not next.has_consent("performance", false), "a later no through the addon stays")
	_write_window_answer(3, "accepted", 2, "declined")
	_check(next.take_window_answer() and next.has_consent("performance", true) and not next.has_consent("usage", false), "a newer answer in the window counts for each choice")
	# An addon before 1.8.0 did not write down which answer was newer.
	var old := ConfigFile.new()
	old.set_value("consent", "set", true)
	old.save(AnalyticsHelper.CONSENT_FILE)
	next = start.call()
	_check(not next.take_window_answer() and not next.has_consent("usage", false), "a no saved by an older addon stays")
	_check(not start.call().take_window_answer(), "also after another restart")
	_write_window_answer(4, "accepted", 2)
	_check(start.call().take_window_answer(), "until the player answers in the window again")
	var file := FileAccess.open(AnalyticsHelper.ENGINE_CONSENT_FILE, FileAccess.WRITE)
	file.store_string("{ broken")
	file.close()
	_check(not start.call().take_window_answer(), "a broken file is no answer")
	DirAccess.remove_absolute(AnalyticsHelper.ENGINE_CONSENT_FILE)
	_clean_user_files()

func _test_consent_four_choices_and_decline_wipe() -> void:
	print("-- 4-choice consent persistence, decline wipe, reset_install_id and delete_my_data")
	_clean_user_files()
	_clear_conns()
	var g := _new_games(false)
	g.require_analytics_consent = true
	var got_signals: Array = []
	g.consent_changed.connect(func(c: Dictionary): got_signals.append(c))
	var updated := g.set_consent({"crashes": true, "errors": false, "performance": true, "usage": true})
	_check(updated["status"] == "set" and updated["crashes"] and not updated["errors"] and updated["performance"] and updated["usage"], "4-choice consent saved")
	_check(got_signals.size() == 1, "consent_changed emitted")
	var dev_id := g.device_uid()
	_check(Queue.valid_hex32(dev_id) and FileAccess.file_exists(GamesScript.DEVICE_FILE), "device_uid created only after explicit usage consent")
	g.error_event("warning", "errors declined")
	_check(g._launch.pending.is_empty(), "error_event respects errors=false choice")
	g.level_start("lvl_1")
	g.level_complete("lvl_1", 250)
	_check(g._launch.pending.size() == 2 and FileAccess.file_exists(_queue_path()), "usage events queued after usage=true")
	await _dispose(g)
	# Restart and verify choice persisted.
	var g2 := _new_games(false)
	g2.require_analytics_consent = true
	var persisted := g2.get_consent()
	_check(persisted["status"] == "set" and persisted["usage"] and not persisted["errors"] and persisted["crashes"], "consent choice survives restart")
	# Decline usage consent -> queue, device ID, and state files must all be removed immediately.
	g2.set_consent(false)
	_check(not FileAccess.file_exists(GamesScript.DEVICE_FILE), "declining deletes blazium_device.cfg")
	_check(not FileAccess.file_exists(_queue_path()), "declining deletes queue file")
	_check(not FileAccess.file_exists(AnalyticsHelper.STATE_FILE), "declining deletes local state file")
	g2.level_complete("lvl_2", 999)
	_check(not FileAccess.file_exists(_queue_path()), "declined game writes no new queue file")
	# Re-accept, create files, then test reset_install_id and delete_my_data.
	g2.set_consent(true)
	var first_id := g2.device_uid()
	g2.level_complete("lvl_3", 300)
	_check(FileAccess.file_exists(GamesScript.DEVICE_FILE) and FileAccess.file_exists(_queue_path()), "files exist before reset_install_id")
	_check(g2.reset_install_id(), "reset_install_id returns true")
	_check(not FileAccess.file_exists(GamesScript.DEVICE_FILE) and not FileAccess.file_exists(_queue_path()), "reset_install_id deletes ID and queue files")
	var second_id := g2.device_uid()
	_check(Queue.valid_hex32(second_id) and second_id != first_id, "reset_install_id rotates to a fresh ID")
	var deleted_events: Array = []
	g2.analytics_data_deleted.connect(func(res: Dictionary): deleted_events.append(res))
	g2.level_complete("lvl_4", 400)
	var del := g2.delete_my_data()
	_check(bool(del["ok"]) and bool(del["local_cleared"]) and bool(del["had_install_id"]) and deleted_events.size() == 1, "delete_my_data clears local data and emits signal")
	_check(not FileAccess.file_exists(GamesScript.DEVICE_FILE) and not FileAccess.file_exists(_queue_path()) and not g2.has_consent("usage"), "delete_my_data removes files and withdraws consent")
	await _dispose(g2)

func _test_free_game_no_signin_level_complete() -> void:
	print("-- Free game with no sign-in sends level_complete to /public/events")
	_clean_user_files()
	_clear_conns()
	var g := _new_games(true)
	g.set_consent(true)
	g.set_global_fields({"difficulty": "hard", "character": "knight"})
	g.set_player_group("cohort_a", "shop_ab", "v2")
	g.set_config_version("cfg-42")
	g.level_start("forest_1", {"world": "overworld"})
	g.level_complete("forest_1", 1250, {"world": "overworld"})
	var recorded: Array = []
	var flushed: Array = []
	g.progress_recorded.connect(func(b: Dictionary): recorded.append(b))
	g.events_flushed.connect(func(n: int): flushed.append(n))
	g.flush_events()
	var conn = await _wait_req("/public/events")
	_check(conn != null, "Free unsigned-in game posted to /public/events")
	if conn != null:
		var req: Dictionary = conn["req"]
		var hdrs: Dictionary = req["headers"]
		_check(not hdrs.has("authorization"), "no Authorization header required for /public/events")
		_check(str(hdrs.get("x-app-id", "")) == GAME_UID, "X-App-Id header matches game_uid")
		_check(str(hdrs.get("x-build-id", "")) == TEST_BUILD, "X-Build-Id header matches build")
		var payload = JSON.parse_string(str(req["body"]))
		_check(typeof(payload) == TYPE_DICTIONARY and bool(payload.get("partial", false)), "envelope sets partial=true")
		_check(absf(float(payload.get("sent_at", 0)) - Time.get_unix_time_from_system()) < 60.0, "envelope says when it is sent")
		_check(payload.has("editor") and payload.has("debug_build") and payload.has("editor_test"), "developer run markers attached")
		var evs: Array = payload.get("events", [])
		_check(evs.size() == 2 and evs[0]["event"] == "level_start" and evs[1]["event"] == "level_complete", "both level events present")
		var lc: Dictionary = evs[1]
		var props: Dictionary = lc.get("properties", {})
		_check(props.get("level") == "forest_1" and int(props.get("score", 0)) == 1250 and int(props.get("attempt", 0)) == 1, "level_complete carries level, score and attempt")
		_check(props.get("difficulty") == "hard" and props.get("world") == "overworld", "global fields and extra fields merged")
		_check(lc.get("config_version") == "cfg-42" and lc.get("test_version") == "shop_ab:v2", "config_version and test_version attached")
		_check(Queue.valid_hex32(lc.get("event_id")) and Queue.valid_hex32(lc.get("session_id")) and lc.get("event_id") != lc.get("session_id"), "stable 32-hex event_id and session_id")
		_check(bool(lc.get("anonymous", false)) and not lc.has("device_uid") and not lc.has("install_id"), "anonymous by default without an ID")
		_reply_http(conn, 202, JSON.stringify({"ok": true, "count": 2, "inserted": 2, "rejected": []}))
		await _wait_frames(10)
		_check(recorded.size() == 1 and int(recorded[0]["count"]) == 2 and flushed == [2], "202 reply emits progress_recorded and events_flushed")
		_check(g._launch.pending.is_empty(), "queue cleared after acknowledgement")
	await _dispose(g)

func _test_offline_restart_retry_and_dedup() -> void:
	print("-- offline events survive restart, respect Retry-After, reuse event_id and arrive once")
	_clean_user_files()
	_clear_conns()
	# Run 1: offline, queue custom + typed events and exit without delivery.
	var run1 := _new_games(false)
	run1.set_consent(true)
	run1.level_complete("cave_2", 900)
	run1.currency_earned("gold", 50, "reward", "chest")
	run1.purchase("USD", 499, "starter_pack", "bundle", "shop", "blazium", "txn-1")
	run1.track("boss_seen", {"boss": "hydra"})
	var expected_ids: Array = []
	for row in run1._launch.pending:
		expected_ids.append(str(row["event_id"]))
	_check(expected_ids.size() == 4, "4 offline events persisted before restart")
	await _dispose(run1)
	# Run 2: fresh instance after simulated restart, pointed at live local HTTP server.
	var run2 := _new_games(true)
	run2.flush_events()
	var attempt1 = await _wait_req("/public/events")
	_check(attempt1 != null, "restarted instance replays persisted offline batch")
	if attempt1 != null:
		var body1 = JSON.parse_string(str(attempt1["req"]["body"]))
		var ids1: Array = []
		for ev in body1["events"]:
			ids1.append(str(ev["event_id"]))
		_check(ids1 == expected_ids, "attempt 1 preserves exact persisted event_ids across restart")
		# Respond 429 with Retry-After: 2
		_reply_http(attempt1, 429, '{"error":"slow down"}', PackedStringArray(["Retry-After: 2"]))
		await _wait_until(func() -> bool: return not run2._launch.busy)
		_check(run2._launch.pending.size() == 4, "429 retains all 4 events on disk")
		_check(run2._launch.next_send >= Time.get_ticks_msec() + 1500, "Retry-After header honored in backoff")
		# Simulate Retry-After elapsing and retry.
		run2._launch.next_send = 0
		run2.flush_events()
		var attempt2 = await _wait_req("/public/events")
		_check(attempt2 != null, "retry sends batch again")
		if attempt2 != null:
			var body2 = JSON.parse_string(str(attempt2["req"]["body"]))
			var ids2: Array = []
			var dedup := {}
			for ev in body2["events"]:
				ids2.append(str(ev["event_id"]))
				dedup[str(ev["event_id"])] = true
			_check(ids2 == expected_ids and dedup.size() == 4, "retry sends identical event_ids so server deduplicates to exactly 1 row each")
			_reply_http(attempt2, 202, JSON.stringify({"ok": true, "count": 4, "inserted": 4, "rejected": []}))
			await _wait_frames(10)
			_check(run2._launch.pending.is_empty(), "queue empty after successful retry")
	await _dispose(run2)

func _test_partial_rejection_and_concurrent_append() -> void:
	print("-- partial batch rejection keeps accepted rows and preserves concurrent appends")
	_clean_user_files()
	_clear_conns()
	var g := _new_games(true)
	g.set_consent(true)
	g.level_complete("partial_1", 100)
	g.track("unregistered_event", {"k": "v"})
	g.flush_events()
	var conn = await _wait_req("/public/events")
	_check(conn != null, "partial batch posted")
	if conn != null:
		# Append a 3rd event while request is in flight!
		g.item_acquired("shield_wood", "armor", 1, "loot")
		_reply_http(conn, 202, JSON.stringify({
			"ok": true,
			"count": 1,
			"inserted": 1,
			"rejected": [{"index": 1, "code": 4158, "message": "unregistered_event is not registered"}],
		}))
		await _wait_frames(10)
		_check(g._launch.pending.size() == 1 and g._launch.pending[0]["event"] == "item_acquired", "partial ack drops sent batch only and preserves mid-flight append")
	await _dispose(g)

func _test_queue_survives_account_switch() -> void:
	print("-- public analytics disk queue survives account switches and logout")
	_clean_user_files()
	_clear_conns()
	var g := _new_games(true)
	g.set_consent(true)
	g.level_complete("acct_switch_lvl", 555)
	g.restore_session_from("eyJhbGciOiJub25lIn0.eyJleHAiOjQxMDI0NDQ4MDAsInN1YiI6InBsYXllci1hIn0.sig")
	g.restore_session_from("eyJhbGciOiJub25lIn0.eyJleHAiOjQxMDI0NDQ4MDAsInN1YiI6InBsYXllci1iIn0.sig")
	g.flush_events()
	var conn = await _wait_req("/public/events")
	_check(conn != null, "queued event still delivered after switching accounts")
	if conn != null:
		var body = JSON.parse_string(str(conn["req"]["body"]))
		var evs: Array = body["events"]
		_check(evs.size() == 1 and evs[0]["properties"]["level"] == "acct_switch_lvl", "exact offline event survived account switches")
		_reply_http(conn, 202, JSON.stringify({"ok": true, "count": 1, "inserted": 1, "rejected": []}))
		await _wait_frames(8)
	await _dispose(g)

func _test_priority_eviction_keeps_sessions_and_purchases() -> void:
	print("-- 5 MiB queue cap drops free events before sessions and purchases")
	var q := Queue.new()
	var owner := "priority-evict-" + Queue.new_id()
	_check(q.open_queue(owner), "open priority test queue")
	var big_pad := "x".repeat(3400)
	var rows: Array = [
		{"event": "session_start", "build_id": TEST_BUILD, "anonymous": true},
		{"event": "purchase", "build_id": TEST_BUILD, "anonymous": true, "properties": {"currency": "USD", "amount": 999, "item_id": "vip"}},
	]
	for i in 1600:
		rows.append({"event": "free_noise", "build_id": TEST_BUILD, "anonymous": true, "properties": {"i": i, "pad": big_pad}})
	_check(q.append(rows), "append > 5 MiB mixed events triggers priority eviction")
	var f := FileAccess.open(q.path, FileAccess.READ)
	_check(f != null and f.get_length() <= Queue.BYTE_LIMIT, "queue file stays <= 5 MiB")
	if f != null:
		f.close()
	var saw_session := false
	var saw_purchase := false
	var first_free := -1
	for row in q.pending:
		if row["event"] == "session_start":
			saw_session = true
		elif row["event"] == "purchase":
			saw_purchase = true
		elif row["event"] == "free_noise" and first_free == -1:
			first_free = int(row["properties"]["i"])
	_check(saw_session and saw_purchase, "session_start and purchase preserved during 5 MiB overflow")
	_check(first_free > 0, "oldest free events dropped first (first remaining free index=%d)" % first_free)
	DirAccess.remove_absolute(q.path)

func _test_engine_analytics_delegation() -> void:
	print("-- Blazium Engine Analytics singleton delegation prevents double-send")
	_clean_user_files()
	_clear_conns()
	var g := _new_games(true)
	var mock := MockEngineAnalytics.new()
	g.mock_engine_analytics = mock
	_check(g.is_using_engine_analytics(), "detects active Blazium Engine Analytics singleton")
	g.set_consent(true)
	g.level_complete("eng_level", 777)
	g.currency_earned("gems", 25)
	g.purchase("EUR", 999, "vip_pass")
	g.track("custom_eng", {"flag": true})
	g.record_standard_batch(TEST_BUILD, ["boot_ok"])
	g.flush_events()
	g.reset_install_id()
	await _wait_frames(10)
	_check(mock.tracked.size() == 5, "all 5 analytics events delegated to engine singleton (got %d)" % mock.tracked.size())
	_check(mock.consents == [true], "set_consent delegated to engine singleton")
	_check(mock.flushes == 1, "flush_events delegated to engine singleton")
	_check(mock.resets == 1, "reset_install_id delegated to engine singleton")
	_check(g._launch.pending.is_empty() and not FileAccess.file_exists(_queue_path()), "plugin wrote zero duplicate disk queue rows")
	_check(_sent_without_config().is_empty(), "plugin sent zero duplicate HTTP requests")
	await _dispose(g)

func _test_auto_build_id_manifest_and_settings() -> void:
	print("-- build_id auto-resolution from .blazium-build.yml and ProjectSettings")
	var sample_yaml := "# Generated by Blazium Engine.\nversion: v1\nspec: build\nasset:\n  title: \"Demo 2.4.1\"\n  version: \"2.4.1\"\n  external_id: \"2.4.1+rc3\"\n  platforms:\n    - os: \"windows\"\n      arch: \"x86_64\"\n      channel: \"beta\"\n"
	var parsed := AnalyticsHelper.parse_build_manifest_text(sample_yaml)
	_check(parsed.get("build_id") == "2.4.1+rc3" and parsed.get("os") == "windows" and parsed.get("arch") == "x86_64" and parsed.get("channel") == "beta", "parses .blazium-build.yml external_id and target fields")
	var manifest_path := "user://test_manifest.blazium-build.yml"
	var f := FileAccess.open(manifest_path, FileAccess.WRITE)
	f.store_string(sample_yaml)
	f.close()
	var h := AnalyticsHelper.new()
	var resolved := h.resolve_build_id("", "", null, PackedStringArray([manifest_path]))
	_check(resolved == "2.4.1+rc3", "resolve_build_id reads .blazium-build.yml automatically")
	DirAccess.remove_absolute(manifest_path)
	var prev_ver = ProjectSettings.get_setting("application/config/version", "")
	ProjectSettings.set_setting("application/config/version", "3.0.1")
	var from_ver := h.resolve_build_id("", "", null, PackedStringArray(["user://nonexistent.yml"]))
	_check(from_ver == "3.0.1", "resolve_build_id falls back to application/config/version")
	ProjectSettings.set_setting("application/analytics/build_id", "analytics-build-77")
	var from_analytics := h.resolve_build_id("", "", null, PackedStringArray(["user://nonexistent.yml"]))
	_check(from_analytics == "analytics-build-77", "resolve_build_id prefers application/analytics/build_id over version")
	ProjectSettings.set_setting("application/analytics/build_id", "")
	ProjectSettings.set_setting("application/config/version", prev_ver)

func _test_sessions_unclosed_recovery_and_pause_rollover() -> void:
	print("-- sessions: unclosed session recovery, 30-min pause rollover, and device stats")
	_clean_user_files()
	_clear_conns()
	var g1 := _new_games(false)
	g1.set_consent(true)
	var sid1 := g1.start_session()
	_check(Queue.valid_hex32(sid1), "start_session returns 32-hex session_id")
	_check(g1.get_device_stats()["sessions"] == 1, "device session counter incremented")
	# Simulate process crash / power loss without calling end_session (prevent EXIT_TREE close).
	g1._session_active = false
	await _dispose(g1)
	# Restart: next start_session must recover session 1's session_end before session 2's session_start!
	var g2 := _new_games(false)
	var sid2 := g2.start_session()
	_check(Queue.valid_hex32(sid2) and sid2 != sid1, "new session gets fresh session_id")
	_check(g2.get_device_stats()["sessions"] == 2, "session count persisted across restart")
	var saw_recovered_end := false
	for row in g2._launch.pending:
		if row["event"] == "session_end" and row["session_id"] == sid1:
			saw_recovered_end = true
	_check(saw_recovered_end, "unclosed previous session emitted session_end on next start")
	# Simulate pause for > 30 minutes (1805 seconds) -> resume rolls over into session 3.
	var now := int(Time.get_unix_time_from_system())
	g2._handle_session_pause(now)
	g2._handle_session_resume(now + 1805)
	var sid3 := g2.get_session_id()
	_check(sid3 != sid2 and g2.get_device_stats()["sessions"] == 3, "pause over 30 minutes rolls over into a new session")
	g2.end_session("quit")
	await _dispose(g2)

func _test_all_typed_helpers_and_utf8_sanitization() -> void:
	print("-- all typed helpers, validation errors, UTF-8 preservation and 4 KiB budget")
	_clean_user_files()
	_clear_conns()
	var g := _new_games(false)
	g.set_consent(true)
	var errs: Array = []
	g.progress_failed.connect(func(msg: String): errs.append(msg))
	# Validation failures must be rejected cleanly.
	g.currency_earned("gold", 0)
	g.currency_spent("gold", -10)
	g.purchase("US", 100, "bad_currency")
	g.purchase("USD", 0, "zero_cents")
	g.error_event("unknown_sev", "bad severity")
	_check(errs.size() == 5 and g._launch.pending.is_empty(), "invalid typed calls emit progress_failed and queue nothing")
	# Valid typed calls + tricky UTF-8 + nested dict + > 4 KiB value + NUL byte.
	g.level_start("stage_日本語")
	g.level_fail("stage_日本語", 120, "fell_in_pit")
	g.level_start("stage_日本語")
	g.level_complete("stage_日本語", 999)
	g.currency_earned("gold", 150, "drop", "goblin", {"balance": 300})
	g.currency_spent("gold", 50, "shop", "sword")
	g.item_acquired("sword_1", "weapon", 1, "shop")
	g.item_used("potion_1", "consumable", 2, "boss_fight")
	g.purchase("usd", 499, "pack_1", "bundle", "store_front", "blazium", "tx-99")
	g.ad_event("reward", "rewarded", "admob", "revive", {"revenue": 0.04, "currency": "usd", "seconds": 30})
	var nul_bytes := "Save failed".to_utf8_buffer()
	nul_bytes.append(0)
	nul_bytes.append_array("retry".to_utf8_buffer())
	g.error_event("error", nul_bytes.get_string_from_utf8(), "save.gd:12")
	g.screen("inventory")
	g.ui_action("equip", "inventory")
	g.match_start("ranked", "arena_1", {"players": 4})
	g.match_end("win", 500, 120)
	g.tutorial_step(2, "jump", true)
	g.track("huge_utf8", {"nested": {"a": [1, 2]}, "text": "é日本語🎮".repeat(600)})
	_check(g._launch.pending.size() == 17, "all 17 valid typed/custom events queued (got %d)" % g._launch.pending.size())
	var level_complete_row: Dictionary = g._launch.pending[3]
	_check(int(level_complete_row["properties"]["attempt"]) == 2, "level_complete auto-tracked 2nd attempt after fail")
	var purchase_row: Dictionary = g._launch.pending[8]
	_check(purchase_row["properties"]["currency"] == "USD" and int(purchase_row["properties"]["amount"]) == 499, "purchase uppercases ISO currency and preserves cents")
	var ad_row: Dictionary = g._launch.pending[9]
	_check(ad_row["event"] == "ad_event" and ad_row["properties"]["action"] == "reward" and ad_row["properties"]["ad_type"] == "rewarded" and ad_row["properties"]["currency"] == "USD", "ad_event normalizes action, ad_type, and uppercase ISO currency")
	var screen_row: Dictionary = g._launch.pending[11]
	_check(screen_row["event"] == "ui_action" and screen_row["properties"]["name"] == "screen_view" and screen_row["properties"]["screen"] == "inventory", "screen maps cleanly to ui_action screen_view")
	var huge_row: Dictionary = g._launch.pending[16]
	var huge_bytes := JSON.stringify(huge_row).to_utf8_buffer().size()
	_check(huge_bytes <= Queue.MAX_EVENT_BYTES, "oversized UTF-8 event trimmed cleanly under 4 KiB (%d bytes)" % huge_bytes)
	_check(typeof(huge_row["properties"]["nested"]) == TYPE_STRING, "nested container flattened to keep depth <= 2")
	var err_row: Dictionary = g._launch.pending[10]
	_check(not str(err_row["properties"]["message"]).to_utf8_buffer().has(0), "NUL bytes stripped from strings")
	await _dispose(g)

func _test_signed_in_retry_reuses_request_id() -> void:
	print("-- signed-in queue reuses identical request_id across retries")
	_clean_user_files()
	_clear_conns()
	var g := _new_games(true)
	g.use_signed_in_events = true
	g.restore_session_from("eyJhbGciOiJub25lIn0.eyJleHAiOjQxMDI0NDQ4MDAsInN1YiI6InJldHJ5LXBsYXllciJ9.sig")
	g.queue_event("funnel_step_1", {"step": 1})
	g.flush_events()
	var c1 = await _wait_req("/private/player/progress")
	_check(c1 != null, "signed-in batch attempt 1 posted")
	if c1 != null:
		var b1 = JSON.parse_string(str(c1["req"]["body"]))
		var req_id_1 := str(b1.get("request_id", ""))
		_reply_http(c1, 500, '{"error":"temporary failure"}')
		await _wait_frames(10)
		g.flush_events()
		var c2 = await _wait_req("/private/player/progress")
		_check(c2 != null, "signed-in batch retry posted")
		if c2 != null:
			var b2 = JSON.parse_string(str(c2["req"]["body"]))
			var req_id_2 := str(b2.get("request_id", ""))
			_check(req_id_1 != "" and req_id_1 == req_id_2, "signed-in retry reuses identical request_id (%s)" % req_id_1)
			_reply_http(c2, 200, '{"recorded": 1}')
			await _wait_frames(8)
	await _dispose(g)

func _test_legacy_record_event_public_route() -> void:
	print("-- deprecated record_event works for Free game with no sign-in via /public/events")
	_clean_user_files()
	_clear_conns()
	var g := _new_games(true)
	g.set_consent(true)
	g.record_event("level_complete", {"level": "legacy_1", "score": 42})
	var conn = await _wait_req("/public/events")
	_check(conn != null, "legacy record_event posts to /public/events without sign-in")
	if conn != null:
		var body = JSON.parse_string(str(conn["req"]["body"]))
		_check(body["events"][0]["event"] == "level_complete" and body["events"][0]["properties"]["level"] == "legacy_1", "legacy record_event preserves fields")
		_reply_http(conn, 202, JSON.stringify({"ok": true, "count": 1, "inserted": 1, "rejected": []}))
		await _wait_frames(8)
	await _dispose(g)

func _test_signed_out_and_embedded_web_launches() -> void:
	print("-- signed-out, embedded, and shared Web launches send to /public/events without 403")
	_clean_user_files()
	_clear_conns()
	var web_build := "33333333-3333-4333-8333-333333333333"
	var web_session := "1234567890abcdef1234567890abcdef"
	var g := LocalGames.new()
	g.api_base = "http://127.0.0.1:%d/api/v1" % _port
	g.game_uid = ""
	g.analytics_build_id = ""
	g.event_flush_seconds = 0.0
	g.persist_session = false
	g.mock_web = true
	g.mock_web_host = GAME_UID + ".play.blazium.online"
	g.mock_web_metas = {
		"blazium-build-id": web_build,
		"blazium-session-id": web_session,
	}
	g.mock_web_bridged = true
	g.mock_web_signed_in = false
	root.add_child(g)
	_check(g.game_uid == GAME_UID, "Web play auto-resolves game_uid from play.blazium.online host")
	_check(g.resolve_build_id() == web_build, "Web play auto-resolves build_id from blazium-build-id meta tag")
	var sid := g.start_session()
	_check(sid == web_session, "Web play reuses page blazium-session-id meta tag")
	g.record_standard_batch("", [{"event": "boot_ok", "ms": 320}, {"event": "first_input", "ms": 950}], true)
	g.end_session("quit")
	g.flush_standard_events()
	var conn = await _wait_req("/public/events")
	_check(conn != null, "signed-out Web launch batch posted directly to /public/events")
	_check(g.mock_bridge_calls.is_empty(), "signed-out Web launch skips /blazium/progress/write bridge (zero 403s)")
	if conn != null:
		_check(str(conn["req"]["headers"].get("x-app-id", "")) == GAME_UID, "signed-out Web launch sends X-App-Id")
		_check(str(conn["req"]["headers"].get("x-build-id", "")) == web_build, "signed-out Web launch sends X-Build-Id")
		var body = JSON.parse_string(str(conn["req"]["body"]))
		_check(bool(body.get("partial", false)), "signed-out Web launch sets partial=true")
		var names: Array = []
		var end_has_seconds := false
		for ev in body.get("events", []):
			names.append(str(ev.get("event", "")))
			if str(ev.get("event", "")) == "session_end" and ev.has("seconds"):
				end_has_seconds = true
		_check("session_start" in names and "boot_ok" in names and "first_input" in names and "session_end" in names and "quit" in names and end_has_seconds, "signed-out Web launch delivers full launch lifecycle with session_end seconds")
		_reply_http(conn, 202, JSON.stringify({"ok": true, "count": names.size(), "inserted": names.size(), "rejected": []}))
		await _wait_frames(8)
	# Embedded / shared play where player.events still rejects with AUTH_REQUIRED (403) must fall back to /public/events.
	g.mock_web_signed_in = true
	g.mock_bridge_calls.clear()
	g.mock_bridge_reply = {"ok": false, "error": {"code": "AUTH_REQUIRED", "message": "Sign in to use online features", "retryable": false}}
	g.record_standard_batch(web_build, [{"event": "boot_ok", "ms": 210}], true)
	g.flush_standard_events()
	var fallback_conn = await _wait_req("/public/events")
	_check(g.mock_bridge_calls.size() == 1 and str(g.mock_bridge_calls[0]["method"]) == "player.events", "signed-in Web launch tries play bridge first")
	_check(fallback_conn != null, "AUTH_REQUIRED (403) on embedded/shared play falls back to /public/events")
	if fallback_conn != null:
		_reply_http(fallback_conn, 202, JSON.stringify({"ok": true, "count": 1, "inserted": 1, "rejected": []}))
		await _wait_frames(8)
	# Funnel step events route on the same /public/events queue.
	g.tutorial_step(1, "intro_complete", true)
	g.track("funnel_opened_shop", {"step": 2})
	g.flush_events()
	var funnel_conn = await _wait_req("/public/events")
	_check(funnel_conn != null, "funnel events route on the same /public/events queue")
	if funnel_conn != null:
		var fbody = JSON.parse_string(str(funnel_conn["req"]["body"]))
		var fnames: Array = []
		for ev in fbody.get("events", []):
			fnames.append(str(ev.get("event", "")))
		_check("tutorial_step" in fnames and "funnel_opened_shop" in fnames, "funnel step names preserved on /public/events")
		_reply_http(funnel_conn, 202, JSON.stringify({"ok": true, "count": fnames.size(), "inserted": fnames.size(), "rejected": []}))
		await _wait_frames(8)
	await _dispose(g)

func _test_dead_network_never_stalls_frame() -> void:
	print("-- dead network never stalls a frame")
	_clean_user_files()
	_clear_conns()
	var g := _new_games(true)
	g.set_consent(true)
	g.start_session()
	var t0 := Time.get_ticks_msec()
	# Local server accepts TCP connection and intentionally never replies (stalled endpoint).
	g.flush_standard_events()
	var elapsed := Time.get_ticks_msec() - t0
	_check(elapsed < 100, "flush_standard_events returns immediately without blocking frame (%d ms)" % elapsed)
	# Confirm queue remains persisted safely while stalled and frames keep ticking smoothly.
	var frame_t0 := Time.get_ticks_msec()
	await _wait_frames(3)
	var frame_ms := Time.get_ticks_msec() - frame_t0
	_check(frame_ms < 500 and g._launch.pending.size() >= 1, "frames continue ticking smoothly while network is dead (%d ms)" % frame_ms)
	g._cancel_launch_request()
	await _dispose(g)

func _test_example_scene_runs_all_calls() -> void:
	print("-- example scene examples/analytics_demo.tscn loads and runs every typed call")
	_clean_user_files()
	_clear_conns()
	var packed = load("res://examples/analytics_demo.tscn")
	_check(packed != null, "analytics_demo.tscn loaded")
	if packed != null:
		var demo = packed.instantiate()
		root.add_child(demo)
		demo.blazium.game_uid = GAME_UID
		demo.blazium.analytics_build_id = TEST_BUILD
		demo.blazium.prefer_engine_analytics = false
		demo.blazium._open_launch_queue()
		demo.blazium._launch.busy = true
		demo.run_all_calls()
		demo.blazium._launch.busy = false
		_check(demo.blazium._launch.pending.size() >= 18, "example scene queued all typed events (%d)" % demo.blazium._launch.pending.size())
		await _dispose(demo)
