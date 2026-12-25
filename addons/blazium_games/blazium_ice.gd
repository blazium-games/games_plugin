class_name BlaziumIce
extends Node

## ICE uses the same JWT. stun and turn are two hostnames on one service.

signal ice_servers_received(servers: Array)
signal ice_denied

# By path, because Blazium Engine has a native class with the name BlaziumGames.
const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")

const STUN_ICE := "https://stun.blazium.online/v1/ice"
const TURN_SIGNAL := "wss://turn.blazium.online/v1/signal"

var ice_servers: Array = []
var ice_enabled := true
var ice_session_id := ""
var _http: HTTPRequest
var _hold := false
var _deferred_jwt := ""
## BlaziumGames.session_epoch for the relay servers, admitted session and deferred login held here.
var _epoch := GamesScript.session_epoch

func _ready() -> void:
	add_to_group("blazium_ice")

func _enter_tree() -> void:
	if _epoch != GamesScript.session_epoch:
		forget_session()

func set_ice_enabled(on: bool) -> void:
	ice_enabled = on

func cancel_ice_hold() -> void:
	_hold = false
	_deferred_jwt = ""

## Drops the relay servers (their credentials belong to the previous login), the admitted session and
## any deferred login. BlaziumGames calls it on sign-out, on a new sign-in and on a restore.
func forget_session() -> void:
	if _http != null:
		_http.cancel_request()
	ice_servers = []
	ice_session_id = ""
	_hold = false
	_deferred_jwt = ""
	_epoch = GamesScript.session_epoch

func hold_ice(on: bool) -> void:
	if _epoch != GamesScript.session_epoch:
		forget_session()
	_hold = on
	if on or _deferred_jwt == "":
		return
	var jwt := _deferred_jwt
	_deferred_jwt = ""
	fetch_ice(jwt, "")

func note_lobby(result: Dictionary) -> void:
	if _epoch != GamesScript.session_epoch:
		forget_session()
	var body: Dictionary = result
	if body.has("data") and typeof(body["data"]) == TYPE_DICTIONARY:
		body = body["data"]
	if body.has("ice_enabled"):
		set_ice_enabled(bool(body["ice_enabled"]))
	var admitted := str(body.get("ice_session_id", ""))
	if admitted != "":
		ice_session_id = admitted

func fetch_ice(jwt: String, _session_id: String) -> void:
	if OS.get_name() == "Web":
		_fetch_ice_web(_session_id)
		return
	if _epoch != GamesScript.session_epoch:
		forget_session()
	if _hold:
		_deferred_jwt = jwt
		return
	var game_uid := str(ProjectSettings.get_setting("blazium/game/game_uid", ""))
	var session_id := _session_id
	if session_id == "":
		session_id = ice_session_id
	if not ice_enabled or jwt == "" or session_id == "" or not _valid_uid(game_uid):
		ice_servers = []
		ice_denied.emit()
		return
	if _http == null:
		_http = HTTPRequest.new()
		add_child(_http)
		_http.request_completed.connect(_on_ice)
	var url := STUN_ICE + "?game_uid=" + game_uid.uri_encode() + "&session_id=" + session_id.uri_encode()
	var err := _http.request(url, ["Authorization: Bearer " + jwt])
	if err == ERR_BUSY:
		return
	if err != OK:
		ice_servers = []
		ice_denied.emit()

func _on_ice(result: int, code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	if _epoch != GamesScript.session_epoch:
		forget_session()
		return
	if result != HTTPRequest.RESULT_SUCCESS or code != 200:
		ice_servers = []
		ice_denied.emit()
		return
	var parsed = JSON.parse_string(body.get_string_from_utf8())
	if typeof(parsed) != TYPE_DICTIONARY or not parsed.has("ice_servers"):
		ice_servers = []
		ice_denied.emit()
		return
	ice_servers = parsed["ice_servers"]
	ice_servers_received.emit(ice_servers)

func _fetch_ice_web(session_id: String) -> void:
	if not is_inside_tree():
		ice_denied.emit()
		return
	var bridge = get_node_or_null("/root/BlaziumBridge")
	if bridge == null or not bridge.has_method("call_service"):
		ice_denied.emit()
		return
	var res: Dictionary = await bridge.call_service("lobby.iceServers", {"session_id": session_id})
	var data = res.get("data", {})
	if not bool(res.get("ok", false)) or typeof(data) != TYPE_DICTIONARY:
		ice_servers = []
		ice_denied.emit()
		return
	var servers = data.get("ice_servers", data.get("servers", []))
	if typeof(servers) != TYPE_ARRAY:
		ice_servers = []
		ice_denied.emit()
		return
	ice_servers = servers
	ice_servers_received.emit(ice_servers)

func signal_url() -> String:
	return TURN_SIGNAL

static func user_from_jwt(token: String) -> String:
	var parts := token.split(".")
	if parts.size() < 2:
		return ""
	var segment := parts[1].replace("-", "+").replace("_", "/")
	var pad := segment.length() % 4
	if pad != 0:
		segment += "=".repeat(4 - pad)
	var body := Marshalls.base64_to_utf8(segment)
	var parsed = JSON.parse_string(body)
	if typeof(parsed) != TYPE_DICTIONARY:
		return ""
	return str(parsed.get("user_uid", parsed.get("uid", parsed.get("user_id", ""))))

static func player_id(token: String, tree: SceneTree) -> String:
	var id := user_from_jwt(token)
	if id != "":
		return id
	if tree == null:
		return ""
	for node in tree.get_nodes_in_group("blazium_games"):
		var saved := str(node.get("user_id"))
		if saved != "":
			return saved
	return ""

func _valid_uid(uid: String) -> bool:
	var re := RegEx.new()
	re.compile("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
	return re.search(uid) != null
