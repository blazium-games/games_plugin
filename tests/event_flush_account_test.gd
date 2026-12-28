extends SceneTree

## Events taken off the queue for one player must not be posted with a later player's login.
##
## Run with Blazium 0.6.927 (Godot 4.3) from a project that contains addons/blazium_games:
##   blazium --headless --path <project> --script res://tests/event_flush_account_test.gd
## The process exits 0 only when every check below passes. Until the flush keeps a batch with
## the sign-in that owned it, the cross-account checks fail and the process exits 1.

const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")
const GAME_UID := "11111111-1111-4111-8111-111111111111"
const PREV_TOKEN := "placeholder-login-prev"
const NEXT_TOKEN := "placeholder-login-next"
const PREV_EVENT := "evt_prev_player"
const NEXT_EVENT := "evt_next_player"
const PREV_FIELD := "field_prev_player_marker"
const NEXT_FIELD := "field_next_player_marker"

var failures := 0
var server := TCPServer.new()
var port := 0

class LocalGames:
	extends GamesScript
	var api_base := "http://127.0.0.1:9"
	func _init() -> void:
		auto_refresh_config = false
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
	raw = raw.replace("\n", "").replace("+", "-").replace("/", "_")
	while raw.ends_with("="):
		raw = raw.substr(0, raw.length() - 1)
	return raw

func _placeholder_jwt(sub: String) -> String:
	var header := _b64url('{"alg":"none","typ":"JWT"}')
	var payload := _b64url('{"exp":4102444800,"sub":"%s"}' % sub)
	return header + "." + payload + ".placeholder"

func _login_message(games: GamesScript, token: String) -> void:
	games._socket = WebSocketPeer.new()
	games._on_message({"action": "jwt", "jwt": token, "uid": "uid-" + token})

func _new_games() -> LocalGames:
	var games := LocalGames.new()
	games.api_base = "http://127.0.0.1:%d" % port
	root.add_child(games)
	games.game_uid = GAME_UID
	games.event_flush_seconds = 0.0
	games.persist_session = false
	games.use_signed_in_events = true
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

func _reply(peer: StreamPeerTCP, status_line: String) -> void:
	peer.poll()
	var text := "HTTP/1.1 %s\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}" % status_line
	peer.put_data(text.to_utf8_buffer())

func _wait_until_idle(games: GamesScript, frames: int) -> bool:
	for _i in frames:
		if not games._event_flushing:
			return true
		await process_frame
	return not games._event_flushing

func _crossed(req: Dictionary, token: String, marker: String) -> bool:
	return str(req.get("auth", "")).find(token) >= 0 and str(req.get("body", "")).find(marker) >= 0

func _is_progress_post(req: Dictionary) -> bool:
	return str(req.get("request_line", "")).begins_with("POST /private/player/progress ")

func _drop_games(games: Node) -> void:
	if is_instance_valid(games):
		games.queue_free()
	for _i in 3:
		while server.is_connection_available():
			var extra := server.take_connection()
			extra.disconnect_from_host()
		await process_frame

## Sign in, queue one event, and flush. Returns the games node and the accepted post, or fails the check.
func _start_flush(token: String, event_name: String, field: String) -> Dictionary:
	var games := _new_games()
	_login_message(games, token)
	games.queue_event(event_name, {"marker": field})
	games.flush_events()
	var peer := await _accept(90)
	if peer == null:
		_check(false, "flush opened a local progress post for " + event_name)
		return {"games": games, "peer": null, "req": {}}
	var req := await _read_request(peer, 90)
	var ok := bool(req.get("complete", false)) and _is_progress_post(req) and _crossed(req, token, field)
	_check(ok, "in-flight post carries %s with that player's login" % event_name)
	if not ok:
		printerr("  request was: %s auth=%s body=%s" % [req.get("request_line", ""), req.get("auth", ""), req.get("body", "")])
	return {"games": games, "peer": peer, "req": req}

func _finish_then_flush_again(games: GamesScript, peer: StreamPeerTCP, status_line: String, close_without_status: bool) -> Dictionary:
	if close_without_status:
		peer.disconnect_from_host()
	else:
		_reply(peer, status_line)
	var idle := await _wait_until_idle(games, 90)
	_check(idle, "flush callback finished after " + status_line)
	games.flush_events()
	var again := await _accept(45)
	if again == null:
		return {"req": {}}
	var req := await _read_request(again, 90)
	again.disconnect_from_host()
	return {"req": req}

