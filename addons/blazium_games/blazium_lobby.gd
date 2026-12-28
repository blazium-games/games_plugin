class_name BlaziumLobby
extends Node

## Scripted lobby socket. Uses the JWT from BlaziumGames. Never downloads the pack.

signal lobby_created(lobby_id: String)
signal lobby_joined(lobby_id: String)
signal lobby_loading
signal seated(peers: Array)
signal peer_joined(peer_id: String)
signal peer_left(peer_id: String)
signal lobby_failed(message: String)
## The reply to list_lobbies or subscribe_lobbies: rows of {id, name, max_players, current_players,
## lobby_state, tags, has_password}.
signal lobby_list_received(lobbies: Array)
## Something the lobby script sent with lobby:broadcast(event, payload).
signal lobby_event(event: String, payload: Dictionary)
## The lobby moved between "in_lobby" and "in_game".
signal lobby_state_changed(state: String)
signal chat_received(sender: String, message: String, meta: Dictionary)
## The server declined send_chat. The player stays in the lobby.
## For compatibility lobby_failed follows with the same message.
signal chat_rejected(code: String, message: String)
## What the script's on_action returned for send_action.
signal action_replied(action_id: String, result: Dictionary)
## The script or the server refused send_action.
signal action_refused(action_id: String, code: String, message: String)
signal lobby_data_received(data: Dictionary)
signal lobby_left

# By path, because Blazium Engine has a native class with the name BlaziumGames.
const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")

const LOBBY_URL := "wss://lobby.blazium.online/"
const API := "https://api.blazium.online/api/v1"
## Seconds. The page itself gives up earlier: 10 for the ticket, 45 for the sign-in and 45 for the answer.
const PAGE_ENTER_TIMEOUT := 120.0

## Override in a test.
func _is_web() -> bool:
	return OS.get_name() == "Web"

func _discord_application_id() -> String:
	if OS.get_name() != "Web":
		return ""
	var bridge = Engine.get_singleton("JavaScriptBridge")
	if bridge == null:
		return ""
	var embedded = bridge.eval("typeof window !== 'undefined' && !!window.DiscordEmbed && window.DiscordEmbed.isDiscordEmbed()", true)
	# The web engine returns a JavaScript boolean as the integer 1 or 0.
	if not bool(embedded):
		return ""
	var host := str(bridge.eval("window.location.hostname", true))
	if not host.ends_with(".discordsays.com"):
		return ""
	var id := host.split(".")[0]
	if id.length() < 17 or id.length() > 20:
		return ""
	for i in id.length():
		var c := id.unicode_at(i)
		if c < 48 or c > 57:
			return ""
	var host_id := id
	var configured := str(ProjectSettings.get_setting("blazium/discord/application_id", "")).strip_edges()
	if configured == "" or host_id != configured:
		return ""
	return host_id

func _api() -> String:
	var id := _discord_application_id()
	if id != "":
		return "https://%s.discordsays.com/.proxy/blazium/api/api/v1" % id
	return API

func _lobby_url() -> String:
	var id := _discord_application_id()
	if id != "":
		return "wss://%s.discordsays.com/.proxy/blazium/lobby/" % id
	return LOBBY_URL

var _socket: WebSocketPeer
var _jwt := ""
var _ticket := ""
var _next_id := 1
var _authed := false
var _pending_join := ""
var _game_uid := ""
var _inflight_id := ""
var _inflight_op := ""
var _announced_join := ""
var _announced_create := ""
## The lobby this socket sits in, from the create or join reply.
var _lobby_id := ""
var _peer_id := ""
## The server answered the auth op.
var _auth_ok := false
## Requests waiting for a reply, by request id: {"op", "action_id"}.
var _pending := {}
## Calls to the page that make or join a lobby and have no answer yet.
var _entering := 0
## How often leave_lobby was called. A create or join from before it is over.
var _left := 0
## The bridge whose lobby messages this node hears.
var _page = null
## BlaziumGames.session_epoch when the current admit was asked for. An admit reply, socket or ticket
## from an older epoch belongs to an account that is no longer signed in.
var _epoch := -1

func _ready() -> void:
	add_to_group("blazium_lobby")

func _enter_tree() -> void:
	if _holds_session() and _epoch != GamesScript.session_epoch:
		forget_session()

