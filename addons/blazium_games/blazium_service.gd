class_name BlaziumService
extends Node

## Bridge between a game and the page or launcher it runs in.
##
## In the browser the play page loads the Blazium SDK (window.Blazium). This node talks to it through
## JavaScriptBridge: it relays lifecycle, sign-in, the Scripted API, lobby credentials and host events.
## Everywhere else (desktop, console, an export without the SDK) there is no bridge: every call returns
## a NO_HOST result, and the focus signals come from the engine's focus notifications.
## A game that never uses this node behaves exactly as before.
##
## Setup: the other nodes of the addon make one bridge for all of them when a browser game needs it. Add the node
## yourself in Project Settings > Globals when your game uses the signals or functions of this class:
##   BlaziumBridge="*res://addons/blazium_games/blazium_service.gd"
## The addon then uses yours. The plugin does not manage autoloads.
##
## The page keeps one event listener, and this node registers itself there. So do not call
## window.Blazium.godotOnEvent yourself: the later listener replaces the earlier one. Use the signals below.
##
## Startup: wait for `initialized`. It fires once, with ok = true and the init payload when the SDK
## answered, or with ok = false and {} when there is no SDK (desktop) or it did not answer within
## `init_timeout` seconds (3 by default). After a timeout the bridge stays off, so every call is a no-op.
##
## Results: call_service() returns {"ok": true, "data": ...} or
## {"ok": false, "error": {"code", "message", "retryable", "details"}}. It never errors and never blocks:
## a call that gets no answer within `call_timeout` seconds returns TIMEOUT.
## Error codes: AUTH_REQUIRED NOT_SUPPORTED RATE_LIMITED NETWORK TIMEOUT FEATURE_OFF BAD_REQUEST
## SERVER_ERROR GUEST_MERGED UPGRADE_FAILED NO_HOST.
##
## Tokens are never logged or stored here.

signal initialized(ok: bool, init: Dictionary)
## The signed-in account changed in the host (sign-in in place, sign-out). The addon's lobby and relay
## state has already been dropped when this fires. info: {signed_in, user_id?, merged_guest?}.
signal auth_changed(info: Dictionary)
signal overlay_toggled(open: bool)
signal focus_lost
signal focus_gained
signal wallet_synced
signal launch_intent_received(intent_type: String, params: Dictionary)
signal audio_host_muted(muted: bool)
signal lobby_credentials_invalidated
## Something the lobby server sent to the page, as it came. BlaziumLobby turns it into its own signals.
signal lobby_message(message: Dictionary)
## The page's connection to the lobby server ended by itself. The page says so since web SDK 1.7.1.
signal lobby_closed
## A guest session was merged into the account that just signed in. status: done, pending, skipped or none.
signal guest_merged(status: String)

# By path, because Blazium Engine has a native class with the name BlaziumGames.
const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")

const LAUNCH_TYPES := ["none", "daily", "continue", "open_popup", "custom_level", "join_lobby"]
const ERROR_CODES := ["AUTH_REQUIRED", "NOT_SUPPORTED", "RATE_LIMITED", "NETWORK", "TIMEOUT", "FEATURE_OFF", "BAD_REQUEST", "SERVER_ERROR", "GUEST_MERGED", "UPGRADE_FAILED", "NO_HOST"]
const CONTEXT_ARG := "--blazium-context="
const URL_SCHEME := "blazium://"

enum _State { DETECTING, WAITING_INIT, READY, OFF }

## True when ICE relay servers can be asked for (the host allows it and the plan has it).
var ice_available := false
## What the player launched the game for: {"type": "none"|"daily"|"continue"|"open_popup"|"custom_level"|"join_lobby", "params": {}}.
var launch_context := {"type": "none", "params": {}}
## The init payload the SDK sent (see the bridge contract), or {} when there is none.
var init_data := {}
## Seconds to wait for window.Blazium to appear and answer before giving up.
var init_timeout := 3.0
## Seconds to wait for one call to answer.
var call_timeout := 30.0

## True for the bridge that the addon made itself. It makes way when the game adds its own.
var shared := false
var _retired := false
## Calls that have not returned yet.
var _busy := 0

var _state := _State.DETECTING
var _elapsed := 0.0
var _init_emitted := false
var _bridge: Object
var _sdk: Object
## Kept so the engine does not free the JavaScript callbacks while the page can still call them.
var _event_cb
var _callbacks := {}
var _pending := {}
var _next_id := 1
var _focused := true
var _ice: Node
var _ice_busy := false

