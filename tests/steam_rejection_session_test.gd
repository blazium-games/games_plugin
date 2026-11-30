extends SceneTree

## A 401 ends the Blazium login only when that request sent the current login.
##
## A rejected Steam ticket, a bug or patch call authorized with a stored Steam
## session, and the unauthenticated launch-event post must fail that call alone.
## The login, cached game tokens, and playtime reporting stay as they were.
## A game that logs out when session_expired fires must not be told to log out.
##
## Run (fails while those 401s are treated as Blazium session expiry):
##   godot --headless --path . --script res://tests/steam_rejection_session_test.gd
##
## A local TCP server stands in for the API. The status used for a refused Steam
## ticket is the documented HTTP 401. Requests are the addon's real HTTPRequest
## calls. Nothing here is a live credential: the login and the Steam session are
## placeholders this file builds.
##
## Not covered: server_progress, server_unlock_achievement, server_set_stat, and
## server_record_event. Those return before any request unless the engine has the
## dedicated_server feature, and they authorize with a server key. request_scoped_token
## uses its Steam branch only when no Blazium login is stored. refresh_session,
## request_chat_token, progress, set_presence, apply_lobby_presence, transfer_item,
## and flush_events send the current login; ownership, a jwt bug report, jwt bug
## notices, jwt patch notices, and playtime are the controls for that.

const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")
const GAME_UID := "11111111-1111-4111-8111-111111111111"
const WAIT_MS := 2000
const PROBE_MS := 400
const TICKET := "00112233445566778899aabbccddeeff"
const STEAM_SESSION := "steam-session-placeholder"
const STEAM_ID := "steam-id-placeholder"
const SCOPED := "scoped-token-placeholder"

class LocalApiGames extends GamesScript:
	var api_base := ""

	func _api() -> String:
		return api_base

var failures := 0
var _server := TCPServer.new()
var _conns: Array = []
var _base := ""
var _login := ""

func _check(cond: bool, what: String) -> void:
	if not cond:
		failures += 1
		printerr("FAIL: " + what)

func _b64url(text: String) -> String:
	var raw := Marshalls.raw_to_base64(text.to_utf8_buffer())
	return raw.replace("+", "-").replace("/", "_").replace("=", "").replace("\n", "")

func _placeholder_jwt(subject: String) -> String:
	var header := _b64url('{"alg":"none","typ":"JWT"}')
	var payload := _b64url('{"exp":2000000000,"sub":"%s"}' % subject)
	return header + "." + payload + ".placeholder"

func _init() -> void:
	_login = _placeholder_jwt("player-a")
	call_deferred("_main")

func _main() -> void:
	var code: int = await _run()
	quit(code)

func _run():
	var err := _server.listen(0, "127.0.0.1")
	if err != OK:
		printerr("HARNESS: TCPServer.listen failed (%s)" % err)
		return 1
	_base = "http://127.0.0.1:%d/api/v1" % _server.get_local_port()

	await _empty_ticket_is_local()

	# Other refusal statuses already leave the login alone.
	await _exchange("steam_ticket_400", "/auth", _start_steam, "steam_sign_in_failed", "none", 400, false, false)
	await _exchange("steam_ticket_403", "/auth", _start_steam, "steam_sign_in_failed", "none", 403, false, false)

	# A 401 on a call that did not send the current login must not end it.
	await _exchange("steam_ticket_401", "/auth", _start_steam, "steam_sign_in_failed", "none", 401, false, true)
	await _exchange("report_bug_steam_401", "/bugs", _start_bug, "bug_report_failed", "steam", 401, false, false, true)
	await _exchange("bug_notices_steam_401", "/bugs/notices", _start_bug_notices, "bug_notices_failed", "steam", 401, false, false, true)
	await _exchange("ack_bug_notices_steam_401", "/bugs/notices/ack", _start_ack_bugs, "bug_notices_failed", "steam", 401, false, false, true)
	await _exchange("patch_notices_steam_401", "/patch/notices", _start_patch, "patch_notices_failed", "steam", 401, false, false, true)
	await _exchange("ack_patch_notices_steam_401", "/patch/notices/ack", _start_ack_patch, "patch_notices_failed", "steam", 401, false, false, true)
	await _exchange("standard_events_401", "/public/events", _start_events, "progress_failed", "none", 401, false, false)
	await _exchange("standard_batch_401", "/public/events", _start_batch, "progress_failed", "none", 401, false, false)

	# A 401 on a call that sent the current login still ends it.
	await _exchange("ownership_401", "/ownership", _start_ownership, "ownership_failed", "jwt", 401, true, false)
	await _exchange("report_bug_jwt_401", "/bugs", _start_bug, "bug_report_failed", "jwt", 401, true, false, false)
	await _exchange("bug_notices_jwt_401", "/bugs/notices", _start_bug_notices, "bug_notices_failed", "jwt", 401, true, false, false)
	await _exchange("patch_notices_jwt_401", "/patch/notices", _start_patch, "patch_notices_failed", "jwt", 401, true, false, false)
	await _exchange("playtime_401", "/playtime", _start_playtime, "", "jwt", 401, true, false)
	await _exchange("ownership_401_logout", "/ownership", _start_ownership, "ownership_failed", "jwt", 401, true, true)

	await _server_methods_not_reached()

	_server.stop()
	if failures == 0:
		print("steam rejection session ok")
	else:
		print("steam rejection session failures: %d" % failures)
	return 1 if failures > 0 else 0

