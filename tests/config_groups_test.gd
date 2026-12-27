extends "res://tests/analytics_plugin_test.gd"
## Values for a group of players: only a signed-in player who agreed to analytics is asked for with a
## token, and only in a game that has such values.
## Run: blazium --headless --path <project> --script res://tests/config_groups_test.gd

func _player(login: String, agreed: bool = true) -> LocalGames:
	var g := LocalGames.new()
	g.api_base = "http://127.0.0.1:%d/api/v1" % _port
	g.game_uid = GAME_UID
	g.analytics_build_id = TEST_BUILD
	g.event_flush_seconds = 0.0
	g.anonymous_analytics = false
	g.auto_refresh_config = false
	root.add_child(g)
	g.auto_refresh_config = false
	g.set_consent(agreed)
	if login != "":
		_sign_in(g, login)
	return g

func _sign_in(g: LocalGames, login: String) -> void:
	g._on_message({"action": "jwt", "jwt": login, "uid": "uid-" + login})

func _config_request() -> Variant:
	var start := Time.get_ticks_msec()
	while Time.get_ticks_msec() - start < 2000:
		_poll_net()
		for c in _conns:
			if c.get("req") != null and not c.get("used", false) and str(c["req"]["path"]).contains("/public/config?"):
				c["used"] = true
				return c
		await process_frame
	return null

func _auth(conn) -> String:
	return str(conn["req"]["headers"].get("authorization", "")) if conn != null else "no request"

func _answer(conn, speed: int, groups: bool = true) -> void:
	var data := {"version": "v1", "channel": "stable", "values": {"speed": speed}}
	if groups:
		data["player_groups"] = true
	_reply_http(conn, 200, JSON.stringify({"ok": true, "data": data}), PackedStringArray(["ETag: \"rc-%d\"" % speed]))

func _give_token(token: String, code: int = 200) -> void:
	var ask: Variant = await _wait_req("/tokens")
	_check(ask != null and JSON.parse_string(ask["req"]["body"]) == {"audience": "events"}, "asks for a short-lived token of this game")
	if ask != null:
		_reply_http(ask, code, JSON.stringify({"ok": true, "token": token, "expires_in": 600}))

func _speed(g: LocalGames, want: int, what: String) -> void:
	for _i in 60:
		_poll_net()
		await process_frame
		if g.get_config_int("speed", 0) == want:
			break
	_check(g.get_config_int("speed", 0) == want, what)

## A Web export: the page signs the player in and out, and its own address gives out the token.
class WebGames extends LocalGames:
	func _web_token_url() -> String:
		return api_base + "/tokens"

func _web_player(signed_in: bool) -> LocalGames:
	var g := WebGames.new()
	g.mock_web = true
	g.mock_web_bridged = true
	g.mock_web_signed_in = signed_in
	g.api_base = "http://127.0.0.1:%d/api/v1" % _port
	g.game_uid = GAME_UID
	g.analytics_build_id = TEST_BUILD
	g.event_flush_seconds = 0.0
	g.anonymous_analytics = false
	g.auto_refresh_config = false
	root.add_child(g)
	g.auto_refresh_config = false
	g.set_consent(true)
	g.clear_config_cache()
	return g

func _page_signs(g: LocalGames, signed_in: bool) -> void:
	g.adopt_bridge_session() # the bridge calls this first
	g.mock_web_signed_in = signed_in

func _main() -> void:
	_server.listen(0, "127.0.0.1")
	_port = _server.get_local_port()
	await _run_all()
	_server.stop()
	if failures == 0:
		print("config group tests ok")
	quit(1 if failures > 0 else 0)

