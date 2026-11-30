extends SceneTree

## Playtime seconds accumulated for one sign-in must not be posted under a login that
## replaced it while the heartbeat was adding its HTTP request node.
##
## Run with Godot 4.7 (this project’s config/features) from the repository root:
##   godot --headless --path . --script res://tests/playtime_reentry_test.gd
## The process exits 0 only when every check below passes. Until the heartbeat
## captures the login before add_child and drops those seconds when that login
## generation is no longer current, the reentry checks fail and the process exits 1.
##
## Same window, also covered here: transfer_item / _item reads the login after
## add_child and would authorize the previous call’s item body as the replacement.
##
## Not covered here, because they do not post a payload already taken from the
## previous player:
##   refresh_session and request_chat_token read jwt after add_child, then discard
##   the reply if the generation changed, but the body is not the previous player’s
##   stored data.
##   ownership and progress (the GET) read jwt after add_child and query whoever
##   is current; they do not write the previous player’s data.
##   record_standard_batch computes its anonymous flag before add_child and sends
##   no login.
##   report_bug, bug notices, patch notices, logout, request_scoped_token,
##   flush_events, set_presence, apply_lobby_presence, and _progress capture the
##   login (or refuse a generation change) before the request is sent.
##   server_progress and _server_progress authorize with the server key.
##   BlaziumLobby._ask_service, BlaziumIce.fetch_ice, and BlaziumSapi._send take
##   the credential they send before add_child.

const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")
const GAME_UID := "11111111-1111-4111-8111-111111111111"
const PREV_TOKEN := "placeholder-login-prev"
const NEXT_TOKEN := "placeholder-login-next"

class LocalGames:
	extends GamesScript
	var api_base := ""
	func _api() -> String:
		return api_base

var failures := 0
var server := TCPServer.new()
var port := 0

func _check(cond: bool, what: String) -> void:
	if cond:
		print("PASS: " + what)
	else:
		failures += 1
		printerr("FAIL: " + what)

func _b64url(text: String) -> String:
	var raw := Marshalls.raw_to_base64(text.to_utf8_buffer())
	raw = raw.replace("\n", "").replace("+", "-").replace("/", "_")
	while raw.ends_with("="):
		raw = raw.substr(0, raw.length() - 1)
	return raw

func _placeholder_jwt(sub: String) -> String:
	var header := _b64url('{"alg":"none","typ":"JWT"}')
	var payload := _b64url('{"exp":4102444800,"sub":"%s"}' % sub)
	return header + "." + payload + ".placeholder"

func _login_message(games, token: String) -> void:
	games._socket = WebSocketPeer.new()
	games._on_message({"action": "jwt", "jwt": token, "uid": "uid-" + token})

func _new_games() -> LocalGames:
	var games := LocalGames.new()
	games.api_base = "http://127.0.0.1:%d" % port
	root.add_child(games)
	games.game_uid = GAME_UID
	games.persist_session = false
	games.event_flush_seconds = 0.0
	return games

func _parse_request(buf: PackedByteArray) -> Dictionary:
	var text := buf.get_string_from_utf8()
	var sep := text.find("\r\n\r\n")
	if sep < 0:
		return {"complete": false}
	var head := text.substr(0, sep)
	var body := text.substr(sep + 4)
	var length := -1
	var auth := ""
	var lines := head.split("\r\n")
	var request_line := lines[0] if not lines.is_empty() else ""
	for i in range(1, lines.size()):
		var line: String = lines[i]
		var colon := line.find(":")
		if colon < 1:
			continue
		var name := line.substr(0, colon).strip_edges().to_lower()
		var value := line.substr(colon + 1).strip_edges()
		if name == "content-length":
			length = value.to_int()
		elif name == "authorization":
			auth = value
	if length < 0 or body.to_utf8_buffer().size() < length:
		return {"complete": false}
	body = body.to_utf8_buffer().slice(0, length).get_string_from_utf8()
	return {
		"complete": true,
		"request_line": request_line,
		"auth": auth,
		"body": body,
	}

func _accept(frames: int) -> StreamPeerTCP:
	for _i in frames:
		if server.is_connection_available():
			return server.take_connection()
		await process_frame
	return null