signal _call_resolved(id: int)
signal _ice_resolved

## Override in a test to return an object with eval(code, global), get_interface(name) and create_callback(callable).
func _js_bridge() -> Object:
	if OS.get_name() != "Web" or not Engine.has_singleton("JavaScriptBridge"):
		return null
	return Engine.get_singleton("JavaScriptBridge")

func _ready() -> void:
	launch_context = parse_launch_context(_launch_args())
	_bridge = _js_bridge()
	if _bridge == null:
		_go_off(false)
		return
	set_process(true)
	_probe()

func _launch_args() -> PackedStringArray:
	var args := PackedStringArray()
	args.append_array(OS.get_cmdline_args())
	args.append_array(OS.get_cmdline_user_args())
	return args

func _process(delta: float) -> void:
	if _state != _State.DETECTING and _state != _State.WAITING_INIT:
		set_process(false)
		return
	_elapsed += delta
	if _state == _State.DETECTING:
		_probe()
	elif _state == _State.WAITING_INIT:
		_read_init()
	if _state != _State.DETECTING and _state != _State.WAITING_INIT:
		return
	if _elapsed >= init_timeout:
		_go_off(true)

## True while the SDK is present, answered with its init payload, and calls go through it.
func is_web_bridged() -> bool:
	return _state == _State.READY

## Returns once initialization is over (immediately when it already is, or the node is not in the tree).
func _settle() -> void:
	if (_state == _State.DETECTING or _state == _State.WAITING_INIT) and is_inside_tree():
		await initialized

func is_initialized() -> bool:
	return _init_emitted

## Seconds since 1970 by the server's clock when bridged, the local clock otherwise.
func server_now() -> float:
	if _state == _State.READY and _sdk != null:
		var ms = _sdk.getServerNowMs()
		if typeof(ms) == TYPE_FLOAT or typeof(ms) == TYPE_INT:
			if float(ms) > 0.0:
				return float(ms) / 1000.0
	return Time.get_unix_time_from_system()

## Asks the host to sign the player in. Where there is no host the game's own flow runs instead:
## the BlaziumGames node starts its device sign-in (watch its login_url_received).
func prompt_sign_in(reason := "") -> void:
	var res := await call_service("auth.promptSignIn", {"reason": reason})
	if bool(res.get("ok", false)):
		return
	var code := str(res.get("error", {}).get("code", ""))
	if code != "NO_HOST":
		return
	var games := _games()
	if games != null and not games.is_signed_in():
		games.start_login()

func gameplay_start(mode := "") -> void:
	await call_service("lifecycle.gameplayStart", {"mode": mode})

func gameplay_stop() -> void:
	await call_service("lifecycle.gameplayStop")

func game_ready() -> void:
	await call_service("lifecycle.ready")

## Runs one SDK method (for example "sapi.call", "daily.status", "time.now"). Use it with await.
## timeout is in seconds. 0 means call_timeout.
func call_service(method: String, params := {}, timeout := 0.0) -> Dictionary:
	if not is_inside_tree():
		return error_result("NO_HOST", "the Blazium service is not in the scene tree", false)
	_busy += 1
	var result := await _call_page(method, params, timeout)
	_busy -= 1
	if _retired:
		_go_when_idle.call_deferred()
	return result

func _call_page(method: String, params, timeout: float) -> Dictionary:
	await _settle()
	if _state != _State.READY or _sdk == null or not is_inside_tree():
		return error_result("NO_HOST", "no Blazium host is available", false)
	var id := _next_id
	_next_id += 1
	_pending[id] = null
	var cb = _bridge.create_callback(Callable(self, "_on_call_result").bind(id))
	_callbacks[id] = cb
	_sdk.godotCall(method, JSON.stringify(params), cb)
	if _pending.get(id, null) == null:
		var timer := get_tree().create_timer(timeout if timeout > 0.0 else call_timeout)
		timer.timeout.connect(_on_call_timeout.bind(id))
		while _pending.get(id, null) == null:
			await _call_resolved
	var result: Dictionary = _pending.get(id, {})
	_pending.erase(id)
	_callbacks.erase(id)
	return result