func _start_steam(g) -> void:
	g.sign_in_with_steam_ticket("  " + TICKET + "  ")

func _start_bug(g) -> void:
	g.report_bug("player fell through the floor", "1.0.0")

func _start_bug_notices(g) -> void:
	g.bug_notices()

func _start_ack_bugs(g) -> void:
	g.ack_bug_notices(["notice-a"])

func _start_patch(g) -> void:
	g.patch_notices()

func _start_ack_patch(g) -> void:
	g.ack_patch_notices(["patch-a"])

func _start_events(g) -> void:
	g.record_standard_events("build-placeholder")

func _start_batch(g) -> void:
	g.record_standard_batch("build-placeholder", ["session_start", "boot_ok"])

func _start_ownership(g) -> void:
	g.ownership()

func _start_playtime(g) -> void:
	g._play_accum = 59.0
	g._process(1.0)

func _empty_ticket_is_local() -> void:
	var games := _new_games()
	var failed: Array = []
	var expired: Array = []
	games.steam_sign_in_failed.connect(func(message: String): failed.append(message))
	games.session_expired.connect(func(): expired.append(true))
	if not _sign_in(games):
		_check(false, "empty ticket harness sign-in")
		_dispose(games)
		return
	games.sign_in_with_steam_ticket("   ")
	await process_frame
	var conn = await _wait_request("/auth", PROBE_MS)
	_check(conn == null, "empty ticket must not be sent")
	_check(failed.size() == 1 and str(failed[0]) == "ticket is empty", "empty ticket fails locally: %s" % [failed])
	_check(expired.is_empty(), "empty ticket must not emit session_expired")
	_check(games.jwt == _login and games._reporting, "empty ticket must leave the login and playtime reporting")
	if conn != null:
		await _reply(conn, 500, "{}")
	_dispose(games)

func _exchange(name: String, path: String, start: Callable, signal_name: String, auth: String, status: int, ends_login: bool, follow_logout: bool, with_steam: bool = false) -> void:
	var games := _new_games()
	var got: Array = []
	var expired: Array = []
	var logged_out: Array = []
	_arm(games, signal_name, got)
	games.session_expired.connect(func(): expired.append(true))
	games.logged_out.connect(func(): logged_out.append(true))
	if follow_logout:
		games.session_expired.connect(func(): games.logout())
	if not _sign_in(games):
		_check(false, name + " harness sign-in")
		_dispose(games)
		return
	if with_steam and not await _store_steam(games, name):
		_dispose(games)
		return
	if not await _cache_scoped_token(games, name):
		_dispose(games)
		return
	var steam_before := games.steam_token
	start.call(games)
	var conn = await _wait_request(path, WAIT_MS)
	_check(conn != null, name + " request is sent")
	if conn == null:
		_dispose(games)
		return
	_check(_auth_matches(conn, auth, games), name + " authorization is " + auth + ", got " + str(conn.req.headers.get("authorization", "")))
	if auth == "none":
		_check(not conn.req.headers.has("authorization"), name + " sends no Authorization header")
	if path == "/auth":
		var parsed = JSON.parse_string(str(conn.req.body))
		_check(typeof(parsed) == TYPE_DICTIONARY and str(parsed.get("ticket", "")) == TICKET, name + " sends the stripped ticket")
		_check(str(conn.req.method) == "POST", name + " is a POST")
	if path == "/bugs" and not str(conn.req.path).ends_with("/notices"):
		_check(str(conn.req.body).find("player fell through the floor") >= 0, name + " carries the bug message")
	if path.ends_with("/ack"):
		var ack_body := str(conn.req.body)
		var ack_ids := ack_body.find("notice-a") >= 0 or ack_body.find("patch-a") >= 0
		_check(str(conn.req.method) == "POST" and ack_ids, name + " posts the ack ids")
	if path == "/public/events":
		_check(str(conn.req.headers.get("x-app-id", "")) == GAME_UID, name + " names the game and not the login")
		_check(str(conn.req.body).find("session_start") >= 0, name + " carries the launch event")
	var sent: bool = await _reply(conn, status, '{"success":false,"error":{"message":"refused"}}')
	_check(sent, name + " reply is sent")
	if follow_logout:
		await _finish_logout(games, name, ends_login, logged_out)
	else:
		await _settle(games)
	if ends_login:
		_check(not expired.is_empty(), name + " emits session_expired")
		_check(games._scoped_tokens.is_empty(), name + " drops scoped tokens")
		_check(not games._reporting, name + " stops playtime reporting")
		if follow_logout:
			_check(games.jwt == "", name + " logout clears the login the signal named")
		else:
			_check(games.jwt == _login, name + " leaves the login token in place until the game logs out")
			_check(await _playtime_quiet(games), name + " does not keep reporting playtime")
	else:
		_check(expired.is_empty(), name + " must not emit session_expired")
		_check(logged_out.is_empty(), name + " must not log the player out")
		_check(games.jwt == _login, name + " must leave the Blazium login in place")
		_check(games.steam_token == steam_before, name + " must leave the Steam session unchanged")
		_check(games._reporting, name + " must keep playtime reporting on")
		_check(await _cache_still_held(games, name), name + " must keep the cached game token")
		_check(await _playtime_continues(games, name), name + " must still report playtime with the Blazium login")
	if signal_name != "":
		_check(not got.is_empty(), name + " still reports that this call failed")
	_dispose(games)

