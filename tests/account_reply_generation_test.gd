extends SceneTree

## Stale account replies must not be applied to the player who signed in later.
##
## Run (fails while the missing sign-in generation check is present):
##   godot --headless --path . --script res://tests/account_reply_generation_test.gd
##
## A local TCP server stands in for the API. Requests are the addon's real HTTPRequest
## calls. The reply is held until another sign-in finishes, then delivered.
##
## Not covered here: server_progress and _server_progress (they return before any
## request unless the engine has the dedicated_server feature, and they authorize with
## a server key). socket_item, unsocket_item, set_item_stats, and use_item never send.

const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")
const GAME_UID := "11111111-1111-4111-8111-111111111111"
const WAIT_MS := 2000
const FOLLOW_MS := 500

class LocalApiGames extends GamesScript:
	var api_base := ""

	func _api() -> String:
		return api_base

var failures := 0
var _server := TCPServer.new()
var _conns: Array = []
var _base := ""
var _token_a := ""
var _token_b := ""
var _steam_a := "steam-session-placeholder"
var _epoch := 0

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
	_token_a = _placeholder_jwt("player-a")
	_token_b = _placeholder_jwt("player-b")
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

	# Controls that already ignore a reply from an older sign-in, and a same-session reply.
	await _control_same_session_ownership()
	await _control_current_unauthorized()
	await _control_stale_chat()
	await _control_stale_refresh()
	await _control_stale_scoped_token()

	# Successful bodies from the previous sign-in.
	await _stale_signal("ownership", "/ownership", "ownership_ready", func(g): g.ownership(), "restore")
	await _stale_signal("progress", "/private/player/progress", "progress_ready", func(g): g.progress(), "restore")
	await _stale_signal("bug_notices", "/bugs/notices", "bug_notices_ready", func(g): g.bug_notices(), "restore")
	await _stale_signal("ack_bug_notices", "/bugs/notices/ack", "bug_notices_ready", func(g): g.ack_bug_notices(["notice-a"]), "restore")
	await _stale_signal("patch_notices", "/patch/notices", "patch_notices_ready", func(g): g.patch_notices(), "restore")
	await _stale_signal("ack_patch_notices", "/patch/notices/ack", "patch_notices_ready", func(g): g.ack_patch_notices(["patch-a"]), "restore")
	await _stale_signal("transfer_item", "/private/items/transfer", "item_completed", func(g): g.transfer_item(["item-a"], "deposit", "req-a"), "restore")
	await _stale_signal("report_bug", "/bugs", "bug_reported", func(g): g.report_bug("report from the previous player"), "restore")
	await _stale_signal("unlock_achievement", "/private/player/progress", "progress_recorded", func(g): g.unlock_achievement("ach-a"), "restore")
	await _stale_signal("set_stat", "/private/player/progress", "progress_recorded", func(g): g.set_stat("score", 1), "restore")
	await _stale_signal("record_event", "/private/player/progress", "progress_recorded", func(g): g.record_event("event-a", {"from": "a"}), "restore")
	await _stale_signal("flush_events", "/private/player/progress", "events_flushed", _start_flush, "restore")
	await _stale_signal("bug_notices_steam", "/bugs/notices", "bug_notices_ready", func(g): g.bug_notices(), "restore", true)
	await _stale_signal("ownership_device_sign_in", "/ownership", "ownership_ready", func(g): g.ownership(), "device")

	# Refusals from the previous sign-in must not surface as the new player's failure.
	await _stale_failure("ownership_failed", "/ownership", "ownership_failed", func(g): g.ownership())
	await _stale_failure("progress_failed", "/private/player/progress", "progress_failed", func(g): g.progress())
	await _stale_failure("bug_notices_failed", "/bugs/notices", "bug_notices_failed", func(g): g.bug_notices())
	await _stale_failure("patch_notices_failed", "/patch/notices", "patch_notices_failed", func(g): g.patch_notices())
	await _stale_failure("item_failed", "/private/items/transfer", "item_failed", func(g): g.transfer_item(["item-a"], "deposit", "req-a"))
	await _stale_failure("bug_report_failed", "/bugs", "bug_report_failed", func(g): g.report_bug("report from the previous player"))
	await _stale_failure("progress_write_failed", "/private/player/progress", "progress_failed", func(g): g.unlock_achievement("ach-a"))
	await _stale_failure("events_failed", "/private/player/progress", "progress_failed", _start_flush)

	# A late 401 is the previous login ending, not the current one.
	await _stale_unauthorized("ownership_401", "/ownership", "ownership_failed", func(g): g.ownership(), "restore")
	await _stale_unauthorized("progress_401", "/private/player/progress", "progress_failed", func(g): g.progress(), "restore")
	await _stale_unauthorized("bug_notices_401", "/bugs/notices", "bug_notices_failed", func(g): g.bug_notices(), "restore")
	await _stale_unauthorized("patch_notices_401", "/patch/notices", "patch_notices_failed", func(g): g.patch_notices(), "restore")
	await _stale_unauthorized("transfer_item_401", "/private/items/transfer", "item_failed", func(g): g.transfer_item(["item-a"], "deposit", "req-a"), "restore")
	await _stale_unauthorized("report_bug_401", "/bugs", "bug_report_failed", func(g): g.report_bug("report from the previous player"), "restore")
	await _stale_unauthorized("progress_write_401", "/private/player/progress", "progress_failed", func(g): g.unlock_achievement("ach-a"), "restore")
	await _stale_unauthorized("flush_events_401", "/private/player/progress", "progress_failed", _start_flush, "restore")
	await _stale_unauthorized("playtime_401", "/playtime", "", _start_playtime, "restore")
	await _stale_unauthorized("set_presence_401", "/ownership", "progress_failed", func(g): g.set_presence("away"), "restore")
	await _stale_unauthorized("apply_lobby_presence_401", "/ownership", "", func(g): g.apply_lobby_presence("away", "lobby-a", 1, "notice-placeholder"), "restore")
	await _stale_unauthorized("standard_events_401", "/public/events", "progress_failed", _start_launch, "restore")
	await _stale_unauthorized("bug_notices_steam_401", "/bugs/notices", "bug_notices_failed", func(g): g.bug_notices(), "restore", true)
	await _stale_unauthorized("ownership_device_sign_in_401", "/ownership", "ownership_failed", func(g): g.ownership(), "device")

	await _stale_playtime_logged_off()
	await _stale_events_requeued()
	await _stale_presence_followup("set_presence", func(g): g.set_presence("away"), "client")
	await _stale_presence_followup("apply_lobby_presence", func(g): g.apply_lobby_presence("away", "lobby-a", 1, "notice-placeholder"), "scripted_lobby")

	_server.stop()
	if failures == 0:
		print("account reply generation ok")
	else:
		print("account reply generation failures: %d" % failures)
	return 1 if failures > 0 else 0