## In a browser the page is signed in, so jwt is not used, and the lobby always gets the type set for the game.
func create_lobby(jwt: String, lobby_type: String, options: Dictionary = {}) -> void:
	if _is_web():
		_enter_page.call_deferred("lobby.create", options, _left)
		return
	var game_uid := str(ProjectSettings.get_setting("blazium/game/game_uid", ""))
	if not _valid_uid(game_uid):
		lobby_failed.emit("blazium/game/game_uid must be the project UUID")
		return
	_pending_join = ""
	var payload := {"lobby_type": lobby_type, "game_uid": game_uid}
	if options.has("name"):
		payload["name"] = options["name"]
	if options.has("max_players"):
		payload["max_players"] = options["max_players"]
	if options.has("password"):
		payload["password"] = options["password"]
	if options.has("tags"):
		payload["tags"] = options["tags"]
	_queue_after_auth("create_lobby", payload)
	_ask_service(jwt, "/private/lobbies", {"game_uid": game_uid, "lobby_type": lobby_type})

## In a browser the page is signed in, so jwt is not used.
func join_lobby(jwt: String, lobby_id: String, options: Dictionary = {}) -> void:
	if _is_web():
		_enter_page.call_deferred("lobby.join", {"lobby_id": lobby_id, "password": str(options.get("password", ""))}, _left)
		return
	var game_uid := str(ProjectSettings.get_setting("blazium/game/game_uid", ""))
	if not _valid_uid(game_uid):
		lobby_failed.emit("blazium/game/game_uid must be the project UUID")
		return
	_pending_join = lobby_id
	var payload := {"lobby_id": lobby_id, "game_uid": game_uid}
	if options.has("password"):
		payload["password"] = options["password"]
	if options.has("name"):
		payload["name"] = options["name"]
	if options.has("max_players"):
		payload["max_players"] = options["max_players"]
	_queue_after_auth("join_lobby", payload)
	_ask_service(jwt, "/private/lobbies/" + game_uid.uri_encode() + "/join", {"game_uid": game_uid, "lobby_id": lobby_id})

## Asks for the open lobbies of this game; lobby_list_received answers. With the socket closed, jwt (the
## login, or a "lobby" token from BlaziumGames.request_scoped_token) opens it first.
func list_lobbies(jwt: String = "") -> void:
	_listing("list_lobbies", jwt)

## Like list_lobbies, and the server keeps sending the list while it changes.
func subscribe_lobbies(jwt: String = "") -> void:
	_listing("subscribe_lobbies", jwt)

func _listing(op: String, jwt: String) -> void:
	if _is_web():
		_web_list()
		return
	if is_open():
		_send(op, {})
		return
	if jwt == "":
		lobby_failed.emit("Sign in before listing lobbies")
		return
	var game_uid := str(ProjectSettings.get_setting("blazium/game/game_uid", ""))
	if not _valid_uid(game_uid):
		lobby_failed.emit("blazium/game/game_uid must be the project UUID")
		return
	_queue_after_auth(op, {})
	_ask_service(jwt, "/private/lobbies/" + game_uid.uri_encode() + "/join", {"game_uid": game_uid})

## Makes or joins a lobby through the page. Called deferred, so that a game can await a signal after the call.
## It ends without a signal when the game left meanwhile or another player signed in.
func _enter_page(method: String, params: Dictionary, left: int) -> void:
	# First, so that a game that leaves while the bridge is made has not asked the page yet.
	await GamesScript.open_web_bridge(self)
	if left != _left:
		return
	var epoch := GamesScript.session_epoch
	_entering += 1
	var res: Dictionary = await _page_call(method, params, PAGE_ENTER_TIMEOUT)
	_entering -= 1
	if epoch != GamesScript.session_epoch or left != _left:
		return
	if not bool(res.get("ok", false)):
		var err: Dictionary = res.get("error", {})
		var reason := str(err.get("message", ""))
		lobby_failed.emit(reason if reason != "" else str(err.get("code", "SERVER_ERROR")))
		return
	var data = res.get("data", {})
	if typeof(data) != TYPE_DICTIONARY or str(data.get("lobby_id", "")) == "":
		lobby_failed.emit("The page named no lobby")
		return
	if method == "lobby.create":
		_announce_created(data)
		return
	_lobby_id = str(data["lobby_id"])
	_announced_join = _lobby_id
	lobby_joined.emit(_lobby_id)
	seated.emit(_peers(data))