## The game has its own BlaziumService now. This one hears nothing more, and goes when its last call is answered.
func _make_way(bridge: Node) -> void:
	_retired = true
	remove_from_group(GamesScript.BRIDGE_GROUP)
	get_tree().call_group("blazium_lobby", "_move_to_bridge", bridge)
	_go_when_idle.call_deferred()

## Deferred, because the one who got an answer may ask again at once, as list_lobbies() does.
func _go_when_idle() -> void:
	if _busy == 0:
		queue_free()

## A lobby token for this game: {"ok": true, "token", "expires_in", "guest"} or {"ok": false, "error": {...}}.
## A guest has no lobby access: the error is AUTH_REQUIRED, and prompt_sign_in() may follow. Use it with await.
func lobby_token() -> Dictionary:
	await _settle()
	if _state == _State.READY:
		var res := await call_service("lobby.token")
		if not bool(res.get("ok", false)):
			return res
		var data = res.get("data", {})
		if typeof(data) != TYPE_DICTIONARY or str(data.get("token", "")) == "":
			return error_result("SERVER_ERROR", "the lobby token reply had no token", true)
		return {"ok": true, "token": str(data["token"]), "expires_in": int(data.get("expires_in", 0)), "guest": bool(data.get("guest", false)), "audience": "lobby"}
	var games := _games()
	if games == null:
		return error_result("NO_HOST", "no BlaziumGames node is in the scene", false)
	var reply: Dictionary = await games.request_scoped_token("lobby")
	if not bool(reply.get("ok", false)):
		return desktop_token_error(reply)
	return {
		"ok": true,
		"token": str(reply.get("token", "")),
		"expires_in": int(reply.get("expires_in", 0)),
		"guest": bool(reply.get("guest", false)),
		"audience": "lobby",
	}

## Relay servers for a lobby session, or [] when there are none. Use it with await.
func ice_servers(session_id: String) -> Array:
	await _settle()
	if _state == _State.READY:
		if not ice_available:
			return []
		var res := await call_service("lobby.iceServers", {"session_id": session_id})
		return ice_from_result(res)
	return await _desktop_ice(session_id)

# ---- Parsing and mapping (static so a test can call them without a node) ------------------------

## One launch context from command-line arguments. --blazium-context=<json | type | type:param> wins over a
## blazium://<type>[/<param>][?key=value] argument. Anything unknown gives {"type": "none", "params": {}}.
static func parse_launch_context(args: PackedStringArray) -> Dictionary:
	for arg in args:
		var text := _unquote(str(arg))
		if text.begins_with(CONTEXT_ARG):
			var found := _context_from_value(text.substr(CONTEXT_ARG.length()))
			if not found.is_empty():
				return found
	for arg in args:
		var text := _unquote(str(arg))
		if text.to_lower().begins_with(URL_SCHEME):
			var found := _context_from_url(text)
			if not found.is_empty():
				return found
	return _none_context()

## JSON.parse_string logs an error for bad input; this stays quiet because bad input is expected here.
static func _parse_json(text: String) -> Variant:
	var json := JSON.new()
	if json.parse(text) != OK:
		return null
	return json.data

static func _none_context() -> Dictionary:
	return {"type": "none", "params": {}}

static func _unquote(text: String) -> String:
	text = text.strip_edges()
	if text.length() >= 2 and text.begins_with("\"") and text.ends_with("\""):
		text = text.substr(1, text.length() - 2)
	return text

static func _normal_type(text: String) -> String:
	var type := text.strip_edges().to_lower().replace("-", "_")
	return type if LAUNCH_TYPES.has(type) else ""

static func _context_from_value(value: String) -> Dictionary:
	value = _unquote(value)
	if value == "":
		return {}
	if value.begins_with("{"):
		var parsed = _parse_json(value)
		if typeof(parsed) != TYPE_DICTIONARY:
			return {}
		return normalize_context(parsed, true)
	if value.to_lower().begins_with(URL_SCHEME):
		return _context_from_url(value)
	var type_text := value
	var param := ""
	var colon := value.find(":")
	if colon >= 0:
		type_text = value.substr(0, colon)
		param = value.substr(colon + 1)
	var type := _normal_type(type_text)
	if type == "":
		return {}
	return _build_context(type, param, {})