func _init() -> void:
	call_deferred("_main")

func _main() -> void:
	ProjectSettings.set_setting("blazium/game/game_uid", GAME_UID)
	var err := server.listen(0, "127.0.0.1")
	if err != OK:
		printerr("FAIL: local progress stand-in did not listen")
		quit(1)
		return
	port = server.get_local_port()
	await _run()
	server.stop()
	if failures == 0:
		print("event flush account tests ok")
	else:
		printerr("event flush account tests: %d failed" % failures)
	quit(1 if failures > 0 else 0)

func _run() -> void:
	await _same_account_retries_after_500()
	await _switch_then_status("login message then 500", "500 Internal Server Error", false, "message")
	await _switch_then_status("login message then 429", "429 Too Many Requests", false, "message")
	await _switch_then_status("login message then 503", "503 Service Unavailable", false, "message")
	await _switch_then_status("login message then connection drop", "", true, "message")
	await _switch_then_status("login message then status 0", "0 Incomplete", false, "message")
	await _switch_then_status("restore_session_from then 500", "500 Internal Server Error", false, "restore")
	await _auto_queue_then_switch()
	await _tick_then_switch()
	await _hundred_slice_then_switch()
	await _reenter_before_header_is_built()
	await _sync_error_callback_after_switch()
	await _refused_status_is_not_requeued("401 Unauthorized")
	await _refused_status_is_not_requeued("400 Bad Request")
	await _success_after_switch_does_not_repost()

func _same_account_retries_after_500() -> void:
	print("-- same account retries a 500 with the same login")
	var started: Dictionary = await _start_flush(PREV_TOKEN, PREV_EVENT, PREV_FIELD)
	var games: LocalGames = started["games"]
	var peer: StreamPeerTCP = started["peer"]
	if peer == null:
		await _drop_games(games)
		return
	var second: Dictionary = await _finish_then_flush_again(games, peer, "500 Internal Server Error", false)
	var req: Dictionary = second["req"]
	var ok := bool(req.get("complete", false)) and _is_progress_post(req) and _crossed(req, PREV_TOKEN, PREV_FIELD)
	_check(ok, "same login retries the batch after a 500")
	if not ok:
		printerr("  retry was: %s auth=%s body=%s" % [req.get("request_line", ""), req.get("auth", ""), req.get("body", "")])
	await _drop_games(games)

func _switch_to_next(games: GamesScript, how: String) -> void:
	if how == "restore":
		var token := _placeholder_jwt("next-player")
		games.set_meta("next_token", token)
		games.restore_session_from(token)
	else:
		games.set_meta("next_token", NEXT_TOKEN)
		_login_message(games, NEXT_TOKEN)

func _switch_then_status(label: String, status_line: String, close_without_status: bool, how: String) -> void:
	print("-- " + label)
	var started: Dictionary = await _start_flush(PREV_TOKEN, PREV_EVENT, PREV_FIELD)
	var games: LocalGames = started["games"]
	var peer: StreamPeerTCP = started["peer"]
	if peer == null:
		await _drop_games(games)
		return
	# The post for the previous player is on the wire. Sign-in of the next player happens
	# before that post's failure is delivered.
	_switch_to_next(games, how)
	var next_token := str(games.get_meta("next_token"))
	_check(games.jwt == next_token, label + " replaced the login")
	_check(games._event_queue.is_empty(), label + " cleared the visible queue")
	if close_without_status:
		peer.disconnect_from_host()
	else:
		_reply(peer, status_line)
	var idle := await _wait_until_idle(games, 90)
	_check(idle, label + " finished the failure callback")
	games.queue_event(NEXT_EVENT, {"marker": NEXT_FIELD})
	games.flush_events()
	var again := await _accept(60)
	if again == null:
		_check(false, label + " still sends the next player's own event")
		await _drop_games(games)
		return
	var req := await _read_request(again, 90)
	again.disconnect_from_host()
	var sends_prev := _crossed(req, next_token, PREV_FIELD) or _crossed(req, next_token, PREV_EVENT)
	var sends_next := _crossed(req, next_token, NEXT_FIELD) and _is_progress_post(req)
	_check(not sends_prev, label + " does not post the previous batch with the next login")
	_check(sends_next, label + " still posts an event queued by the next player")
	if sends_prev or not sends_next:
		printerr("  follow-up was: %s auth=%s body=%s" % [req.get("request_line", ""), req.get("auth", ""), req.get("body", "")])
	await _drop_games(games)