## What the lobby server sent to the page's socket. The page answers create and join itself, and other requests on
## the page, such as those of its own scripts, are not this node's. A lobby that such a script enters is: it is the player's.
func _on_page_message(message: Dictionary) -> void:
	if _epoch != GamesScript.session_epoch:
		return
	var raw_payload = message.get("payload", {})
	var payload: Dictionary = raw_payload if typeof(raw_payload) == TYPE_DICTIONARY else {}
	var op := str(message.get("op", ""))
	if op == "seated" or op == "joined_lobby" or op == "lobby_created":
		var entered := str(payload.get("lobby_id", ""))
		if _entering > 0 or entered == "" or entered == _lobby_id:
			return
		if op == "seated":
			# A join that the page no longer waited for.
			_lobby_id = entered
			_announced_join = entered
			lobby_joined.emit(entered)
	elif message.has("ok"):
		var id := str(message.get("id", ""))
		var known := _pending.has(id) or id.begins_with("chat_notif_") or str(payload.get("op", "")) == "authorized"
		if not known and str(payload.get("state", "")) != "lobby_loading":
			return
	_on_message(message)

func _on_page_closed() -> void:
	if _epoch != GamesScript.session_epoch or _lobby_id == "":
		return
	_lobby_id = ""
	_auth_ok = false
	_pending.clear()
	lobby_failed.emit("Connection lost")

## Remembers a request that the page sent, so that its reply finds the right signal.
func _expect_reply(res: Dictionary, op: String, action_id: String = "") -> void:
	var data = res.get("data", {})
	if typeof(data) == TYPE_DICTIONARY and data.has("request_id"):
		_remember(str(data["request_id"]), op, action_id)

func _remember(request_id: String, op: String, action_id: String) -> void:
	_pending[request_id] = {"op": op, "action_id": action_id}
	if _pending.size() > 64:
		_pending.erase(_pending.keys()[0])

## Hears the lobby messages of one bridge only.
func _listen(bridge: Node) -> void:
	if is_instance_valid(_page):
		if _page == bridge:
			return
		if _page.has_signal("lobby_message"):
			_page.lobby_message.disconnect(_on_page_message)
		if _page.has_signal("lobby_closed"):
			_page.lobby_closed.disconnect(_on_page_closed)
	_page = bridge
	if bridge.has_signal("lobby_message"):
		bridge.lobby_message.connect(_on_page_message)
	if bridge.has_signal("lobby_closed"):
		bridge.lobby_closed.connect(_on_page_closed)

## The game added its own BlaziumService after the addon had made one.
func _move_to_bridge(bridge: Node) -> void:
	if _page != null:
		_listen(bridge)

func _page_call(method: String, params: Dictionary = {}, timeout := 0.0) -> Dictionary:
	if not is_inside_tree():
		return {"ok": false, "error": {"code": "NO_HOST", "message": "NO_HOST"}}
	var bridge = await GamesScript.open_web_bridge(self)
	if bridge == null or not bridge.has_method("call_service"):
		return {"ok": false, "error": {"code": "NO_HOST", "message": "NO_HOST"}}
	if _epoch != GamesScript.session_epoch:
		forget_session()
		_epoch = GamesScript.session_epoch
	_listen(bridge)
	var res = await bridge.call_service(method, params, timeout)
	return res if typeof(res) == TYPE_DICTIONARY else {"ok": false, "error": {"code": "SERVER_ERROR", "message": "SERVER_ERROR"}}

## Sends op "game_action" to the lobby script. Actions run once the lobby is "in_game", except
## "start_game". The reply comes back as action_replied or action_refused. Returns the request id, or "" in a browser.
func send_action(action_id: String, params: Dictionary = {}) -> String:
	if _is_web():
		_send_action_web(action_id, params)
		return ""
	if _lobby_id == "" or not is_open():
		action_refused.emit(action_id, "NO_LOBBY", "Join a lobby first")
		return ""
	return _send("game_action", {"action_id": action_id, "params": params}, _lobby_id, action_id)

