extends SceneTree

## Session refresh and chat-token requests must send the login copied before the HTTP
## node is added, and must not send at all when that add signs someone else in.
##
## These checks fail while refresh_session and request_chat_token read the login after
## add_child. A generation check that then reads the login again still fails the
## replaced-login cases. Run:
##   godot --headless --path . --import --quit
##   godot --headless --path . --script res://tests/session_refresh_reentry_test.gd
##
## The process exits 0 only when every check passes. Until the calls copy the login
## before add_child and cancel when the login generation changes during that add, the
## reentry checks fail and the process exits 1.
##
## Not covered: _tick_playtime, ownership, progress, and _item also read the login
## after add_child, but those calls do not discard a replacement login returned for
## the bearer they send. request_scoped_token copies the login into the request
## headers before add_child.

const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")
const GAME_UID := "11111111-1111-4111-8111-111111111111"
const WAIT_FRAMES := 60
const QUIET_FRAMES := 8

var failures := 0
var server := TCPServer.new()
var port := 0
var conns: Array = []

class LocalGames:
	extends GamesScript
	var api_base := ""
	func _api() -> String:
		return api_base

func _check(cond: bool, what: String) -> void:
	if cond:
		print("PASS: " + what)
	else:
		failures += 1
		printerr("FAIL: " + what)

func _b64url(text: String) -> String:
	var raw := Marshalls.raw_to_base64(text.to_utf8_buffer())
	return raw.replace("+", "-").replace("/", "_").replace("=", "").replace("\n", "")

func _placeholder_jwt(subject: String, exp: int) -> String:
	var header := _b64url('{"alg":"none","typ":"JWT"}')
	var payload := _b64url('{"exp":%d,"sub":"%s"}' % [exp, subject])
	return header + "." + payload + ".placeholder"

func _init() -> void:
	call_deferred("_main")

func _main() -> void:
	var err := server.listen(0, "127.0.0.1")
	if err != OK:
		printerr("FAIL: local API stand-in did not listen")
		quit(1)
		return
	port = server.get_local_port()
	await _run()
	server.stop()
	if failures == 0:
		print("session refresh reentry tests ok")
	else:
		printerr("session refresh reentry tests: %d failed" % failures)
	quit(1 if failures > 0 else 0)

func _run() -> void:
	var now := int(Time.get_unix_time_from_system())
	var far := now + 10 * 24 * 3600
	var soon := now + 3600
	var login_a := _placeholder_jwt("player-a", far)
	var login_b := _placeholder_jwt("player-b", far)
	var login_a_soon := _placeholder_jwt("player-a", soon)
	var renewed := _placeholder_jwt("player-a-renewed", far)

	await _refresh_same_login(login_a, renewed)
	await _refresh_sign_in_during_add(login_a, login_b, renewed, "device")
	await _refresh_sign_in_during_add(login_a, login_b, renewed, "restore")
	await _refresh_tick_sign_in_during_add(login_a_soon, login_b, renewed)
	await _refresh_login_replaced_without_generation(login_a, login_b, renewed)
	await _chat_same_login(login_a)
	await _chat_sign_in_during_add(login_a, login_b, "device")
	await _chat_sign_in_during_add(login_a, login_b, "restore")
	await _chat_login_replaced_without_generation(login_a, login_b)

func _new_games(login: String) -> LocalGames:
	var games := LocalGames.new()
	games.api_base = "http://127.0.0.1:%d/api/v1" % port
	root.add_child(games)
	games.game_uid = GAME_UID
	games.persist_session = false
	games.jwt = login
	games._session_expired_sent = false
	return games

func _sign_in(games: LocalGames, how: String, login: String) -> void:
	if how == "restore":
		games.restore_session_from(login)
		return
	# Same completion the login socket uses after it has parsed a jwt message.
	games._socket = WebSocketPeer.new()
	var text := JSON.stringify({"action": "jwt", "jwt": login, "uid": "player-b"})
	var parsed = JSON.parse_string(text)
	games._on_message(parsed)

func _arm_reentry(games: LocalGames, entered: Dictionary, action: Callable) -> void:
	games.child_entered_tree.connect(func(child: Node) -> void:
		if not (child is HTTPRequest) or bool(entered["done"]):
			return
		entered["done"] = true
		entered["generation_before"] = games._login_gen
		action.call()
		entered["generation_after"] = games._login_gen
		entered["login_after"] = games.jwt
	)