func _read_request(peer: StreamPeerTCP, frames: int) -> Dictionary:
	var buf := PackedByteArray()
	for _i in frames:
		peer.poll()
		var avail := peer.get_available_bytes()
		if avail > 0:
			var got: Array = peer.get_data(avail)
			if int(got[0]) == OK:
				buf.append_array(got[1])
		var parsed := _parse_request(buf)
		if bool(parsed.get("complete", false)):
			return parsed
		await process_frame
	return {"complete": false, "request_line": "", "auth": "", "body": buf.get_string_from_utf8()}

func _reply(peer: StreamPeerTCP) -> void:
	peer.poll()
	var text := "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
	peer.put_data(text.to_utf8_buffer())

func _drop_games(games: Node) -> void:
	if is_instance_valid(games):
		games.queue_free()
	for _i in 3:
		while server.is_connection_available():
			var extra := server.take_connection()
			extra.disconnect_from_host()
		await process_frame

func _body_json(req: Dictionary) -> Dictionary:
	var parsed = JSON.parse_string(str(req.get("body", "")))
	if typeof(parsed) != TYPE_DICTIONARY:
		return {}
	return parsed

func _is_playtime(req: Dictionary) -> bool:
	return str(req.get("request_line", "")).begins_with("POST /private/library/%s/playtime " % GAME_UID)

func _is_transfer(req: Dictionary) -> bool:
	return str(req.get("request_line", "")).begins_with("POST /private/items/transfer ")

func _auth_is(req: Dictionary, token: String) -> bool:
	return str(req.get("auth", "")) == "Bearer " + token

func _take_playtime(frames: int) -> Dictionary:
	var peer := await _accept(frames)
	if peer == null:
		return {"sent": false}
	var req := await _read_request(peer, frames)
	_reply(peer)
	peer.disconnect_from_host()
	return {"sent": true, "req": req}

## how: "message" runs the login-socket handler; "restore" runs restore_session_from;
## "assign" writes the public jwt field and does not bump the login generation.
func _replace_login(games, how: String) -> String:
	if how == "restore":
		var token := _placeholder_jwt("player-b")
		games.restore_session_from(token)
		return token
	if how == "assign":
		games.jwt = NEXT_TOKEN
		return NEXT_TOKEN
	_login_message(games, NEXT_TOKEN)
	return NEXT_TOKEN

func _arm(games, signal_name: String, how: String) -> Dictionary:
	var entered := {"request": false, "next": "", "signal_name": signal_name}
	var swap := func(node: Node) -> void:
		if bool(entered["request"]) or not (node is HTTPRequest):
			return
		entered["request"] = true
		entered["next"] = _replace_login(games, how)
	entered["callback"] = swap
	if signal_name == "node_added":
		games.get_tree().node_added.connect(swap)
	else:
		games.child_entered_tree.connect(swap)
	return entered

func _disarm(games, entered: Dictionary) -> void:
	var callback: Callable = entered.get("callback", Callable())
	if not callback.is_valid():
		return
	if str(entered.get("signal_name", "")) == "node_added":
		var tree: SceneTree = games.get_tree()
		if tree != null and tree.node_added.is_connected(callback):
			tree.node_added.disconnect(callback)
	elif is_instance_valid(games) and games.child_entered_tree.is_connected(callback):
		games.child_entered_tree.disconnect(callback)
	entered["callback"] = Callable()

func _init() -> void:
	call_deferred("_main")

func _main() -> void:
	var err := server.listen(0, "127.0.0.1")
	if err != OK:
		printerr("FAIL: local playtime stand-in did not listen")
		quit(1)
		return
	port = server.get_local_port()
	await _run()
	server.stop()
	if failures == 0:
		print("playtime reentry tests ok")
	else:
		printerr("playtime reentry tests: %d failed" % failures)
	quit(1 if failures > 0 else 0)

func _run() -> void:
	await _posts_owned_seconds(120)
	await _caps_at_five_minutes()
	await _below_minute_does_not_post()
	await _sign_in_after_request_keeps_owner()
	await _reentry_sign_in("child_entered_tree", "message", 180.0, true)
	await _reentry_sign_in("node_added", "message", 240.0, true)
	await _reentry_sign_in("child_entered_tree", "restore", 180.0, false)
	await _reentry_sign_in("child_entered_tree", "message", 480.0, false)
	await _jwt_reread_after_add_uses_replacement()
	await _transfer_reentry()

