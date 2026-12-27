extends SceneTree

## Guest merge at sign-in: bind_guest on the login socket, merged_guest on the jwt message, merge_status,
## and the order scoped tokens are asked in. No real network: a local TCP server answers the HTTP calls
## and the login socket is replaced by a recorder.
##
## Run from the repo root (import once first):
##   blazium --headless --path . --import --quit
##   blazium --headless --path . --script res://tests/guest_merge_test.gd

const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")
const GAME_UID := "11111111-1111-4111-8111-111111111111"
const DEVICE := "0123456789abcdef0123456789abcdef"
const GUEST := "guest-sapi-token-placeholder"
const WAIT_MS := 3000

class Probe:
	extends GamesScript
	var api_base := ""
	var sent: Array = []
	func _api() -> String:
		return api_base
	func _login_url() -> String:
		return "ws://127.0.0.1:1/api/v1/connect"
	func _send_login_text(text: String) -> void:
		sent.append(text)

var failures := 0
var _server := TCPServer.new()
var _conns: Array = []
var _base := ""

func _check(cond: bool, what: String) -> void:
	if not cond:
		failures += 1
		printerr("FAIL: " + what)

func _b64url(text: String) -> String:
	return Marshalls.raw_to_base64(text.to_utf8_buffer()).replace("+", "-").replace("/", "_").replace("=", "").replace("\n", "")

func _placeholder_jwt(subject: String) -> String:
	return _b64url('{"alg":"none","typ":"JWT"}') + "." + _b64url('{"exp":2000000000,"sub":"%s"}' % subject) + ".placeholder"

func _init() -> void:
	call_deferred("_main")

func _main() -> void:
	if _server.listen(0, "127.0.0.1") != OK:
		printerr("HARNESS: TCPServer.listen failed")
		quit(1)
		return
	_base = "http://127.0.0.1:%d/api/v1" % _server.get_local_port()
	await _bind_guest_messages()
	await _guest_token_cache()
	await _jwt_message_merge()
	await _merge_status()
	await _scoped_token_prefers_login()
	_server.stop()
	if failures == 0:
		print("guest merge ok")
	else:
		print("guest merge failures: %d" % failures)
	quit(1 if failures > 0 else 0)

func _games() -> Probe:
	var g := Probe.new()
	g.api_base = _base
	g._device_uid = DEVICE
	root.add_child(g)
	g.game_uid = GAME_UID
	return g

func _watch(g: Node) -> Dictionary:
	var seen := {"events": []}
	g.logged_in.connect(func(_jwt: String): seen["events"].append("logged_in"))
	g.login_failed.connect(func(m: String): seen["events"].append("login_failed:" + m))
	g.guest_merged.connect(func(status: String, guest_id: String): seen["events"].append("guest_merged:%s:%s" % [status, guest_id]))
	g.login_url_received.connect(func(_u: String): seen["events"].append("url"))
	g.login_pending.connect(func(_gate: String): seen["events"].append("pending"))
	return seen

# ---- bind_guest ---------------------------------------------------------------------------------------

func _bind_guest_messages() -> void:
	var g := _games()
	var seen := _watch(g)
	# No guest token: only getlogin goes out, exactly as before.
	g._on_message({"action": "conn_id"})
	_check(g.sent == ['{"action":"getlogin"}'], "bind: no guest token sends only getlogin: %s" % [g.sent])
	_check(g._bind_guest_message() == "", "bind: no message without a token")
	# A guest token: getlogin, then bind_guest with the token and the device uid.
	g.sent.clear()
	g._guest_sapi_token = GUEST
	g._guest_sapi_until = Time.get_ticks_msec() + 60000
	g._on_message({"action": "id"})
	_check(g.sent.size() == 2 and g.sent[0] == '{"action":"getlogin"}', "bind: getlogin first: %s" % [g.sent])
	var bind = JSON.parse_string(g.sent[1])
	_check(typeof(bind) == TYPE_DICTIONARY and bind == {"action": "bind_guest", "token": GUEST, "device_uid": DEVICE}, "bind: bind_guest body: %s" % [bind])
	# The two answers are silent and do not stop the sign-in.
	g.sent.clear()
	g._on_message({"action": "guest_bound"})
	g._on_message({"action": "guest_bind_failed", "reason": "expired"})
	_check(seen["events"].is_empty() and g.sent.is_empty(), "bind: guest_bound and guest_bind_failed are silent: %s" % [seen["events"]])
	_check(g._guest_sapi_token == GUEST, "bind: the token is kept until a login completes")
	# An expired token is not sent.
	g._guest_sapi_until = Time.get_ticks_msec() - 1
	g._on_message({"action": "conn_id"})
	_check(g.sent == ['{"action":"getlogin"}'], "bind: an expired guest token is not sent")
	g.free()

