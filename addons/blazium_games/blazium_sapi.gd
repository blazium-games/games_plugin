class_name BlaziumSapi
extends Node

## Calls this game's Scripted API logic at https://sapi.blazium.online/v1/{game_uid}/{logic}.
## Signed-in calls send a short-lived token for this game, requested from BlaziumGames.request_scoped_token
## (a native game asks with its login, a browser game asks the play origin). The login token is never sent.
## Logic marked auth = anonymous works without one.

signal call_completed(logic: String, status: int, body: Variant, request_id: String)
signal call_failed(logic: String, status: int, error_key: String, message: String, request_id: String)

# By path, because Blazium Engine has a native class with the name BlaziumGames.
const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")

const SAPI := "https://sapi.blazium.online"
const MAX_BODY_BYTES := 64 * 1024

## Release channel sent as X-Blazium-Channel. Empty uses blazium/sapi/channel, then stable.
var channel := ""
## Build sent as X-Build-Id, so events a script records can be filtered by build. Empty uses
## blazium/game/build_id; with neither, no header is sent.
var build_id := ""
## Tries after a 429, a 503, or a 504 that stands for a 503, before call_failed is emitted.
var max_retries := 3
## Seconds per request.
var timeout := 15.0

var _game_uid := ""

func _ready() -> void:
	_game_uid = str(ProjectSettings.get_setting("blazium/game/game_uid", ""))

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

func _base() -> String:
	var id := _discord_application_id()
	if id != "":
		return "https://%s.discordsays.com/.proxy/blazium/sapi" % id
	return SAPI

## The Authorization token for one attempt, or "" when there is none. The BlaziumGames node asks for a
## short-lived token for this game (a Steam-only player asks with the Steam session): this class never
## reads or sends the login token or the Steam session.
func _bearer(req: Dictionary) -> String:
	req["scoped"] = false
	if not is_inside_tree():
		return ""
	var games := get_tree().get_first_node_in_group("blazium_games")
	if games == null:
		return ""
	if not games.has_method("request_scoped_token"):
		return ""
	var reply: Dictionary = await games.request_scoped_token("sapi")
	if not bool(reply.get("ok", false)):
		return ""
	req["scoped"] = true
	return str(reply.get("token", ""))

func _forget_tokens() -> void:
	if not is_inside_tree():
		return
	var games := get_tree().get_first_node_in_group("blazium_games")
	if games != null and games.has_method("forget_scoped_tokens"):
		games.forget_scoped_tokens()
func _channel() -> String:
	var ch := channel.strip_edges().to_lower()
	if ch == "":
		ch = str(ProjectSettings.get_setting("blazium/sapi/channel", "stable")).strip_edges().to_lower()
	return "stable" if ch == "" else ch

func _build() -> String:
	var b := build_id.strip_edges()
	if b == "":
		b = str(ProjectSettings.get_setting("blazium/game/build_id", "")).strip_edges()
	return b if b.length() <= 64 and b.find("\n") == -1 and b.find("\r") == -1 else ""

static func _valid_logic(logic: String) -> bool:
	if logic.length() < 1 or logic.length() > 64:
		return false
	for i in logic.length():
		var c := logic.unicode_at(i)
		var ok := (c >= 97 and c <= 122) or (c >= 48 and c <= 57) or c == 95 or c == 45
		if not ok:
			return false
	return true

static func _new_key() -> String:
	var crypto := Crypto.new()
	return crypto.generate_random_bytes(16).hex_encode()