func _send_action_web(action_id: String, params: Dictionary) -> void:
	var left := _left
	var epoch := GamesScript.session_epoch
	var res: Dictionary = await _page_call("lobby.send", {"action_id": action_id, "params": params, "lobby": _lobby_id})
	if epoch != GamesScript.session_epoch or left != _left:
		return
	if not bool(res.get("ok", false)):
		var err = res.get("error", {})
		var code := str(err.get("code", "NO_HOST")) if typeof(err) == TYPE_DICTIONARY else "NO_HOST"
		action_refused.emit(action_id, code, code)
		return
	_expect_reply(res, "game_action", action_id)

## The host starts the match. The script decides what that means; it usually calls lobby:set_state("in_game").
func start_game(params: Dictionary = {}) -> String:
	return send_action("start_game", params)

## Marks this player ready or not. Sent as the action "ready" with {"ready": bool}; the lobby script
## decides what ready means. Actions only run once the lobby is "in_game", so a room that wants a ready
## step before the match sets that state when it is created and keeps its own phase.
func set_ready(ready: bool) -> String:
	return send_action("ready", {"ready": ready})

## Asks the script to remove a player (action "kick" with {"peer_id"}); the script checks that the
## caller is the host and calls lobby:kick.
func kick(peer_id: String) -> String:
	return send_action("kick", {"peer_id": peer_id})

## Says something to everyone in the lobby. The script may filter it with _can_peer_chat.
func send_chat(message: String, meta: Dictionary = {}) -> void:
	if _is_web():
		var left := _left
		var epoch := GamesScript.session_epoch
		var res: Dictionary = await _page_call("lobby.chat", {"message": message, "meta": meta, "lobby": _lobby_id})
		if epoch != GamesScript.session_epoch or left != _left:
			return
		if not bool(res.get("ok", false)):
			var err = res.get("error", {})
			lobby_failed.emit(str(err.get("code", "NO_HOST")) if typeof(err) == TYPE_DICTIONARY else "NO_HOST")
			return
		_expect_reply(res, "chat_lobby")
		return
	if _lobby_id == "" or not is_open():
		lobby_failed.emit("Join a lobby first")
		return
	var payload := {"message": message.substr(0, 256)}
	if not meta.is_empty():
		payload["meta"] = meta
	_send("chat_lobby", payload, _lobby_id)

## Reads this lobby's public_data, private_data or tags; lobby_data_received answers.
func get_lobby_data(keys: Array = ["public_data", "tags"]) -> void:
	if _is_web():
		var left := _left
		var epoch := GamesScript.session_epoch
		var res: Dictionary = await _page_call("lobby.data", {"keys": keys, "lobby": _lobby_id})
		if epoch != GamesScript.session_epoch or left != _left:
			return
		if not bool(res.get("ok", false)):
			lobby_failed.emit("NO_HOST")
			return
		_expect_reply(res, "get_data")
		return
	if _lobby_id == "" or not is_open():
		lobby_failed.emit("Join a lobby first")
		return
	_send("get_data", {"scope": "lobby", "lobby_id": _lobby_id, "keys": keys})

func current_lobby_id() -> String:
	return _lobby_id

## This player's id on the lobby server, the peer_id the script and the other players see.
func my_peer_id() -> String:
	return _peer_id

## True once the lobby server accepted this socket. In a browser, once it accepted the page's.
func is_open() -> bool:
	if _is_web():
		return _auth_ok
	return _socket != null and _auth_ok and _socket.get_ready_state() == WebSocketPeer.STATE_OPEN

var _queued_op := ""
var _queued_payload := {}

func _queue_after_auth(op: String, payload: Dictionary) -> void:
	_queued_op = op
	_queued_payload = payload

func _connect(jwt: String) -> void:
	var game_uid := str(ProjectSettings.get_setting("blazium/game/game_uid", ""))
	if not _valid_uid(game_uid):
		lobby_failed.emit("blazium/game/game_uid must be the project UUID")
		return
	_jwt = jwt
	_game_uid = game_uid
	_authed = false
	_auth_ok = false
	_pending.clear()
	if _socket != null:
		_socket.close()
		_socket = null
	_socket = WebSocketPeer.new()
	var err := _socket.connect_to_url(_lobby_url())
	if err != OK:
		lobby_failed.emit("Lobby connect failed")
		_socket = null