func _posts_owned_seconds(seconds: int) -> void:
	print("-- heartbeat posts the signed-in player's seconds")
	var games := _new_games()
	_login_message(games, PREV_TOKEN)
	games._process(float(seconds))
	var got: Dictionary = await _take_playtime(90)
	var req: Dictionary = got.get("req", {})
	var body := _body_json(req)
	var ok: bool = bool(got.get("sent", false)) and bool(req.get("complete", false)) and _is_playtime(req) and _auth_is(req, PREV_TOKEN) and int(body.get("seconds", -1)) == seconds
	_check(ok, "a %d second heartbeat is posted with that player's login" % seconds)
	if not ok:
		printerr("  request was: %s body=%s auth_matches_prev=%s" % [req.get("request_line", ""), req.get("body", ""), _auth_is(req, PREV_TOKEN)])
	await _drop_games(games)

func _caps_at_five_minutes() -> void:
	print("-- heartbeat caps one post at 300 seconds")
	var games := _new_games()
	_login_message(games, PREV_TOKEN)
	games._tick_playtime(480.0)
	var got: Dictionary = await _take_playtime(90)
	var req: Dictionary = got.get("req", {})
	var body := _body_json(req)
	var ok: bool = bool(got.get("sent", false)) and _is_playtime(req) and _auth_is(req, PREV_TOKEN) and int(body.get("seconds", -1)) == 300
	_check(ok, "480 accumulated seconds are posted as 300 for that player")
	if not ok:
		printerr("  request was: %s body=%s" % [req.get("request_line", ""), req.get("body", "")])
	await _drop_games(games)

func _below_minute_does_not_post() -> void:
	print("-- less than a minute is not posted")
	var games := _new_games()
	_login_message(games, PREV_TOKEN)
	games._process(59.0)
	var got: Dictionary = await _take_playtime(20)
	_check(not bool(got.get("sent", false)), "59 seconds does not open a playtime post")
	await _drop_games(games)

func _sign_in_after_request_keeps_owner() -> void:
	print("-- a sign-in after the request is built does not retarget that post")
	var games := _new_games()
	_login_message(games, PREV_TOKEN)
	games._process(120.0)
	_login_message(games, NEXT_TOKEN)
	_check(games.jwt == NEXT_TOKEN, "later sign-in replaced the stored login")
	var got: Dictionary = await _take_playtime(90)
	var req: Dictionary = got.get("req", {})
	var body := _body_json(req)
	var ok: bool = bool(got.get("sent", false)) and _is_playtime(req) and _auth_is(req, PREV_TOKEN) and int(body.get("seconds", -1)) == 120
	_check(ok, "the post already built stays with the player who accumulated the seconds")
	if not ok:
		printerr("  request was: %s body=%s auth_matches_prev=%s auth_matches_next=%s" % [req.get("request_line", ""), req.get("body", ""), _auth_is(req, PREV_TOKEN), _auth_is(req, NEXT_TOKEN)])
	await _drop_games(games)

## signal_name is the engine notification add_child emits before it returns.
## through_process uses _process, the loop that runs the heartbeat.
func _reentry_sign_in(signal_name: String, how: String, delta: float, through_process: bool) -> void:
	var posted := int(delta)
	if posted > 300:
		posted = 300
	var label := "%s %s during add replaces the login before a %d second post" % [signal_name, how, posted]
	print("-- " + label)
	var games := _new_games()
	_login_message(games, PREV_TOKEN)
	var entered := _arm(games, signal_name, how)
	var gen_before: int = games._login_gen
	if through_process:
		games._process(delta)
	else:
		games._tick_playtime(delta)
	_check(bool(entered["request"]), label + " runs while the request node is entering")
	var next := str(entered["next"])
	_check(games.jwt == next and games._login_gen != gen_before, label + " installed the replacement login")
	var got: Dictionary = await _take_playtime(90)
	var req: Dictionary = got.get("req", {})
	var sent: bool = bool(got.get("sent", false)) and bool(req.get("complete", false)) and _is_playtime(req)
	var body := _body_json(req)
	var crossed: bool = sent and _auth_is(req, next) and int(body.get("seconds", -1)) == posted
	_check(not sent, label + " drops those seconds instead of posting them")
	_check(not crossed, label + " does not authorize the previous seconds as the replacement")
	if sent or crossed:
		printerr("  request was: %s body=%s auth_matches_next=%s" % [req.get("request_line", ""), req.get("body", ""), _auth_is(req, next)])
	# Seconds kept for the player who is signed in now are still reported later.
	_disarm(games, entered)
	games._tick_playtime(75.0)
	var follow: Dictionary = await _take_playtime(90)
	var follow_req: Dictionary = follow.get("req", {})
	var follow_body := _body_json(follow_req)
	var follow_ok: bool = bool(follow.get("sent", false)) and _is_playtime(follow_req) and _auth_is(follow_req, next) and int(follow_body.get("seconds", -1)) == 75
	_check(follow_ok, label + " still posts seconds the replacement player accumulates afterward")
	if not follow_ok:
		printerr("  follow-up was: %s body=%s auth_matches_next=%s" % [follow_req.get("request_line", ""), follow_req.get("body", ""), _auth_is(follow_req, next)])
	_disarm(games, entered)
	await _drop_games(games)