## Runs one logic. args is sent as the JSON body (or the query string for GET).
## opts: method ("POST" default, "GET", "PUT", "PATCH", "DELETE"), anonymous (bool, send no token),
## idempotency_key (String; a non-GET call gets one so retries apply once), channel (String).
func invoke(logic: String, args: Dictionary = {}, opts: Dictionary = {}) -> void:
	if OS.get_name() == "Web":
		_invoke_web(logic, args, opts)
		return
	if not _valid_logic(logic):
		call_failed.emit(logic, 0, "bad_request", "logic names are lowercase letters, digits, _ and -", "")
		return
	if _game_uid == "":
		_game_uid = str(ProjectSettings.get_setting("blazium/game/game_uid", ""))
	if _game_uid == "":
		call_failed.emit(logic, 0, "bad_request", "blazium/game/game_uid is not set", "")
		return
	var method := str(opts.get("method", "POST")).to_upper()
	var verbs := {"GET": HTTPClient.METHOD_GET, "POST": HTTPClient.METHOD_POST, "PUT": HTTPClient.METHOD_PUT, "PATCH": HTTPClient.METHOD_PATCH, "DELETE": HTTPClient.METHOD_DELETE}
	if not verbs.has(method):
		call_failed.emit(logic, 0, "bad_request", "method must be GET, POST, PUT, PATCH or DELETE", "")
		return
	var url := _base() + "/v1/" + _game_uid.uri_encode() + "/" + logic
	var body := ""
	if method == "GET":
		var query := PackedStringArray()
		for k in args.keys():
			query.append(str(k).uri_encode() + "=" + str(args[k]).uri_encode())
		if not query.is_empty():
			url += "?" + "&".join(query)
	else:
		body = JSON.stringify(args)
		if body.to_utf8_buffer().size() > MAX_BODY_BYTES:
			call_failed.emit(logic, 0, "body_too_large", "the request body is larger than 64 KiB", "")
			return
	var headers := PackedStringArray(["Content-Type: application/json", "Accept: application/json"])
	headers.append("X-Blazium-Channel: " + str(opts.get("channel", _channel())))
	var build := _build()
	if build != "":
		headers.append("X-Build-Id: " + build)
	if method != "GET":
		var key := str(opts.get("idempotency_key", ""))
		headers.append("Idempotency-Key: " + (key if key != "" else _new_key()))
	# The token is added per attempt in _send, so a retry gets a fresh one and keeps the other headers.
	var req := {"logic": logic, "url": url, "headers": headers, "verb": verbs[method], "body": body, "anonymous": bool(opts.get("anonymous", false)), "scoped": false, "refreshed": false, "epoch": GamesScript.session_epoch}
	_send(req, 0)

## A signed-in call belongs to the account that was signed in when it was made. Once that account
## session ends, the call is not sent again (retry or new token) and its reply is dropped.
static func _same_session(req: Dictionary) -> bool:
	return bool(req["anonymous"]) or int(req.get("epoch", -1)) == GamesScript.session_epoch

## Same as invoke. Kept for projects written against the first release.
func call_logic(logic: String, args: Dictionary = {}, opts: Dictionary = {}) -> void:
	invoke(logic, args, opts)

func _send(req: Dictionary, attempt: int) -> void:
	var logic: String = req["logic"]
	var headers: PackedStringArray = (req["headers"] as PackedStringArray).duplicate()
	if not bool(req["anonymous"]):
		# A call made for one player is never sent, or retried, with a later player's token.
		if not _same_session(req):
			return
		var token := await _bearer(req)
		if not _same_session(req):
			return
		if token != "":
			headers.append("Authorization: Bearer " + token)
	if not _same_session(req):
		return
	var http := HTTPRequest.new()
	http.timeout = timeout
	add_child(http)
	http.request_completed.connect(func(result: int, code: int, reply_headers: PackedStringArray, raw: PackedByteArray) -> void:
		http.queue_free()
		if not _same_session(req):
			return
		var request_id := _header(reply_headers, "x-request-id")
		if result != HTTPRequest.RESULT_SUCCESS:
			if attempt < max_retries:
				_retry(req, attempt, 0.0)

			else:
				call_failed.emit(logic, 0, "service_unavailable", "the Scripted API could not be reached", request_id)
			return
		if code == 401 and bool(req["scoped"]) and not bool(req["refreshed"]):
			# The token may have been revoked or aged out early. Ask once more.
			req["refreshed"] = true
			_forget_tokens()
			_send(req, attempt)
			return
		if _may_retry(code, reply_headers) and attempt < max_retries:
			_retry(req, attempt, _header(reply_headers, "retry-after").to_float())
			return
		var text := raw.get_string_from_utf8()
		var parsed = GamesScript.read_json(raw)
		if code >= 200 and code < 300:
			call_completed.emit(logic, code, parsed if parsed != null else text, request_id)
			return
		var key := "http_%d" % code
		var message := "the call was refused"
		if typeof(parsed) == TYPE_DICTIONARY and typeof(parsed.get("error")) == TYPE_DICTIONARY:
			key = str(parsed["error"].get("key", key))
			message = str(parsed["error"].get("message", message))
		elif text != "" and parsed == null:
			message = "the answer (HTTP %d) was not from the Scripted API" % code
		call_failed.emit(logic, code, key, message, request_id)
	)
	var err := http.request(str(req["url"]), headers, int(req["verb"]), str(req["body"]))
	if err != OK:
		http.queue_free()
		call_failed.emit(logic, 0, "bad_request", "the request could not be sent", "")