func _process(_delta: float) -> void:
	if _socket == null:
		return
	if _epoch != GamesScript.session_epoch:
		forget_session()
		return
	_socket.poll()
	if _socket.get_ready_state() == WebSocketPeer.STATE_CLOSED:
		_socket = null
		_authed = false
		_auth_ok = false
		_lobby_id = ""
		_pending.clear()
		_inflight_id = ""
		_inflight_op = ""
		lobby_failed.emit("Connection lost")
		return
	if _socket.get_ready_state() == WebSocketPeer.STATE_OPEN and not _authed and _jwt != "":
		if _game_uid == "":
			lobby_failed.emit("blazium/game/game_uid must be the project UUID")
			return
		_send("auth", {"ticket": _ticket, "user_id": BlaziumIce.player_id(_jwt, get_tree()), "game_uid": _game_uid})
		_authed = true
	while _socket != null and _socket.get_available_packet_count() > 0:
		var parsed = JSON.parse_string(_socket.get_packet().get_string_from_utf8())
		if typeof(parsed) != TYPE_DICTIONARY:
			continue
		_on_message(parsed)

func _ask_service(jwt: String, path: String, body: Dictionary) -> void:
	var epoch := GamesScript.session_epoch
	_epoch = epoch
	_hold_ice(true)
	var http := HTTPRequest.new()
	add_child(http)
	http.request_completed.connect(func(result: int, code: int, _headers: PackedStringArray, raw: PackedByteArray) -> void:
		if epoch != GamesScript.session_epoch:
			http.queue_free()
			return
		var parsed = GamesScript.read_json(raw)
		if result != HTTPRequest.RESULT_SUCCESS or (code != 200 and code != 202):
			_queued_op = ""
			_queued_payload = {}
			_cancel_ice_hold()
			lobby_failed.emit(_lobby_error(parsed, code))
			http.queue_free()
			return
		var data = parsed
		if typeof(parsed) == TYPE_DICTIONARY and typeof(parsed.get("data", null)) == TYPE_DICTIONARY:
			data = parsed["data"]
		var ticket := ""
		if typeof(data) == TYPE_DICTIONARY:
			ticket = str(data.get("ticket", ""))
			_note_ice(data)
		if ticket == "":
			_queued_op = ""
			_queued_payload = {}
			_cancel_ice_hold()
			lobby_failed.emit("Lobby admit did not return a ticket")
			http.queue_free()
			return
		_ticket = ticket
		_hold_ice(false)
		_connect(jwt)
		http.queue_free()
	)
	var err := http.request(_api() + path, ["Authorization: Bearer " + jwt, "Content-Type: application/json"], HTTPClient.METHOD_POST, JSON.stringify(body))
	if err != OK:
		_queued_op = ""
		_queued_payload = {}
		_cancel_ice_hold()
		lobby_failed.emit("Lobby request failed")
		http.queue_free()

func _lobby_error(parsed, code: int) -> String:
	if typeof(parsed) == TYPE_DICTIONARY:
		var err = parsed.get("error", {})
		if typeof(err) == TYPE_DICTIONARY and str(err.get("message", "")) != "":
			return str(err.get("message", ""))
	if code == 0:
		return "Lobby request failed"
	return "Lobby request failed (%d)" % code

func _cancel_ice_hold() -> void:
	var tree := get_tree()
	if tree == null:
		return
	tree.call_group("blazium_ice", "cancel_ice_hold")

func _hold_ice(on: bool) -> void:
	var tree := get_tree()
	if tree == null:
		return
	tree.call_group("blazium_ice", "hold_ice", on)

func _note_ice(result: Dictionary) -> void:
	var tree := get_tree()
	if tree == null:
		return
	tree.call_group("blazium_ice", "note_lobby", result)

