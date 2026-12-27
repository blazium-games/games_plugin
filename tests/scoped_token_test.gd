extends "res://tests/analytics_plugin_test.gd"
## request_scoped_token() reads the answers of the service as it sends them: a token in "data", a refusal in
## "error" (games_service issueScoped, games_common httpx/envelope.go).
## Run: blazium --headless --path <project> --script res://tests/scoped_token_test.gd

const LOGIN := "/api/v1/private/games/" + GAME_UID + "/tokens"
const STEAM := "/api/v1/steam/" + GAME_UID + "/tokens"

func _main() -> void:
	_server.listen(0, "127.0.0.1")
	_port = _server.get_local_port()
	await _run_all()
	_server.stop()
	if failures == 0:
		print("scoped token tests ok")
	quit(1 if failures > 0 else 0)

func _answer(audience: String, token: String) -> String:
	return '{"success":true,"data":{"audience":"%s","expires_at":"2033-05-18T03:33:20Z","expires_in":899,"game_uid":"%s","ok":true,"token":"%s"}}' % [audience, GAME_UID, token]

func _ask(g: LocalGames, audience: String, path: String, status: int, body: String) -> Dictionary:
	var out: Array = []
	(func() -> void: out.append(await g.request_scoped_token(audience))).call()
	var conn: Variant = await _wait_req(path)
	_check(conn != null, "%s is asked" % path)
	if conn != null:
		_reply_http(conn, status, body)
	for _i in 200:
		if not out.is_empty():
			break
		_poll_net()
		await process_frame
	_check(out.size() == 1, "the call returns")
	return out[0] if not out.is_empty() else {}

func _player() -> LocalGames:
	_clear_conns()
	var g := LocalGames.new()
	g.api_base = "http://127.0.0.1:%d/api/v1" % _port
	g.game_uid = GAME_UID
	g.auto_refresh_config = false
	root.add_child(g)
	g.auto_refresh_config = false
	return g

func _run_all() -> void:
	_clean_user_files()
	for case in [["login", LOGIN], ["Steam session", STEAM]]:
		print("-- " + case[0])
		for audience in ["server", "sapi", "lobby", "events"]:
			var g := _player()
			g.set("jwt" if case[1] == LOGIN else "steam_token", "placeholder")
			var reply := await _ask(g, audience, case[1], 200, _answer(audience, audience + "-one"))
			_check(reply == {"ok": true, "token": audience + "-one", "audience": audience, "game_uid": GAME_UID,
				"expires_at": "2033-05-18T03:33:20Z", "expires_in": 899, "guest": false}, "%s: %s" % [audience, reply])
			_check(g._scoped_tokens.has(audience) == (audience != "server"), "%s: only a server token is not kept" % audience)
			await _dispose(g)

	print("-- refusals")
	for case in [
		[409, '{"success":false,"error":{"code":4097,"message":"Lobbies are off for this game"}}', "http_409", "Lobbies are off for this game"],
		[403, '{"success":false,"error":{"code":4030,"message":"You need to own this game or hold a license"}}', "http_403", "You need to own this game or hold a license"],
		[429, '{"success":false,"error":{"code":4290,"message":"Too many token requests. Try again shortly."}}', "http_429", "Too many token requests. Try again shortly."],
		[200, '{"success":true,"data":{"ok":true}}', "http_200", "the token was refused"],
	]:
		var g := _player()
		g.jwt = "placeholder"
		var reply := await _ask(g, "lobby", LOGIN, case[0], case[1])
		_check(reply == {"ok": false, "code": case[2], "error": case[3]}, "%d: %s" % [case[0], reply])
		_check(g._scoped_tokens.is_empty() and g.jwt == "placeholder", "%d: nothing is kept and the player stays signed in" % case[0])
		await _dispose(g)
	var ended := _player()
	ended.jwt = "placeholder"
	var over: Array = []
	ended.session_expired.connect(func() -> void: over.append(true))
	var last := await _ask(ended, "lobby", LOGIN, 401, '{"success":false,"error":{"code":4001,"message":"User not authenticated"}}')
	_check(last.get("code") == "http_401" and last.get("error") == "User not authenticated" and over.size() == 1, "401 says that the sign-in is over: %s" % [last])
	await _dispose(ended)
