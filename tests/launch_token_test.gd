extends "res://tests/analytics_plugin_test.gd"
## Launch events of a signed-in player who agreed to analytics carry an "events" token.
## Run: blazium --headless --path <project> --script res://tests/launch_token_test.gd
## Set BLAZIUM_RECORD to a file to save the launch request.

class PlayerGames:
	extends LocalGames
	func _is_player_build() -> bool:
		return true

func _player(token: String, agreed: bool = true) -> PlayerGames:
	var g := PlayerGames.new()
	g.api_base = "http://127.0.0.1:%d/api/v1" % _port
	g.game_uid = GAME_UID
	g.analytics_build_id = TEST_BUILD
	g.event_flush_seconds = 0.0
	g.anonymous_analytics = false
	root.add_child(g)
	if agreed:
		g.set_consent(true)
	else:
		# Blazium Engine 0.9.125 and newer sends nothing before the player is asked, unless a game turns that off.
		g.require_analytics_consent = false
	if token != "":
		_sign_in(g, token)
	return g

func _sign_in(g: PlayerGames, token: String) -> void:
	g._on_message({"action": "jwt", "jwt": token, "uid": "uid-" + token})

func _names(conn) -> Array:
	return JSON.parse_string(conn["req"]["body"])["events"].map(func(e): return e["event"])

func _auth(conn) -> String:
	return str(conn["req"]["headers"].get("authorization", ""))

func _accept_events(conn) -> void:
	_reply_http(conn, 202, JSON.stringify({"ok": true, "count": _names(conn).size(), "rejected": []}))

func _give_token(token: String) -> void:
	var ask = await _wait_req("/tokens")
	_check(ask != null and JSON.parse_string(ask["req"]["body"]) == {"audience": "events"}, "asks for an events token")
	if ask != null:
		_reply_http(ask, 200, _token_answer(ask, token))

func _main() -> void:
	_server.listen(0, "127.0.0.1")
	_port = _server.get_local_port()
	await _run_all()
	_server.stop()
	if failures == 0:
		print("launch token tests ok")
	quit(1 if failures > 0 else 0)

func _run_all() -> void:
	_clean_user_files()
	print("-- signed in and agreed")
	var g := _player("login-one")
	g.start_session()
	g.level_start("1")
	g.record_standard_batch(TEST_BUILD, [{"event": "boot_ok", "ms": 900}])
	await _give_token("events-one")
	var sent = await _wait_req("/public/events")
	_check(sent != null and _auth(sent) == "Bearer events-one" and _names(sent) == ["session_start", "boot_ok"], "the launch carries the token")
	var path := OS.get_environment("BLAZIUM_RECORD")
	if sent != null and path != "":
		var out := FileAccess.open(path, FileAccess.WRITE)
		out.store_string(JSON.stringify({"path": sent["req"]["path"], "headers": sent["req"]["headers"], "body": JSON.parse_string(sent["req"]["body"])}, " "))
		out.close()
	_check(not FileAccess.get_file_as_string(_queue_path()).contains("events-one"), "the token is not saved")
	_accept_events(sent)
	sent = await _wait_req("/public/events")
	_check(sent != null and _auth(sent) == "" and _names(sent) == ["level_start"], "other events go without it")
	_accept_events(sent)
	await _dispose(g)

	print("-- an earlier run and another player")
	_clean_user_files()
	g = _player("login-one")
	g._launch_token_retry = Time.get_ticks_msec() + 60000
	g.start_session()
	await _dispose(g)
	_clear_conns()
	g = _player("login-two")
	g.record_standard_batch(TEST_BUILD, ["first_input"])
	await _wait_frames()
	_sign_in(g, "login-three")
	await _wait_frames()
	_clear_conns()
	g.record_standard_batch(TEST_BUILD, ["boot_ok"])
	await _give_token("events-three")
	sent = await _wait_req("/public/events")
	_check(sent != null and _auth(sent) == "Bearer events-three" and _names(sent) == ["boot_ok"], "only this player's launch is proven")
	_accept_events(sent)
	sent = await _wait_req("/public/events")
	_check(sent != null and _auth(sent) == "" and _names(sent) == ["session_start", "session_end", "first_input"], "older launches go without the token")
	_accept_events(sent)
	await _dispose(g)

	print("-- the player changes while the token is requested")
	_clean_user_files()
	g = _player("login-one")
	g.record_standard_batch(TEST_BUILD, ["boot_ok"])
	var ask = await _wait_req("/tokens")
	_sign_in(g, "login-two")
	_reply_http(ask, 200, _token_answer(ask, "events-one"))
	for _i in 20:
		await process_frame
	g.flush_standard_events()
	sent = await _wait_req("/public/events")
	_check(sent != null and _auth(sent) == "" and _names(sent) == ["boot_ok"], "the first player's launch is not sent as the second's")
	_accept_events(sent)
	await _dispose(g)

	print("-- nothing changes for others")
	for who in ["signed out", "not asked", "anonymous", "test mode", "refused token"]:
		_clean_user_files()
		_clear_conns()
		g = _player("" if who == "signed out" else "login-one", who != "not asked")
		g.anonymous_analytics = who == "anonymous"
		g.analytics_test_mode = who == "test mode"
		g.start_session()
		if who == "refused token":
			g.record_standard_batch(TEST_BUILD, ["boot_ok"])
			ask = await _wait_req("/tokens")
			_reply_http(ask, 403, "{}")
		elif who != "test mode":
			g.record_standard_batch(TEST_BUILD, ["boot_ok"], who in ["not asked", "anonymous"])
			g.flush_standard_events()
		sent = await _wait_req("/public/events")
		_check(sent != null and _auth(sent) == "" and _conns.all(func(c): return c["req"] == null or c["replied"] or not str(c["req"]["path"]).ends_with("/tokens")), who + ": events are sent without a token")
		await _dispose(g)
	_clean_user_files()