func _start_launch(g) -> void:
	g.record_standard_events("build-a")
	g.flush_standard_events()

func _start_flush(g) -> void:
	g.queue_event("event-a", {"from": "a"})
	g.flush_events()

func _start_playtime(g) -> void:
	g._play_accum = 59.0
	g._process(1.0)

func _begin() -> void:
	_epoch += 1

func _new_games() -> LocalApiGames:
	var games := LocalApiGames.new()
	games.api_base = _base
	root.add_child(games)
	games.game_uid = GAME_UID
	games.use_signed_in_events = true
	# Nobody is asked in this test. Blazium Engine 0.9.125 and newer sends nothing then, unless a game turns that off.
	games.require_analytics_consent = false
	return games

func _sign_in_restore(games, token: String) -> bool:
	var failed: Array = []
	games.login_failed.connect(func(message: String): failed.append(message))
	games.restore_session_from(token)
	# Each synthetic session owns a fresh queue. An interrupted prior test
	# must not race this fixture's expected request with an offline replay.
	games.clear_standard_events()
	if not failed.is_empty() or games.jwt != token or not games.is_signed_in():
		printerr("HARNESS: restore did not sign in (%s)" % [failed])
		return false
	return true

func _finish_device_sign_in(games, token: String) -> void:
	# Completion branch of device sign-in. start_login() would open the real login host, so it is not called.
	games._socket = WebSocketPeer.new()
	games._on_message({"action": "jwt", "jwt": token, "uid": "player-b"})

