extends SceneTree

## A local lobby refuses chat but keeps the player seated.
const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")
var seen: Array = []
var failures := 0

func _check(ok: bool, label: String) -> void:
	if not ok:
		printerr("FAIL: ", label, " ", seen)
		failures += 1

func _init() -> void:
	_run.call_deferred()

func _run() -> void:
	var listener := TCPServer.new()
	if listener.listen(0, "127.0.0.1") != OK:
		printerr("FAIL: cannot listen on loopback")
		quit(1)
		return
	var lobby := BlaziumLobby.new()
	root.add_child(lobby)
	lobby.chat_rejected.connect(func(code, msg): seen.append(["chat", code, msg]))
	lobby.lobby_failed.connect(func(msg): seen.append(["failed", msg]))
	lobby.lobby_left.connect(func(): seen.append(["left"]))
	lobby._epoch = GamesScript.session_epoch
	lobby._socket = WebSocketPeer.new()
	_check(lobby._socket.connect_to_url("ws://127.0.0.1:%d/" % listener.get_local_port()) == OK, "connect")
	var server := WebSocketPeer.new()
	var accepted := false
	var sent := false
	var count := 0
	var deadline := Time.get_ticks_msec() + 5000
	while Time.get_ticks_msec() < deadline:
		await process_frame
		if not accepted and listener.is_connection_available():
			accepted = server.accept_stream(listener.take_connection()) == OK
		if not accepted:
			continue
		server.poll()
		if server.get_ready_state() != WebSocketPeer.STATE_OPEN:
			continue
		if not sent and lobby._socket != null and lobby._socket.get_ready_state() == WebSocketPeer.STATE_OPEN:
			sent = true
			lobby._auth_ok = true
			lobby._lobby_id = "pier"
			lobby.send_chat("first")
			lobby.send_chat("second")
		while server.get_available_packet_count() > 0:
			var request: Dictionary = JSON.parse_string(server.get_packet().get_string_from_utf8())
			_check(request.op == "chat_lobby" and request.lobby == "pier", "chat request")
			var ok := count > 0
			var error = null if ok else {"code": "CHAT_REJECTED", "msg": "Chat is off for class projects"}
			server.send_text(JSON.stringify({"v": 1, "id": request.id, "ok": ok, "err": error, "payload": {} if ok else null}))
			count += 1
		if count == 2 and lobby._pending.is_empty():
			break
	_check(count == 2 and lobby._pending.is_empty(), "received both replies")
	_check(seen == [["chat", "CHAT_REJECTED", "Chat is off for class projects"], ["failed", "Chat is off for class projects"]], "refusal then compatibility signal")
	_check(lobby.current_lobby_id() == "pier" and lobby.is_open(), "still seated")
	seen.clear()
	# The page also relays the raw message. Ignore answers to other scripts and duplicate replies.
	lobby._expect_reply({"data": {"request_id": "page"}}, "chat_lobby")
	var refusal := {"id": "page", "ok": false, "err": {"code": "CHAT_REJECTED", "msg": "Chat message rejected by script"}}
	lobby._on_page_message(refusal)
	lobby._on_page_message(refusal)
	_check(seen == [["chat", "CHAT_REJECTED", "Chat message rejected by script"], ["failed", "Chat message rejected by script"]], "page refusal once")
	seen.clear()
	lobby._remember("busy", "chat_lobby", "")
	lobby._on_page_message({"id": "busy", "ok": false, "err": {"code": "BUSY", "msg": "Later"}})
	lobby._on_page_message({"id": "other", "ok": false, "err": {"code": "CHAT_REJECTED"}})
	_check(seen == [["failed", "Later"]], "other errors keep their old routing")
	lobby.forget_session()
	server.close()
	listener.stop()
	lobby.free()
	if failures == 0:
		print("lobby chat refusal ok")
	quit(1 if failures > 0 else 0)