static func _context_from_url(url: String) -> Dictionary:
	var rest := url.substr(URL_SCHEME.length())
	var frag := rest.find("#")
	if frag >= 0:
		rest = rest.substr(0, frag)
	var query := ""
	var question := rest.find("?")
	if question >= 0:
		query = rest.substr(question + 1)
		rest = rest.substr(0, question)
	var parts := rest.split("/", false)
	if parts.is_empty():
		return {}
	var type := _normal_type(str(parts[0]).uri_decode())
	if type == "":
		return {}
	var param := ""
	if parts.size() > 1:
		param = str(parts[1]).replace("+", " ").uri_decode()
	var extra := {}
	for pair in query.split("&", false):
		var eq := pair.find("=")
		var key := pair if eq < 0 else pair.substr(0, eq)
		var val := "" if eq < 0 else pair.substr(eq + 1)
		key = key.replace("+", " ").uri_decode()
		if key == "" or key.length() > 64:
			continue
		extra[key] = val.replace("+", " ").uri_decode()
	return _build_context(type, param, extra)

static func _build_context(type: String, param: String, extra: Dictionary) -> Dictionary:
	var params := {}
	for key in extra:
		params[key] = extra[key]
	if param != "":
		params["param"] = param
		match type:
			"join_lobby", "custom_level":
				params["id"] = param
			"open_popup":
				params["name"] = param
	return {"type": type, "params": add_param_aliases(type, params)}

## The host sends open_popup {name}, join_lobby {id} and custom_level {id}. Adds the alias keys
## (popup, lobby_id, level_id) so a game can read either form. Existing keys are kept.
static func add_param_aliases(type: String, params: Dictionary) -> Dictionary:
	var out := params.duplicate(true)
	match type:
		"open_popup":
			if out.has("name") and not out.has("popup"):
				out["popup"] = out["name"]
		"join_lobby":
			if out.has("id") and not out.has("lobby_id"):
				out["lobby_id"] = out["id"]
		"custom_level":
			if out.has("id") and not out.has("level_id"):
				out["level_id"] = out["id"]
	return out

## A launch context from the SDK or a JSON argument. A dictionary with an unknown or missing type is "none"
## (an empty dictionary when `strict`, so a bad command-line value does not hide a later argument).
static func normalize_context(raw: Variant, strict := false) -> Dictionary:
	if typeof(raw) != TYPE_DICTIONARY:
		return {} if strict else _none_context()
	var type := _normal_type(str(raw.get("type", "")))
	if type == "":
		return {} if strict else _none_context()
	var params = raw.get("params", {})
	if typeof(params) != TYPE_DICTIONARY:
		params = {}
	return {"type": type, "params": add_param_aliases(type, params)}

static func error_result(code: String, message: String, retryable := false, details = null) -> Dictionary:
	return {"ok": false, "error": {"code": code, "message": message, "retryable": retryable, "details": details}}

## Turns the SDK's result JSON into {ok, data} or {ok:false, error:{code, message, retryable, details}}.
static func map_result(raw: Variant) -> Dictionary:
	var parsed = _parse_json(str(raw)) if typeof(raw) == TYPE_STRING or typeof(raw) == TYPE_STRING_NAME else null
	if typeof(parsed) != TYPE_DICTIONARY:
		return error_result("SERVER_ERROR", "the host sent a result that is not JSON", true)
	if parsed.get("ok", false) == true:
		return {"ok": true, "data": parsed.get("data", null)}
	var err = parsed.get("error", {})
	if typeof(err) != TYPE_DICTIONARY:
		err = {"message": str(err)}
	var code := str(err.get("code", "SERVER_ERROR"))
	return {"ok": false, "error": {
		"code": code if code != "" else "SERVER_ERROR",
		"message": str(err.get("message", "")),
		"retryable": bool(err.get("retryable", false)),
		"details": err.get("details", null),
	}}

static func ice_from_result(res: Dictionary) -> Array:
	if not bool(res.get("ok", false)):
		return []
	var data = res.get("data", null)
	if typeof(data) == TYPE_ARRAY:
		return data
	if typeof(data) == TYPE_DICTIONARY and typeof(data.get("ice_servers", null)) == TYPE_ARRAY:
		return data["ice_servers"]
	return []