func _auto_queue_then_switch() -> void:
	print("-- queue_event flushes at 20 and that batch stays with the signer")
	var games := _new_games()
	_login_message(games, PREV_TOKEN)
	for i in 20:
		games.queue_event(PREV_EVENT, {"marker": PREV_FIELD, "i": i})
	var peer := await _accept(90)
	if peer == null:
		_check(false, "the 20th queue_event posted a batch")
		await _drop_games(games)
		return
	var req := await _read_request(peer, 90)
	_check(bool(req.get("complete", false)) and _crossed(req, PREV_TOKEN, PREV_FIELD), "auto flush posted the previous player's batch")
	_switch_to_next(games, "message")
	_reply(peer, "500 Internal Server Error")
	await _wait_until_idle(games, 90)
	games.flush_events()
	var again := await _accept(60)
	var follow := {}
	if again != null:
		follow = await _read_request(again, 90)
		again.disconnect_from_host()
	_check(not _crossed(follow, NEXT_TOKEN, PREV_FIELD), "auto-flush batch is not retried as the next player")
	await _drop_games(games)

func _tick_then_switch() -> void:
	print("-- _tick_events flushes and that batch stays with the signer")
	var games := _new_games()
	_login_message(games, PREV_TOKEN)
	games.event_flush_seconds = 5.0
	games.queue_event(PREV_EVENT, {"marker": PREV_FIELD})
	games._tick_events(5.0)
	var peer := await _accept(90)
	if peer == null:
		_check(false, "_tick_events posted a batch")
		await _drop_games(games)
		return
	var req := await _read_request(peer, 90)
	_check(bool(req.get("complete", false)) and _crossed(req, PREV_TOKEN, PREV_FIELD), "timer flush posted the previous player's batch")
	_switch_to_next(games, "message")
	_reply(peer, "429 Too Many Requests")
	await _wait_until_idle(games, 90)
	games.event_flush_seconds = 0.0
	games.flush_events()
	var again := await _accept(60)
	var follow := {}
	if again != null:
		follow = await _read_request(again, 90)
		again.disconnect_from_host()
	_check(not _crossed(follow, NEXT_TOKEN, PREV_FIELD), "timer batch is not retried as the next player")
	await _drop_games(games)

func _hundred_slice_then_switch() -> void:
	print("-- a 100-event slice stays with the signer")
	var games := _new_games()
	_login_message(games, PREV_TOKEN)
	games._event_flushing = true
	for i in 120:
		games.queue_event("evt_prev_%03d" % i, {"marker": PREV_FIELD})
	games._event_flushing = false
	_check(games._event_queue.size() == 120, "events can pile up while a flush is in flight")
	games.flush_events()
	var peer := await _accept(90)
	if peer == null:
		_check(false, "flush posted the first 100 events")
		await _drop_games(games)
		return
	var req := await _read_request(peer, 90)
	var body := str(req.get("body", ""))
	var sliced := bool(req.get("complete", false)) and body.find("evt_prev_000") >= 0 and body.find("evt_prev_099") >= 0 and body.find("evt_prev_100") < 0
	_check(sliced and _crossed(req, PREV_TOKEN, PREV_FIELD), "flush posts only the first 100 events for the current login")
	_switch_to_next(games, "message")
	_reply(peer, "500 Internal Server Error")
	await _wait_until_idle(games, 90)
	games.flush_events()
	var again := await _accept(60)
	var follow := {}
	if again != null:
		follow = await _read_request(again, 90)
		again.disconnect_from_host()
	var follow_body := str(follow.get("body", ""))
	var leaked := str(follow.get("auth", "")).find(NEXT_TOKEN) >= 0 and (follow_body.find("evt_prev_000") >= 0 or follow_body.find(PREV_FIELD) >= 0)
	_check(not leaked, "the 100-event slice is not posted with the next login")
	await _drop_games(games)