func _start_refresh(pending: Dictionary, games: LocalGames) -> void:
	var waiter := func() -> void:
		pending["reply"] = await games.refresh_session()
		pending["done"] = true
	waiter.call()

func _start_chat(pending: Dictionary, games: LocalGames) -> void:
	var waiter := func() -> void:
		pending["reply"] = await games.request_chat_token()
		pending["done"] = true
	waiter.call()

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
	var length := -1
	for line in header.split("\r\n"):
		var lower := line.to_lower()
		if lower.begins_with("content-length:"):
			length = int(lower.substr("content-length:".length()).strip_edges())
	if length >= 0 and buf.size() < marker + 4 + length:
		return null
	var lines: PackedStringArray = header.split("\r\n")
	if lines.is_empty():
		return null
	var parts: PackedStringArray = lines[0].split(" ")
	if parts.size() < 2:
		return null
	var headers := {}
	for i in range(1, lines.size()):
		var colon := lines[i].find(":")
		if colon > 0:
			headers[lines[i].substr(0, colon).strip_edges().to_lower()] = lines[i].substr(colon + 1).strip_edges()
	var body := ""
	if length > 0:
		body = buf.slice(marker + 4, marker + 4 + length).get_string_from_utf8()
	return {"method": parts[0], "path": parts[1], "headers": headers, "body": body}

func _poll() -> void:
	while server.is_connection_available():
		conns.append({"peer": server.take_connection(), "buf": PackedByteArray(), "req": null})
	for c in conns:
		if c.req != null:
			continue
		var peer: StreamPeerTCP = c.peer
		peer.poll()
		if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED and peer.get_available_bytes() <= 0:
			continue
		var available := peer.get_available_bytes()
		if available > 0:
			var got: Array = peer.get_data(available)
			if int(got[0]) == OK:
				var buf: PackedByteArray = c.buf
				buf.append_array(got[1])
				c.buf = buf
		if c.buf.is_empty():
			continue
		c.req = _parse_request(c.buf)

func _take_request(path_suffix: String):
	_poll()
	for c in conns:
		if c.req == null:
			continue
		var path := str(c.req.path).split("?")[0]
		if path.ends_with(path_suffix):
			return c
	return null

func _reply(conn, body: String) -> void:
	var payload := body.to_utf8_buffer()
	var head := "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % payload.size()
	var bytes := head.to_utf8_buffer()
	bytes.append_array(payload)
	var peer: StreamPeerTCP = conn.peer
	var offset := 0
	var spins := 0
	while offset < bytes.size() and spins < 200:
		peer.poll()
		var result: Array = peer.put_partial_data(bytes.slice(offset))
		offset += int(result[1])
		spins += 1
		if int(result[0]) != OK and int(result[1]) == 0:
			break
		if int(result[1]) == 0:
			await process_frame
	peer.disconnect_from_host()

func _await_call(pending: Dictionary, path_suffix: String) -> Dictionary:
	var found = null
	var quiet := 0
	for _i in WAIT_FRAMES:
		var conn = _take_request(path_suffix)
		if conn != null:
			found = conn
			break
		if bool(pending.get("done", false)):
			quiet += 1
			if quiet >= QUIET_FRAMES:
				break
		await process_frame
	if found != null:
		return {"sent": true, "auth": str(found.req.headers.get("authorization", "")), "conn": found}
	return {"sent": false, "auth": "", "conn": null}

func _finish(pending: Dictionary) -> void:
	var spins := 0
	while not bool(pending.get("done", false)) and spins < WAIT_FRAMES:
		_poll()
		await process_frame
		spins += 1

func _drop(games: Node) -> void:
	if is_instance_valid(games):
		games.free()
	for c in conns:
		var peer: StreamPeerTCP = c.peer
		if peer.get_status() == StreamPeerTCP.STATUS_CONNECTED:
			peer.disconnect_from_host()
	conns.clear()
	for _i in 3:
		while server.is_connection_available():
			server.take_connection().disconnect_from_host()
		await process_frame

func _bearer(login: String) -> String:
	return "Bearer " + login