func _on_message(message: Dictionary) -> void:
	var op := str(message.get("op", ""))
	var raw_payload = message.get("payload", {})
	var payload: Dictionary = raw_payload if typeof(raw_payload) == TYPE_DICTIONARY else {}
	if op == "presence":
		var tree := get_tree()
		if tree != null:
			for node in tree.get_nodes_in_group("blazium_games"):
				node.apply_lobby_presence(str(payload.get("status", "")), str(payload.get("lobby_id", "")), int(payload.get("notice_exp", 0)), str(payload.get("notice_sig", "")))
		if payload.has("ice_enabled"):
			_note_ice(payload)
		return
	if payload.has("ice_enabled"):
		_note_ice(payload)
	if op == "authorized":
		_auth_ok = true
		_peer_id = str(payload.get("user_id", _peer_id))
		return
	var reply_id := str(message.get("id", ""))
	if message.has("ok") and reply_id != "" and _pending.has(reply_id):
		var asked: Dictionary = _pending[reply_id]
		_pending.erase(reply_id)
		if _route_reply(asked, message, payload):
			return
	if message.has("ok") and message.get("ok") == true and reply_id.begins_with("chat_notif_"):
		var raw_meta = payload.get("meta", {})
		chat_received.emit(str(payload.get("sender", "")), str(payload.get("message", "")), raw_meta if typeof(raw_meta) == TYPE_DICTIONARY else {})
		return
	if op == "lobby_loading" or str(payload.get("state", "")) == "lobby_loading":
		lobby_loading.emit()
		return
	if op == "peer_joined":
		peer_joined.emit(str(payload.get("peer_id", "")))
		return
	if op == "peer_left":
		peer_left.emit(str(payload.get("peer_id", "")))
		return
	if op == "state_changed":
		lobby_state_changed.emit(str(payload.get("state", "")))
		return
	if message.has("ok") and message.get("ok") == true:
		if str(payload.get("op", "")) == "authorized":
			_auth_ok = true
			_peer_id = str(payload.get("user_id", _peer_id))
		if _queued_op != "":
			var op_name := _queued_op
			var body: Dictionary = _queued_payload
			_queued_op = ""
			_send(op_name, body)
			return
		if reply_id != "" and reply_id == _inflight_id and _inflight_op == "join_lobby":
			_inflight_id = ""
			_inflight_op = ""
			var joined_id := str(payload.get("lobby_id", _pending_join))
			_announced_join = joined_id
			_lobby_id = joined_id
			lobby_joined.emit(joined_id)
			seated.emit(_peers(payload))
			return
		if reply_id != "" and reply_id == _inflight_id and _inflight_op == "create_lobby":
			_inflight_id = ""
			_inflight_op = ""
			if payload.has("lobby_id"):
				_announce_created(payload)
			else:
				seated.emit(_peers(payload))
			return
		if payload.has("peers"):
			seated.emit(_peers(payload))
	elif op == "joined_lobby":
		var joined_id := str(payload.get("lobby_id", ""))
		if joined_id != "":
			_lobby_id = joined_id
		if joined_id != _announced_join:
			_announced_join = joined_id
			lobby_joined.emit(joined_id)
		seated.emit(_peers(payload))
	elif op == "lobby_created" and payload.has("lobby_id"):
		_announce_created(payload)
	elif op == "seated" or op == "lobby_created" or payload.has("peers"):
		seated.emit(_peers(payload))
	elif message.has("ok") and message.get("ok") == false:
		lobby_failed.emit(_reply_error(message)[1])
	elif op != "" and not message.has("ok"):
		lobby_event.emit(op, payload)

## The server answers create_lobby and then also sends lobby_created. The game hears of a new lobby once.
func _announce_created(payload: Dictionary) -> void:
	var created_id := str(payload["lobby_id"])
	if created_id == _announced_create:
		return
	_announced_create = created_id
	_lobby_id = created_id
	lobby_created.emit(created_id)
	seated.emit(_peers(payload))

## Hands a reply to the signal for the request that asked for it. false lets _on_message handle it.
func _route_reply(asked: Dictionary, message: Dictionary, payload: Dictionary) -> bool:
	var ok: bool = message.get("ok") == true
	match str(asked.get("op", "")):
		"list_lobbies", "subscribe_lobbies":
			if ok:
				var rows = payload.get("lobbies", [])
				lobby_list_received.emit(rows if typeof(rows) == TYPE_ARRAY else [])
				return true
		"chat_lobby":
			if message.get("ok") == false:
				var err := _reply_error(message)
				if err[0] == "CHAT_REJECTED":
					chat_rejected.emit(err[0], err[1])
					lobby_failed.emit(err[1])
					return true
		"game_action":
			var action := str(asked.get("action_id", ""))
			if ok:
				action_replied.emit(action, payload)
			else:
				var err := _reply_error(message)
				action_refused.emit(action, err[0], err[1])
			return true
		"get_data":
			if ok:
				lobby_data_received.emit(payload)
				return true
	return false