func _reenter_before_header_is_built() -> void:
	print("-- login read for the outgoing post is the login that owned the batch")
	var games := _new_games()
	_login_message(games, PREV_TOKEN)
	games.queue_event(PREV_EVENT, {"marker": PREV_FIELD})
	# A lambda assignment does not write back to a captured bool, so the flag lives in a dictionary.
	var entered := {"request": false}
	games.child_entered_tree.connect(func(child: Node) -> void:
		if not (child is HTTPRequest) or bool(entered["request"]):
			return
		entered["request"] = true
		# Runs after the batch is removed and before HTTPRequest.request reads jwt.
		_login_message(games, NEXT_TOKEN)
	)
	games.flush_events()
	_check(bool(entered["request"]), "flush adds the request node before the post is built")
	var peer := await _accept(90)
	var req := {}
	if peer != null:
		req = await _read_request(peer, 90)
		_reply(peer, "200 OK")
		await _wait_until_idle(games, 90)
		peer.disconnect_from_host()
	_check(not _crossed(req, NEXT_TOKEN, PREV_FIELD), "the post is not sent with a login that replaced the owner while the request was built")
	if _crossed(req, NEXT_TOKEN, PREV_FIELD):
		printerr("  post was: %s auth=%s body=%s" % [req.get("request_line", ""), req.get("auth", ""), req.get("body", "")])
	await _drop_games(games)

func _sync_error_callback_after_switch() -> void:
	print("-- a request() error reported on the next frame is not retried as the next player")
	var games := _new_games()
	_login_message(games, PREV_TOKEN)
	games.queue_event(PREV_EVENT, {"marker": PREV_FIELD})
	# Host shorter than HTTPClient's minimum. connect_to_host fails before any socket, and the
	# completion is deferred to the next message flush.
	games.api_base = "http://x"
	games.flush_events()
	_login_message(games, NEXT_TOKEN)
	games.api_base = "http://127.0.0.1:%d" % port
	# request() queues request_completed for the next message flush. Wait until that
	# handler has put the batch back, then flush again.
	await process_frame
	await process_frame
	games.queue_event(NEXT_EVENT, {"marker": NEXT_FIELD})
	games.flush_events()
	var peer := await _accept(60)
	var req := {}
	if peer != null:
		req = await _read_request(peer, 90)
		_reply(peer, "200 OK")
		peer.disconnect_from_host()
	else:
		_check(false, "sync-error path still sends the next player's own event")
		await _drop_games(games)
		return
	_check(not _crossed(req, NEXT_TOKEN, PREV_FIELD), "sync request failure does not replay the previous batch as the next player")
	_check(_crossed(req, NEXT_TOKEN, NEXT_FIELD), "sync request failure still allows the next player's event")
	if _crossed(req, NEXT_TOKEN, PREV_FIELD) or not _crossed(req, NEXT_TOKEN, NEXT_FIELD):
		printerr("  post was: %s auth=%s body=%s" % [req.get("request_line", ""), req.get("auth", ""), req.get("body", "")])
	await _drop_games(games)

func _refused_status_is_not_requeued(status_line: String) -> void:
	print("-- " + status_line + " drops the batch")
	var started: Dictionary = await _start_flush(PREV_TOKEN, PREV_EVENT, PREV_FIELD)
	var games: LocalGames = started["games"]
	var peer: StreamPeerTCP = started["peer"]
	if peer == null:
		await _drop_games(games)
		return
	_reply(peer, status_line)
	await _wait_until_idle(games, 90)
	_check(games._event_queue.is_empty(), status_line + " does not put the batch back")
	games.flush_events()
	var again := await _accept(20)
	_check(again == null, status_line + " is not sent again")
	if again != null:
		again.disconnect_from_host()
	await _drop_games(games)

func _success_after_switch_does_not_repost() -> void:
	print("-- a completed post is not replayed after the next sign-in")
	var started: Dictionary = await _start_flush(PREV_TOKEN, PREV_EVENT, PREV_FIELD)
	var games: LocalGames = started["games"]
	var peer: StreamPeerTCP = started["peer"]
	if peer == null:
		await _drop_games(games)
		return
	_switch_to_next(games, "message")
	_reply(peer, "200 OK")
	await _wait_until_idle(games, 90)
	games.queue_event(NEXT_EVENT, {"marker": NEXT_FIELD})
	games.flush_events()
	var again := await _accept(60)
	if again == null:
		_check(false, "next player can post after a successful flush")
		await _drop_games(games)
		return
	var req := await _read_request(again, 90)
	again.disconnect_from_host()
	_check(not _crossed(req, NEXT_TOKEN, PREV_FIELD), "a successful post is not sent again as the next player")
	_check(_crossed(req, NEXT_TOKEN, NEXT_FIELD), "the next player's event is what the follow-up post contains")
	await _drop_games(games)