func _finish_logout(games, name: String, ends_login: bool, logged_out: Array) -> void:
	# The call's callback runs logout before it returns. Wait until that callback
	# has finished, or until the logout request it started is on the socket.
	var conn = null
	var start := Time.get_ticks_msec()
	while Time.get_ticks_msec() - start < WAIT_MS:
		_poll_net()
		for c in _conns:
			if c.replied or c.req == null:
				continue
			if _path_matches(str(c.req.path), "/private/logout"):
				conn = c
				break
		if conn != null or _http_live(games) == 0:
			await process_frame
			_poll_net()
			if conn == null:
				for c in _conns:
					if c.replied or c.req == null:
						continue
					if _path_matches(str(c.req.path), "/private/logout"):
						conn = c
						break
			break
		await process_frame
	if ends_login:
		_check(conn != null, name + " logout request is sent")
		if conn == null:
			return
		_check(_authorized_as(conn, _login), name + " logout revokes the login that was still in use")
		var sent: bool = await _reply(conn, 200, "{}")
		_check(sent, name + " logout reply is sent")
		await _settle(games)
		_check(not logged_out.is_empty(), name + " emits logged_out after the login is revoked")
	else:
		_check(conn == null, name + " must not revoke the Blazium login")
		if conn == null:
			_check(_http_live(games) == 0, name + " call did not finish")
		else:
			_check(_authorized_as(conn, _login), name + " logout would revoke the current Blazium login")
			await _reply(conn, 200, "{}")
			await _settle(games)

func _server_methods_not_reached() -> void:
	var games := _new_games()
	if not _sign_in(games):
		_check(false, "server gate harness sign-in")
		_dispose(games)
		return
	var user := "22222222-2222-4222-8222-222222222222"
	games.server_unlock_achievement("server-key-placeholder", user, "ach")
	games.server_set_stat("server-key-placeholder", user, "score", 1)
	games.server_record_event("server-key-placeholder", user, "event-a")
	var pending := {}
	var waiter := func():
		pending["reply"] = await games.server_progress("server-key-placeholder", user)
		pending["done"] = true
	waiter.call()
	var conn = await _wait_request("/server/progress", PROBE_MS)
	var start := Time.get_ticks_msec()
	while not pending.get("done", false) and Time.get_ticks_msec() - start < PROBE_MS:
		await process_frame
	if conn != null or not bool(pending.get("done", false)):
		_check(false, "dedicated_server is enabled here; server-key 401 is not covered by this harness")
		if conn != null:
			await _reply(conn, 500, "{}")
	else:
		var reply = pending.get("reply", {})
		_check(typeof(reply) == TYPE_DICTIONARY and str(reply.get("error", "")).find("dedicated server") >= 0, "server_progress explains that it is unavailable: %s" % [reply])
		_check(games.jwt == _login and games._reporting, "server methods that do not send must leave the login")
		print("UNTESTED: server_progress and the server progress writes return before a request without the dedicated_server feature")
	_dispose(games)