func _refresh_same_login(login_a: String, renewed: String) -> void:
	print("-- refresh stores the renewal for the login that started it")
	var games := _new_games(login_a)
	var refreshed: Array = []
	games.session_refreshed.connect(func(_jwt: String) -> void:
		refreshed.append(true)
	)
	var pending := {}
	_start_refresh(pending, games)
	var outcome: Dictionary = await _await_call(pending, "/public/token/refresh")
	_check(bool(outcome["sent"]), "same-login refresh sends a request")
	_check(str(outcome["auth"]) == _bearer(login_a), "same-login refresh sends the login that started it")
	if outcome["conn"] != null:
		await _reply(outcome["conn"], JSON.stringify({"token": renewed}))
	await _finish(pending)
	_check(pending.get("reply", false) == true, "same-login refresh returns success")
	_check(games.jwt == renewed, "same-login refresh stores the renewed login")
	_check(refreshed.size() == 1, "same-login refresh emits session_refreshed")
	await _drop(games)

func _refresh_sign_in_during_add(login_a: String, login_b: String, renewed: String, how: String) -> void:
	print("-- refresh cancels when %s sign-in replaces the login during add" % how)
	var games := _new_games(login_a)
	var generation := games._login_gen
	var refreshed: Array = []
	games.session_refreshed.connect(func(_jwt: String) -> void:
		refreshed.append(true)
	)
	var entered := {"done": false}
	_arm_reentry(games, entered, func() -> void:
		_sign_in(games, how, login_b)
	)
	var pending := {}
	_start_refresh(pending, games)
	_check(bool(entered["done"]), "refresh add runs the node-entered callback before the request is built")
	_check(games.jwt == login_b and games._login_gen != generation, how + " sign-in during refresh replaced the login")
	var outcome: Dictionary = await _await_call(pending, "/public/token/refresh")
	_check(not bool(outcome["sent"]), how + " sign-in during refresh sends no refresh request")
	_check(str(outcome["auth"]) != _bearer(login_b), how + " sign-in during refresh does not present the replacement login")
	if outcome["conn"] != null:
		await _reply(outcome["conn"], JSON.stringify({"token": renewed}))
	await _finish(pending)
	_check(pending.get("reply", true) == false, how + " sign-in during refresh does not report success")
	_check(games.jwt == login_b, how + " sign-in during refresh leaves the replacement login in place")
	_check(games.jwt != renewed, how + " sign-in during refresh does not store a discarded renewal")
	_check(refreshed.is_empty(), how + " sign-in during refresh does not emit session_refreshed")
	await _drop(games)

func _refresh_tick_sign_in_during_add(login_a_soon: String, login_b: String, renewed: String) -> void:
	print("-- the refresh timer uses the same cancel-before-send rule")
	var games := _new_games(login_a_soon)
	var entered := {"done": false}
	_arm_reentry(games, entered, func() -> void:
		_sign_in(games, "device", login_b)
	)
	games._refresh_clock = 0.0
	games._tick_refresh(300.0)
	_check(bool(entered["done"]), "the refresh timer adds the request node")
	_check(games.jwt == login_b, "sign-in during the timer refresh replaced the login")
	var pending := {"done": true}
	var outcome: Dictionary = await _await_call(pending, "/public/token/refresh")
	_check(not bool(outcome["sent"]), "timer refresh sends no request after the login generation changes")
	_check(str(outcome["auth"]) != _bearer(login_b), "timer refresh does not present the replacement login")
	if outcome["conn"] != null:
		await _reply(outcome["conn"], JSON.stringify({"token": renewed}))
		for _i in QUIET_FRAMES:
			_poll()
			await process_frame
	_check(games.jwt == login_b, "timer refresh leaves the replacement login in place")
	_check(games.jwt != renewed, "timer refresh does not store a discarded renewal")
	await _drop(games)

func _refresh_login_replaced_without_generation(login_a: String, login_b: String, renewed: String) -> void:
	print("-- refresh sends the login copied before add when the property changes without a new generation")
	var games := _new_games(login_a)
	var generation := games._login_gen
	var entered := {"done": false}
	_arm_reentry(games, entered, func() -> void:
		# The generation check still sees the caller's generation. Reading jwt again
		# after that check would send this replacement.
		games.jwt = login_b
	)
	var pending := {}
	_start_refresh(pending, games)
	_check(bool(entered["done"]), "refresh add runs before the login is read for the header")
	_check(games._login_gen == generation, "replacing the login property does not bump the generation")
	var outcome: Dictionary = await _await_call(pending, "/public/token/refresh")
	_check(bool(outcome["sent"]), "a refresh whose generation did not change is still sent")
	_check(str(outcome["auth"]) == _bearer(login_a), "refresh sends the login from before add, not the login read again after it")
	_check(str(outcome["auth"]) != _bearer(login_b), "refresh does not present the login written during add")
	if outcome["conn"] != null:
		await _reply(outcome["conn"], JSON.stringify({"token": renewed}))
	await _finish(pending)
	_check(games.jwt == renewed, "the renewal for the copied login is stored when the generation matches")
	_check(games.jwt != login_b, "the renewal is not discarded in favor of the login written during add")
	await _drop(games)