## Maps a BlaziumGames.request_scoped_token failure ({ok:false, code, error}) to the bridge's error shape.
static func desktop_token_error(reply: Dictionary) -> Dictionary:
	var code := str(reply.get("code", ""))
	var mapped := "SERVER_ERROR"
	match code:
		"not_logged_on", "http_401":
			mapped = "AUTH_REQUIRED"
		"bad_audience", "bad_request", "http_400":
			mapped = "BAD_REQUEST"
		"no_host":
			mapped = "NO_HOST"
		"service_unavailable":
			mapped = "NETWORK"
		"session_changed":
			mapped = "AUTH_REQUIRED"
		"http_429":
			mapped = "RATE_LIMITED"
		"http_403", "http_404", "http_409":
			mapped = "FEATURE_OFF"
	return error_result(mapped, str(reply.get("error", "the token was refused")), mapped == "NETWORK" or mapped == "RATE_LIMITED", code)

# ---- Web bridge ----------------------------------------------------------------------------------

func _probe() -> void:
	var present = _bridge.eval("typeof window !== 'undefined' && typeof window.Blazium !== 'undefined' && window.Blazium !== null", true)
	# The web engine hands a JavaScript boolean back as the integer 1 or 0, so compare by truth, not by `== true`.
	if not bool(present):
		return
	_sdk = _bridge.get_interface("Blazium")
	if _sdk == null:
		return
	# Events are replayed once a listener is registered, so `ready` is not missed.
	_event_cb = _bridge.create_callback(Callable(self, "_on_js_event"))
	_sdk.godotOnEvent(_event_cb)
	_state = _State.WAITING_INIT
	_read_init()

func _read_init() -> void:
	var raw = _sdk.getInitDataJson()
	var parsed = _parse_json(str(raw)) if raw != null else null
	if typeof(parsed) == TYPE_DICTIONARY and not parsed.is_empty():
		_apply_init(parsed)

func _apply_init(init: Dictionary) -> void:
	if _state == _State.READY or _state == _State.OFF:
		return
	_state = _State.READY
	init_data = init
	launch_context = normalize_context(init.get("launch_context", {}))
	var caps = init.get("capabilities", {})
	var lobby = init.get("lobby", {})
	var surface := str(init.get("host_surface", ""))
	ice_available = typeof(caps) == TYPE_DICTIONARY and bool(caps.get("ice", false)) \
		and typeof(lobby) == TYPE_DICTIONARY and bool(lobby.get("ice_enabled", false)) \
		and surface != "discord" and surface != "telegram"
	_init_emitted = true
	initialized.emit(true, init)
	# The settings may have been asked for before the page said who is signed in.
	var games := _games()
	if games != null:
		games._drop_group_values()

## No bridge: desktop, or the SDK did not answer. Calls become no-ops.
func _go_off(web_timeout: bool) -> void:
	_state = _State.OFF
	set_process(false)
	_sdk = null
	_event_cb = null
	ice_available = not web_timeout and _bridge == null
	init_data = {}
	if web_timeout:
		launch_context = _none_context()
	if _init_emitted:
		return
	_init_emitted = true
	if web_timeout:
		initialized.emit(false, {})
	else:
		# One frame later, so a script that connects in its own _ready still hears it.
		_emit_initialized.call_deferred(false, {})

func _emit_initialized(ok: bool, init: Dictionary) -> void:
	initialized.emit(ok, init)

func _on_call_result(args: Array, id: int) -> void:
	if not _pending.has(id) or _pending[id] != null:
		return
	_pending[id] = map_result(args[0] if args.size() > 0 else null)
	_call_resolved.emit(id)

func _on_call_timeout(id: int) -> void:
	if _pending.has(id) and _pending[id] == null:
		_pending[id] = error_result("TIMEOUT", "the host did not answer in time", true)
		_call_resolved.emit(id)

func _on_js_event(args: Array) -> void:
	if _retired:
		return
	var event_name := str(args[0]) if args.size() > 0 else ""
	var data := {}
	if args.size() > 1:
		var parsed = _parse_json(str(args[1]))
		if typeof(parsed) == TYPE_DICTIONARY:
			data = parsed
	handle_event(event_name, data)

## Maps one SDK event to a signal. Public so a test can feed events without JavaScript.
func handle_event(event_name: String, data: Dictionary) -> void:
	match event_name:
		"ready":
			var init = data.get("init", null)
			if typeof(init) == TYPE_DICTIONARY and not init.is_empty():
				_apply_init(init)
		"overlay.changed":
			overlay_toggled.emit(bool(data.get("open", false)))
		"auth.changed":
			_on_auth_changed(data)
		"focus.lost", "lifecycle.hidden":
			_set_focus(false)
		"focus.gained", "lifecycle.visible":
			_set_focus(true)
		"wallet.updated":
			wallet_synced.emit()
		"launch.intent":
			var params = data.get("params", {})
			var intent_type := str(data.get("type", "none"))
			launch_intent_received.emit(intent_type, add_param_aliases(intent_type, params if typeof(params) == TYPE_DICTIONARY else {}))
		"audio.host_mute":
			audio_host_muted.emit(bool(data.get("muted", false)))
		"lobby.credentials_invalidated":
			lobby_credentials_invalidated.emit()
		"lobby.message":
			lobby_message.emit(data)
		"lobby.closed":
			lobby_closed.emit()