## Our host sends a 504 in place of the service's 503 and names the 503 in a header. Any other 504 can
## come after the script changed something, so it is not sent again.
static func _may_retry(code: int, headers: PackedStringArray) -> bool:
	return code == 429 or code == 503 or (code == 504 and _header(headers, "x-do-orig-status") == "503")

func _retry(req: Dictionary, attempt: int, retry_after: float) -> void:
	var wait := retry_after if retry_after > 0.0 else 0.5 * pow(2.0, attempt)
	await get_tree().create_timer(minf(wait, 8.0)).timeout
	if not _same_session(req):
		return
	_send(req, attempt + 1)

static func _header(headers: PackedStringArray, name: String) -> String:
	for h in headers:
		var i := h.find(":")
		if i > 0 and h.substr(0, i).strip_edges().to_lower() == name:
			return h.substr(i + 1).strip_edges()
	return ""

## Reads the public remote config values for the channel. Emits call_completed with logic "_config".
func _invoke_web(logic: String, args: Dictionary, opts: Dictionary) -> void:
	if not is_inside_tree():
		call_failed.emit(logic, 0, "NO_HOST", "no Blazium host is available", "")
		return
	var bridge = get_node_or_null("/root/BlaziumBridge")
	if bridge == null or not bridge.has_method("call_service"):
		call_failed.emit(logic, 0, "NO_HOST", "no Blazium host is available", "")
		return
	var res: Dictionary = await bridge.call_service("sapi.call", {"logic": logic, "args": args, "method": str(opts.get("method", "POST"))})
	if bool(res.get("ok", false)):
		call_completed.emit(logic, 200, res.get("data", {}), "")
		return
	var err = res.get("error", {})
	var key := "NO_HOST"
	var message := "no Blazium host is available"
	if typeof(err) == TYPE_DICTIONARY:
		key = str(err.get("code", key))
		message = str(err.get("message", message))
	call_failed.emit(logic, 0, key, message, "")

func get_public_config() -> void:
	if OS.get_name() == "Web":
		_invoke_web("_config", {}, {"method": "GET"})
		return
	if _game_uid == "":
		_game_uid = str(ProjectSettings.get_setting("blazium/game/game_uid", ""))
	if _game_uid == "":
		call_failed.emit("_config", 0, "bad_request", "blazium/game/game_uid is not set", "")
		return
	var url := _base() + "/v1/" + _game_uid.uri_encode() + "/_config?channel=" + _channel().uri_encode()
	_send({"logic": "_config", "url": url, "headers": PackedStringArray(["Accept: application/json"]), "verb": HTTPClient.METHOD_GET, "body": "", "anonymous": true, "scoped": false, "refreshed": false, "epoch": GamesScript.session_epoch}, 0)

func _games_node() -> Node:
	var tree := get_tree()
	return tree.get_first_node_in_group("blazium_games") if tree != null else null

## Refreshes the unified remote config on the BlaziumGames node (typed, cached on disk, works offline/without sign-in).
func refresh_config(explicit_build_id: String = "") -> void:
	var games := _games_node()
	if games != null and games.has_method("refresh_config"):
		games.call("refresh_config", explicit_build_id)

func get_config_string(key: String, default_value: String = "") -> String:
	var games := _games_node()
	return str(games.call("get_config_string", key, default_value)) if games != null and games.has_method("get_config_string") else default_value

func get_config_number(key: String, default_value: float = 0.0) -> float:
	var games := _games_node()
	return float(games.call("get_config_number", key, default_value)) if games != null and games.has_method("get_config_number") else default_value

func get_config_int(key: String, default_value: int = 0) -> int:
	var games := _games_node()
	return int(games.call("get_config_int", key, default_value)) if games != null and games.has_method("get_config_int") else default_value

func get_config_bool(key: String, default_value: bool = false) -> bool:
	var games := _games_node()
	return bool(games.call("get_config_bool", key, default_value)) if games != null and games.has_method("get_config_bool") else default_value

func get_config_json(key: String, default_value: Variant = {}) -> Variant:
	var games := _games_node()
	return games.call("get_config_json", key, default_value) if games != null and games.has_method("get_config_json") else default_value

func get_config_version() -> String:
	var games := _games_node()
	return str(games.call("get_config_version")) if games != null and games.has_method("get_config_version") else ""