func _switch_to_b(games, how: String) -> void:
	if how == "device":
		_finish_device_sign_in(games, _token_b)
	else:
		_sign_in_restore(games, _token_b)

func _dispose(games: Node) -> void:
	if is_instance_valid(games):
		games.free()

func _poll_net() -> void:
	while _server.is_connection_available():
		_conns.append({
			"peer": _server.take_connection(),
			"buf": PackedByteArray(),
			"req": null,
			"replied": false,
			"epoch": _epoch,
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
			if c.replied or c.req == null or int(c.epoch) != _epoch:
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

func _authorized_as(conn, token: String) -> bool:
	return str(conn.req.headers.get("authorization", "")) == "Bearer " + token

func _cache_scoped_token(games) -> bool:
	var pending := {}
	var waiter := func():
		pending["reply"] = await games.request_scoped_token("lobby")
		pending["done"] = true
	waiter.call()
	var conn = await _wait_request("/tokens", WAIT_MS)
	if conn == null:
		printerr("HARNESS: scoped token request did not arrive")
		return false
	if not _authorized_as(conn, games.jwt):
		printerr("HARNESS: scoped token request was not authorized as the current player")
		await _reply(conn, 500, "{}")
		return false
	var sent: bool = await _reply(conn, 200, JSON.stringify({"success": true, "data": {
		"token": "scoped-token-placeholder",
		"audience": "lobby",
		"game_uid": GAME_UID,
		"expires_in": 600,
		"expires_at": "2033-05-18T03:33:20Z",
	}}))
	if not sent:
		printerr("HARNESS: scoped token reply was not sent")
		return false
	var start := Time.get_ticks_msec()
	while not pending.get("done", false) and Time.get_ticks_msec() - start < WAIT_MS:
		_poll_net()
		await process_frame
	var reply = pending.get("reply", {})
	if typeof(reply) != TYPE_DICTIONARY or not bool(reply.get("ok", false)):
		printerr("HARNESS: scoped token was not cached")
		return false
	if games._scoped_tokens.is_empty():
		printerr("HARNESS: scoped token cache is empty after a successful request")
		return false
	return true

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
			# The completion handler is deferred; one more frame lets it emit.
			await process_frame
			_poll_net()
			return
		await process_frame
	_check(false, "reply was not delivered to the addon")

func _control_same_session_ownership() -> void:
	_begin()
	var games := _new_games()
	var ready: Array = []
	games.ownership_ready.connect(func(body: Dictionary): ready.append(body))
	if not _sign_in_restore(games, _token_b):
		_check(false, "same-session harness sign-in")
		_dispose(games)
		return
	games.ownership()
	var conn = await _wait_request("/ownership", WAIT_MS)
	_check(conn != null, "same-session ownership request is sent")
	if conn == null:
		_dispose(games)
		return
	_check(_authorized_as(conn, _token_b), "same-session ownership uses the current login")
	var sent: bool = await _reply(conn, 200, '{"data":{"subject":"player-b","owned":true}}')
	_check(sent, "same-session ownership reply is sent")
	await _settle(games)
	_check(ready.size() == 1 and str(ready[0].get("subject", "")) == "player-b", "same-session ownership_ready delivers the current body: %s" % [ready])
	_dispose(games)

func _control_current_unauthorized() -> void:
	_begin()
	var games := _new_games()
	var got: Array = []
	var expired: Array = []
	_arm(games, "ownership_failed", got)
	games.session_expired.connect(func(): expired.append(true))
	if not _sign_in_restore(games, _token_b):
		_check(false, "current 401 harness sign-in")
		_dispose(games)
		return
	if not await _cache_scoped_token(games):
		_check(false, "current 401 could not cache a scoped token")
		_dispose(games)
		return
	games.ownership()
	var conn = await _wait_request("/ownership", WAIT_MS)
	_check(conn != null, "current 401 ownership request is sent")
	if conn == null:
		_dispose(games)
		return
	_check(_authorized_as(conn, _token_b), "current 401 ownership uses the current login")
	var sent: bool = await _reply(conn, 401, '{"error":"login ended"}')
	_check(sent, "current 401 reply is sent")
	await _settle(games)
	_check(not expired.is_empty(), "current 401 emits session_expired")
	_check(not got.is_empty(), "current 401 emits ownership_failed")
	_check(not games._reporting, "current 401 stops playtime reporting")
	_check(games._scoped_tokens.is_empty(), "current 401 drops scoped tokens")
	_check(games.jwt == _token_b, "current 401 leaves the login token in place")
	_dispose(games)

func _control_stale_chat() -> void:
	_begin()
	var games := _new_games()
	if not _sign_in_restore(games, _token_a):
		_check(false, "chat harness sign-in")
		_dispose(games)
		return
	var pending := {}
	var waiter := func():
		pending["reply"] = await games.request_chat_token()
		pending["done"] = true
	waiter.call()
	var conn = await _wait_request("/private/irc/token", WAIT_MS)
	_check(conn != null, "chat request is sent")
	if conn == null:
		_dispose(games)
		return
	_check(_authorized_as(conn, _token_a), "chat request uses the previous login")
	if not _sign_in_restore(games, _token_b):
		_check(false, "chat harness second sign-in")
		await _reply(conn, 500, "{}")
		_dispose(games)
		return
	await _reply(conn, 200, '{"ok":true,"host":"chat.example","port":6667,"nick":"a","password":"chat-password-placeholder"}')
	var start := Time.get_ticks_msec()
	while not pending.get("done", false) and Time.get_ticks_msec() - start < WAIT_MS:
		_poll_net()
		await process_frame
	var reply = pending.get("reply", {})
	_check(typeof(reply) == TYPE_DICTIONARY and reply.get("ok", true) == false, "stale chat reply is ignored: %s" % [reply])
	_check(str(reply.get("host", "")) == "", "stale chat reply does not return the previous host")
	_check(games.jwt == _token_b, "stale chat reply does not replace the current login")
	_dispose(games)

func _control_stale_refresh() -> void:
	_begin()
	var games := _new_games()
	if not _sign_in_restore(games, _token_a):
		_check(false, "refresh harness sign-in")
		_dispose(games)
		return
	var pending := {}
	var waiter := func():
		pending["reply"] = await games.refresh_session()
		pending["done"] = true
	waiter.call()
	var conn = await _wait_request("/public/token/refresh", WAIT_MS)
	_check(conn != null, "refresh request is sent")
	if conn == null:
		_dispose(games)
		return
	_check(_authorized_as(conn, _token_a), "refresh request uses the previous login")
	if not _sign_in_restore(games, _token_b):
		_check(false, "refresh harness second sign-in")
		await _reply(conn, 500, "{}")
		_dispose(games)
		return
	await _reply(conn, 200, '{"token":"refreshed-placeholder"}')
	var start := Time.get_ticks_msec()
	while not pending.get("done", false) and Time.get_ticks_msec() - start < WAIT_MS:
		_poll_net()
		await process_frame
	_check(pending.get("reply", true) == false, "stale refresh reply is ignored")
	_check(games.jwt == _token_b, "stale refresh reply does not replace the current login")
	_dispose(games)

func _control_stale_scoped_token() -> void:
	_begin()
	var games := _new_games()
	if not _sign_in_restore(games, _token_a):
		_check(false, "scoped harness sign-in")
		_dispose(games)
		return
	var pending := {}
	var waiter := func():
		pending["reply"] = await games.request_scoped_token("sapi")
		pending["done"] = true
	waiter.call()
	var conn = await _wait_request("/tokens", WAIT_MS)
	_check(conn != null, "scoped token request is sent")
	if conn == null:
		_dispose(games)
		return
	_check(_authorized_as(conn, _token_a), "scoped token request uses the previous login")
	if not _sign_in_restore(games, _token_b):
		_check(false, "scoped harness second sign-in")
		await _reply(conn, 500, "{}")
		_dispose(games)
		return
	await _reply(conn, 200, JSON.stringify({"success": true, "data": {
		"token": "scoped-token-placeholder",
		"audience": "sapi",
		"game_uid": GAME_UID,
		"expires_in": 600,
	}}))
	var start := Time.get_ticks_msec()
	while not pending.get("done", false) and Time.get_ticks_msec() - start < WAIT_MS:
		_poll_net()
		await process_frame
	var reply = pending.get("reply", {})
	_check(typeof(reply) == TYPE_DICTIONARY and str(reply.get("code", "")) == "session_changed", "stale scoped token reply is ignored: %s" % [reply])
	_check(games._scoped_tokens.is_empty(), "stale scoped token reply is not cached")
	_check(games.jwt == _token_b, "stale scoped token reply leaves the current login")
	_dispose(games)

func _arm(games, signal_name: String, bucket: Array) -> void:
	if signal_name == "":
		return
	if signal_name == "bug_reported":
		games.bug_reported.connect(func(_bug_uid: String): bucket.append(signal_name))
	elif signal_name == "events_flushed":
		games.events_flushed.connect(func(_count: int): bucket.append(signal_name))
	elif signal_name.ends_with("_ready") or signal_name == "item_completed" or signal_name == "progress_recorded":
		games.connect(signal_name, func(_body: Dictionary): bucket.append(signal_name))
	else:
		games.connect(signal_name, func(_message: String): bucket.append(signal_name))

func _stale_signal(name: String, path: String, signal_name: String, start: Callable, how: String, steam: bool = false) -> void:
	_begin()
	var games := _new_games()
	var got: Array = []
	_arm(games, signal_name, got)
	if not _sign_in_restore(games, _token_a):
		_check(false, name + " harness sign-in")
		_dispose(games)
		return
	if steam:
		games.steam_token = _steam_a
	start.call(games)
	var conn = await _wait_request(path, WAIT_MS)
	_check(conn != null, name + " request is sent")
	if conn == null:
		_dispose(games)
		return
	var expected: String = _steam_a if steam else _token_a
	_check(_authorized_as(conn, expected), name + " request is authorized as the previous player")
	_switch_to_b(games, how)
	_check(games.jwt == _token_b, name + " second sign-in is current before the reply")
	var body := '{"data":{"subject":"player-a","bug_uid":"bug-from-a","owned":true}}'
	var sent: bool = await _reply(conn, 200, body)
	_check(sent, name + " reply is sent")
	await _settle(games)
	_check(got.is_empty(), name + " stale success must not emit " + signal_name + ": %s" % [got])
	_dispose(games)

func _stale_failure(name: String, path: String, signal_name: String, start: Callable) -> void:
	_begin()
	var games := _new_games()
	var got: Array = []
	_arm(games, signal_name, got)
	if not _sign_in_restore(games, _token_a):
		_check(false, name + " harness sign-in")
		_dispose(games)
		return
	start.call(games)
	var conn = await _wait_request(path, WAIT_MS)
	_check(conn != null, name + " request is sent")
	if conn == null:
		_dispose(games)
		return
	_check(_authorized_as(conn, _token_a), name + " request is authorized as the previous player")
	_switch_to_b(games, "restore")
	var sent: bool = await _reply(conn, 403, '{"error":"refused for the previous player"}')
	_check(sent, name + " reply is sent")
	await _settle(games)
	_check(got.is_empty(), name + " stale refusal must not emit " + signal_name + ": %s" % [got])
	_dispose(games)

func _stale_unauthorized(name: String, path: String, signal_name: String, start: Callable, how: String, steam: bool = false) -> void:
	_begin()
	var games := _new_games()
	var got: Array = []
	var expired: Array = []
	_arm(games, signal_name, got)
	games.session_expired.connect(func(): expired.append(true))
	if not _sign_in_restore(games, _token_a):
		_check(false, name + " harness sign-in")
		_dispose(games)
		return
	if steam:
		games.steam_token = _steam_a
	start.call(games)
	var conn = await _wait_request(path, WAIT_MS)
	_check(conn != null, name + " request is sent")
	if conn == null:
		_dispose(games)
		return
	if path != "/public/events":
		var expected: String = _steam_a if steam else _token_a
		_check(_authorized_as(conn, expected), name + " request is authorized as the previous player")
	_switch_to_b(games, how)
	_check(games.jwt == _token_b, name + " second sign-in is current before the 401")
	if not await _cache_scoped_token(games):
		_check(false, name + " could not cache the new player's scoped token")
		await _reply(conn, 500, "{}")
		_dispose(games)
		return
	var reporting_before: bool = games._reporting
	var sent: bool = await _reply(conn, 401, '{"error":"previous login ended"}')
	_check(sent, name + " 401 is sent")
	await _settle(games)
	_check(expired.is_empty(), name + " stale 401 must not emit session_expired")
	_check(got.is_empty(), name + " stale 401 must not emit " + signal_name + ": %s" % [got])
	_check(games._reporting == reporting_before and games._reporting, name + " stale 401 must not stop playtime reporting")
	_check(not games._scoped_tokens.is_empty(), name + " stale 401 must not drop the new player's scoped tokens")
	_check(games.jwt == _token_b, name + " stale 401 must leave the current login in place")
	_dispose(games)

func _stale_playtime_logged_off() -> void:
	_begin()
	var games := _new_games()
	var expired: Array = []
	games.session_expired.connect(func(): expired.append(true))
	if not _sign_in_restore(games, _token_a):
		_check(false, "playtime logged_off harness sign-in")
		_dispose(games)
		return
	_start_playtime(games)
	var conn = await _wait_request("/playtime", WAIT_MS)
	_check(conn != null, "playtime request is sent")
	if conn == null:
		_dispose(games)
		return
	_check(_authorized_as(conn, _token_a), "playtime request is authorized as the previous player")
	_switch_to_b(games, "restore")
	var sent: bool = await _reply(conn, 200, '{"logged_on":"false"}')
	_check(sent, "playtime logged_off reply is sent")
	await _settle(games)
	_check(games._reporting, "stale playtime logged_on=false must not stop the new player's reporting")
	_check(expired.is_empty(), "stale playtime success must not emit session_expired")
	_dispose(games)

func _stale_events_requeued() -> void:
	_begin()
	var games := _new_games()
	var failed: Array = []
	games.progress_failed.connect(func(_message: String): failed.append(true))
	if not _sign_in_restore(games, _token_a):
		_check(false, "event requeue harness sign-in")
		_dispose(games)
		return
	_start_flush(games)
	var conn = await _wait_request("/private/player/progress", WAIT_MS)
	_check(conn != null, "event batch request is sent")
	if conn == null:
		_dispose(games)
		return
	_check(_authorized_as(conn, _token_a), "event batch is authorized as the previous player")
	_check(str(conn.req.body).find("event-a") >= 0, "event batch carries the previous player's event")
	_switch_to_b(games, "restore")
	_check(games._event_queue.is_empty(), "sign-in clears the event queue before the stale reply")
	var sent: bool = await _reply(conn, 500, '{"error":"try again"}')
	_check(sent, "event batch 500 is sent")
	await _settle(games)
	var leaked := false
	for ev in games._event_queue:
		if typeof(ev) == TYPE_DICTIONARY and str(ev.get("event", "")) == "event-a":
			leaked = true
	_check(not leaked, "stale event failure must not put the previous player's events on the new queue")
	_check(failed.is_empty(), "stale event failure must not emit progress_failed")
	_dispose(games)

func _stale_presence_followup(name: String, start: Callable, writer: String) -> void:
	_begin()
	var games := _new_games()
	var failed: Array = []
	var recorded: Array = []
	games.progress_failed.connect(func(_message: String): failed.append(true))
	games.progress_recorded.connect(func(_body: Dictionary): recorded.append(true))
	if not _sign_in_restore(games, _token_a):
		_check(false, name + " harness sign-in")
		_dispose(games)
		return
	start.call(games)
	var conn = await _wait_request("/ownership", WAIT_MS)
	_check(conn != null, name + " ownership request is sent")
	if conn == null:
		_dispose(games)
		return
	_check(_authorized_as(conn, _token_a), name + " ownership request is authorized as the previous player")
	_switch_to_b(games, "restore")
	var sent: bool = await _reply(conn, 200, '{"data":{"presence_writers":["%s"],"subject":"player-a"}}' % writer)
	_check(sent, name + " ownership reply is sent")
	var follow = await _wait_request("/private/player/progress", FOLLOW_MS)
	if follow != null:
		await _reply(follow, 200, '{"data":{"ok":true}}')
	await _settle(games)
	_check(follow == null, name + " stale ownership reply must not start a presence write for the new player")
	_check(failed.is_empty(), name + " stale ownership reply must not emit progress_failed")
	_check(recorded.is_empty(), name + " stale ownership reply must not emit progress_recorded")
	_dispose(games)