func _sign_in(games) -> bool:
	var failed: Array = []
	games.login_failed.connect(func(message: String): failed.append(message))
	games.restore_session_from(_login)
	if not failed.is_empty() or games.jwt != _login or not games.is_signed_in() or not games._reporting:
		printerr("HARNESS: restore did not sign in (%s)" % [failed])
		return false
	return true

func _store_steam(games, name: String) -> bool:
	var signed: Array = []
	var failed: Array = []
	games.steam_signed_in.connect(func(_id: String, _token: String): signed.append(true))
	games.steam_sign_in_failed.connect(func(message: String): failed.append(message))
	games.sign_in_with_steam_ticket(TICKET)
	var conn = await _wait_request("/auth", WAIT_MS)
	if conn == null:
		_check(false, name + " steam session setup was not sent")
		return false
	var body := JSON.stringify({"success": true, "data": {"token": STEAM_SESSION, "steam_id": STEAM_ID}})
	if not await _reply(conn, 200, body):
		_check(false, name + " steam session setup reply was not sent")
		return false
	await _settle(games)
	if games.steam_token != STEAM_SESSION or games.jwt != _login or signed.is_empty() or not failed.is_empty():
		_check(false, name + " steam session was not stored from the sign-in reply")
		return false
	return true

func _new_games() -> LocalApiGames:
	var games := LocalApiGames.new()
	games.api_base = _base
	games._device_uid = "0123456789abcdef0123456789abcdef"
	root.add_child(games)
	games.game_uid = GAME_UID
	return games

func _dispose(games: Node) -> void:
	if is_instance_valid(games):
		games.free()

func _cache_scoped_token(games, name: String) -> bool:
	var pending := {}
	var waiter := func():
		pending["reply"] = await games.request_scoped_token("lobby")
		pending["done"] = true
	waiter.call()
	var conn = await _wait_request("/tokens", WAIT_MS)
	if conn == null:
		_check(false, name + " scoped token request did not arrive")
		return false
	if not _authorized_as(conn, games.jwt):
		_check(false, name + " scoped token request did not use the Blazium login")
		await _reply(conn, 500, "{}")
		return false
	var sent: bool = await _reply(conn, 200, JSON.stringify({
		"token": SCOPED,
		"audience": "lobby",
		"game_uid": GAME_UID,
		"expires_in": 600,
		"expires_at": "2033-05-18T03:33:20Z",
	}))
	if not sent:
		_check(false, name + " scoped token reply was not sent")
		return false
	var start := Time.get_ticks_msec()
	while not pending.get("done", false) and Time.get_ticks_msec() - start < WAIT_MS:
		_poll_net()
		await process_frame
	var reply = pending.get("reply", {})
	if typeof(reply) != TYPE_DICTIONARY or str(reply.get("token", "")) != SCOPED or games._scoped_tokens.is_empty():
		_check(false, name + " scoped token was not cached")
		return false
	return true

func _cache_still_held(games, name: String) -> bool:
	var pending := {}
	var waiter := func():
		pending["reply"] = await games.request_scoped_token("lobby")
		pending["done"] = true
	waiter.call()
	var conn = await _wait_request("/tokens", PROBE_MS)
	var start := Time.get_ticks_msec()
	while not pending.get("done", false) and Time.get_ticks_msec() - start < PROBE_MS:
		_poll_net()
		await process_frame
	if conn != null:
		await _reply(conn, 500, "{}")
		printerr("FAIL detail: " + name + " asked for a new game token")
		return false
	var reply = pending.get("reply", {})
	return typeof(reply) == TYPE_DICTIONARY and str(reply.get("token", "")) == SCOPED

func _playtime_continues(games, name: String) -> bool:
	games._play_accum = 59.0
	games._process(1.0)
	var conn = await _wait_request("/playtime", WAIT_MS)
	if conn == null:
		return false
	var ok := _authorized_as(conn, _login)
	if not ok:
		printerr("FAIL detail: " + name + " playtime was not authorized as the Blazium login")
	await _reply(conn, 200, "{}")
	await _settle(games)
	return ok and games._reporting

func _playtime_quiet(games) -> bool:
	games._play_accum = 59.0
	games._process(1.0)
	var conn = await _wait_request("/playtime", PROBE_MS)
	if conn != null:
		await _reply(conn, 200, "{}")
		await _settle(games)
		return false
	return true