## The generation is unchanged, so a check that only compares _login_gen still
## reaches the request. The header must be the login captured before add_child,
## not a second read of jwt.
func _jwt_reread_after_add_uses_replacement() -> void:
	print("-- jwt written during add without a new generation is not what the post authorizes")
	var games := _new_games()
	_login_message(games, PREV_TOKEN)
	var gen_before: int = games._login_gen
	var entered := _arm(games, "child_entered_tree", "assign")
	games._process(150.0)
	_check(bool(entered["request"]), "assigning jwt runs while the request node is entering")
	_check(games.jwt == NEXT_TOKEN and games._login_gen == gen_before, "the public login changed and the generation did not")
	var got: Dictionary = await _take_playtime(90)
	var req: Dictionary = got.get("req", {})
	var sent: bool = bool(got.get("sent", false)) and bool(req.get("complete", false)) and _is_playtime(req)
	var body := _body_json(req)
	var seconds_ok := sent and int(body.get("seconds", -1)) == 150
	var as_prev := sent and _auth_is(req, PREV_TOKEN)
	var as_next := sent and _auth_is(req, NEXT_TOKEN)
	# Dropping the post is also correct. Authorizing the replacement is not.
	# Authorizing the captured login is correct only together with that player's seconds.
	var ok: bool = (not sent) or (as_prev and seconds_ok and not as_next)
	_check(ok, "the post is dropped or authorized as the login captured before add")
	_check(not as_next, "the post is not authorized as the login read again after add")
	if not ok or as_next:
		printerr("  request was: %s body=%s auth_matches_prev=%s auth_matches_next=%s" % [req.get("request_line", ""), req.get("body", ""), as_prev, as_next])
	_disarm(games, entered)
	await _drop_games(games)

func _transfer_reentry() -> void:
	print("-- item transfer started for one login is not authorized as the replacement")
	var games := _new_games()
	_login_message(games, PREV_TOKEN)
	var entered := _arm(games, "child_entered_tree", "message")
	var gen_before: int = games._login_gen
	games.transfer_item(["item-from-first-player"], "deposit", "request-from-first")
	_check(bool(entered["request"]), "transfer adds the request node before the post is built")
	var next := str(entered["next"])
	_check(games.jwt == next and games._login_gen != gen_before, "transfer reentry installed the replacement login")
	var got: Dictionary = await _take_playtime(90)
	var req: Dictionary = got.get("req", {})
	var sent: bool = bool(got.get("sent", false)) and bool(req.get("complete", false)) and _is_transfer(req)
	var body := _body_json(req)
	var ids: Array = body.get("item_ids", [])
	var previous_body := sent and ids.has("item-from-first-player") and str(body.get("request_id", "")) == "request-from-first"
	var as_next := sent and _auth_is(req, next)
	var as_prev := sent and _auth_is(req, PREV_TOKEN)
	var ok: bool = (not sent) or (as_prev and previous_body and not as_next)
	_check(ok, "the transfer is dropped or authorized as the login captured before add")
	_check(not as_next, "the transfer is not authorized as the login read again after add")
	if not ok or as_next:
		printerr("  request was: %s body=%s auth_matches_prev=%s auth_matches_next=%s" % [req.get("request_line", ""), req.get("body", ""), as_prev, as_next])
	_disarm(games, entered)
	await _drop_games(games)