func _guest_token_cache() -> void:
	var g := _games()
	g.jwt = _placeholder_jwt("player")
	# Only a guest sapi token is cached.
	var out: Array = []
	(func(): out.append(await g.request_scoped_token("sapi"))).call()
	var conn = await _wait_request("/tokens")
	_check(conn != null, "cache: token request arrived")
	_respond(conn, 200, '{"success":true,"data":{"token":"member-sapi","expires_in":300,"game_uid":"%s","guest":false}}' % GAME_UID)
	await _until(func(): return out.size() == 1)
	_check(g._guest_sapi_token == "", "cache: a member token is not kept as a guest token")
	g.forget_scoped_tokens()
	out.clear()
	(func(): out.append(await g.request_scoped_token("lobby"))).call()
	conn = await _wait_request("/tokens")
	_respond(conn, 200, '{"success":true,"data":{"token":"guest-lobby","expires_in":300,"game_uid":"%s","guest":true,"user_id":"guest-1"}}' % GAME_UID)
	await _until(func(): return out.size() == 1)
	_check(g._guest_sapi_token == "", "cache: only the sapi audience is kept")
	g.forget_scoped_tokens()
	out.clear()
	(func(): out.append(await g.request_scoped_token("sapi"))).call()
	conn = await _wait_request("/tokens")
	_respond(conn, 200, '{"success":true,"data":{"token":"%s","expires_in":300,"game_uid":"%s","guest":true,"user_id":"guest-1"}}' % [GUEST, GAME_UID])
	await _until(func(): return out.size() == 1)
	_check(out[0].get("guest", false) == true and g._guest_sapi_token == GUEST, "cache: a guest sapi token is kept")
	_check(g._guest_sapi_until > Time.get_ticks_msec(), "cache: it has an expiry")
	# The scoped cache is cleared by start_login, the guest token is not.
	g.jwt = ""
	g.start_login()
	_check(g._scoped_tokens.is_empty(), "cache: start_login clears the scoped cache")
	_check(g._guest_sapi_token == GUEST, "cache: start_login keeps the guest token for bind_guest")
	g.cancel_login()
	g.logout()
	_check(g._guest_sapi_token == "", "cache: logout drops the guest token")
	g._guest_sapi_token = GUEST
	g.adopt_bridge_session()
	_check(g._guest_sapi_token == "", "cache: adopt_bridge_session drops the guest token")
	g.free()

# ---- jwt message ----------------------------------------------------------------------------------------

func _jwt_message_merge() -> void:
	var g := _games()
	var seen := _watch(g)
	var token := _placeholder_jwt("player-a")
	g._guest_sapi_token = GUEST
	g._guest_sapi_until = Time.get_ticks_msec() + 60000
	g._on_message({"action": "jwt", "jwt": token, "uid": "user-1", "merged_guest": {"status": "done", "guest_id": "guest-9"}})
	_check(g.jwt == token and g.user_id == "user-1", "jwt: login is stored")
	_check(seen["events"] == ["logged_in", "guest_merged:done:guest-9"], "jwt: logged_in, then guest_merged(status, guest_id): %s" % [seen["events"]])
	_check(g.last_merged_guest == {"status": "done", "guest_id": "guest-9"}, "jwt: last_merged_guest is kept")
	_check(g._guest_sapi_token == "", "jwt: the guest token is dropped after a login completes")
	# No merged_guest: nothing extra.
	seen["events"].clear()
	g._on_message({"action": "jwt", "jwt": _placeholder_jwt("player-b")})
	_check(seen["events"] == ["logged_in"] and g.last_merged_guest.is_empty(), "jwt: without merged_guest only logged_in fires: %s" % [seen["events"]])
	# Other statuses and a partial object.
	seen["events"].clear()
	g._on_message({"action": "login_success", "token": _placeholder_jwt("player-c"), "merged_guest": {"status": "pending"}})
	_check(seen["events"] == ["logged_in", "guest_merged:pending:"], "jwt: a partial merged_guest: %s" % [seen["events"]])
	seen["events"].clear()
	g._on_message({"action": "jwt", "jwt": _placeholder_jwt("player-d"), "merged_guest": null})
	_check(seen["events"] == ["logged_in"], "jwt: a null merged_guest is ignored")
	seen["events"].clear()
	g._on_message({"action": "jwt", "jwt": ""})
	_check(seen["events"] == ["login_failed:Login response had no token"], "jwt: an empty token still fails")
	g.free()

# ---- merge_status ------------------------------------------------------------------------------------------