func _auth_matches(conn, auth: String, games) -> bool:
	var header := str(conn.req.headers.get("authorization", ""))
	if auth == "none":
		return header == ""
	if auth == "steam":
		return header == "Bearer " + STEAM_SESSION and games.jwt == _login and header != "Bearer " + _login
	if auth == "jwt":
		return header == "Bearer " + _login
	return false

func _authorized_as(conn, token: String) -> bool:
	return str(conn.req.headers.get("authorization", "")) == "Bearer " + token

func _arm(games, signal_name: String, bucket: Array) -> void:
	if signal_name == "":
		return
	games.connect(signal_name, func(_message: String): bucket.append(signal_name))

func _poll_net() -> void:
	while _server.is_connection_available():
		_conns.append({
			"peer": _server.take_connection(),
			"buf": PackedByteArray(),
			"req": null,
			"replied": false,
		})
	for c in _conns:
		if c.replied or c.req != null:
			continue
		var peer: StreamPeerTCP = c.peer
		peer.poll()
		if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			continue
		var available := peer.get_available_bytes()
		if available <= 0:
			continue
		var got: Array = peer.get_data(available)
		if int(got[0]) != OK:
			continue
		var buf: PackedByteArray = c.buf
		buf.append_array(got[1])
		c.buf = buf
		c.req = _parse_request(buf)

func _header_end(buf: PackedByteArray) -> int:
	if buf.size() < 4:
		return -1
	for i in buf.size() - 3:
		if buf[i] == 13 and buf[i + 1] == 10 and buf[i + 2] == 13 and buf[i + 3] == 10:
			return i
	return -1

func _parse_request(buf: PackedByteArray):
	var marker := _header_end(buf)
	if marker < 0:
		return null
	var header := buf.slice(0, marker).get_string_from_utf8()
	var length := 0
	for line in header.split("\r\n"):
		var lower := line.to_lower()
		if lower.begins_with("content-length:"):
			length = int(lower.substr("content-length:".length()).strip_edges())
	if buf.size() < marker + 4 + length:
		return null
	var lines: PackedStringArray = header.split("\r\n")
	var parts: PackedStringArray = lines[0].split(" ")
	if parts.size() < 2:
		return null
	var headers := {}
	for i in range(1, lines.size()):
		var colon := lines[i].find(":")
		if colon > 0:
			headers[lines[i].substr(0, colon).strip_edges().to_lower()] = lines[i].substr(colon + 1).strip_edges()
	var body := buf.slice(marker + 4, marker + 4 + length).get_string_from_utf8()
	return {"method": parts[0], "path": parts[1], "headers": headers, "body": body}

func _path_matches(path: String, marker: String) -> bool:
	var bare := path.split("?")[0]
	return bare.ends_with(marker)

func _wait_request(path_marker: String, timeout_ms: int):
	var start := Time.get_ticks_msec()
	while Time.get_ticks_msec() - start < timeout_ms:
		_poll_net()
		for c in _conns:
			if c.replied or c.req == null:
				continue
			if _path_matches(str(c.req.path), path_marker):
				return c
		await process_frame
	return null

func _send_all(peer: StreamPeerTCP, data: PackedByteArray) -> bool:
	var offset := 0
	var spins := 0
	while offset < data.size() and spins < 200:
		peer.poll()
		var result: Array = peer.put_partial_data(data.slice(offset))
		var sent := int(result[1])
		offset += sent
		spins += 1
		if int(result[0]) != OK and sent == 0:
			return false
		if sent == 0:
			await process_frame
	return offset == data.size()

func _reply(conn, code: int, body: String) -> bool:
	var payload := body.to_utf8_buffer()
	var reason := "OK"
	if code == 401:
		reason = "Unauthorized"
	elif code == 400:
		reason = "Bad Request"
	elif code == 403:
		reason = "Forbidden"
	elif code == 500:
		reason = "Error"
	var head := "HTTP/1.1 %d %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % [code, reason, payload.size()]
	var bytes := head.to_utf8_buffer()
	bytes.append_array(payload)
	var peer: StreamPeerTCP = conn.peer
	var ok: bool = await _send_all(peer, bytes)
	peer.disconnect_from_host()
	conn.replied = true
	return ok

func _http_live(games: Node) -> int:
	var live := 0
	for child in games.get_children():
		if child is HTTPRequest:
			live += 1
	return live

func _settle(games) -> void:
	var start := Time.get_ticks_msec()
	while Time.get_ticks_msec() - start < WAIT_MS:
		_poll_net()
		if _http_live(games) == 0:
			await process_frame
			_poll_net()
			return
		await process_frame
	_check(false, "reply was not delivered to the addon")