func _chat_same_login(login_a: String) -> void:
	print("-- chat token uses the login that asked")
	var games := _new_games(login_a)
	var pending := {}
	_start_chat(pending, games)
	var outcome: Dictionary = await _await_call(pending, "/private/irc/token")
	_check(bool(outcome["sent"]), "same-login chat request is sent")
	_check(str(outcome["auth"]) == _bearer(login_a), "same-login chat request sends the login that asked")
	if outcome["conn"] != null:
		await _reply(outcome["conn"], JSON.stringify({
			"ok": true,
			"host": "chat.example",
			"port": 6667,
			"nick": "placeholder-nick",
			"password": "placeholder-chat-password",
		}))
	await _finish(pending)
	var reply = pending.get("reply", {})
	_check(typeof(reply) == TYPE_DICTIONARY and str(reply.get("host", "")) == "chat.example", "same-login chat request returns the chat fields")
	_check(games.jwt == login_a, "same-login chat request leaves the login in place")
	await _drop(games)

func _chat_sign_in_during_add(login_a: String, login_b: String, how: String) -> void:
	print("-- chat token cancels when %s sign-in replaces the login during add" % how)
	var games := _new_games(login_a)
	var generation := games._login_gen
	var entered := {"done": false}
	_arm_reentry(games, entered, func() -> void:
		_sign_in(games, how, login_b)
	)
	var pending := {}
	_start_chat(pending, games)
	_check(bool(entered["done"]), "chat add runs the node-entered callback before the request is built")
	_check(games.jwt == login_b and games._login_gen != generation, how + " sign-in during chat replaced the login")
	var outcome: Dictionary = await _await_call(pending, "/private/irc/token")
	_check(not bool(outcome["sent"]), how + " sign-in during chat sends no chat request")
	_check(str(outcome["auth"]) != _bearer(login_b), how + " sign-in during chat does not present the replacement login")
	if outcome["conn"] != null:
		await _reply(outcome["conn"], JSON.stringify({
			"ok": true,
			"host": "chat.example",
			"port": 6667,
			"nick": "placeholder-nick",
			"password": "placeholder-chat-password",
		}))
	await _finish(pending)
	var reply = pending.get("reply", {})
	_check(typeof(reply) == TYPE_DICTIONARY and reply.get("ok", true) == false, how + " sign-in during chat does not return chat fields")
	_check(str(reply.get("host", "")) == "", how + " sign-in during chat does not return a host")
	_check(games.jwt == login_b, how + " sign-in during chat leaves the replacement login in place")
	await _drop(games)

func _chat_login_replaced_without_generation(login_a: String, login_b: String) -> void:
	print("-- chat token sends the login copied before add when the property changes without a new generation")
	var games := _new_games(login_a)
	var generation := games._login_gen
	var entered := {"done": false}
	_arm_reentry(games, entered, func() -> void:
		games.jwt = login_b
	)
	var pending := {}
	_start_chat(pending, games)
	_check(bool(entered["done"]), "chat add runs before the login is read for the header")
	_check(games._login_gen == generation, "replacing the login property during chat does not bump the generation")
	var outcome: Dictionary = await _await_call(pending, "/private/irc/token")
	_check(bool(outcome["sent"]), "a chat request whose generation did not change is still sent")
	_check(str(outcome["auth"]) == _bearer(login_a), "chat sends the login from before add, not the login read again after it")
	_check(str(outcome["auth"]) != _bearer(login_b), "chat does not present the login written during add")
	if outcome["conn"] != null:
		await _reply(outcome["conn"], JSON.stringify({
			"ok": true,
			"host": "chat.example",
			"port": 6667,
			"nick": "placeholder-nick",
			"password": "placeholder-chat-password",
		}))
	await _finish(pending)
	var reply = pending.get("reply", {})
	_check(typeof(reply) == TYPE_DICTIONARY and str(reply.get("host", "")) == "chat.example", "chat fields for the copied login are returned when the generation matches")
	_check(games.jwt == login_a or games.jwt == login_b, "chat token request does not replace the stored login")
	await _drop(games)
