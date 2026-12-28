extends SceneTree

## Presence must be posted for the sign-in that was checked, or not posted.
## These checks fail until that is fixed.
## godot --headless --path . --import --quit
## godot --headless --path . --script tests/presence_ownership_test.gd
##
## The local peer answers every ownership read, including one made after the
## sign-in changes, with both client and scripted_lobby allowed. A progress
## post is accepted only when its Authorization is the login that was on the
## ownership request started by that presence call. Posting the captured
## status for a later sign-in fails, including when the code asks again
## before posting. Posting before that ownership reply is sent also fails.

const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")
const LobbyScript := preload("res://addons/blazium_games/blazium_lobby.gd")
const GAME_UID := "11111111-1111-4111-8111-111111111111"
const LISTEN_PORT := 18765
const SETTLE_MSEC := 1000
const CASE_LIMIT_MSEC := 8000

class Probe:
	extends GamesScript
	var api_base := ""
	func _api() -> String:
		return api_base

var _server := TCPServer.new()
var _conns: Array = []
var _failures := 0
var _cases: Array = []
var _case_i := 0
var _phase := ""
var _games: Node
var _lobby: Node
var _first_login := ""
var _second_login := ""
var _captured_status := ""
var _ownership_auth := ""
var _ownership_peer: StreamPeerTCP
var _ownership_answered := false
var _saw_progress := false
var _case_started_msec := 0
var _answered_msec := 0
var _started := false

func _check(cond: bool, what: String) -> void:
	if not cond:
		_failures += 1
		printerr("FAIL: " + what)

func _login(mark: String) -> String:
	# Unsigned placeholder with a far-future exp. Not a real login.
	var header := _b64('{"alg":"none","typ":"JWT"}')
	var payload := _b64('{"exp":2000000000,"sub":"%s"}' % mark)
	var sig := _b64("placeholder")
	return "%s.%s.%s" % [header, payload, sig]

func _b64(text: String) -> String:
	var raw := Marshalls.raw_to_base64(text.to_utf8_buffer())
	return raw.replace("+", "-").replace("/", "_").trim_suffix("=")

func _bearer_is(header: String, token: String) -> bool:
	return header == "Bearer " + token

func _init() -> void:
	_cases = [
		{"name": "set_presence_then_restore_session", "entry": "set_presence", "switch": "restore"},
		{"name": "set_presence_then_device_sign_in", "entry": "set_presence", "switch": "device"},
		{"name": "lobby_presence_then_restore_session", "entry": "lobby", "switch": "restore"},
		{"name": "lobby_presence_then_device_sign_in", "entry": "lobby", "switch": "device"},
	]
	var err := _server.listen(LISTEN_PORT, "127.0.0.1")
	if err != OK:
		_check(false, "listen on 127.0.0.1:%d failed (%d)" % [LISTEN_PORT, err])
		quit(1)
		return
	process_frame.connect(_on_frame)

func _on_frame() -> void:
	if not _started:
		_started = true
		_start_case()
	_poll()
	if _phase == "":
		return
	if Time.get_ticks_msec() - _case_started_msec > CASE_LIMIT_MSEC:
		_check(false, "%s timed out in phase %s" % [_case_name(), _phase])
		_next_case()
		return
	if _phase == "wait_ownership" and _ownership_peer != null and not _ownership_answered:
		_switch_sign_in()
		_reply(_ownership_peer, '{"presence_writers":["client","scripted_lobby"]}')
		_ownership_answered = true
		_answered_msec = Time.get_ticks_msec()
		_phase = "wait_progress"
		_poll()
		return
	if _phase == "wait_progress" and _saw_progress:
		_next_case()
		return
	if _phase == "wait_progress" and Time.get_ticks_msec() - _answered_msec >= SETTLE_MSEC:
		_next_case()

func _case_name() -> String:
	if _case_i < 0 or _case_i >= _cases.size():
		return ""
	return str(_cases[_case_i]["name"])

func _start_case() -> void:
	if _case_i >= _cases.size():
		_finish()
		return
	_ownership_peer = null
	_ownership_auth = ""
	_ownership_answered = false
	_saw_progress = false
	_answered_msec = 0
	var spec: Dictionary = _cases[_case_i]
	_first_login = _login("player-a-placeholder")
	_second_login = _login("player-b-placeholder")
	_captured_status = "from-first-" + str(spec["entry"])
	var games := Probe.new()
	games.api_base = "http://127.0.0.1:%d" % LISTEN_PORT
	_games = games
	root.add_child(games)
	games.game_uid = GAME_UID
	games.jwt = _first_login
	var live := games.session_expiry() > int(Time.get_unix_time_from_system()) + int(games.refresh_margin)
	_check(live, _case_name() + " first placeholder login is not a live session")
	if not live:
		_next_case()
		return
	_case_started_msec = Time.get_ticks_msec()
	_phase = "wait_ownership"
	if str(spec["entry"]) == "set_presence":
		games.set_presence(_captured_status)
	else:
		var lobby := LobbyScript.new()
		_lobby = lobby
		root.add_child(lobby)
		# Same JSON parse the lobby socket uses before _on_message.
		var text := JSON.stringify({
			"op": "presence",
			"payload": {
				"status": _captured_status,
				"lobby_id": "lobby-from-first",
				"notice_exp": 2000000000,
				"notice_sig": "notice-signature-placeholder",
			},
		})
		var parsed = JSON.parse_string(text)
		lobby._on_message(parsed)
	print("CASE " + _case_name())