func _run_all() -> void:
	_clean_user_files()
	print("-- a signed-in player who agreed")
	var g := _player("login-one")
	g.clear_config_cache()
	var seen: Array = []
	g.config_updated.connect(func(values: Dictionary, _v: String) -> void: seen.append(int(values.get("speed", 0))))
	g.refresh_config()
	var ask: Variant = await _config_request()
	_check(_auth(ask) == "", "the first request does not say who plays")
	_answer(ask, 1)
	await _give_token("events-one")
	ask = await _config_request()
	_check(_auth(ask) == "Bearer events-one", "the second one carries the token, never the login")
	_answer(ask, 2)
	await _speed(g, 2, "the group gets its value")
	_check(seen == [2], "the game never sees the normal value in between")
	var saved := FileAccess.get_file_as_string(g._remote_config._path) if FileAccess.file_exists(g._remote_config._path) else ""
	_check(not saved.contains("events-one") and not saved.contains("speed"), "neither the token nor the value of the group is saved")
	g.refresh_config()
	ask = await _config_request()
	_check(_auth(ask) == "Bearer events-one", "later requests carry it at once")
	_reply_http(ask, 304, "")
	await _speed(g, 2, "an unchanged answer keeps the value")

	print("-- signing out")
	_sign_in(g, "login-two")
	ask = await _config_request()
	_check(g.get_config_int("speed", 0) == 0, "the value of the one before is gone")
	_check(_auth(ask) == "", "and the next request starts again without a token")
	_answer(ask, 1)
	await _give_token("events-two")
	ask = await _config_request()
	_check(_auth(ask) == "Bearer events-two", "the new player has an own token")
	_answer(ask, 1)
	await _speed(g, 1, "somebody outside the group gets the normal value")

	print("-- signing in later")
	await _dispose(g)
	_clear_conns()
	_clean_user_files()
	g = _player("")
	g.clear_config_cache()
	g.refresh_config()
	_answer(await _config_request(), 1)
	await _speed(g, 1, "signed out, the normal value")
	_sign_in(g, "login-three")
	await _give_token("events-three")
	ask = await _config_request()
	_check(_auth(ask) == "Bearer events-three", "the sign-in asks at once")
	_answer(ask, 2)
	await _speed(g, 2, "and the group gets its value")

	print("-- saying no")
	g.set_consent(false)
	ask = await _config_request()
	_check(_auth(ask) == "" and not str(ask["req"]["path"]).contains("rollout_key"), "after a no neither the player nor a key is sent")
	_answer(ask, 1)
	await _speed(g, 1, "the normal value comes")
	g.refresh_config()
	ask = await _config_request()
	_check(_auth(ask) == "", "and it stays that way")
	_answer(ask, 1)
	await _dispose(g)

	for case in [["nobody is signed in", "", true, true], ["the player did not agree", "login-one", false, true], ["the game has no groups", "login-one", true, false]]:
		print("-- " + case[0])
		_clear_conns()
		_clean_user_files()
		g = _player(case[1], case[2])
		g.clear_config_cache()
		g.refresh_config()
		ask = await _config_request()
		_check(_auth(ask) == "", "no token")
		_answer(ask, 1, case[3])
		await _speed(g, 1, "the normal value")
		_check(await _wait_req("/tokens", 300) == null, "no token is asked for")
		await _dispose(g)

	print("-- tokens for a dedicated server")
	_clear_conns()
	_clean_user_files()
	g = _player("login-one")
	for audience in ["server", "sapi"]:
		var got: Array = []
		for n in 2:
			var ended := [false]
			(func() -> void:
				got.append(str((await g.request_scoped_token(audience)).get("token", "")))
				ended[0] = true).call()
			var request: Variant = await _wait_req("/tokens", 300)
			if request != null:
				_reply_http(request, 200, JSON.stringify({"ok": true, "token": "%s-%d" % [audience, n], "expires_in": 600}))
			for _i in 120:
				if ended[0]:
					break
				_poll_net()
				await process_frame
		if audience == "server":
			_check(got == ["server-0", "server-1"], "a server accepts a token once, so the next one is new: %s" % [got])
		else:
			_check(got == ["sapi-0", "sapi-0"], "the others are reused: %s" % [got])
	await _dispose(g)

	print("-- a Web export")
	_clear_conns()
	_clean_user_files()
	g = _web_player(false)
	g.refresh_config()
	_answer(await _config_request(), 1)
	await _speed(g, 1, "a guest of the page gets the normal value")
	_check(await _wait_req("/tokens", 300) == null, "and no token is asked for")
	var refused := await g.request_scoped_token("events")
	_check(refused.get("code") == "bad_audience", "a guest cannot have one either")
	_page_signs(g, true)
	await _give_token("events-web")
	ask = await _config_request()
	_check(_auth(ask) == "Bearer events-web", "the sign-in on the page asks at once")
	_answer(ask, 2)
	await _speed(g, 2, "and the group gets its value")
	_page_signs(g, false)
	ask = await _config_request()
	_check(g.get_config_int("speed", 0) == 0 and _auth(ask) == "", "signing out on the page ends the value of the group")
	_answer(ask, 1)
	await _speed(g, 1, "the normal value comes")

	print("-- another player of the page while the token is on its way")
	_page_signs(g, true)
	var first: Variant = await _wait_req("/tokens")
	_check(first != null, "the token of the first one is asked for")
	_page_signs(g, true)
	if first != null:
		_reply_http(first, 200, JSON.stringify({"ok": true, "token": "events-old", "expires_in": 600}))
	await _give_token("events-new")
	ask = await _config_request()
	_check(_auth(ask) == "Bearer events-new", "the old token is not used, and the new player does not wait")
	_page_signs(g, false)
	_answer(ask, 2)
	ask = await _config_request()
	_check(g.get_config_int("speed", 0) == 1 and _auth(ask) == "", "a late answer for the one before is not used")
	_answer(ask, 1)
	await _speed(g, 1, "the normal value stays")
	await _dispose(g)

	print("-- no token to be had")
	_clear_conns()
	_clean_user_files()
	g = _player("login-one")
	g.clear_config_cache()
	g.refresh_config()
	_answer(await _config_request(), 1)
	await _give_token("", 503)
	ask = await _config_request()
	_check(_auth(ask) == "", "asks once more without it")
	_answer(ask, 1)
	await _speed(g, 1, "the normal value comes, without a loop")
	_clear_conns()
	await _wait_frames(20)
	_check(_conns.is_empty(), "nothing else is sent")
	await _dispose(g)
