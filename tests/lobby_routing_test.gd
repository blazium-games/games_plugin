extends SceneTree

## Feeds lobby server messages to BlaziumLobby and checks which signal each one reaches.
## Run from a project that has addons/blazium_games: blazium --headless --script tests/lobby_routing_test.gd

const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")
var failures := 0
var seen: Array = []

func _check(cond: bool, what: String) -> void:
	if not cond:
		failures += 1
		printerr("FAIL: " + what)

func _init() -> void:
	var lobby := BlaziumLobby.new()
	root.add_child(lobby)
	lobby.lobby_list_received.connect(func(rows): seen.append(["list", rows]))
	lobby.lobby_event.connect(func(ev, p): seen.append(["event", ev, p]))
	lobby.lobby_state_changed.connect(func(s): seen.append(["state", s]))
	lobby.chat_received.connect(func(sender, text, meta): seen.append(["chat", sender, text, meta]))
	lobby.action_replied.connect(func(a, r): seen.append(["replied", a, r]))
	lobby.action_refused.connect(func(a, c, m): seen.append(["refused", a, c, m]))
	lobby.lobby_data_received.connect(func(d): seen.append(["data", d]))
	lobby.lobby_created.connect(func(id): seen.append(["created", id]))
	var seats: Array = []
	lobby.seated.connect(func(peers): seats.append(peers))
	lobby.lobby_failed.connect(func(m): seen.append(["failed", m]))
	lobby.peer_joined.connect(func(id): seen.append(["peer_joined", id]))

	# Authorized.
	lobby._on_message({"v": 1, "id": "1", "ok": true, "err": null, "payload": {"user_id": "peer-a", "op": "authorized"}})
	lobby._on_message({"v": 1, "id": "1", "op": "authorized", "payload": {"user_id": "peer-a"}})
	_check(lobby._auth_ok, "authorized sets _auth_ok")
	_check(lobby.my_peer_id() == "peer-a", "peer id from authorized")
	_check(seen.is_empty(), "authorized emits nothing: %s" % [seen])

	# A create reply records the lobby.
	lobby._inflight_id = "2"
	lobby._inflight_op = "create_lobby"
	lobby._on_message({"v": 1, "id": "2", "ok": true, "payload": {"lobby_id": "L1", "peers": ["peer-a"]}})
	_check(lobby.current_lobby_id() == "L1", "create sets the lobby id")
	_check(seen.size() == 1 and seen[0] == ["created", "L1"], "create emits lobby_created: %s" % [seen])
	# The server sends a notice after its reply. It is the same lobby.
	lobby._on_message({"v": 1, "id": "notif_1", "op": "lobby_created", "payload": {"lobby_id": "L1", "name": "Lobby L1"}})
	_check(seen.size() == 1 and seats == [["peer-a"]], "the notice for the same lobby is not a second one: %s %s" % [seen, seats])
	seen.clear()

	# Replies go to the request that asked.
	lobby._pending["3"] = {"op": "list_lobbies", "action_id": ""}
	lobby._on_message({"v": 1, "id": "3", "ok": true, "payload": {"lobbies": [{"id": "L1"}]}})
	_check(seen.size() == 1 and seen[0][0] == "list" and seen[0][1].size() == 1, "list reply: %s" % [seen])
	seen.clear()

	lobby._pending["4"] = {"op": "game_action", "action_id": "finish"}
	lobby._on_message({"v": 1, "id": "4", "ok": true, "payload": {"place": 1}})
	_check(seen.size() == 1 and seen[0] == ["replied", "finish", {"place": 1}], "action reply: %s" % [seen])
	seen.clear()

	lobby._pending["5"] = {"op": "game_action", "action_id": "start_game"}
	lobby._on_message({"v": 1, "id": "5", "ok": false, "err": {"code": "not_host", "msg": "Only the host can start"}, "payload": null})
	_check(seen.size() == 1 and seen[0] == ["refused", "start_game", "not_host", "Only the host can start"], "action refusal: %s" % [seen])
	_check(lobby._pending.is_empty(), "replies leave nothing pending")
	seen.clear()

	lobby._pending["6"] = {"op": "get_data", "action_id": ""}
	lobby._on_message({"v": 1, "id": "6", "ok": true, "payload": {"public_data": {"host": "peer-a"}}})
	_check(seen.size() == 1 and seen[0][0] == "data", "data reply: %s" % [seen])
	seen.clear()

	# Pushes from the server and the script.
	lobby._on_message({"v": 1, "id": "notif_1", "op": "state_changed", "lobby": "L1", "payload": {"state": "in_game"}})
	lobby._on_message({"v": 1, "id": "notif_2", "op": "race_start", "lobby": "L1", "payload": {"seed": 7}})
	lobby._on_message({"v": 1, "id": "chat_notif_3", "ok": true, "payload": {"sender": "peer-b", "message": "gl", "lobby_id": "L1"}})
	lobby._on_message({"v": 1, "id": "notif_4", "op": "peer_joined", "payload": {"peer_id": "peer-b"}})
	_check(seen.size() == 4, "four pushes: %s" % [seen])
	if seen.size() == 4:
		_check(seen[0] == ["state", "in_game"], "state push")
		_check(seen[1] == ["event", "race_start", {"seed": 7}], "script broadcast")
		_check(seen[2] == ["chat", "peer-b", "gl", {}], "chat push")
		_check(seen[3] == ["peer_joined", "peer-b"], "peer push")
	seen.clear()

	# A refusal nobody is waiting for is a lobby failure.
	lobby._on_message({"v": 1, "id": "99", "ok": false, "err": {"code": "BUSY", "msg": "busy"}})
	_check(seen.size() == 1 and seen[0] == ["failed", "busy"], "unowned refusal: %s" % [seen])
	seen.clear()

	# Without a socket, actions are refused locally.
	lobby._socket = null
	lobby.send_action("finish", {})
	_check(seen.size() == 1 and seen[0][0] == "refused" and seen[0][2] == "NO_LOBBY", "action without a socket: %s" % [seen])

	lobby.forget_session()
	_check(lobby.current_lobby_id() == "" and not lobby._auth_ok, "forget_session clears the lobby")

	# Analytics: consent gates device_uid; after consent it is stable per install, and signed-in mode queues until login.
	var games := GamesScript.new()
	root.add_child(games)
	games.set_consent(true)
	var a: String = games.device_uid()
	var again := GamesScript.new()
	root.add_child(again)
	_check(a.length() == 32 and again.device_uid() == a, "device_uid is stable")
	games.event_flush_seconds = 0.0
	games.use_signed_in_events = true
	for i in 5:
		games.queue_event("level_done", {"level": i})
	_check(games._event_queue.size() == 5, "queue keeps events until a flush")
	_check(games._event_queue[0].get("device_uid", "") == a, "queued events carry the device")
	games.flush_events()
	_check(games._event_queue.size() == 5, "no flush without a login")
	games.delete_my_data()

	if failures == 0:
		print("lobby routing ok")
	quit(1 if failures > 0 else 0)