func _switch_sign_in() -> void:
	var spec: Dictionary = _cases[_case_i]
	var games: Node = _games
	if str(spec["switch"]) == "restore":
		games.restore_session_from(_second_login)
	else:
		# Same parse the login socket uses, then the handler that installs the login.
		games._socket = WebSocketPeer.new()
		var text := JSON.stringify({"action": "jwt", "jwt": _second_login, "uid": "player-b-placeholder"})
		var parsed = JSON.parse_string(text)
		games._on_message(parsed)
	var installed: bool = games.jwt == _second_login
	_check(installed, _case_name() + " second sign-in did not replace the login")
	_check(_bearer_is(_ownership_auth, _first_login), _case_name() + " ownership request was not authorized as the first sign-in")

func _poll() -> void:
	while _server.is_connection_available():
		_conns.append({"peer": _server.take_connection(), "buf": PackedByteArray()})
	var i := 0
	while i < _conns.size():
		var conn: Dictionary = _conns[i]
		var peer: StreamPeerTCP = conn["peer"]
		peer.poll()
		if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			_conns.remove_at(i)
			continue
		var available := peer.get_available_bytes()
		if available > 0:
			var buf: PackedByteArray = conn["buf"]
			buf.append_array(peer.get_data(available)[1])
			conn["buf"] = buf
		var req := _parse(conn["buf"])
		if req.is_empty():
			if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
				_conns.remove_at(i)
				continue
			i += 1
			continue
		_on_request(peer, req)
		_conns.remove_at(i)

func _parse(buf: PackedByteArray) -> Dictionary:
	var text := buf.get_string_from_utf8()
	var sep := text.find("\r\n\r\n")
	if sep < 0:
		return {}
	var head := text.substr(0, sep)
	var rest := text.substr(sep + 4)
	var lines := head.split("\r\n")
	if lines.is_empty():
		return {}
	var first := lines[0].split(" ")
	var length := 0
	var auth := ""
	for line in lines:
		var lower := str(line).to_lower()
		if lower.begins_with("content-length:"):
			length = int(str(line).split(":", true, 1)[1].strip_edges())
		elif lower.begins_with("authorization:"):
			auth = str(line).substr(str(line).find(":") + 1).strip_edges()
	if rest.length() < length:
		return {}
	return {
		"method": first[0] if first.size() > 0 else "",
		"path": first[1] if first.size() > 1 else "",
		"auth": auth,
		"body": rest.substr(0, length),
	}

func _on_request(peer: StreamPeerTCP, req: Dictionary) -> void:
	var path := str(req["path"])
	var method := str(req["method"])
	if method == "GET" and path.find("/ownership") >= 0:
		if _ownership_peer == null:
			_ownership_auth = str(req["auth"])
			_ownership_peer = peer
			print("  ownership held for " + _case_name())
			return
		# A later lookup, including one authorized as the replacement sign-in, still allows both writers.
		_reply(peer, '{"presence_writers":["client","scripted_lobby"]}')
		return
	if method == "POST" and path.find("/private/player/progress") >= 0:
		_on_progress(req)
		_reply(peer, '{"ok":true}')
		return
	_reply(peer, '{"ok":false}')

func _on_progress(req: Dictionary) -> void:
	var body = JSON.parse_string(str(req["body"]))
	var kind := ""
	var status := ""
	if typeof(body) == TYPE_DICTIONARY:
		kind = str(body.get("kind", ""))
		status = str(body.get("status", ""))
	if kind != "presence" or status != _captured_status:
		return
	var who := "other"
	if _bearer_is(str(req["auth"]), _first_login):
		who = "first"
	elif _bearer_is(str(req["auth"]), _second_login):
		who = "second"
	print("  progress post for captured status authorized as " + who)
	if not _ownership_answered:
		_check(false, _case_name() + " posted presence before the ownership reply")
	_check(who == "first", _case_name() + " posted the first sign-in's presence as the " + who + " sign-in")
	if str(_cases[_case_i]["entry"]) == "lobby":
		var lobby_id := str(body.get("lobby_id", "")) if typeof(body) == TYPE_DICTIONARY else ""
		var notice := str(body.get("notice_sig", "")) if typeof(body) == TYPE_DICTIONARY else ""
		var notice_exp := int(body.get("notice_exp", 0)) if typeof(body) == TYPE_DICTIONARY else 0
		_check(lobby_id == "lobby-from-first" and notice == "notice-signature-placeholder" and notice_exp == 2000000000, _case_name() + " lobby notice fields were not the ones from the first sign-in")
	_saw_progress = true

func _reply(peer: StreamPeerTCP, json: String) -> void:
	var payload := json.to_utf8_buffer()
	var head := "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % payload.size()
	var bytes := head.to_utf8_buffer()
	bytes.append_array(payload)
	peer.put_data(bytes)
	peer.disconnect_from_host()

func _next_case() -> void:
	_phase = ""
	_drop_nodes()
	_case_i += 1
	if _case_i >= _cases.size():
		_finish()
		return
	_start_case()

func _drop_nodes() -> void:
	if _lobby != null and is_instance_valid(_lobby):
		_lobby.queue_free()
	_lobby = null
	if _games != null and is_instance_valid(_games):
		_games.queue_free()
	_games = null
	_conns.clear()

func _finish() -> void:
	_server.stop()
	if _failures == 0:
		print("presence ownership ok")
		quit(0)
	else:
		printerr("%d presence ownership check(s) failed" % _failures)
		quit(1)