func _merge_status() -> void:
	var g := _games()
	var res: Dictionary = await g.merge_status()
	_check(res.get("ok", true) == false, "merge_status: signed out is refused without a request")
	g.jwt = _placeholder_jwt("player")
	var out: Array = []
	(func(): out.append(await g.merge_status())).call()
	var conn = await _wait_request("/auth/merge-status")
	_check(conn != null, "merge_status: request arrived")
	if conn != null:
		_check(conn.req.method == "GET", "merge_status: GET")
		_check(str(conn.req.path).begins_with("/api/v1/runtime/games/%s/auth/merge-status" % GAME_UID), "merge_status: path %s" % conn.req.path)
		_check(conn.req.headers.get("authorization", "") == "Bearer " + g.jwt, "merge_status: the login jwt is the bearer")
		_respond(conn, 200, '{"ok":true,"merged_guest":{"status":"done","guest_id":"g-1"}}')
	await _until(func(): return out.size() == 1)
	_check(out.size() == 1 and out[0] == {"ok": true, "merged_guest": {"status": "done", "guest_id": "g-1"}}, "merge_status: body is returned: %s" % [out])
	out.clear()
	(func(): out.append(await g.merge_status())).call()
	conn = await _wait_request("/auth/merge-status")
	_respond(conn, 200, '{"ok":true,"merged_guest":null}')
	await _until(func(): return out.size() == 1)
	_check(out[0].get("ok", false) == true and out[0].has("merged_guest") and out[0]["merged_guest"] == null, "merge_status: null merged_guest")
	out.clear()
	(func(): out.append(await g.merge_status())).call()
	conn = await _wait_request("/auth/merge-status")
	_respond(conn, 403, '{"error":{"message":"not allowed"}}')
	await _until(func(): return out.size() == 1)
	_check(out[0] == {"ok": false, "error": "not allowed"}, "merge_status: a refusal is {ok:false, error}: %s" % [out])
	# A reply for a login that was replaced is dropped.
	out.clear()
	(func(): out.append(await g.merge_status())).call()
	conn = await _wait_request("/auth/merge-status")
	g._new_login_session()
	_respond(conn, 200, '{"ok":true,"merged_guest":null}')
	await _until(func(): return out.size() == 1)
	_check(out[0].get("ok", true) == false, "merge_status: a reply after the login changed is refused")
	g.free()

# ---- scoped tokens use the login first ---------------------------------------------------------------------

func _scoped_token_prefers_login() -> void:
	var g := _games()
	var login := _placeholder_jwt("player")
	g.jwt = login
	g.steam_token = "steam-session-placeholder"
	var out: Array = []
	(func(): out.append(await g.request_scoped_token("sapi"))).call()
	var conn = await _wait_request("/tokens")
	_check(conn != null, "scoped: request arrived")
	if conn != null:
		_check(str(conn.req.path).begins_with("/api/v1/private/games/%s/tokens" % GAME_UID), "scoped: the login route is used even with a Steam token: %s" % conn.req.path)
		_check(conn.req.headers.get("authorization", "") == "Bearer " + login, "scoped: the login jwt is the bearer")
		_check(JSON.parse_string(conn.req.body) == {"audience": "sapi"}, "scoped: audience is sent")
		_respond(conn, 200, '{"success":true,"data":{"token":"scoped-placeholder","expires_in":300,"game_uid":"%s"}}' % GAME_UID)
	await _until(func(): return out.size() == 1)
	_check(out[0].get("ok", false) == true, "scoped: the login token is issued")
	# Signed out on the desktop there is nothing to fall back to.
	g.jwt = ""
	g.steam_token = ""
	g.forget_scoped_tokens()
	var none: Dictionary = await g.request_scoped_token("sapi")
	_check(none.get("ok", true) == false and none.get("code", "") == "not_logged_on", "scoped: signed out without a web host is refused: %s" % [none])
	g.free()

# ---- local HTTP server ---------------------------------------------------------------------------------------

func _until(cond: Callable) -> void:
	var start := Time.get_ticks_msec()
	while not cond.call() and Time.get_ticks_msec() - start < WAIT_MS:
		await process_frame

func _wait_request(marker: String):
	var start := Time.get_ticks_msec()
	while Time.get_ticks_msec() - start < WAIT_MS:
		_poll_net()
		for c in _conns:
			if c.replied or c.req == null:
				continue
			if str(c.req.path).split("?")[0].ends_with(marker):
				return c
		await process_frame
	return null

func _poll_net() -> void:
	while _server.is_connection_available():
		_conns.append({"peer": _server.take_connection(), "buf": PackedByteArray(), "req": null, "replied": false})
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

func _parse_request(buf: PackedByteArray):
	var text := buf.get_string_from_utf8()
	var split := text.find("\r\n\r\n")
	if split < 0:
		return null
	var lines := text.substr(0, split).split("\r\n")
	var parts := lines[0].split(" ")
	if parts.size() < 2:
		return null
	var headers := {}
	for i in range(1, lines.size()):
		var colon := lines[i].find(":")
		if colon > 0:
			headers[lines[i].substr(0, colon).strip_edges().to_lower()] = lines[i].substr(colon + 1).strip_edges()
	var length := int(headers.get("content-length", "0"))
	var body := buf.slice(split + 4).get_string_from_utf8()
	if body.to_utf8_buffer().size() < length:
		return null
	return {"method": parts[0], "path": parts[1], "headers": headers, "body": body}

func _respond(conn, code: int, body: String) -> void:
	var reason := "OK" if code < 300 else "Error"
	var payload := body.to_utf8_buffer()
	var head := "HTTP/1.1 %d %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % [code, reason, payload.size()]
	var peer: StreamPeerTCP = conn.peer
	peer.put_data(head.to_utf8_buffer())
	peer.put_data(payload)
	conn.replied = true