func _on_auth_changed(info: Dictionary) -> void:
	# Same effect as a sign-in change: lobby and relay state of the previous account is dropped first.
	_adopt_session()
	var player = init_data.get("player", null)
	if typeof(player) == TYPE_DICTIONARY:
		player["signed_in"] = bool(info.get("signed_in", false))
		if info.has("user_id"):
			player["uid"] = str(info["user_id"])
	auth_changed.emit(info)
	var merged = info.get("merged_guest", null)
	if typeof(merged) == TYPE_DICTIONARY:
		guest_merged.emit(str(merged.get("status", "none")))

func _adopt_session() -> void:
	var games := _games()
	if games != null:
		games.adopt_bridge_session()
		return
	GamesScript.session_epoch += 1
	var tree := get_tree()
	if tree != null:
		tree.call_group("blazium_lobby", "forget_session")
		tree.call_group("blazium_ice", "forget_session")

func _set_focus(focused: bool) -> void:
	if _focused == focused:
		return
	_focused = focused
	if focused:
		focus_gained.emit()
	else:
		focus_lost.emit()

func _notification(what: int) -> void:
	# Here and not in _enter_tree(), which a script that extends this class may replace.
	if what == NOTIFICATION_ENTER_TREE and not _retired:
		if not shared:
			for other in get_tree().get_nodes_in_group(GamesScript.BRIDGE_GROUP):
				if other != self and other.get("shared") == true:
					other._make_way(self)
		add_to_group(GamesScript.BRIDGE_GROUP)
	if _state == _State.READY:
		return
	# Without the SDK the engine tells us about focus.
	if what == NOTIFICATION_APPLICATION_FOCUS_OUT or what == NOTIFICATION_APPLICATION_PAUSED:
		_set_focus(false)
	elif what == NOTIFICATION_APPLICATION_FOCUS_IN or what == NOTIFICATION_APPLICATION_RESUMED:
		_set_focus(true)

# ---- Desktop -------------------------------------------------------------------------------------

func _games() -> Node:
	var tree := get_tree()
	if tree == null:
		return null
	return tree.get_first_node_in_group("blazium_games")

func _desktop_ice(session_id: String) -> Array:
	var games := _games()
	if games == null or not is_inside_tree():
		return []
	while _ice_busy:
		await _ice_resolved
	_ice_busy = true
	var servers := await _fetch_desktop_ice(games, session_id)
	_ice_busy = false
	_ice_resolved.emit()
	return servers

func _fetch_desktop_ice(games: Node, session_id: String) -> Array:
	var reply: Dictionary = await games.request_scoped_token("lobby")
	if not bool(reply.get("ok", false)):
		return []
	var node := _ice_node()
	var state := {"done": false, "servers": []}
	var on_ok := func(servers: Array) -> void:
		state["servers"] = servers.duplicate(true)
		state["done"] = true
		_ice_resolved.emit()
	var on_denied := func() -> void:
		state["done"] = true
		_ice_resolved.emit()
	node.ice_servers_received.connect(on_ok)
	node.ice_denied.connect(on_denied)
	node.fetch_ice(str(reply.get("token", "")), session_id)
	if not state["done"]:
		var timer := get_tree().create_timer(call_timeout)
		timer.timeout.connect(_on_ice_timeout.bind(state))
		while not state["done"]:
			await _ice_resolved
	node.ice_servers_received.disconnect(on_ok)
	node.ice_denied.disconnect(on_denied)
	return state["servers"]

func _on_ice_timeout(state: Dictionary) -> void:
	state["done"] = true
	_ice_resolved.emit()

func _ice_node() -> Node:
	var found := get_tree().get_first_node_in_group("blazium_ice")
	if found != null:
		return found
	if _ice == null or not is_instance_valid(_ice):
		_ice = BlaziumIce.new()
		add_child(_ice)
	return _ice