## [code, message] of a refused reply.
func _reply_error(message: Dictionary) -> Array:
	var raw_err = message.get("err", {})
	var err: Dictionary = raw_err if typeof(raw_err) == TYPE_DICTIONARY else {}
	var reason := str(err.get("msg", err.get("message", "")))
	if reason == "":
		reason = "Lobby request failed"
	return [str(err.get("code", "")), reason]

func _web_list() -> void:
	if not is_inside_tree():
		lobby_failed.emit("NO_HOST")
		return
	var bridge = await GamesScript.open_web_bridge(self)
	if bridge == null or not bridge.has_method("call_service"):
		lobby_failed.emit("NO_HOST")
		return
	var res: Dictionary = await bridge.call_service("lobby.token", {})
	if not bool(res.get("ok", false)):
		var err = res.get("error", {})
		lobby_failed.emit(str(err.get("code", "NO_HOST")) if typeof(err) == TYPE_DICTIONARY else "NO_HOST")
		return
	var listed: Dictionary = await bridge.call_service("lobby.config", {})
	var rows: Array = []
	var data = listed.get("data", {})
	if typeof(data) == TYPE_DICTIONARY and typeof(data.get("lobbies", null)) == TYPE_ARRAY:
		rows = data["lobbies"]
	lobby_list_received.emit(rows)

## A create or join that still waits ends without a signal of its own: lobby_left is the last one.
func leave_lobby() -> void:
	if _is_web():
		_left += 1
		if is_inside_tree():
			var bridge = GamesScript.web_bridge(self)
			if bridge != null and bridge.has_method("call_service"):
				bridge.call_service("lobby.forget", {})
		forget_session()
		lobby_left.emit()
		return
	var was_in := _lobby_id != ""
	if _socket != null and _socket.get_ready_state() == WebSocketPeer.STATE_OPEN:
		_send("leave_lobby", {})
		if _socket != null:
			_socket.close()
	_socket = null
	_authed = false
	_auth_ok = false
	_queued_op = ""
	_queued_payload = {}
	_inflight_id = ""
	_inflight_op = ""
	_announced_join = ""
	_announced_create = ""
	_lobby_id = ""
	_pending.clear()
	if was_in:
		lobby_left.emit()

## Closes the socket and drops the admit ticket and login. BlaziumGames calls it on sign-out, on a new
## sign-in and on a restore, so the next player cannot act in this lobby as the previous one.
func forget_session() -> void:
	if _socket != null:
		_socket.close()
	_socket = null
	_jwt = ""
	_ticket = ""
	_authed = false
	_auth_ok = false
	_pending_join = ""
	_queued_op = ""
	_queued_payload = {}
	_inflight_id = ""
	_inflight_op = ""
	_announced_join = ""
	_announced_create = ""
	_lobby_id = ""
	_peer_id = ""
	_pending.clear()

func _holds_session() -> bool:
	return _lobby_id != "" or _socket != null or _ticket != "" or _jwt != "" or _queued_op != ""

func _peers(payload: Dictionary) -> Array:
	var peers = payload.get("peers", [])
	return peers if typeof(peers) == TYPE_ARRAY else []

## Sends one request and returns its id. lobby names the lobby for the action and chat layers.
func _send(op: String, payload: Dictionary, lobby: String = "", action_id: String = "") -> String:
	if _socket == null:
		return ""
	if _epoch != GamesScript.session_epoch:
		forget_session()
		return ""
	var request_id := str(_next_id)
	var layer := "data"
	if op == "game_action":
		layer = "action"
	elif op == "chat_lobby":
		layer = "chat"
	var envelope := {
		"v": 1,
		"id": request_id,
		"ts": Time.get_unix_time_from_system() * 1000,
		"layer": layer,
		"op": op,
		"lobby": lobby,
		"payload": payload,
	}
	_next_id += 1
	if op == "create_lobby" or op == "join_lobby":
		_inflight_id = request_id
		_inflight_op = op
	elif op != "auth" and op != "leave_lobby":
		_remember(request_id, op, action_id)
	_socket.send_text(JSON.stringify(envelope))
	return request_id

func _valid_uid(uid: String) -> bool:
	var re := RegEx.new()
	re.compile("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
	return re.search(uid) != null
