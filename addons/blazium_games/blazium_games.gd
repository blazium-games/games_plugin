class_name BlaziumGames
extends Node

## Auth channel only. The socket closes after the JWT arrives.
## Lobby and ICE use that token on their own connections.

signal login_url_received(url: String)
## A console or TV can show this code and verification_url instead of a link. The player types the code at that address.
signal login_code_received(user_code: String, verification_url: String)
## The player signed in but still has to finish a step on the website (terms, setup, authenticator). The socket stays open and logged_in follows.
signal login_pending(gate: String)
signal session_refreshed(jwt: String)
signal logged_out
signal logged_in(jwt: String)
signal login_failed(message: String)
signal session_expired
signal steam_signed_in(steam_id: String, token: String)
signal steam_sign_in_failed(message: String)
signal bug_reported(bug_uid: String)
signal bug_report_failed(message: String)
## A part of a bug report was left out ("screenshot" or "log"). The report itself is still sent.
signal bug_report_incomplete(part: String, reason: String)
## The service could not be reached, so the report waits on this device. bug_reported follows once it is sent.
signal bug_report_saved(report_id: String)
signal bug_notices_ready(body: Dictionary)
signal bug_notices_failed(message: String)
signal ownership_ready(body: Dictionary)
signal ownership_failed(message: String)
signal progress_recorded(body: Dictionary)
signal progress_ready(body: Dictionary)
signal progress_failed(message: String)
signal patch_notices_ready(body: Dictionary)
signal patch_notices_failed(message: String)
signal item_completed(body: Dictionary)
signal item_failed(message: String)
signal events_flushed(count: int)
## The player updated analytics/telemetry consent choices.
signal consent_changed(consent: Dictionary)
## Local analytics data was cleared (and any remote deletion request finished).
signal analytics_data_deleted(result: Dictionary)
## Remote config values were fetched and changed from the previous cached snapshot.
signal config_updated(values: Dictionary, version: String)
## The guest session this game held was merged into the account that just signed in. status is
## done, pending, skipped or none; guest_id is the guest that was merged.
signal guest_merged(status: String, guest_id: String)

const DEVICE_FILE := "user://blazium_device.cfg"
const MAX_QUEUED_EVENTS := 500
const SIGNED_IN_BATCH_LIMIT := 60 * 1024
const LOGIN_URL := "wss://login.blazium.online/api/v1/connect"
const API := "https://api.blazium.online/api/v1"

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

func _login_url() -> String:
	var id := _discord_application_id()
	if id != "":
		return "wss://%s.discordsays.com/.proxy/blazium/login/api/v1/connect" % id
	return LOGIN_URL

var jwt: String = ""
var user_id: String = ""
var game_uid: String = ""
var steam_token: String = ""
var steam_id: String = ""

## Short-lived tokens by audience ("sapi", "lobby"): {"reply": Dictionary, "until": msec}.
var _scoped_tokens := {}
## Bumped whenever the Blazium login, the Steam session, or the scoped-token cache is replaced or
## dropped. A network call records them when it starts and discards its reply if they changed, so
## a reply for a player who signed out, or was replaced, never becomes the current session.
var _login_gen := 0
var _steam_gen := 0
var _scoped_gen := 0

var _socket: WebSocketPeer
var _sent_getid := false
var _play_accum := 0.0
var _reporting := true
## Seconds to wait for the browser sign-in. 0 waits until the socket closes.
var login_timeout := 120.0
var _login_elapsed := 0.0
var _session_expired_sent := false
## Seconds between automatic sends of signed-in queue_event batches. 0 sends only on flush_events or a full queue.
var event_flush_seconds := 30.0
var _event_queue: Array = []
var _event_flushing := false
var _event_flush_accum := 0.0
var _errors: Node
var _metrics: Node
var _signed_in_retry_request_id := ""
var _signed_in_retry_count := 0
var _device_uid := ""
## Optional build ID override. When empty, resolved automatically from .blazium-build.yml or ProjectSettings.
var analytics_build_id: String = ""
## When true, no analytics files are created and no events are queued until set_consent() accepts usage.
var require_analytics_consent := false
## When true (default), public analytics events omit device identifiers.
## When false, they carry the random install ID after the player accepted usage, signed in or not.
var anonymous_analytics := true
## When true, record_event/queue_event/track send through the signed-in /private/player/progress route.
## Default false routes through the persistent disk queue to /api/v1/public/events without sign-in.
var use_signed_in_events := false
## When true, script errors and runs that ended without a clean exit are counted and sent. Off by default.
## Script errors need Godot 4.5 or newer. They follow the "errors" consent, unclean exits "crashes".
var report_errors := false
## When true, starts and ends an analytics session automatically on _ready(), pause/resume and quit.
var auto_manage_sessions := false
## When true, marks batches with editor_test = true, flushes immediately and prints rejection hints.
var analytics_test_mode := false
## In the editor, events go out at once as tests, and the Output panel says what the service thinks of each one.
## A test never counts as a player. Set to false to send them like the events of a debug build.
var test_events_in_editor := true
## When true and Blazium Engine's built-in Analytics singleton is active, delegate to it and never send twice.
var prefer_engine_analytics := true
## Pause duration (seconds) after which resuming starts a new analytics session (30 minutes by default).
var session_timeout_seconds := 1800
## When true, fetches remote config non-blockingly on _ready() and refreshes periodically.
var auto_refresh_config := true
## Seconds between periodic remote config checks (minimum 30s; 0 disables periodic polling).
var config_refresh_seconds := 300.0

## A running play session says so this often, together with the next send. The service takes a session
## for gone after 4 minutes without a word.
const ALIVE_MSEC := 60000
const LaunchQueue = preload("res://addons/blazium_games/standard_event_queue.gd")
const AnalyticsHelper = preload("res://addons/blazium_games/blazium_analytics.gd")
const ErrorReporter = preload("res://addons/blazium_games/blazium_errors.gd")
const MetricCollector = preload("res://addons/blazium_games/blazium_metrics.gd")
const RemoteConfigHelper = preload("res://addons/blazium_games/blazium_remote_config.gd")
var _launch := LaunchQueue.new()
var _launch_http: HTTPRequest
var _launch_token_retry := 0
var _analytics := AnalyticsHelper.new()
var _remote_config := RemoteConfigHelper.new()
var _config_http: HTTPRequest
var _config_fetching := false
var _config_refresh_accum := 0.0
var _global_fields := {}
var _config_version := ""
var _test_version := ""
var _experiment_id := ""
var _experiment_variant := ""
var _experiments := {}
var _session_active := false
var _session_build_id := ""
var _session_start_msec := 0
var _session_start_unix := 0
## The player agreed to a record of this play session before it started, in words that named it.
var _session_agreed := false
var _session_errors_before := 0
var _next_alive_msec := 0
var _app_asleep := false
var _session_last_touch_unix := 0
var _session_paused_unix := 0
var _session_touch_accum := 0.0
var _boot_ok_sent := false
var _first_input_sent := false
var _web_lifecycle_hooked := false
var _web_hide_cb
## The guest Scripted API token request_scoped_token("sapi") last returned, sent once with the next
## sign-in so the guest's progress follows the player. It is a secret: never logged, saved or emitted.
## It outlives forget_scoped_tokens (start_login clears the cache first) and is dropped when a login completes.
var _guest_sapi_token := ""
var _guest_sapi_until := 0
## What the service said about the last guest merge: {"status", "guest_id"}, or {}.
var last_merged_guest := {}

## Changes whenever the signed-in account may change (sign-out, a new sign-in, a restore). It is shared
## by every node in the process: lobby and ICE nodes record it when they are admitted and drop the
## socket, admit ticket and relay servers they hold once it moves on.
static var session_epoch := 0

func _init() -> void:
	preload("blazium_log_text.gd").mark_start()

func _ready() -> void:
	add_to_group("blazium_games")
	if game_uid == "":
		game_uid = str(ProjectSettings.get_setting("blazium/game/game_uid", ""))
	if game_uid == "" and _is_web_platform():
		game_uid = _resolve_web_game_uid()
	if analytics_build_id == "":
		analytics_build_id = str(ProjectSettings.get_setting("blazium/game/build_id", "")).strip_edges()
	if not require_analytics_consent:
		if ProjectSettings.has_setting("blazium/analytics/require_user_consent"):
			require_analytics_consent = bool(ProjectSettings.get_setting("blazium/analytics/require_user_consent", false))
		elif ProjectSettings.has_setting("application/analytics/require_user_consent"):
			require_analytics_consent = bool(ProjectSettings.get_setting("application/analytics/require_user_consent", false))
	var eng := _engine_analytics_singleton()
	if eng != null and eng.has_signal("consent_changed"):
		eng.connect("consent_changed", _on_engine_consent_changed)
	_take_window_answer()
	_follow_engine_no()
	# The player said yes before this game had a crash reporter that sends a crash dump. Ask again first.
	if get_crash_reporter() == "extension" and _analytics.withdraw_short_crash_yes():
		Engine.get_singleton("BlaziumCrash").call("reload_consent")
	if not auto_manage_sessions and ProjectSettings.has_setting("blazium/analytics/auto_sessions"):
		auto_manage_sessions = bool(ProjectSettings.get_setting("blazium/analytics/auto_sessions", false))
	if ProjectSettings.has_setting("blazium/config/auto_refresh"):
		auto_refresh_config = bool(ProjectSettings.get_setting("blazium/config/auto_refresh", true))
	_forget_legacy_session_file()
	logged_in.connect(func(_jwt: String) -> void: send_saved_bug_reports())
	steam_signed_in.connect(func(_id: String, _token: String) -> void: send_saved_bug_reports())
	send_saved_bug_reports.call_deferred()
	_install_web_lifecycle_hooks()
	# A paused game still runs, so its sign of life must not stop with _process().
	var alive := Timer.new()
	alive.process_mode = Node.PROCESS_MODE_ALWAYS
	alive.autostart = true
	alive.timeout.connect(func() -> void:
		if _is_alive_due():
			flush_standard_events())
	add_child(alive, false, Node.INTERNAL_MODE_BACK)
	if not report_errors:
		report_errors = bool(ProjectSettings.get_setting("blazium/errors/report", false))
	if report_errors:
		start_error_reports()
	_metric_collector()
	_ensure_remote_config_loaded()
	if auto_refresh_config and _valid_uid(game_uid):
		call_deferred("refresh_config")
	if auto_manage_sessions and has_consent("usage") and not is_using_engine_analytics():
		start_session()
		call_deferred("_record_auto_boot_ok")

## Ends everything the previous account opened through the other nodes. Runs before anything else in
## logout, start_login and restore, so a lobby or relay list cannot outlive the login it was made with.
func _end_account_session() -> void:
	session_epoch += 1
	forget_scoped_tokens()
	_event_queue.clear()
	_signed_in_retry_request_id = ""
	_signed_in_retry_count = 0
	var tree := get_tree()
	if tree == null:
		return
	tree.call_group("blazium_lobby", "forget_session")
	tree.call_group("blazium_ice", "forget_session")

const BRIDGE_PATH := "/root/BlaziumBridge"
const BRIDGE_GROUP := "blazium_service"
## Set by a test to get a bridge outside a browser.
static var bridge_script: Script = null

## The node that talks to the page: the autoload BlaziumBridge, another BlaziumService of the game, or the one
## that open_web_bridge() made. null when there is none.
static func web_bridge(node: Node) -> Node:
	if not node.is_inside_tree():
		return null
	var named := node.get_node_or_null(BRIDGE_PATH)
	return named if named != null else node.get_tree().get_first_node_in_group(BRIDGE_GROUP)

## Same, and makes the bridge in a browser when the game has none. All nodes of the addon share it, and it stays
## until the game ends. Use it with await.
static func open_web_bridge(node: Node) -> Node:
	var found := web_bridge(node)
	if found != null or not node.is_inside_tree() or (OS.get_name() != "Web" and bridge_script == null):
		return found
	var root := node.get_tree().root
	# While the game starts, its autoloads may still be on their way, and the root takes no new child.
	await node.get_tree().process_frame
	found = web_bridge(root)
	if found != null:
		return found
	# By path at run time, because the service itself preloads this script.
	var script: Script = bridge_script if bridge_script != null else load("res://addons/blazium_games/blazium_service.gd")
	var made: Node = script.new()
	made.name = "BlaziumSharedBridge"
	made.shared = true
	# A paused game waits for the page too.
	made.process_mode = Node.PROCESS_MODE_ALWAYS
	root.add_child(made)
	return made

## Asks the play page. The browser never holds a login JWT, so player calls go through window.Blazium.
func _bridge_call(method: String, params: Dictionary = {}) -> Dictionary:
	if not is_inside_tree():
		return {"ok": false, "error": {"code": "NO_HOST", "message": "NO_HOST"}}
	var bridge = await open_web_bridge(self)
	if bridge == null or not bridge.has_method("call_service"):
		return {"ok": false, "error": {"code": "NO_HOST", "message": "NO_HOST"}}
	var res = await bridge.call_service(method, params)
	if typeof(res) != TYPE_DICTIONARY:
		return {"ok": false, "error": {"code": "SERVER_ERROR", "message": "SERVER_ERROR"}}
	return res

func _bridge_error(res: Dictionary, fallback: String) -> String:
	var err = res.get("error", {})
	if typeof(err) == TYPE_DICTIONARY:
		var code := str(err.get("code", ""))
		if code != "":
			return code
	elif typeof(err) == TYPE_STRING and str(err) != "":
		return str(err)
	return fallback

func _bridge_data(res: Dictionary) -> Dictionary:
	var data = res.get("data", {})
	return data if typeof(data) == TYPE_DICTIONARY else {}

## Who is signed in now. A function, because a lambda in Godot 4.1 reads an old value of a static variable.
func _owner_now() -> Array:
	return [_login_gen, session_epoch]

## Called when the page hosting the game switched the account in place (sign-in or sign-out in the
## browser) without this node signing anyone in. Ends what the previous account opened, exactly like a
## sign-in change: session_epoch moves on, scoped tokens are dropped, and lobby and ICE nodes forget their session.
func adopt_bridge_session() -> void:
	_drop_guest_token()
	_end_account_session()
	_launch_token_retry = 0
	_drop_group_values()

## Values for a group of players belong to the one who was signed in, and the next one may have others.
func _drop_group_values() -> void:
	if _remote_config.is_personal():
		_forget_experiments.call_deferred()
	elif _remote_config.uses_groups():
		refresh_config.call_deferred()

func _drop_guest_token() -> void:
	_guest_sapi_token = ""
	_guest_sapi_until = 0

## The message that hands a held guest token to the login service, or "" when there is none (or it ran out).
func _bind_guest_message() -> String:
	if _guest_sapi_token == "" or Time.get_ticks_msec() >= _guest_sapi_until:
		return ""
	return JSON.stringify({"action": "bind_guest", "token": _guest_sapi_token, "device_uid": device_uid()})

func _send_login_text(text: String) -> void:
	if _socket != null:
		_socket.send_text(text)

## Forgets the Steam session of the previous player; a Steam reply still in flight is dropped.
func _drop_steam_session() -> void:
	_steam_gen += 1
	steam_token = ""
	steam_id = ""

## Not through prompt_sign_in() of the bridge: without a page that one starts this node's sign-in again.
func _web_sign_in() -> void:
	var res: Dictionary = await _bridge_call("auth.promptSignIn", {"reason": ""})
	if not bool(res.get("ok", false)) and _bridge_error(res, "NO_HOST") == "NO_HOST":
		login_failed.emit("NO_HOST")

func start_login() -> void:
	if OS.get_name() == "Web":
		forget_scoped_tokens()
		_web_sign_in()
		return
	_end_account_session()
	if not _valid_uid(game_uid):
		login_failed.emit("blazium/game/game_uid must be the project UUID")
		return
	jwt = ""
	user_id = ""
	_drop_steam_session()
	_new_login_session()
	forget_scoped_tokens()
	_reporting = true
	_play_accum = 0.0
	_sent_getid = false
	_login_elapsed = 0.0
	_session_expired_sent = false
	if _socket != null:
		_socket.close()
		_socket = null
	_socket = WebSocketPeer.new()
	_socket.supported_protocols = PackedStringArray(["blazium", game_uid])
	var err := _socket.connect_to_url(_login_url())
	if err != OK:
		login_failed.emit("WebSocket connect failed")
		_socket = null

func cancel_login() -> void:
	_login_elapsed = 0.0
	_sent_getid = false
	if _socket != null:
		_socket.close()
		_socket = null

func _process(delta: float) -> void:
	_engine_no_wait -= delta
	if _engine_no_wait <= 0.0:
		_engine_no_wait = 1.0
		_follow_engine_no()
		if _saved_bugs_held and not _is_engine_restricted():
			send_saved_bug_reports()
	_tick_playtime(delta)
	_tick_refresh(delta)
	_tick_events(delta)
	_tick_launch_events()
	_tick_analytics_session(delta)
	_tick_remote_config(delta)
	if _socket == null:
		return
	_socket.poll()
	var state := _socket.get_ready_state()
	if state == WebSocketPeer.STATE_CLOSED and jwt == "":
		_socket = null
		_login_elapsed = 0.0
		login_failed.emit("Connection closed")
		return
	if jwt == "" and login_timeout > 0.0:
		_login_elapsed += delta
		if _login_elapsed >= login_timeout:
			if _socket != null:
				_socket.close()
			_socket = null
			_sent_getid = false
			_login_elapsed = 0.0
			login_failed.emit("Sign-in timed out")
			return
	if state == WebSocketPeer.STATE_OPEN and not _sent_getid:
		_socket.send_text('{"action":"getid"}')
		_sent_getid = true
	while _socket != null and _socket.get_available_packet_count() > 0:
		var text := _socket.get_packet().get_string_from_utf8()
		var parsed = JSON.parse_string(text)
		if typeof(parsed) != TYPE_DICTIONARY:
			continue
		_on_message(parsed)

func _on_message(message: Dictionary) -> void:
	var action := str(message.get("action", ""))
	if action == "conn_id" or action == "id":
		_send_login_text('{"action":"getlogin"}')
		# Hand over the guest session so its progress follows the player. A refusal never stops the sign-in.
		var bind := _bind_guest_message()
		if bind != "":
			_send_login_text(bind)
	elif action == "guest_bound" or action == "guest_bind_failed":
		# Non-fatal and silent: sign-in continues either way.
		pass
	elif action == "login_url" or action == "getlogin":
		var url := str(message.get("login_url", message.get("url", "")))
		if url != "":
			login_url_received.emit(url)
		var code := str(message.get("user_code", ""))
		if code != "":
			login_code_received.emit(code, str(message.get("verification_url", "")))
	elif action == "login_pending":
		login_pending.emit(str(message.get("gate", "")))
	elif action == "jwt" or action == "login_success":
		var token := str(message.get("jwt", message.get("token", "")))
		if token == "":
			login_failed.emit("Login response had no token")
			return
		_new_login_session()
		_end_account_session()
		jwt = token
		_reporting = true
		_play_accum = 0.0
		_login_elapsed = 0.0
		_session_expired_sent = false
		user_id = str(message.get("uid", message.get("user_id", "")))
		_drop_guest_token()
		if _socket != null:
			_socket.close()
		_socket = null
		_save_session()
		var merged = message.get("merged_guest", null)
		last_merged_guest = {}
		if typeof(merged) == TYPE_DICTIONARY:
			last_merged_guest = {"status": str(merged.get("status", "none")), "guest_id": str(merged.get("guest_id", ""))}
		logged_in.emit(jwt)
		if not last_merged_guest.is_empty():
			guest_merged.emit(last_merged_guest["status"], last_merged_guest["guest_id"])
	elif action == "error":
		login_failed.emit(str(message.get("message", "Login failed")))

## ---- Session for a player who signed in without the launcher -------------------------------------
##
## The launcher keeps a session fresh for a game it started. A game with no launcher keeps its own:
## it refreshes the login before it expires, can remember it between runs, and signs out.

## Remember the login between runs. Off by default. The login token is kept only in the operating
## system's credential store: the Secret Service keyring (secret-tool) on Linux and BSD, the login
## keychain on macOS, and DPAPI for the current user on Windows. Where no such store is reachable (web,
## Android, iOS, consoles, a desktop without one, or Godot 4.1 and 4.2) nothing is saved: keep the token in the platform's
## secure storage yourself and call restore_session_from(token).
var persist_session := false
## Refresh when this many seconds are left. The service accepts a refresh at any time while the login is live.
var refresh_margin := 24 * 3600
## Written by earlier versions with a key anyone holding the game could rebuild. Never read, only deleted.
const LEGACY_SESSION_FILE := "user://blazium_session.dat"
## Windows only: the login token sealed with DPAPI for the current user and this game.
const SESSION_DPAPI_FILE := "user://blazium_session.dpapi"
const SESSION_SERVICE := "blazium-games"
const KEYCHAIN_TOOL := "/usr/bin/security"
const CREDENTIAL_TOOL_TIMEOUT_MSEC := 15000
var _refresh_clock := 0.0
var _refreshing := false

## Seconds since 1970 when the current login token expires, or 0 when there is none.
func session_expiry() -> int:
	if jwt == "":
		return 0
	var parts := jwt.split(".")
	if parts.size() != 3:
		return 0
	var raw := parts[1].replace("-", "+").replace("_", "/")
	while raw.length() % 4 != 0:
		raw += "="
	var parsed = JSON.parse_string(Marshalls.base64_to_raw(raw).get_string_from_utf8())
	if typeof(parsed) != TYPE_DICTIONARY:
		return 0
	return int(parsed.get("exp", 0))

func is_signed_in() -> bool:
	var exp := session_expiry()
	return jwt != "" and exp > int(Time.get_unix_time_from_system())

func _tick_refresh(delta: float) -> void:
	if jwt == "" or _refreshing:
		return
	_refresh_clock += delta
	if _refresh_clock < 300.0:
		return
	_refresh_clock = 0.0
	var left := session_expiry() - int(Time.get_unix_time_from_system())
	if left > 0 and left <= refresh_margin:
		refresh_session()

## Asks for a new login token before the current one expires. Returns true when it worked. A refusal
## because the login is over emits session_expired. Use it with await, or watch session_refreshed.
func refresh_session() -> bool:
	if jwt == "" or _refreshing or not is_inside_tree():
		return false
	_refreshing = true
	var gen := _login_gen
	var token := jwt
	var http := _add_request()
	if http == null:
		return false
	http.timeout = 15.0
	var err := http.request(_api() + "/public/token/refresh", ["Authorization: Bearer " + token], HTTPClient.METHOD_POST)
	if err != OK:
		http.queue_free()
		_refreshing = false
		return false
	var result: Array = await http.request_completed
	http.queue_free()
	if gen != _login_gen:
		return false
	_refreshing = false
	if result.size() < 4 or int(result[0]) != HTTPRequest.RESULT_SUCCESS:
		return false
	var code: int = result[1]
	_note_http(code, token)
	var body = _data(result[3])
	if code < 200 or code >= 300 or typeof(body) != TYPE_DICTIONARY or str(body.get("token", "")) == "":
		return false
	jwt = str(body["token"])
	# The old login id is gone, so tokens made from it are too.
	forget_scoped_tokens()
	_save_session()
	session_refreshed.emit(jwt)
	return true

## Uses a login token the game kept elsewhere (a platform secure store, for example). If it is
## close to expiry it is refreshed first. Emits logged_in on success, login_failed otherwise.
func restore_session_from(token: String) -> void:
	_new_login_session()
	_end_account_session()
	_drop_steam_session()
	var gen := _login_gen
	jwt = token.strip_edges()
	user_id = ""
	_session_expired_sent = false
	var left := session_expiry() - int(Time.get_unix_time_from_system())
	if jwt == "" or left <= 0:
		jwt = ""
		login_failed.emit("The saved sign-in has expired")
		return
	var ok := true
	if left <= refresh_margin:
		ok = await refresh_session()
	if gen != _login_gen:
		return
	if not ok and session_expiry() <= int(Time.get_unix_time_from_system()):
		jwt = ""
		login_failed.emit("The saved sign-in could not be renewed")
		return
	_reporting = true
	_drop_guest_token()
	logged_in.emit(jwt)

## Reads the login saved by an earlier run when persist_session is on. Emits logged_in or login_failed.
func restore_session() -> void:
	_end_account_session()
	if not persist_session:
		login_failed.emit("Saved sign-ins are off")
		return
	var token := _load_session()
	if token == "":
		login_failed.emit("No saved sign-in")
		return
	await restore_session_from(token)

## Signs out: the service ends this login, and the saved copy and cached tokens are dropped.
func logout() -> void:
	if OS.get_name() == "Web":
		await _bridge_call("auth.logout", {})
		_end_account_session()
		logged_out.emit()
		return
	_end_account_session()
	_drop_guest_token()
	var token := jwt
	cancel_login()
	_new_login_session()
	_steam_gen += 1
	forget_scoped_tokens()
	jwt = ""
	user_id = ""
	steam_token = ""
	steam_id = ""
	_forget_saved_session()
	_reporting = false
	var gen := _login_gen
	if token != "" and is_inside_tree():
		var http := HTTPRequest.new()
		http.timeout = 10.0
		add_child(http)
		if http.request(_api() + "/private/logout", ["Authorization: Bearer " + token], HTTPClient.METHOD_POST) == OK:
			await http.request_completed
		http.queue_free()
	# Someone signed in while the service was ending this login; they are not signed out.
	if gen != _login_gen:
		return
	logged_out.emit()

## Adds the HTTP node for a request made for the signed-in account. Copy the login before calling it:
## add_child runs game code (child_entered_tree) that can sign someone else in. When that happens the
## node is freed and null is returned, so the request is never sent. steam also covers the Steam session.
func _add_request(steam: bool = false) -> HTTPRequest:
	var login_gen := _login_gen
	var steam_gen := _steam_gen
	var http := HTTPRequest.new()
	add_child(http)
	if login_gen != _login_gen or (steam and steam_gen != _steam_gen):
		http.queue_free()
		return null
	return http

## Starts a new login generation: replies to calls made under the previous login are ignored.
func _new_login_session() -> void:
	# A public request contains no bearer token. Let its response finish,
	# but reserve the old queue and callbacks for that sign-in alone.
	var prev_session := _launch.session
	_launch_http = null
	_launch = LaunchQueue.new()
	_launch.session = prev_session
	_launch_token_retry = 0
	_login_gen += 1
	_refreshing = false
	_refresh_clock = 0.0
	# A batch still in flight belongs to the previous login; its reply is dropped unseen.
	_event_flushing = false
	_signed_in_retry_request_id = ""
	_signed_in_retry_count = 0
	_drop_group_values()

## Wraps a request_completed handler for a request made for the signed-in account. Call it in the
## same frame the request is sent: it records that sign-in (the login, and the Steam session when the
## request is authorized with it), and a reply that arrives after either changed is freed unseen, so a
## previous player's body, refusal or 401 never reaches the player signed in now.
func _bind_reply(http: HTTPRequest, on_reply: Callable, steam: bool = false) -> Callable:
	var login_gen := _login_gen
	var steam_gen := _steam_gen if steam else -1
	return func(result: int, code: int, headers: PackedStringArray, raw: PackedByteArray) -> void:
		if login_gen != _login_gen or (steam_gen >= 0 and steam_gen != _steam_gen):
			http.queue_free()
			return
		on_reply.call(result, code, headers, raw)

## Which credential store holds the saved login here: "secret-tool", "keychain", "dpapi", or "" for none.
func _session_store() -> String:
	if not _valid_uid(game_uid):
		return ""
	if not OS.has_method("execute_with_pipe") or not OS.has_method("get_process_exit_code"):
		return ""  # Godot 4.1 and 4.2 cannot give a tool its text on stdin.
	if OS.has_feature("linuxbsd"):
		return "secret-tool" if _secret_tool() != "" else ""
	if OS.get_name() == "macOS":
		return "keychain" if FileAccess.file_exists(KEYCHAIN_TOOL) else ""
	if OS.get_name() == "Windows":
		return "dpapi" if _powershell() != "" else ""
	return ""

func _secret_tool() -> String:
	# OS.execute with output runs through sh on Unix, so only plain directories are accepted.
	var plain := RegEx.new()
	plain.compile("^/[A-Za-z0-9._/+-]*$")
	for dir in OS.get_environment("PATH").split(":", false):
		if plain.search(dir) == null:
			continue
		var path := dir.path_join("secret-tool")
		if FileAccess.file_exists(path):
			return path
	return ""

func _powershell() -> String:
	var root := OS.get_environment("SystemRoot")
	if root == "" or not root.is_absolute_path():
		return ""
	var path := root.trim_suffix("\\") + "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"
	return path if FileAccess.file_exists(path) else ""

## A login token is a JWT. Anything else is neither stored nor accepted back from a store.
func _storable_token(token: String) -> bool:
	var re := RegEx.new()
	re.compile("^[A-Za-z0-9_.-]{1,16384}$")
	return re.search(token) != null

func _ps_literal(text: String) -> String:
	for quote in ["'", "\u2018", "\u2019", "\u201A", "\u201B"]:
		text = text.replace(quote, quote + quote)
	return "'" + text + "'"

func _ps_args(script: String) -> PackedStringArray:
	var full := "$ErrorActionPreference='Stop';$ProgressPreference='SilentlyContinue';Add-Type -AssemblyName System.Security;" + script
	return PackedStringArray(["-NoProfile", "-NonInteractive", "-EncodedCommand", Marshalls.raw_to_base64(full.to_utf16_buffer())])

func _dpapi_entropy() -> String:
	return "[Text.Encoding]::UTF8.GetBytes(%s)" % _ps_literal("blazium-session|" + game_uid)

## Hands secret to a credential tool on its stdin, so it never appears in a command line.
func _pipe_secret(path: String, args: PackedStringArray, secret: String) -> bool:
	var proc: Dictionary = OS.call("execute_with_pipe", path, args)
	if proc.is_empty():
		return false
	var stdio: FileAccess = proc["stdio"]
	stdio.store_string(secret)
	stdio.close()
	var pid: int = proc["pid"]
	var deadline := Time.get_ticks_msec() + CREDENTIAL_TOOL_TIMEOUT_MSEC
	var ok := true
	while OS.is_process_running(pid):
		if Time.get_ticks_msec() > deadline:
			OS.kill(pid)
			ok = false
			break
		OS.delay_msec(10)
	var stderr = proc.get("stderr", null)
	if stderr is FileAccess:
		stderr.close()
	return ok and OS.call("get_process_exit_code", pid) == 0

func _save_session() -> void:
	_forget_legacy_session_file()
	if not persist_session or jwt == "" or not _storable_token(jwt):
		return
	match _session_store():
		"secret-tool":
			_pipe_secret(_secret_tool(), PackedStringArray(["store", "--label=Blazium Games sign-in", "service", SESSION_SERVICE, "game", game_uid]), jwt)
		"keychain":
			# Interactive mode reads the command from stdin. game_uid and the token are checked to hold no spaces or quotes.
			_pipe_secret(KEYCHAIN_TOOL, PackedStringArray(["-i"]), "add-generic-password -U -s %s -a %s -w %s\n" % [SESSION_SERVICE, game_uid, jwt])
		"dpapi":
			var target := _ps_literal(ProjectSettings.globalize_path(SESSION_DPAPI_FILE))
			_pipe_secret(_powershell(), _ps_args(
				"$t=[Console]::In.ReadToEnd().Trim();" +
				"$b=[Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($t)," + _dpapi_entropy() + ",[Security.Cryptography.DataProtectionScope]::CurrentUser);" +
				"[IO.File]::WriteAllText(" + target + ",[Convert]::ToBase64String($b))"
			), jwt)

func _load_session() -> String:
	_forget_legacy_session_file()
	var out := []
	var code := -1
	match _session_store():
		"secret-tool":
			code = OS.execute(_secret_tool(), PackedStringArray(["lookup", "service", SESSION_SERVICE, "game", game_uid]), out)
		"keychain":
			code = OS.execute(KEYCHAIN_TOOL, PackedStringArray(["find-generic-password", "-s", SESSION_SERVICE, "-a", game_uid, "-w"]), out)
		"dpapi":
			if not FileAccess.file_exists(SESSION_DPAPI_FILE):
				return ""
			var source := _ps_literal(ProjectSettings.globalize_path(SESSION_DPAPI_FILE))
			code = OS.execute(_powershell(), _ps_args(
				"$b=[Convert]::FromBase64String([IO.File]::ReadAllText(" + source + ").Trim());" +
				"[Console]::Out.Write([Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect($b," + _dpapi_entropy() + ",[Security.Cryptography.DataProtectionScope]::CurrentUser)))"
			), out)
	if code != 0 or out.is_empty():
		return ""
	var token := str(out[0]).strip_edges()
	return token if _storable_token(token) else ""

func _forget_saved_session() -> void:
	_forget_legacy_session_file()
	match _session_store():
		"secret-tool":
			OS.execute(_secret_tool(), PackedStringArray(["clear", "service", SESSION_SERVICE, "game", game_uid]), [])
		"keychain":
			OS.execute(KEYCHAIN_TOOL, PackedStringArray(["delete-generic-password", "-s", SESSION_SERVICE, "-a", game_uid]), [])
	if FileAccess.file_exists(SESSION_DPAPI_FILE):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(SESSION_DPAPI_FILE))

func _forget_legacy_session_file() -> void:
	if FileAccess.file_exists(LEGACY_SESSION_FILE):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(LEGACY_SESSION_FILE))

## Asks for the chat sign-in details (host, port, nick and a ten minute password) for the Blazium IRC
## server. Use it with await. It needs a login. The reply is the service's fields, or {"ok": false, "error"}.
func request_chat_token() -> Dictionary:
	if OS.get_name() == "Web":
		var res: Dictionary = await _bridge_call("chat.token", {})
		if not bool(res.get("ok", false)):
			return {"ok": false, "error": _bridge_error(res, "NO_HOST")}
		var chat := _bridge_data(res)
		chat["ok"] = true
		return chat
	if jwt == "" or not is_inside_tree():
		return {"ok": false, "error": "sign in before asking for chat access"}
	var gen := _login_gen
	var token := jwt
	var http := _add_request()
	if http == null:
		return {"ok": false, "error": "the sign-in changed while chat access was requested"}
	http.timeout = 15.0
	if http.request(_api() + "/private/irc/token", ["Authorization: Bearer " + token, "Content-Type: application/json"], HTTPClient.METHOD_POST, "{}") != OK:
		http.queue_free()
		return {"ok": false, "error": "the chat request could not be sent"}
	var result: Array = await http.request_completed
	http.queue_free()
	if gen != _login_gen:
		return {"ok": false, "error": "the sign-in changed while chat access was requested"}
	if result.size() < 4 or int(result[0]) != HTTPRequest.RESULT_SUCCESS:
		return {"ok": false, "error": "the chat service could not be reached"}
	var code: int = result[1]
	_note_http(code, token)
	var body = _data(result[3])
	if code < 200 or code >= 300 or typeof(body) != TYPE_DICTIONARY:
		return {"ok": false, "error": _error_text(body, "chat access was refused")}
	return body

## Asks whether the guest session this game held was merged into the signed-in account. Needs a login.
## Use it with await. The reply is the service's body, {"ok": true, "merged_guest": {"status", "guest_id"} | null},
## or {"ok": false, "error": "text"}. status is done, pending, skipped or none: poll again while it is pending.
func merge_status() -> Dictionary:
	if OS.get_name() == "Web":
		return {"ok": false, "error": "NOT_SUPPORTED"}
	if jwt == "" or not _valid_uid(game_uid) or not is_inside_tree():
		return {"ok": false, "error": "sign in before asking about a guest merge"}
	var gen := _login_gen
	var token := jwt
	var http := _add_request()
	if http == null:
		return {"ok": false, "error": "the sign-in changed while the merge status was requested"}
	http.timeout = 15.0
	var url := _api() + "/runtime/games/" + game_uid.uri_encode() + "/auth/merge-status"
	if http.request(url, ["Authorization: Bearer " + token], HTTPClient.METHOD_GET) != OK:
		http.queue_free()
		return {"ok": false, "error": "the merge status request could not be sent"}
	var result: Array = await http.request_completed
	http.queue_free()
	if gen != _login_gen:
		return {"ok": false, "error": "the sign-in changed while the merge status was requested"}
	if result.size() < 4 or int(result[0]) != HTTPRequest.RESULT_SUCCESS:
		return {"ok": false, "error": "the merge status could not be reached"}
	var code: int = result[1]
	_note_http(code, token)
	var body = _data(result[3])
	if code < 200 or code >= 300 or typeof(body) != TYPE_DICTIONARY:
		return {"ok": false, "error": _error_text(body, "the merge status was refused")}
	return body

func _tick_playtime(delta: float) -> void:
	if jwt == "" or not _reporting or not _valid_uid(game_uid):
		return
	_play_accum += delta
	if _play_accum < 60.0:
		return
	var seconds := int(_play_accum)
	if seconds > 300:
		seconds = 300
	_play_accum = 0.0
	var token := jwt
	var http := _add_request()
	if http == null:
		return
	http.request_completed.connect(_bind_reply(http, func(result: int, code: int, _headers: PackedStringArray, raw: PackedByteArray) -> void:
		_note_http(code, token)
		var parsed = read_json(raw)
		var body = parsed
		if typeof(parsed) == TYPE_DICTIONARY and typeof(parsed.get("data", null)) == TYPE_DICTIONARY:
			body = parsed["data"]
		if (code == 401 and token == jwt) or (typeof(body) == TYPE_DICTIONARY and str(body.get("logged_on", "")) == "false"):
			_reporting = false
		http.queue_free()
	))
	var err := http.request(_api() + "/private/library/" + game_uid.uri_encode() + "/playtime", ["Authorization: Bearer " + token, "Content-Type: application/json"], HTTPClient.METHOD_POST, JSON.stringify({"seconds": seconds}))
	if err != OK:
		http.queue_free()

## ticket is the hex string from Steamworks GetAuthTicketForWebApi. The identity
## must be the ticket secret configured on the listing. This does not link Steamworks.
func sign_in_with_steam_ticket(ticket: String) -> void:
	if OS.get_name() == "Web":
		steam_sign_in_failed.emit("NOT_SUPPORTED")
		return
	if not _valid_uid(game_uid):
		steam_sign_in_failed.emit("blazium/game/game_uid must be the project UUID")
		return
	var hex := ticket.strip_edges()
	if hex == "":
		steam_sign_in_failed.emit("ticket is empty")
		return
	_steam_gen += 1
	var gen := _steam_gen
	var http := HTTPRequest.new()
	add_child(http)
	http.request_completed.connect(func(result: int, code: int, _headers: PackedStringArray, raw: PackedByteArray) -> void:
		if gen != _steam_gen:
			http.queue_free()
			return
		# The ticket is the only credential sent; refusing it says nothing about the Blazium login.
		_note_http(code, "")
		var body := _data(raw)
		if code < 200 or code >= 300 or typeof(body) != TYPE_DICTIONARY:
			steam_sign_in_failed.emit(_error_text(body, "Steam sign-in failed"))
		else:
			steam_token = str(body.get("token", ""))
			steam_id = str(body.get("steam_id", ""))
			# Scoped tokens may have come from the Steam session this one replaces.
			# Scoped tokens come from the Steam session only when there is no Blazium login.
			if jwt == "":
				forget_scoped_tokens()
			if steam_token == "":
				steam_sign_in_failed.emit("Steam sign-in had no token")
			else:
				steam_signed_in.emit(steam_id, steam_token)
		http.queue_free()
	)
	http.request(_api() + "/steam/" + game_uid.uri_encode() + "/auth", ["Content-Type: application/json"], HTTPClient.METHOD_POST, JSON.stringify({"ticket": hex}))

## Files an in-game bug. Uses the Steam session when one is stored, then the Blazium login, and sends a
## guest report when nobody is signed in (that needs a build ID the service knows). Empty fields are
## filled in for the game. A report the service could not take is kept and sent again later,
## but not while Blazium Engine runs for a school or a child: then bug_report_failed fires.
## log_text loses the names of the user and the computer, and the values of start options such as --password.
func report_bug(message: String, client_version: String = "", os_name: String = "", arch: String = "", log_text: String = "", screenshot_path: String = "", build_id: String = "") -> void:
	var web := OS.get_name() == "Web"
	var token := steam_token if steam_token != "" else jwt
	var build := resolve_build_id(build_id)
	if message.strip_edges() == "":
		bug_report_failed.emit("Write a message before sending the report")
		return
	if not web and not _valid_uid(game_uid):
		bug_report_failed.emit("Set blazium/game/game_uid before reporting a bug")
		return
	if not web and token == "" and build == "":
		bug_report_failed.emit("Set a build ID or sign in before reporting a bug")
		return
	var fields := {
		"message": message,
		"client_version": client_version if client_version != "" else str(ProjectSettings.get_setting("application/config/version", "")),
		"os": os_name if os_name != "" else OS.get_name(),
		"arch": arch if arch != "" else Engine.get_architecture_name(),
		"build_id": build,
		"log": _bug_log(log_text),
	}
	# Only a player who agreed to usage events has a play session the developer may see.
	if _bug_session_allowed() and LaunchQueue.valid_hex32(get_session_id()):
		fields["session_id"] = get_session_id()
	var owner := "" if web else _bug_owner()
	# The same text sent again after an error keeps its id, so the developer gets one ticket.
	if _bug_try.get("message", "") != message or _bug_try.get("owner", "") != owner:
		_bug_try = {"message": message, "owner": owner, "id": LaunchQueue.new_id()}
	var key := str(_bug_try["id"])
	var shot := {}
	if screenshot_path != "":
		shot = _read_screenshot(screenshot_path, MAX_SCREENSHOT_BYTES if token != "" and not web else MAX_PUBLIC_SCREENSHOT_BYTES)
		if str(shot["error"]) != "":
			bug_report_incomplete.emit("screenshot", str(shot["error"]))
			shot = {}
	if web:
		var params := {"message": message, "log": fields["log"], "client_version": fields["client_version"], "engine": "godot", "build_id": build}
		params["report_id"] = key
		if fields.has("session_id"):
			params["session_id"] = fields["session_id"]
		if not shot.is_empty():
			params["screenshot"] = "data:image/%s;base64,%s" % [shot["type"], Marshalls.raw_to_base64(shot["bytes"])]
		var res: Dictionary = await _bridge_call("bugs.report", params)
		if not bool(res.get("ok", false)):
			bug_report_failed.emit(_bridge_error(res, "Bug report failed"))
		else:
			_bug_done(key)
			bug_reported.emit(str(_bridge_data(res).get("bug_uid", "")))
		return
	_send_bug(key, owner, fields, shot, false)

func _bug_done(key: String) -> void:
	if _bug_try.get("id", "") == key:
		_bug_try = {}

func _bug_session_allowed() -> bool:
	return is_consent_set() and has_consent("usage")

## Sends the reports that could not be sent before. It runs by itself when the game starts, after a
## sign-in and after a report that went through. A player's report is only sent for that player.
## While Blazium Engine runs for a school or a child, they wait. When that ends, they are sent.
## What is older than seven days is deleted in both cases.
func send_saved_bug_reports() -> void:
	if OS.get_name() == "Web" or not is_inside_tree() or not _valid_uid(game_uid):
		return
	_saved_bugs_held = _is_engine_restricted()
	var owner := _bug_owner()
	for key in _saved_bugs():
		if is_instance_valid(_bug_sending.get(key)):
			continue
		var saved = JSON.parse_string(FileAccess.get_file_as_string(_bug_file(key)))
		if typeof(saved) != TYPE_DICTIONARY or typeof(saved.get("fields")) != TYPE_DICTIONARY or Time.get_unix_time_from_system() - float(saved.get("time", 0)) > SAVED_BUG_SECONDS:
			DirAccess.remove_absolute(_bug_file(key))
			continue
		if _saved_bugs_held or str(saved.get("game", "")) != game_uid or not str(saved.get("owner", "")) in ["", owner]:
			continue
		var shot := {}
		if str(saved.get("screenshot", "")) != "":
			shot = {"bytes": Marshalls.base64_to_raw(str(saved["screenshot"])), "type": str(saved.get("type", "png"))}
		_send_bug(key, str(saved["owner"]), saved["fields"], shot, true)

## Deletes the reports that wait on this device.
func clear_saved_bug_reports() -> void:
	for key in _saved_bugs():
		DirAccess.remove_absolute(_bug_file(key))

const SAVED_BUG_DIR := "user://blazium_bug_reports"
const SAVED_BUG_LIMIT := 5
const SAVED_BUG_SECONDS := 7 * 24 * 60 * 60
const MAX_BUG_LOG_BYTES := 512 * 1024
var _bug_sending := {}
var _saved_bugs_held := false
## The report that was tried last and is neither stored nor kept: its text, its sender and its id.
var _bug_try := {}
## True while a bug report signal is about a report that had been waiting on this device.
var bug_report_was_saved := false

func _bug_file(key: String) -> String:
	return SAVED_BUG_DIR + "/" + key + ".json"

func _saved_bugs() -> Array:
	var keys := []
	if DirAccess.dir_exists_absolute(SAVED_BUG_DIR):
		for name in DirAccess.get_files_at(SAVED_BUG_DIR):
			if name.ends_with(".json") and LaunchQueue.valid_hex32(name.trim_suffix(".json")):
				keys.append(name.trim_suffix(".json"))
	return keys

## Names the signed-in account without writing who it is to disk. "" is a guest.
func _bug_owner() -> String:
	if steam_token != "":
		return ("steam:" + steam_id).sha256_text()
	if jwt == "":
		return ""
	var parts := jwt.split(".")
	var claims = null
	if parts.size() == 3:
		var payload := parts[1].replace("-", "+").replace("_", "/")
		while payload.length() % 4 != 0:
			payload += "="
		claims = JSON.parse_string(Marshalls.base64_to_raw(payload).get_string_from_utf8())
	var subject := str(claims.get("sub", "")) if typeof(claims) == TYPE_DICTIONARY else ""
	return ("login:" + (subject if subject != "" else jwt)).sha256_text()

## The service keeps 512 KiB. The end of a log is what explains a bug, so the start is cut.
func _bug_log(text: String) -> String:
	var log_rules := preload("blazium_log_text.gd")
	text = _redact_log(log_rules.clean_names(text, log_rules.home(), log_rules.people()))
	var bytes := text.to_utf8_buffer()
	if bytes.size() <= MAX_BUG_LOG_BYTES:
		return text
	bytes = bytes.slice(bytes.size() - MAX_BUG_LOG_BYTES)
	var line := bytes.find(10)
	bug_report_incomplete.emit("log", "Only the last 512 KiB of the log are sent")
	return bytes.slice(line + 1).get_string_from_utf8() if line >= 0 else ""  # One endless line cannot be cut safely.

func _save_bug(key: String, owner: String, fields: Dictionary, shot: Dictionary) -> bool:
	var keys := _saved_bugs()
	if not key in keys and keys.size() >= SAVED_BUG_LIMIT:
		return false
	if DirAccess.make_dir_recursive_absolute(SAVED_BUG_DIR) != OK:
		return false
	var row := {"time": Time.get_unix_time_from_system(), "game": game_uid, "owner": owner, "fields": fields}
	if not shot.is_empty():
		if shot["bytes"].size() <= MAX_PUBLIC_SCREENSHOT_BYTES:
			row["screenshot"] = Marshalls.raw_to_base64(shot["bytes"])
			row["type"] = shot["type"]
		else:
			bug_report_incomplete.emit("screenshot", "A report that waits on this device keeps a screenshot of up to 2 MiB")
	var file := FileAccess.open(_bug_file(key), FileAccess.WRITE)
	if file == null:
		return false
	file.store_string(JSON.stringify(row))
	file.flush()
	var stored := file.get_error() == OK
	file.close()
	if not stored:
		DirAccess.remove_absolute(_bug_file(key))
	return stored

func _send_bug(key: String, owner: String, fields: Dictionary, shot: Dictionary, saved: bool) -> void:
	# A signal handler can change the login. A player's report never goes out under another one.
	if owner != "" and owner != _bug_owner():
		_bug_answer(key, owner, fields, shot, saved, 0, null)
		return
	var steam := owner != "" and steam_token != ""
	var token := "" if owner == "" else (steam_token if steam else jwt)
	var login := "" if steam else token
	var boundary := "blazium-" + LaunchQueue.new_id()
	var body := PackedByteArray()
	for name in ["message", "client_version", "os", "arch", "log", "session_id"]:
		# The player may have said no since the report was written.
		if name == "session_id" and not _bug_session_allowed():
			continue
		if str(fields.get(name, "")) != "":
			_part(body, boundary, name, str(fields[name]))
	if not shot.is_empty():
		body.append_array(("--%s\r\nContent-Disposition: form-data; name=\"screenshot\"; filename=\"screenshot.%s\"\r\nContent-Type: image/%s\r\n\r\n" % [boundary, shot["type"], shot["type"]]).to_utf8_buffer())
		body.append_array(shot["bytes"])
		body.append_array("\r\n".to_utf8_buffer())
	body.append_array(("--%s--\r\n" % boundary).to_utf8_buffer())
	var headers := PackedStringArray([
		"Content-Type: multipart/form-data; boundary=" + boundary,
		"X-App-Id: " + game_uid,
		"Idempotency-Key: " + key,
	])
	if str(fields.get("build_id", "")) != "":
		headers.append("X-Build-Id: " + str(fields["build_id"]))
	var http := _add_request(steam)
	if http == null:
		_bug_answer(key, owner, fields, shot, saved, 0, null)
		return
	http.timeout = 120.0
	# A game is usually paused while its bug form is open.
	http.process_mode = Node.PROCESS_MODE_ALWAYS
	_bug_sending[key] = http
	var on_reply := func(result: int, code: int, _headers: PackedStringArray, raw: PackedByteArray) -> void:
		if token != "":
			_note_http(code, login)
		http.queue_free()
		_bug_sending.erase(key)
		_bug_answer(key, owner, fields, shot, saved, code if result == HTTPRequest.RESULT_SUCCESS else 0, _data(raw))
	var err := OK
	if token == "":
		http.request_completed.connect(on_reply)
		err = http.request_raw(_api() + "/public/bugs", headers, HTTPClient.METHOD_POST, body)
	else:
		headers.append("Authorization: Bearer " + token)
		http.request_completed.connect(_bind_reply(http, on_reply, steam))
		err = http.request_raw(_api() + "/games/" + game_uid.uri_encode() + "/bugs", headers, HTTPClient.METHOD_POST, body)
	if err != OK:
		http.queue_free()
		_bug_sending.erase(key)
		_bug_answer(key, owner, fields, shot, saved, 0, null)

func _bug_answer(key: String, owner: String, fields: Dictionary, shot: Dictionary, saved: bool, code: int, body: Variant) -> void:
	bug_report_was_saved = saved
	_emit_bug_answer(key, owner, fields, shot, saved, code, body)
	bug_report_was_saved = false

func _emit_bug_answer(key: String, owner: String, fields: Dictionary, shot: Dictionary, saved: bool, code: int, body: Variant) -> void:
	if code >= 200 and code < 300 and typeof(body) == TYPE_DICTIONARY:
		if saved:
			DirAccess.remove_absolute(_bug_file(key))
		_bug_done(key)
		bug_reported.emit(str(body.get("bug_uid", "")))
		if not saved:
			send_saved_bug_reports()
		return
	# No answer or a fault on the service: the same key makes a second try safe.
	var later := code == 0 or code >= 500 or (code >= 200 and code < 300)
	if saved:
		if not later and code != 401 and code != 429:
			DirAccess.remove_absolute(_bug_file(key))
			bug_report_failed.emit(_error_text(body, "Bug report failed"))
		return
	if later and not _is_engine_restricted() and _save_bug(key, owner, fields, shot):
		_bug_done(key)
		bug_report_saved.emit(key)
		return
	bug_report_failed.emit(_error_text(body, "Bug report failed"))

func bug_notices() -> void:
	if OS.get_name() == "Web":
		var res: Dictionary = await _bridge_call("bugs.notices", {})
		if not bool(res.get("ok", false)):
			bug_notices_failed.emit(_bridge_error(res, "Bug notices were refused"))
		else:
			bug_notices_ready.emit(_bridge_data(res))
		return
	_bug_notice("GET", "")

func ack_bug_notices(uids: Array) -> void:
	if OS.get_name() == "Web":
		var res: Dictionary = await _bridge_call("bugs.ack", {"uids": uids})
		if not bool(res.get("ok", false)):
			bug_notices_failed.emit(_bridge_error(res, "Bug notices were refused"))
		else:
			bug_notices_ready.emit(_bridge_data(res))
		return
	_bug_notice("POST", JSON.stringify({"uids": uids}))

func _bug_notice(method: String, raw_body: String) -> void:
	var steam := steam_token != ""
	var token := steam_token if steam else jwt
	var login := "" if steam else token
	if token == "" or not _valid_uid(game_uid):
		bug_notices_failed.emit("Sign in before reading bug notices")
		return
	var http := _add_request(steam)
	if http == null:
		return
	http.request_completed.connect(_bind_reply(http, func(_result: int, code: int, _headers: PackedStringArray, raw: PackedByteArray) -> void:
		_note_http(code, login)
		var body := _data(raw)
		if code < 200 or code >= 300 or typeof(body) != TYPE_DICTIONARY:
			bug_notices_failed.emit(_error_text(body, "Bug notices were refused"))
		else:
			bug_notices_ready.emit(body)
		http.queue_free()
	, steam))
	var verb := HTTPClient.METHOD_GET if method == "GET" else HTTPClient.METHOD_POST
	var path := "/bugs/notices" if method == "GET" else "/bugs/notices/ack"
	var headers := PackedStringArray(["Authorization: Bearer " + token, "Content-Type: application/json", "X-App-Id: " + game_uid])
	http.request(_api() + "/games/" + game_uid.uri_encode() + path, headers, verb, raw_body)

const MAX_SCREENSHOT_BYTES := 32 * 1024 * 1024
## The limit for a guest report and for the play page.
const MAX_PUBLIC_SCREENSHOT_BYTES := 2 * 1024 * 1024

## Reads a picture from the game's user folder: {"bytes", "type", "error"}. error says why it cannot be sent.
func _read_screenshot(path: String, most: int) -> Dictionary:
	var out := {"bytes": PackedByteArray(), "type": "", "error": ""}
	var root := OS.get_user_data_dir().simplify_path().trim_suffix("/").to_lower()
	var absolute := ProjectSettings.globalize_path(path) if path.begins_with("user://") else path
	if not absolute.is_absolute_path() or not absolute.simplify_path().to_lower().begins_with(root + "/"):
		out["error"] = "The screenshot must be inside the game's user folder"
		return out
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null:
		out["error"] = "The screenshot could not be read"
		return out
	if file.get_length() > most:
		out["error"] = "The screenshot is larger than %d MiB" % (most / 1048576)
		return out
	var bytes := file.get_buffer(file.get_length())
	var head := bytes.slice(0, 12).hex_encode()
	if head.begins_with("89504e470d0a1a0a"):
		out["type"] = "png"
	elif head.begins_with("ffd8ff"):
		out["type"] = "jpeg"
	elif head.begins_with("52494646") and head.ends_with("57454250"):
		out["type"] = "webp"
	else:
		out["error"] = "The screenshot is not a PNG, JPEG or WebP"
		return out
	out["bytes"] = bytes
	return out

func _redact_log(text: String) -> String:
	var steam := RegEx.new()
	if steam.compile("\\b7656119\\d{10}\\b") == OK:
		text = steam.sub(text, "<steam_id>", true)
	var discord := RegEx.new()
	if discord.compile("(\"discord_id\"\\s*:\\s*\")[^\"]*\"") == OK:
		text = discord.sub(text, "$1<redacted>\"", true)
	return text

## Answers whether this session owns an edition (sku slug or kind) and, optionally, a second listing used as DLC.
func ownership(edition: String = "", listing_uid: String = "") -> void:
	if OS.get_name() == "Web":
		var res: Dictionary = await _bridge_call("player.ownership", {"edition": edition, "listing": listing_uid})
		if not bool(res.get("ok", false)):
			ownership_failed.emit(_bridge_error(res, "Ownership check failed"))
		else:
			ownership_ready.emit(_bridge_data(res))
		return
	if jwt == "" or not _valid_uid(game_uid):
		ownership_failed.emit("Sign in before asking about ownership")
		return
	var query := ""
	if edition != "":
		query += "?edition=" + edition.uri_encode()
	if listing_uid != "":
		query += ("&" if query != "" else "?") + "listing=" + listing_uid.uri_encode()
	var token := jwt
	var http := _add_request()
	if http == null:
		return
	http.request_completed.connect(_bind_reply(http, func(_result: int, code: int, _headers: PackedStringArray, raw: PackedByteArray) -> void:
		_note_http(code, token)
		var body := _data(raw)
		if code < 200 or code >= 300 or typeof(body) != TYPE_DICTIONARY:
			ownership_failed.emit(_error_text(body, "Ownership check failed"))
		else:
			ownership_ready.emit(body)
		http.queue_free()
	))
	http.request(_api() + "/private/games/" + game_uid.uri_encode() + "/ownership" + query, ["Authorization: Bearer " + token], HTTPClient.METHOD_GET)

## Reads this player's unlocked achievements and stat values.
func progress() -> void:
	if OS.get_name() == "Web":
		var res: Dictionary = await _bridge_call("player.progress", {})
		if not bool(res.get("ok", false)):
			progress_failed.emit(_bridge_error(res, "Progress read failed"))
		else:
			progress_ready.emit(_bridge_data(res))
		return
	if jwt == "" or not _valid_uid(game_uid):
		progress_failed.emit("Sign in before reading progress")
		return
	var token := jwt
	var http := _add_request()
	if http == null:
		return
	http.request_completed.connect(_bind_reply(http, func(_result: int, code: int, _headers: PackedStringArray, raw: PackedByteArray) -> void:
		_note_http(code, token)
		var body := _data(raw)
		if code < 200 or code >= 300 or typeof(body) != TYPE_DICTIONARY:
			progress_failed.emit(_error_text(body, "Progress read failed"))
		else:
			progress_ready.emit(body)
		http.queue_free()
	))
	http.request(_api() + "/private/player/progress?game_id=" + game_uid.uri_encode(), ["Authorization: Bearer " + token], HTTPClient.METHOD_GET)

func _web_presence(status: String) -> void:
	var res: Dictionary = await _bridge_call("social.setPresence", {"status": status})
	if not bool(res.get("ok", false)) and _bridge_error(res, "NO_HOST") == "NO_HOST":
		progress_failed.emit("NO_HOST")

## Sets this player's status when presence_writers includes client. A lobby signature is not sent.
func set_presence(status: String) -> void:
	if OS.get_name() == "Web":
		_web_presence(status)
		return
	if jwt == "" or not _valid_uid(game_uid):
		progress_failed.emit("Sign in before setting presence")
		return
	if status.length() > 40:
		progress_failed.emit("status is too long")
		return
	# The status and game belong to the login that asked; a reply after sign-in changes is dropped.
	var token := jwt
	var game := game_uid
	var owner := _owner_now()
	var http := HTTPRequest.new()
	add_child(http)
	if owner != _owner_now():
		http.queue_free()
		return
	http.request_completed.connect(_bind_reply(http, func(_result: int, code: int, _headers: PackedStringArray, raw: PackedByteArray) -> void:
		if token != jwt:
			http.queue_free()
			return
		_note_http(code, token)
		var body := _data(raw)
		if code < 200 or code >= 300 or typeof(body) != TYPE_DICTIONARY:
			progress_failed.emit(_error_text(body, "Presence was refused"))
			return
		var writers: Array = body.get("presence_writers", [])
		if not writers.has("client"):
			progress_failed.emit("This game does not let the client set presence")
			return
		_progress({"game_id": game, "kind": "presence", "status": status}, token, game)
	))
	http.request(_api() + "/private/games/" + game.uri_encode() + "/ownership", ["Authorization: Bearer " + token], HTTPClient.METHOD_GET)

## Reads the newest stable patch note this player has not acknowledged.
func patch_notices() -> void:
	if OS.get_name() == "Web":
		var res: Dictionary = await _bridge_call("patches.notices", {})
		if not bool(res.get("ok", false)):
			patch_notices_failed.emit(_bridge_error(res, "Patch notes were refused"))
		else:
			patch_notices_ready.emit(_bridge_data(res))
		return
	_patch("GET", "")

## Acknowledges patch note uids returned by patch_notices.
func ack_patch_notices(uids: Array) -> void:
	if OS.get_name() == "Web":
		var res: Dictionary = await _bridge_call("patches.ack", {"uids": uids})
		if not bool(res.get("ok", false)):
			patch_notices_failed.emit(_bridge_error(res, "Patch notes were refused"))
		else:
			patch_notices_ready.emit(_bridge_data(res))
		return
	_patch("POST", JSON.stringify({"uids": uids}))

func _patch(method: String, raw_body: String) -> void:
	var steam := steam_token != ""
	var token := steam_token if steam else jwt
	var login := "" if steam else token
	if token == "" or not _valid_uid(game_uid):
		patch_notices_failed.emit("Sign in before reading patch notes")
		return
	var http := _add_request(steam)
	if http == null:
		return
	http.request_completed.connect(_bind_reply(http, func(_result: int, code: int, _headers: PackedStringArray, raw: PackedByteArray) -> void:
		_note_http(code, login)
		var body := _data(raw)
		if code < 200 or code >= 300 or typeof(body) != TYPE_DICTIONARY:
			patch_notices_failed.emit(_error_text(body, "Patch notes were refused"))
		else:
			patch_notices_ready.emit(body)
		http.queue_free()
	, steam))
	var verb := HTTPClient.METHOD_GET if method == "GET" else HTTPClient.METHOD_POST
	var path := "/patch/notices" if method == "GET" else "/patch/notices/ack"
	http.request(_api() + "/games/" + game_uid.uri_encode() + path, ["Authorization: Bearer " + token, "Content-Type: application/json"], verb, raw_body)

func transfer_item(item_ids: Array, direction: String, request_id: String, itemdef_id: int = 0, count: int = 0) -> void:
	if OS.get_name() == "Web":
		var res: Dictionary = await _bridge_call("player.transfer", {"item_ids": item_ids, "direction": direction, "request_id": request_id, "itemdef_id": itemdef_id, "count": count})
		if not bool(res.get("ok", false)):
			item_failed.emit(_bridge_error(res, "The item action was refused"))
		else:
			item_completed.emit(_bridge_data(res))
		return
	_item("/private/items/transfer", {"game_id": game_uid, "item_ids": item_ids, "itemdef_id": itemdef_id, "count": count, "direction": direction, "request_id": request_id})

func socket_item(_parent_id: String, _child_id: String, _index: int, _request_id: String) -> void:
	if OS.get_name() == "Web":
		item_failed.emit("NOT_SUPPORTED")
		return
	item_failed.emit("Only the game owner, an accepted admin, or a mint key can socket items")

func unsocket_item(_child_id: String, _request_id: String) -> void:
	if OS.get_name() == "Web":
		item_failed.emit("NOT_SUPPORTED")
		return
	item_failed.emit("Only the game owner, an accepted admin, or a mint key can unsocket items")

func set_item_stats(_item_id: String, _stats: Dictionary, _request_id: String) -> void:
	if OS.get_name() == "Web":
		item_failed.emit("NOT_SUPPORTED")
		return
	item_failed.emit("Only the game owner, an accepted admin, or a mint key can set item stats")

func use_item(_item_id: String, _request_id: String) -> void:
	if OS.get_name() == "Web":
		item_failed.emit("NOT_SUPPORTED")
		return
	item_failed.emit("Only the game owner, an accepted admin, or a mint key can use items")

func _item(path: String, body: Dictionary) -> void:
	if jwt == "" or not _valid_uid(game_uid):
		item_failed.emit("Sign in before changing items")
		return
	var token := jwt
	var http := _add_request()
	if http == null:
		return
	http.request_completed.connect(_bind_reply(http, func(_result: int, code: int, _headers: PackedStringArray, raw: PackedByteArray) -> void:
		_note_http(code, token)
		var parsed := _data(raw)
		if code < 200 or code >= 300 or typeof(parsed) != TYPE_DICTIONARY:
			item_failed.emit(_error_text(parsed, "The item action was refused"))
		else:
			item_completed.emit(parsed)
		http.queue_free()
	))
	http.request(_api() + path, ["Authorization: Bearer " + token, "Content-Type: application/json"], HTTPClient.METHOD_POST, JSON.stringify(body))

func unlock_achievement(slug: String) -> void:
	if OS.get_name() == "Web":
		var res: Dictionary = await _bridge_call("player.achievement", {"slug": slug})
		if not bool(res.get("ok", false)):
			progress_failed.emit(_bridge_error(res, "Progress was refused"))
		else:
			progress_recorded.emit(_bridge_data(res))
		return
	_progress({"game_id": game_uid, "kind": "achievement", "slug": slug})

func set_stat(slug: String, value: int) -> void:
	if OS.get_name() == "Web":
		var res: Dictionary = await _bridge_call("player.stat", {"slug": slug, "value": value})
		if not bool(res.get("ok", false)):
			progress_failed.emit(_bridge_error(res, "Progress was refused"))
		else:
			progress_recorded.emit(_bridge_data(res))
		return
	_progress({"game_id": game_uid, "kind": "stat", "slug": slug, "value": value})

## ---- Analytics, typed events, sessions and consent -----------------------------------------------

## Override in tests to inject a mock Blazium Engine Analytics singleton.
func _engine_analytics_singleton() -> Object:
	if Engine.has_singleton("Analytics"):
		return Engine.get_singleton("Analytics")
	return null

## True when running on Blazium Engine with its built-in Analytics module enabled.
## When true, all plugin analytics calls delegate to that singleton so events are never sent twice.
func is_using_engine_analytics() -> bool:
	if not prefer_engine_analytics:
		return false
	var eng := _engine_analytics_singleton()
	if eng == null:
		return false
	if bool(ProjectSettings.get_setting("application/analytics/enabled", false)):
		return true
	if eng.has_method("is_enabled") and bool(eng.call("is_enabled")):
		return true
	return false

## Resolves the build ID automatically from explicit override, node property, the Web play page meta tag,
## .blazium-build.yml, ProjectSettings (blazium/game/build_id, application/analytics/build_id,
## application/config/version), or Blazium Engine's Analytics singleton.
func resolve_build_id(explicit: String = "") -> String:
	return _analytics.resolve_build_id(explicit, analytics_build_id, _engine_analytics_singleton(), PackedStringArray(), _resolve_web_build_id())

## Sets analytics/telemetry consent and persists the choice under user://.
## Accepts a bool (applies to all four categories) or a Dictionary with any of:
## {"crashes": bool, "errors": bool, "performance": bool, "usage": bool}.
## Declining "usage" immediately removes the local event queue, install ID file, and local analytics state.
## Only BlaziumConsentForm and the window of Blazium Engine also name the record of each play session.
## With auto_manage_sessions, a yes to "usage" starts the session that could not start before the answer.
func set_consent(consent: Variant) -> Dictionary:
	var updated := _set_consent(consent)
	if is_node_ready():
		_start_session_after_yes()
	return updated

## Not for games: only the consent window knows which words the player read.
func _set_consent_from_window(choices: Dictionary) -> Dictionary:
	var words := {}
	for cat in choices:
		words[cat] = AnalyticsHelper.WINDOW_TEXT
	# The record starts with the yes to it, not before. So close the session that began without it.
	var build := ""
	if _session_active and not _session_agreed and bool(choices.get("usage", false)):
		build = _session_build_id
		end_session()
	var updated := _set_consent(choices, words)
	if bool(choices.get("crashes", false)) and get_crash_reporter() == "":
		_analytics.mark_crashes_without_dump()
	_start_session_after_yes(build)
	return updated

## Who sends the crash dumps of this game: "engine" is Blazium Engine, "extension" is BlaziumCrash of the
## Blazium Games extension for Godot, and "" is nobody.
func get_crash_reporter() -> String:
	if Engine.has_singleton("CrashReporter"):
		return "engine" if bool(Engine.get_singleton("CrashReporter").call("is_enabled")) else ""
	if Engine.has_singleton("BlaziumCrash") and bool(ProjectSettings.get_setting("blazium/crash/enabled", true)):
		return "extension"
	return ""

## True when crash dumps can be sent now, and the player answered words that named none.
func is_crash_answer_too_short() -> bool:
	return get_crash_reporter() != "" and _analytics.is_crashes_without_dump()

## True when the player agreed to a record of each play session, in the consent window that names it.
func is_play_session_agreed() -> bool:
	return not _in_editor() and is_consent_set() and has_consent("usage") and _analytics.get_window_text("usage") >= AnalyticsHelper.PLAY_SESSION_TEXT

## Which words the player answered in a category. 0 is an answer that came without a consent window.
func get_consent_text_version(category: String) -> int:
	return _analytics.get_window_text(category)

func _in_editor() -> bool:
	return OS.has_feature("editor")

func _start_session_after_yes(build: String = "") -> void:
	if _session_active and not _session_agreed and is_play_session_agreed():
		build = _session_build_id
		end_session()
	if _session_active or is_using_engine_analytics() or not has_consent("usage"):
		return
	if build != "" or auto_manage_sessions:
		start_session(build)
	if auto_manage_sessions:
		_record_auto_boot_ok.call_deferred()

func _set_consent(consent: Variant, window_text: Dictionary = {}) -> Dictionary:
	var newer_yes: Array = AnalyticsHelper.CONSENT_CATEGORIES.filter(_analytics.is_yes_newer_than_engine)
	var updated := _analytics.set_consent(consent, window_text)
	var eng := _engine_analytics_singleton()
	if eng != null and eng.has_method("set_consent"):
		_telling_engine = true
		eng.call("set_consent", bool(updated.get("usage", false)))
		_telling_engine = false
	if eng != null and typeof(consent) in [TYPE_BOOL, TYPE_DICTIONARY]:
		_analytics.mark_yes_newer_than_engine(AnalyticsHelper.CONSENT_CATEGORIES.filter(func(cat: String) -> bool:
			var answered: bool = typeof(consent) == TYPE_BOOL or consent.has(cat)
			return bool(updated[cat]) and (answered or cat in newer_yes)))
		_engine_no = _engine_no_categories()
	updated = get_consent()
	if not bool(updated.get("usage", false)):
		_forget_experiments()
		_purge_local_analytics_data()
	_apply_error_consent()
	_apply_metric_consent()
	consent_changed.emit(updated)
	return updated

## Starts counting script errors and unclean exits. Runs by itself when report_errors is on.
## Returns false when it is not needed here: in the editor, in the browser player (the page does it),
## with Blazium Engine's own collection, or when another node of this kind already does it.
func start_error_reports() -> bool:
	if is_instance_valid(_errors):
		return true
	if OS.has_feature("editor") and not analytics_test_mode:
		return false
	if OS.get_name() == "Web" or not _valid_uid(game_uid) or get_tree().get_first_node_in_group("blazium_errors") != null:
		return false
	if Engine.has_singleton("Analytics") and bool(ProjectSettings.get_setting("application/analytics/script_errors", false)):
		return false
	_errors = ErrorReporter.new()
	_errors.add_to_group("blazium_errors")
	_errors.game_uid = game_uid
	_errors.build_id = resolve_build_id()
	_errors.api = _api()
	_errors.envelope = _analytics.envelope_hints(analytics_test_mode)
	_errors.engine_version = AnalyticsHelper.engine_version_string()
	_errors.allowed = has_consent
	_errors.answered = is_consent_set
	# The crash reporter of Blazium Engine sees the crash itself.
	var native: Object = Engine.get_singleton("CrashReporter") if Engine.has_singleton("CrashReporter") else null
	_errors.watch_exits = native == null or not native.has_method("is_breakpad_enabled") or not bool(native.call("is_breakpad_enabled"))
	add_child(_errors, false, Node.INTERNAL_MODE_BACK)
	return true

func _apply_error_consent() -> void:
	if is_instance_valid(_errors):
		_errors.refresh_consent()
	elif not has_consent("errors") or not has_consent("crashes"):
		ErrorReporter.delete_files()

## Adds to a number that only goes up, such as shots fired: count("shots", 1, "count", {"weapon": "bow"}).
## Metrics are summed up on the device for 5 minutes and follow the "performance" consent.
## Returns false when the value is not counted, for example without consent.
func count(metric: String, value: float = 1.0, unit: String = "count", attributes: Dictionary = {}) -> bool:
	return _add_metric(metric, "counter", value, unit, attributes)

## Records a level that goes up and down, such as enemies alive.
func gauge(metric: String, value: float, unit: String = "count", attributes: Dictionary = {}) -> bool:
	return _add_metric(metric, "gauge", value, unit, attributes)

## Records a value you want percentiles of, such as a loading time: distribution("load_time", 840, "ms").
func distribution(metric: String, value: float, unit: String, attributes: Dictionary = {}) -> bool:
	return _add_metric(metric, "distribution", value, unit, attributes)

## Sets attributes that go with every metric from now on, for example {"difficulty": "hard"}.
## Use a few fixed values and nothing about a person. {} removes them.
func set_metric_attributes(attributes: Dictionary) -> bool:
	var collector := _metric_collector()
	return collector != null and collector.set_shared(attributes)

## Sends the metrics now, without waiting for the end of the 5 minutes.
func flush_metrics() -> void:
	var collector := _metric_collector()
	if collector != null:
		collector.flush()

func _add_metric(metric: String, type: String, value: float, unit: String, attributes: Dictionary) -> bool:
	var collector := _metric_collector()
	return collector != null and collector.add(metric, type, value, unit, attributes)

## The one collector of the game, also when it has more than one node of this kind.
func _metric_collector() -> Node:
	if is_instance_valid(_metrics):
		return _metrics
	if not is_inside_tree() or not _valid_uid(game_uid):
		return null
	_metrics = get_tree().get_first_node_in_group("blazium_metrics")
	if _metrics != null:
		return _metrics
	_metrics = MetricCollector.new()
	_metrics.add_to_group("blazium_metrics")
	_metrics.game_uid = game_uid
	_metrics.build_id = resolve_build_id()
	_metrics.api = _api()
	_metrics.envelope = _analytics.envelope_hints(analytics_test_mode)
	_metrics.allowed = has_consent
	_metrics.install_id = func() -> String: return "" if anonymous_analytics or not has_consent("usage") else device_uid()
	add_child(_metrics, false, Node.INTERNAL_MODE_BACK)
	return _metrics

func _apply_metric_consent() -> void:
	if is_instance_valid(_metrics):
		_metrics.refresh_consent()
	elif not has_consent("performance"):
		MetricCollector.delete_files()

## Returns {"status": "unset"|"set", "crashes": bool, "errors": bool, "performance": bool, "usage": bool}.
## A category is false when the player said no in the consent window of Blazium Engine.
func get_consent() -> Dictionary:
	var consent := _analytics.get_consent()
	for cat in _engine_no_categories():
		consent[cat] = false
	return consent

static var _telling_engine := false
var _engine_no: Array = []
var _engine_no_wait := 1.0

## True when Blazium Engine runs for a school or a child.
func _is_engine_restricted() -> bool:
	var eng := _engine_analytics_singleton()
	return eng != null and eng.has_method("is_restricted_session") and bool(eng.call("is_restricted_session"))

## True when the player said no in Blazium Engine's own consent window, or the engine runs for a school
## or a child. It counts whatever the project settings say, until the player says yes through set_consent().
func _engine_says_no(category: String) -> bool:
	var eng := _engine_analytics_singleton()
	if eng == null:
		return false
	if _is_engine_restricted():
		return true
	var answer := ""
	if eng.has_method("get_category_consent"):
		answer = str(eng.call("get_category_consent", category))
	elif category == "usage" and eng.has_method("get_consent"):
		answer = str(eng.call("get_consent"))
	# set_consent() tells the engine about usage, so for usage the engine always has the newest answer.
	return answer == "declined" and (category == "usage" or not _analytics.is_yes_newer_than_engine(category))

func _engine_no_categories() -> Array:
	return AnalyticsHelper.CONSENT_CATEGORIES.filter(_engine_says_no)

func _on_engine_consent_changed(_consent: Variant = null) -> void:
	if _telling_engine:
		return
	_analytics.forget_newer_yes()
	if not _take_window_answer():
		_follow_engine_no()
		return
	_engine_no = _engine_no_categories()
	var consent := get_consent()
	if not bool(consent["usage"]):
		_forget_experiments()
		_purge_local_analytics_data()
	_apply_error_consent()
	_apply_metric_consent()
	consent_changed.emit(consent)
	_start_session_after_yes()

## One answer for both: what the player chose in the consent window of Blazium Engine also counts here,
## when its words name what this addon sends. The newest answer counts, from the window or set_consent().
func _take_window_answer() -> bool:
	if _engine_analytics_singleton() == null or _is_engine_restricted():
		return false
	return _analytics.take_window_answer()

## A new no in the engine deletes what waits here, like a no through set_consent().
func _follow_engine_no() -> void:
	var before := _engine_no
	_engine_no = _engine_no_categories()
	if _engine_no.all(func(cat: String) -> bool: return cat in before):
		return
	if "usage" in _engine_no and not "usage" in before:
		_forget_experiments()
		_purge_local_analytics_data()
	_apply_error_consent()
	_apply_metric_consent()
	consent_changed.emit(get_consent())

## True when consent allows the given category ("usage", "errors", "performance", "crashes").
func has_consent(category: String = "usage") -> bool:
	var cat := category.strip_edges().to_lower()
	if _engine_says_no(cat if cat in AnalyticsHelper.CONSENT_CATEGORIES else "usage"):
		return false
	return _analytics.has_consent(category, require_analytics_consent)

static var _asked_warning_shown := false

## has_consent() for an event the game wants to send. While developing, it says once per run why nothing
## is sent when the player was never asked. A no from the player and a released game stay silent.
func _may_send(category: String = "usage") -> bool:
	if has_consent(category):
		return true
	if not _asked_warning_shown and not is_consent_set() and _engine_no_categories().is_empty() and (OS.is_debug_build() or analytics_test_mode):
		_asked_warning_shown = true
		push_warning("Blazium Games: this event was not sent, because the player was not asked for consent yet. See https://docs.blazium.games/docs/analytics/consent")
	return false

## True once set_consent() has stored an explicit choice on this device.
func is_consent_set() -> bool:
	return _analytics.is_consent_set()

func _purge_local_analytics_data() -> void:
	_session_active = false
	_session_agreed = false
	_device_uid = ""
	if FileAccess.file_exists(DEVICE_FILE):
		DirAccess.remove_absolute(DEVICE_FILE)
	_analytics.clear_state()
	clear_analytics_queue()

## Deletes the local install ID, queued events, and local analytics state, and rotates the session ID.
func reset_install_id() -> bool:
	var eng := _engine_analytics_singleton()
	if eng != null and eng.has_method("reset_install_id"):
		eng.call("reset_install_id")
	_purge_local_analytics_data()
	_launch.session = LaunchQueue.new_id()
	return not FileAccess.file_exists(DEVICE_FILE)

## Withdraws usage consent, clears all local analytics files/queues/IDs, and notifies listeners.
func delete_my_data() -> Dictionary:
	var had_install_id := FileAccess.file_exists(DEVICE_FILE) or _device_uid != ""
	var eng := _engine_analytics_singleton()
	if eng != null and eng.has_method("reset_install_id"):
		eng.call("reset_install_id")
	_analytics.set_consent(false)
	if eng != null and eng.has_method("set_consent"):
		_telling_engine = true
		eng.call("set_consent", false)
		_telling_engine = false
		_engine_no = _engine_no_categories()
	_forget_experiments()
	_purge_local_analytics_data()
	_apply_error_consent()
	_apply_metric_consent()
	_launch.session = LaunchQueue.new_id()
	var result := {
		"ok": true,
		"local_cleared": true,
		"had_install_id": had_install_id,
		"consent": _analytics.get_consent(),
	}
	consent_changed.emit(result["consent"])
	analytics_data_deleted.emit(result)
	return result

## Sets custom fields merged into every subsequent analytics event (for example difficulty or character).
func set_global_fields(fields: Dictionary) -> void:
	_global_fields = AnalyticsHelper.sanitize_properties(fields)

func get_global_fields() -> Dictionary:
	return _global_fields.duplicate()

func clear_global_fields() -> void:
	_global_fields.clear()

## Sets the player's cohort or A/B test group attached to subsequent analytics events.
func set_player_group(group: String, experiment: String = "", variant: String = "") -> void:
	var clean_group := AnalyticsHelper.clean_text(group).strip_edges()
	var clean_exp := AnalyticsHelper.clean_text(experiment).strip_edges()
	var clean_var := AnalyticsHelper.clean_text(variant).strip_edges()
	if clean_exp != "" and clean_var != "":
		_test_version = "%s:%s" % [clean_exp, clean_var]
	elif clean_var != "":
		_test_version = clean_var
	else:
		_test_version = clean_group
	if clean_group != "":
		_global_fields["player_group"] = clean_group
	else:
		_global_fields.erase("player_group")
	if clean_exp != "":
		_global_fields["experiment"] = clean_exp
	else:
		_global_fields.erase("experiment")
	if clean_var != "":
		_global_fields["variant"] = clean_var
	else:
		_global_fields.erase("variant")

## Sets the remote configuration version attached to subsequent analytics events.
func set_config_version(version: String) -> void:
	_config_version = AnalyticsHelper.clean_text(version).strip_edges()

## ---- Remote config (works without sign-in and without analytics consent) -------------------------

func _ensure_remote_config_loaded() -> void:
	if not _valid_uid(game_uid):
		return
	if _remote_config.open_cache(game_uid):
		var cached_ver := _remote_config.get_version()
		if cached_ver != "" and _config_version == "":
			_config_version = cached_ver
		if _experiments.is_empty() and _can_attach_experiments():
			_take_experiments()

func _tick_remote_config(delta: float) -> void:
	if not auto_refresh_config or config_refresh_seconds <= 0.0 or not _valid_uid(game_uid):
		return
	_config_refresh_accum += delta
	var interval := maxf(30.0, config_refresh_seconds)
	if _config_refresh_accum < interval:
		return
	_config_refresh_accum = 0.0
	refresh_config()

func _config_rollout_key() -> String:
	# Remote config never requires analytics consent and never sends an install ID
	# when analytics is declined or anonymous. Only when explicit usage consent is on
	# and anonymous_analytics is false do we send a salted one-way hash for percentage rollouts.
	if anonymous_analytics or not has_consent("usage") or not _analytics.can_create_install_id():
		return ""
	var dev := device_uid()
	if dev == "":
		return ""
	return ("rc:v1:" + game_uid + ":" + dev).sha256_text()

## Non-blocking fetch of the game's live remote configuration from GET /api/v1/public/config.
## Uses ETag / If-None-Match so unchanged configs return 304 quickly, persists the latest copy
## on disk for offline restarts, updates config_version for analytics events, and emits
## config_updated when values change. Never blocks game startup and works even if analytics
## consent was declined (without sending an install id).
##
## A developer can give a group of players other values. Only the service knows who is in a group, so
## when it says that the game has such values, a signed-in player who agreed to analytics is asked for
## with a short-lived "events" token. Nobody else and no other game sends one.
func refresh_config(explicit_build_id: String = "") -> void:
	if _config_fetching or not _valid_uid(game_uid) or not is_inside_tree():
		return
	_ensure_remote_config_loaded()
	if _remote_config.uses_groups() and _may_ask_for_group():
		_ask_for_group(explicit_build_id)
	else:
		_request_config(explicit_build_id)

func _request_config(explicit_build_id: String, token: String = "", asked: bool = false) -> void:
	var resolved_build := resolve_build_id(explicit_build_id)
	if not LaunchQueue.valid_build_id(resolved_build):
		resolved_build = "dev"
	var manifest := _analytics.read_build_manifest()
	var channel := AnalyticsHelper.normalized_channel(str(manifest.get("channel", "")))
	var platform := str(manifest.get("os", AnalyticsHelper.normalized_os()))
	var lang := OS.get_locale()
	var stats := _analytics.get_device_stats()
	var has_new_player := has_consent("usage")
	var is_new_player := int(stats.get("sessions", 0)) <= 1
	var rollout_key := _config_rollout_key()
	var url := RemoteConfigHelper.build_request_url(
		_api(),
		game_uid,
		resolved_build,
		platform,
		channel,
		lang,
		has_new_player,
		is_new_player,
		rollout_key
	)
	var headers := PackedStringArray([
		"Accept: application/json",
		"X-App-Id: " + game_uid,
		"X-Build-Id: " + resolved_build,
	])
	if token != "":
		headers.append("Authorization: Bearer " + token)
	var etag := _remote_config.get_etag()
	if etag != "":
		headers.append("If-None-Match: " + etag)
	_config_fetching = true
	var target_game := game_uid
	var login := _owner_now()
	var http := HTTPRequest.new()
	_config_http = http
	http.timeout = 10.0
	http.max_redirects = 0
	http.body_size_limit = RemoteConfigHelper.MAX_CACHE_BYTES
	add_child(http)
	http.request_completed.connect(func(result: int, code: int, reply_headers: PackedStringArray, raw: PackedByteArray) -> void:
		http.queue_free()
		if _config_http == http:
			_config_http = null
		_config_fetching = false
		if target_game != game_uid:
			return
		if (rollout_key != "" and rollout_key != _config_rollout_key()) or (token != "" and login != _owner_now()):
			# The player said no while this answer was on its way, or somebody else signed in. It can hold
			# values of a test or a group, and a request made in the meantime did not start.
			refresh_config.call_deferred(explicit_build_id)
			return
		if result != HTTPRequest.RESULT_SUCCESS or code == 304:
			return
		if code < 200 or code >= 300:
			return
		var parsed = read_json(raw)
		if typeof(parsed) != TYPE_DICTIONARY:
			return
		if not asked and RemoteConfigHelper.names_groups(parsed) and _may_ask_for_group():
			_ask_for_group(explicit_build_id)
			return
		_take_config(parsed, reply_headers, rollout_key, token != "")
	)
	if http.request(url, headers, HTTPClient.METHOD_GET) != OK:
		http.queue_free()
		if _config_http == http:
			_config_http = null
		_config_fetching = false

func _may_ask_for_group() -> bool:
	return (_is_web_signed_in() if _is_web_platform() else jwt != "") and _config_rollout_key() != ""

## Asks as the signed-in player. Without a token the answer is the one for everybody.
func _ask_for_group(explicit_build_id: String) -> void:
	_config_fetching = true
	var login := _owner_now()
	var game := game_uid
	var token := await _launch_token()
	_config_fetching = false
	if not is_inside_tree():
		return
	if game != game_uid or login != _owner_now() or not _may_ask_for_group():
		refresh_config.call_deferred(explicit_build_id)
		return
	_request_config(explicit_build_id, token, true)

func _take_config(parsed: Dictionary, reply_headers: PackedStringArray, rollout_key: String, personal: bool) -> void:
	var reply_etag := RemoteConfigHelper.extract_header(reply_headers, "etag")
	var allow_exp := rollout_key != "" and not anonymous_analytics and has_consent("usage") and _analytics.can_create_install_id()
	var changed := _remote_config.apply_response(parsed, reply_etag, allow_exp, personal)
	var ver := _remote_config.get_version()
	if ver != "":
		_config_version = ver
	if allow_exp:
		_take_experiments()
	else:
		_clear_active_experiments()
	if changed:
		config_updated.emit(_remote_config.get_all(), _remote_config.get_version())

func get_config_string(key: String, default_value: String = "") -> String:
	_ensure_remote_config_loaded()
	return _remote_config.get_string(key, default_value)

func get_config_number(key: String, default_value: float = 0.0) -> float:
	_ensure_remote_config_loaded()
	return _remote_config.get_number(key, default_value)

func get_config_int(key: String, default_value: int = 0) -> int:
	_ensure_remote_config_loaded()
	return _remote_config.get_int(key, default_value)

func get_config_bool(key: String, default_value: bool = false) -> bool:
	_ensure_remote_config_loaded()
	return _remote_config.get_bool(key, default_value)

func get_config_json(key: String, default_value: Variant = {}) -> Variant:
	_ensure_remote_config_loaded()
	return _remote_config.get_json(key, default_value)

func get_config_version() -> String:
	_ensure_remote_config_loaded()
	return _remote_config.get_version()

func get_all_config() -> Dictionary:
	_ensure_remote_config_loaded()
	return _remote_config.get_all()

func has_config_key(key: String) -> bool:
	_ensure_remote_config_loaded()
	return _remote_config.has_key(key)

func clear_config_cache() -> bool:
	_ensure_remote_config_loaded()
	_config_version = ""
	_clear_active_experiments()
	return _remote_config.clear_cache()

func _take_experiments() -> void:
	_clear_test_version()
	_experiment_id = _remote_config.get_experiment_id()
	_experiment_variant = _remote_config.get_experiment_variant()
	_experiments = _remote_config.get_experiments()
	if _test_version == "" and _experiment_id != "" and _experiment_variant != "":
		_test_version = "%s:%s" % [_experiment_id, _experiment_variant]

## Removes the version that came from a test. One that the game set itself stays.
func _clear_test_version() -> void:
	if _experiment_id != "" and _test_version == "%s:%s" % [_experiment_id, _experiment_variant]:
		_test_version = ""

## A player who says no to analytics gets the normal values again, not those of a test.
func _forget_experiments() -> void:
	_ensure_remote_config_loaded()
	var had := _remote_config.is_personal() or not _remote_config.get_experiments().is_empty()
	_clear_active_experiments()
	if had:
		_config_version = ""
		_remote_config.clear_cache()
		refresh_config()

func _clear_active_experiments() -> void:
	_clear_test_version()
	_experiment_id = ""
	_experiment_variant = ""
	_experiments = {}
	_remote_config.clear_experiments()

func _can_attach_experiments() -> bool:
	return not anonymous_analytics and has_consent("usage") and _analytics.can_create_install_id()

func get_experiment_variant(experiment_id: String = "") -> String:
	if not _can_attach_experiments():
		return ""
	var target := experiment_id.strip_edges()
	if target != "":
		return str(_experiments.get(target, ""))
	return _experiment_variant

func get_active_experiments() -> Dictionary:
	if not _can_attach_experiments():
		return {}
	return _experiments.duplicate(true)

func get_session_id() -> String:
	if is_using_engine_analytics():
		var eng := _engine_analytics_singleton()
		if eng != null and eng.has_method("get_resolved_config"):
			var cfg = eng.call("get_resolved_config")
			if typeof(cfg) == TYPE_DICTIONARY and str(cfg.get("session_id", "")) != "":
				return str(cfg["session_id"])
	return _launch.session

func get_device_stats() -> Dictionary:
	return _analytics.get_device_stats()

func _can_persist_local_state() -> bool:
	return has_consent("usage")

func _analytics_anonymous(opts: Dictionary = {}) -> bool:
	if opts.has("anonymous"):
		return bool(opts["anonymous"])
	return anonymous_analytics or not _analytics.can_create_install_id()

## Starts a new analytics session. If the previous run closed unexpectedly without sending session_end,
## emits that previous session's session_end using its last known timestamp before starting the new one.
func start_session(explicit_build_id: String = "") -> String:
	if not _may_send():
		return ""
	if is_using_engine_analytics():
		var eng := _engine_analytics_singleton()
		if eng != null and eng.has_method("get_resolved_config"):
			var cfg = eng.call("get_resolved_config")
			if typeof(cfg) == TYPE_DICTIONARY:
				return str(cfg.get("session_id", _launch.session))
		return _launch.session
	if _is_web_platform() and not _valid_uid(game_uid):
		game_uid = _resolve_web_game_uid()
	var resolved_build := resolve_build_id(explicit_build_id)
	if not _valid_uid(game_uid) or not LaunchQueue.valid_build_id(resolved_build):
		progress_failed.emit("Set game_uid and a valid build ID before starting a session")
		return ""
	var can_persist := _can_persist_local_state()
	var unclosed := _analytics.pop_unclosed_session(can_persist)
	var rows: Array = []
	if not unclosed.is_empty():
		rows.append({
			"event": "session_end",
			"build_id": str(unclosed["build_id"]),
			"session_id": str(unclosed["session_id"]),
			"client_time": int(unclosed["client_time"]),
			"seconds": int(unclosed["seconds"]),
			"ending": "recovered",
			"anonymous": bool(unclosed["anonymous"]),
			LaunchQueue.AGREED: bool(unclosed["agreed"]) and is_play_session_agreed(),
		})
	var sid := ""
	if _is_web_platform():
		var page_sid := _web_meta("blazium-session-id").to_lower()
		if LaunchQueue.valid_hex32(page_sid) and page_sid != _device_uid and page_sid != str(unclosed.get("session_id", "")):
			sid = page_sid
	if sid == "":
		sid = LaunchQueue.new_id(_device_uid)
	_launch.session = sid
	var now_unix := int(Time.get_unix_time_from_system())
	_session_active = true
	_session_build_id = resolved_build
	_session_start_msec = Time.get_ticks_msec()
	_session_start_unix = now_unix
	_session_last_touch_unix = now_unix
	_session_paused_unix = 0
	_session_touch_accum = 0.0
	_session_agreed = is_play_session_agreed()
	_session_errors_before = _errors.total if is_instance_valid(_errors) else 0
	_next_alive_msec = _session_start_msec + ALIVE_MSEC
	var anon := _analytics_anonymous()
	_analytics.mark_session_open(sid, resolved_build, now_unix, anon, can_persist, _session_agreed)
	rows.append({
		"event": "session_start",
		"build_id": resolved_build,
		"session_id": sid,
		"client_time": now_unix,
		"anonymous": anon,
	})
	if _open_launch_queue() and _launch.append(rows, _is_web_platform()):
		if _launch.ready() or _testing_events():
			flush_standard_events()
	return sid

## Ends the active analytics session, records its duration on disk, and starts an asynchronous flush.
func end_session(reason: String = "") -> void:
	if is_using_engine_analytics():
		var eng := _engine_analytics_singleton()
		if eng != null and eng.has_method("flush"):
			eng.call("flush")
		return
	if not _session_active:
		return
	_session_active = false
	var now_unix := int(Time.get_unix_time_from_system())
	var elapsed := clampi(int((Time.get_ticks_msec() - _session_start_msec) / 1000), 0, 86400)
	var delta_play := maxi(0, now_unix - _session_last_touch_unix)
	_analytics.mark_session_closed(delta_play, _can_persist_local_state())
	if not has_consent("usage") or not _valid_uid(game_uid):
		return
	var resolved_build := _session_build_id if LaunchQueue.valid_build_id(_session_build_id) else resolve_build_id()
	var rows: Array = [{
		"event": "session_end",
		"build_id": resolved_build,
		"session_id": _launch.session,
		"client_time": now_unix,
		"seconds": elapsed,
		"anonymous": _analytics_anonymous(),
	}]
	if reason == "quit":
		rows.append({
			"event": "quit",
			"build_id": resolved_build,
			"session_id": _launch.session,
			"client_time": now_unix,
			"anonymous": _analytics_anonymous(),
		})
	if _open_launch_queue() and _launch.append(rows, _is_web_platform()):
		if is_inside_tree():
			flush_standard_events(reason == "quit" and _is_web_platform())

## The player agreed, the session runs, and a minute has passed since the last sign of life. In a browser
## there is no install ID, so there is no record.
func _is_alive_due() -> bool:
	return _session_active and _session_agreed and not _app_asleep and not anonymous_analytics and not _launch.busy \
			and Time.get_ticks_msec() >= _next_alive_msec and Time.get_ticks_msec() >= _launch.next_send \
			and not _is_web_platform() and not is_using_engine_analytics() and is_play_session_agreed()

func _sign_of_life() -> Dictionary:
	var fields := {}
	var scene := get_tree().current_scene
	if scene != null:
		fields["scene"] = scene.scene_file_path if scene.scene_file_path != "" else str(scene.name)
	if is_instance_valid(_errors) and has_consent("errors"):
		fields["errors"] = _errors.total - _session_errors_before
	return {"event": "session_alive", "session_id": _launch.session, "client_time": int(Time.get_unix_time_from_system()), "properties": fields}

func _record_auto_boot_ok() -> void:
	if _boot_ok_sent or not _session_active or not has_consent("usage") or is_using_engine_analytics():
		return
	_boot_ok_sent = true
	var resolved_build := _session_build_id if LaunchQueue.valid_build_id(_session_build_id) else resolve_build_id()
	record_standard_batch(resolved_build, [{"event": "boot_ok", "ms": Time.get_ticks_msec()}], _analytics_anonymous())

func _input(_event: InputEvent) -> void:
	if not auto_manage_sessions or _first_input_sent or not _session_active or not has_consent("usage") or is_using_engine_analytics():
		return
	_first_input_sent = true
	var resolved_build := _session_build_id if LaunchQueue.valid_build_id(_session_build_id) else resolve_build_id()
	record_standard_batch(resolved_build, [{"event": "first_input", "ms": Time.get_ticks_msec()}], _analytics_anonymous())

func _tick_analytics_session(delta: float) -> void:
	if not _session_active or is_using_engine_analytics():
		return
	_session_touch_accum += delta
	if _session_touch_accum >= 30.0:
		_session_touch_accum = 0.0
		var now_unix := int(Time.get_unix_time_from_system())
		var added := maxi(0, now_unix - _session_last_touch_unix)
		_session_last_touch_unix = now_unix
		_analytics.touch_session(now_unix, added, _can_persist_local_state())

## Simulates or handles an app pause/resume transition. Exposed cleanly so tests can exercise
## 30-minute pause session rollover without waiting in real time.
func _handle_session_pause(now_unix: int) -> void:
	_session_paused_unix = now_unix
	if _session_active:
		var added := maxi(0, now_unix - _session_last_touch_unix)
		_session_last_touch_unix = now_unix
		_analytics.touch_session(now_unix, added, _can_persist_local_state())
	if is_inside_tree():
		flush_standard_events(OS.get_name() == "Web")

func _handle_session_resume(now_unix: int) -> void:
	if _session_paused_unix <= 0:
		return
	var paused_for := now_unix - _session_paused_unix
	_session_paused_unix = 0
	if _session_active and session_timeout_seconds > 0 and paused_for >= session_timeout_seconds:
		var prev_build := _session_build_id
		end_session()
		start_session(prev_build)

func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_PAUSED or what == NOTIFICATION_APPLICATION_RESUMED:
		_app_asleep = what == NOTIFICATION_APPLICATION_PAUSED
	match what:
		NOTIFICATION_APPLICATION_PAUSED, NOTIFICATION_APPLICATION_FOCUS_OUT:
			if _session_active or not _launch.pending.is_empty():
				_handle_session_pause(int(Time.get_unix_time_from_system()))
		NOTIFICATION_APPLICATION_RESUMED, NOTIFICATION_APPLICATION_FOCUS_IN:
			_handle_session_resume(int(Time.get_unix_time_from_system()))
		NOTIFICATION_WM_CLOSE_REQUEST:
			if _session_active:
				end_session("quit" if auto_manage_sessions else "")
			elif not _launch.pending.is_empty() and is_inside_tree():
				flush_standard_events(OS.get_name() == "Web")
		NOTIFICATION_EXIT_TREE:
			if _session_active:
				_session_active = false
				var now_unix := int(Time.get_unix_time_from_system())
				var elapsed := clampi(int((Time.get_ticks_msec() - _session_start_msec) / 1000), 0, 86400)
				_analytics.mark_session_closed(maxi(0, now_unix - _session_last_touch_unix), _can_persist_local_state())
				if has_consent("usage") and _valid_uid(game_uid) and not is_using_engine_analytics():
					var resolved_build := _session_build_id if LaunchQueue.valid_build_id(_session_build_id) else resolve_build_id()
					var rows: Array = [{
						"event": "session_end",
						"build_id": resolved_build,
						"session_id": _launch.session,
						"client_time": now_unix,
						"seconds": elapsed,
						"anonymous": _analytics_anonymous(),
					}]
					if auto_manage_sessions:
						rows.append({
							"event": "quit",
							"build_id": resolved_build,
							"session_id": _launch.session,
							"client_time": now_unix,
							"anonymous": _analytics_anonymous(),
						})
					if _open_launch_queue():
						_launch.append(rows, OS.get_name() == "Web")
			if OS.get_name() == "Web" and not _launch.pending.is_empty():
				_flush_web_keepalive()

func _install_web_lifecycle_hooks() -> void:
	if _web_lifecycle_hooked or OS.get_name() != "Web" or not Engine.has_singleton("JavaScriptBridge"):
		return
	var bridge = Engine.get_singleton("JavaScriptBridge")
	if bridge == null:
		return
	_web_lifecycle_hooked = true
	_web_hide_cb = bridge.create_callback(Callable(self, "_on_web_visibility_event"))
	var win = bridge.get_interface("window")
	if win != null:
		win.__blaziumAnalyticsLifecycle = _web_hide_cb
		bridge.eval(
			"(function(){if(window.__blaziumAnalyticsBound)return;window.__blaziumAnalyticsBound=true;"
			+ "document.addEventListener('visibilitychange',function(){if(window.__blaziumAnalyticsLifecycle)window.__blaziumAnalyticsLifecycle(document.visibilityState||'hidden');});"
			+ "window.addEventListener('pagehide',function(){if(window.__blaziumAnalyticsLifecycle)window.__blaziumAnalyticsLifecycle('pagehide');});})();",
			true
		)

func _on_web_visibility_event(args: Array) -> void:
	var state := str(args[0]) if args.size() > 0 else "hidden"
	var now_unix := int(Time.get_unix_time_from_system())
	if state == "visible":
		_handle_session_resume(now_unix)
	elif state == "pagehide":
		if _session_active:
			end_session("quit" if auto_manage_sessions else "")
		_flush_web_keepalive()
	else:
		_handle_session_pause(now_unix)

## Records a free or custom analytics event using the persistent disk queue and /api/v1/public/events
## (no sign-in or paid plan required). Pass opts = {"signed_in": true} to use the signed-in progress route.
func track(event_name: String, fields: Dictionary = {}, opts: Dictionary = {}) -> void:
	var clean_name := AnalyticsHelper.clean_text(event_name).strip_edges()
	if clean_name == "" or clean_name.length() > 128 or clean_name == "crash":
		progress_failed.emit("Event name must be 1 to 128 characters and cannot be 'crash'. Set report_errors to true to report script errors and unclean exits.")
		return
	var consent_cat := str(opts.get("consent_category", "usage"))
	if not _may_send(consent_cat):
		return
	var explicit_build := str(opts.get("build_id", ""))
	if bool(opts.get("signed_in", use_signed_in_events)):
		_queue_signed_in_event(clean_name, fields, explicit_build)
		return
	if is_using_engine_analytics():
		var eng := _engine_analytics_singleton()
		if eng != null and eng.has_method("track"):
			var merged := _global_fields.duplicate()
			for k in fields.keys():
				merged[k] = fields[k]
			if _config_version != "":
				merged["config_version"] = _config_version
			if _test_version != "":
				merged["test_version"] = _test_version
			if _can_attach_experiments() and _experiment_id != "" and _experiment_variant != "":
				merged["experiment_id"] = _experiment_id
				merged["experiment_variant"] = _experiment_variant
			eng.call("track", clean_name, AnalyticsHelper.sanitize_properties(merged))
		return
	var resolved_build := resolve_build_id(explicit_build)
	if not _valid_uid(game_uid) or not LaunchQueue.valid_build_id(resolved_build):
		progress_failed.emit("Set game_uid and a valid build ID before tracking events")
		return
	var anon := _analytics_anonymous(opts)
	var row := AnalyticsHelper.build_event_row(
		clean_name,
		fields,
		resolved_build,
		_launch.session,
		anon,
		_global_fields,
		_config_version,
		_test_version
	)
	if not anon and _can_attach_experiments():
		if _experiment_id != "" and _experiment_variant != "":
			row["experiment_id"] = _experiment_id
			row["experiment_variant"] = _experiment_variant
		if not _experiments.is_empty():
			row["experiments"] = _experiments.duplicate(true)
	if not _open_launch_queue() or not _launch.append([row], OS.get_name() == "Web"):
		progress_failed.emit("Could not save analytics event on this device")
		return
	if _launch.ready() or _testing_events():
		flush_standard_events()

## Records the start of a level and increments the local per-level attempt counter.
func level_start(level: String, extra: Dictionary = {}) -> void:
	var lvl := level.strip_edges()
	if lvl == "":
		progress_failed.emit("level_start requires a non-empty level name")
		return
	if not _may_send():
		return
	var props := extra.duplicate()
	props["level"] = lvl
	var attempt := _analytics.begin_level(lvl, _can_persist_local_state())
	if not props.has("attempt"):
		props["attempt"] = attempt
	track("level_start", props)

## Records a completed level with optional score, auto-filled attempt count and elapsed seconds.
func level_complete(level: String, score: Variant = null, extra: Dictionary = {}) -> void:
	var lvl := level.strip_edges()
	if lvl == "":
		progress_failed.emit("level_complete requires a non-empty level name")
		return
	if not _may_send():
		return
	var props := extra.duplicate()
	props["level"] = lvl
	if score != null:
		props["score"] = score
	var stats := _analytics.finish_level(lvl, true, _can_persist_local_state())
	if not props.has("attempt"):
		props["attempt"] = int(stats["attempt"])
	if not props.has("seconds") and int(stats["seconds"]) >= 0:
		props["seconds"] = int(stats["seconds"])
	track("level_complete", props)

## Records a failed level attempt with optional score and reason.
func level_fail(level: String, score: Variant = null, reason: String = "", extra: Dictionary = {}) -> void:
	var lvl := level.strip_edges()
	if lvl == "":
		progress_failed.emit("level_fail requires a non-empty level name")
		return
	if not _may_send():
		return
	var props := extra.duplicate()
	props["level"] = lvl
	if score != null:
		props["score"] = score
	if reason.strip_edges() != "":
		props["reason"] = reason.strip_edges()
	var stats := _analytics.finish_level(lvl, false, _can_persist_local_state())
	if not props.has("attempt"):
		props["attempt"] = int(stats["attempt"])
	if not props.has("seconds") and int(stats["seconds"]) >= 0:
		props["seconds"] = int(stats["seconds"])
	track("level_fail", props)

## Records virtual currency earned. amount must be greater than 0.
func currency_earned(currency: String, amount: float, item_type: String = "", item_id: String = "", extra: Dictionary = {}) -> void:
	var cur := currency.strip_edges()
	if cur == "" or amount <= 0.0:
		progress_failed.emit("currency_earned requires a currency name and amount > 0")
		return
	var props := extra.duplicate()
	props["currency"] = cur
	props["amount"] = int(amount) if amount == float(int(amount)) else amount
	if item_type.strip_edges() != "":
		props["item_type"] = item_type.strip_edges()
	if item_id.strip_edges() != "":
		props["item_id"] = item_id.strip_edges()
	track("currency_earned", props)

## Records virtual currency spent. amount must be greater than 0.
func currency_spent(currency: String, amount: float, item_type: String = "", item_id: String = "", extra: Dictionary = {}) -> void:
	var cur := currency.strip_edges()
	if cur == "" or amount <= 0.0:
		progress_failed.emit("currency_spent requires a currency name and amount > 0")
		return
	var props := extra.duplicate()
	props["currency"] = cur
	props["amount"] = int(amount) if amount == float(int(amount)) else amount
	if item_type.strip_edges() != "":
		props["item_type"] = item_type.strip_edges()
	if item_id.strip_edges() != "":
		props["item_id"] = item_id.strip_edges()
	track("currency_spent", props)

## Records acquiring an item.
func item_acquired(item_id: String, item_type: String = "", amount: int = 1, source: String = "", extra: Dictionary = {}) -> void:
	var id := item_id.strip_edges()
	if id == "":
		progress_failed.emit("item_acquired requires a non-empty item_id")
		return
	var props := extra.duplicate()
	props["item_id"] = id
	if item_type.strip_edges() != "":
		props["item_type"] = item_type.strip_edges()
	if amount > 0:
		props["amount"] = amount
	if source.strip_edges() != "":
		props["source"] = source.strip_edges()
	track("item_acquired", props)

## Records using or consuming an item.
func item_used(item_id: String, item_type: String = "", amount: int = 1, source: String = "", extra: Dictionary = {}) -> void:
	var id := item_id.strip_edges()
	if id == "":
		progress_failed.emit("item_used requires a non-empty item_id")
		return
	var props := extra.duplicate()
	props["item_id"] = id
	if item_type.strip_edges() != "":
		props["item_type"] = item_type.strip_edges()
	if amount > 0:
		props["amount"] = amount
	if source.strip_edges() != "":
		props["source"] = source.strip_edges()
	track("item_used", props)

## Records a real-money purchase with ISO 4217 currency code and integer amount in cents.
## Purchases are prioritized over ordinary free events if the local 5 MiB queue fills up.
func purchase(currency: String, amount_cents: int, item_id: String, item_type: String = "", place: String = "", store: String = "", transaction_id: String = "", extra: Dictionary = {}) -> void:
	var iso := AnalyticsHelper.valid_iso_currency(currency)
	var id := item_id.strip_edges()
	if iso == "" or amount_cents <= 0 or id == "":
		progress_failed.emit("purchase requires a 3-letter ISO currency, amount_cents > 0 and item_id")
		return
	var props := extra.duplicate()
	props["currency"] = iso
	props["amount"] = amount_cents
	props["item_id"] = id
	if item_type.strip_edges() != "":
		props["item_type"] = item_type.strip_edges()
	if place.strip_edges() != "":
		props["place"] = place.strip_edges()
	if store.strip_edges() != "":
		props["store"] = store.strip_edges()
	if transaction_id.strip_edges() != "":
		props["transaction_id"] = transaction_id.strip_edges()
	track("purchase", props)

## Records an advertisement lifecycle event on every platform (desktop, web, and mobile).
## Canonical actions: "request", "loaded", "shown", "clicked", "reward", "failed".
func ad_event(action: String, ad_type: String, network: String = "", placement: String = "", extra: Dictionary = {}) -> void:
	var act := action.strip_edges().to_lower()
	var kind := ad_type.strip_edges().to_lower()
	if act == "" or kind == "":
		progress_failed.emit("ad_event requires non-empty action and ad_type")
		return
	var props := extra.duplicate()
	props["action"] = act
	props["ad_type"] = kind
	if props.has("currency"):
		var cur := str(props["currency"]).strip_edges().to_upper()
		if cur != "":
			props["currency"] = cur
		else:
			props.erase("currency")
	if network.strip_edges() != "":
		props["network"] = network.strip_edges()
	if placement.strip_edges() != "":
		props["placement"] = placement.strip_edges()
	track("ad_event", props)

## Records a handled game error with severity ("debug", "info", "warning", "error", "critical").
## Respects the "errors" consent category.
func error_event(severity: String, message: String, where: String = "", extra: Dictionary = {}) -> void:
	var sev := AnalyticsHelper.valid_severity(severity)
	var msg := message.strip_edges()
	if sev == "" or msg == "":
		progress_failed.emit("error_event requires severity (debug/info/warning/error/critical) and message")
		return
	var props := extra.duplicate()
	props["severity"] = sev
	props["message"] = msg
	if where.strip_edges() != "":
		props["where"] = where.strip_edges()
	track("error_event", props, {"consent_category": "errors"})

## Records navigating to a named screen (stored as standard ui_action with name="screen_view").
func screen(screen_name: String, extra: Dictionary = {}) -> void:
	var name := screen_name.strip_edges()
	if name == "":
		progress_failed.emit("screen requires a non-empty screen_name")
		return
	ui_action("screen_view", name, extra)

## Records a UI action on an optional screen.
func ui_action(action_name: String, screen_name: String = "", extra: Dictionary = {}) -> void:
	var name := action_name.strip_edges()
	if name == "":
		progress_failed.emit("ui_action requires a non-empty action_name")
		return
	var props := extra.duplicate()
	props["name"] = name
	if screen_name.strip_edges() != "":
		props["screen"] = screen_name.strip_edges()
	track("ui_action", props)

## Records the start of a multiplayer or arcade match.
func match_start(mode: String = "", map_name: String = "", extra: Dictionary = {}) -> void:
	var props := extra.duplicate()
	if mode.strip_edges() != "":
		props["mode"] = mode.strip_edges()
	if map_name.strip_edges() != "":
		props["map"] = map_name.strip_edges()
	track("match_start", props)

## Records the end of a match.
func match_end(result: String = "", score: Variant = null, seconds: int = -1, extra: Dictionary = {}) -> void:
	var props := extra.duplicate()
	if result.strip_edges() != "":
		props["result"] = result.strip_edges()
	if score != null:
		props["score"] = score
	if seconds >= 0:
		props["seconds"] = seconds
	track("match_end", props)

## Records a tutorial step.
func tutorial_step(step: Variant, step_name: String = "", completed: bool = false, extra: Dictionary = {}) -> void:
	if step == null or str(step).strip_edges() == "":
		progress_failed.emit("tutorial_step requires a non-empty step")
		return
	var props := extra.duplicate()
	props["step"] = step
	if step_name.strip_edges() != "":
		props["name"] = step_name.strip_edges()
	if completed:
		props["completed"] = true
	track("tutorial_step", props)

## ---- Legacy event helpers (kept for backward compatibility) --------------------------------------

## @deprecated Use track() or a typed helper (level_complete, currency_earned, purchase, etc.) instead.
## By default queues to disk and delivers to /api/v1/public/events with no sign-in required.
## Set use_signed_in_events = true to use the legacy signed-in /private/player/progress route.
func record_event(event_name: String, fields: Dictionary = {}, build_id: String = "") -> void:
	if not use_signed_in_events:
		track(event_name, fields, {"build_id": build_id})
		if is_inside_tree() and not is_using_engine_analytics():
			flush_standard_events()
		return
	if OS.get_name() == "Web":
		var body := {"event": event_name}
		var dev := device_uid()
		if dev != "":
			body["device_uid"] = dev
		if not fields.is_empty():
			body["fields"] = fields
		if build_id != "":
			body["build_id"] = build_id
		var res: Dictionary = await _bridge_call("player.event", body)
		if not bool(res.get("ok", false)):
			progress_failed.emit(_bridge_error(res, "Progress was refused"))
		else:
			progress_recorded.emit(_bridge_data(res))
		return
	var body := {"game_id": game_uid, "kind": "event", "event": event_name}
	var dev := device_uid()
	if dev != "":
		body["device_uid"] = dev
	if not fields.is_empty():
		body["fields"] = fields
	if build_id != "":
		body["build_id"] = build_id
	_progress(body)

## @deprecated Use track() or a typed helper instead; analytics events are persisted to disk automatically.
## Set use_signed_in_events = true to queue on the legacy signed-in /private/player/progress route.
func queue_event(event_name: String, fields: Dictionary = {}, build_id: String = "") -> void:
	if not use_signed_in_events:
		track(event_name, fields, {"build_id": build_id})
		return
	_queue_signed_in_event(event_name, fields, build_id)

func _queue_signed_in_event(event_name: String, fields: Dictionary = {}, explicit_build: String = "") -> void:
	var ev := {"event": event_name}
	var dev := device_uid()
	if dev != "":
		ev["device_uid"] = dev
	if not fields.is_empty():
		ev["fields"] = fields
	if explicit_build != "":
		ev["build_id"] = explicit_build
	_event_queue.append(ev)
	if _event_queue.size() > MAX_QUEUED_EVENTS:
		_event_queue = _event_queue.slice(_event_queue.size() - MAX_QUEUED_EVENTS)
	if _event_queue.size() >= 20:
		flush_events()

func _slice_signed_in_batch() -> Array:
	var limit_count := _signed_in_retry_count if _signed_in_retry_request_id != "" and _signed_in_retry_count > 0 else 100
	var batch: Array = []
	var used_bytes := 256
	for i in mini(_event_queue.size(), limit_count):
		var ev = _event_queue[i]
		var sz := JSON.stringify(ev).to_utf8_buffer().size() + 1
		if not batch.is_empty() and used_bytes + sz > SIGNED_IN_BATCH_LIMIT:
			break
		used_bytes += sz
		batch.append(ev)
	return batch

## Flushes queued analytics events (both the persistent public disk queue and any signed-in progress queue).
## Delegates to Blazium Engine's Analytics singleton when active.
func flush_events() -> void:
	if is_using_engine_analytics():
		var eng := _engine_analytics_singleton()
		if eng != null and eng.has_method("flush"):
			eng.call("flush")
		return
	if not _launch.pending.is_empty() or _launch.path == "":
		flush_standard_events()
	_flush_signed_in_events()

func _flush_signed_in_events() -> void:
	if OS.get_name() == "Web":
		if _event_queue.is_empty() or _event_flushing:
			return
		var web_batch: Array = _slice_signed_in_batch()
		if web_batch.is_empty():
			return
		var web_owner := _owner_now()
		var web_request := _signed_in_retry_request_id if _signed_in_retry_request_id != "" else LaunchQueue.new_id()
		_signed_in_retry_request_id = ""
		_signed_in_retry_count = 0
		_event_queue = _event_queue.slice(web_batch.size())
		_event_flushing = true
		var web_res: Dictionary = await _bridge_call("player.events", {"events": web_batch, "request_id": web_request})
		_event_flushing = false
		if web_owner != _owner_now():
			return
		if not bool(web_res.get("ok", false)):
			var err = web_res.get("error", {})
			var retryable := typeof(err) == TYPE_DICTIONARY and (bool(err.get("retryable", false)) or str(err.get("code", "")) in ["NETWORK", "TIMEOUT", "RATE_LIMITED", "SERVER_ERROR"])
			if retryable:
				_event_queue = web_batch + _event_queue
				_signed_in_retry_request_id = web_request
				_signed_in_retry_count = web_batch.size()
			progress_failed.emit(_bridge_error(web_res, "Progress was refused"))
		else:
			events_flushed.emit(web_batch.size())
		return
	if _event_queue.is_empty() or _event_flushing or jwt == "" or not _valid_uid(game_uid):
		return
	var batch: Array = _slice_signed_in_batch()
	if batch.is_empty():
		return
	_event_queue = _event_queue.slice(batch.size())
	# Taken before add_child, which can run game code (child_entered_tree) that signs someone else in.
	var token := jwt
	var owner := _owner_now()
	var request_id := _signed_in_retry_request_id if _signed_in_retry_request_id != "" else LaunchQueue.new_id()
	_signed_in_retry_request_id = ""
	_signed_in_retry_count = 0
	_event_flushing = true
	var http := HTTPRequest.new()
	add_child(http)
	if owner != _owner_now():
		http.queue_free()
		return
	http.request_completed.connect(_bind_reply(http, func(result: int, code: int, _headers: PackedStringArray, raw: PackedByteArray) -> void:
		_event_flushing = false
		_note_http(code, token)
		var parsed := _data(raw)
		if result != HTTPRequest.RESULT_SUCCESS or code == 0 or code >= 500 or code == 429:
			if owner == _owner_now():
				_event_queue = batch + _event_queue
				_signed_in_retry_request_id = request_id
				_signed_in_retry_count = batch.size()
			progress_failed.emit(_error_text(parsed, "Events could not be sent"))
		elif code < 200 or code >= 300 or typeof(parsed) != TYPE_DICTIONARY:
			progress_failed.emit(_error_text(parsed, "Events were refused"))
		else:
			events_flushed.emit(batch.size())
		http.queue_free()
	))
	var err := http.request(_api() + "/private/player/progress", ["Authorization: Bearer " + token, "Content-Type: application/json"], HTTPClient.METHOD_POST, JSON.stringify({"game_id": game_uid, "kind": "events", "events": batch, "request_id": request_id}))
	if err != OK:
		_event_flushing = false
		if owner == _owner_now():
			_event_queue = batch + _event_queue
			_signed_in_retry_request_id = request_id
			_signed_in_retry_count = batch.size()
		http.queue_free()

func _tick_events(delta: float) -> void:
	if _event_queue.is_empty() or event_flush_seconds <= 0.0:
		_event_flush_accum = 0.0
		return
	_event_flush_accum += delta
	if _event_flush_accum >= event_flush_seconds:
		_event_flush_accum = 0.0
		_flush_signed_in_events()

## A random id for this install, kept in user://blazium_device.cfg, so analytics can count devices
## without knowing who plays. Never created on disk before explicit usage consent via set_consent().
func device_uid() -> String:
	if _engine_says_no("usage"):
		return ""
	if _device_uid != "":
		return _device_uid
	if not _analytics.can_create_install_id():
		return ""
	var cfg := ConfigFile.new()
	if cfg.load(DEVICE_FILE) == OK:
		_device_uid = str(cfg.get_value("device", "uid", ""))
	if _device_uid.length() != 32:
		var crypto := Crypto.new()
		_device_uid = crypto.generate_random_bytes(16).hex_encode().to_lower()
		cfg.set_value("device", "uid", _device_uid)
		cfg.save(DEVICE_FILE)
	return _device_uid

## @deprecated Use start_session() / end_session() or record_standard_batch() instead.
## Queues ONE named launch milestone (default "session_start"). The second argument is ignored and kept
## only for older callers.
func record_standard_events(build_id: String = "", _device: String = "", event_name: String = "session_start") -> void:
	record_standard_batch(build_id, [event_name])

## Queues 1 to 100 standard launch milestones (session_start, boot_ok, first_input, session_end, quit)
## to the persistent disk queue. String entries use elapsed process time; Dictionaries can override ms or seconds.
func record_standard_batch(build_id: String, event_names: Array, anonymous: bool = false) -> void:
	if not _may_send():
		return
	if is_using_engine_analytics():
		var eng := _engine_analytics_singleton()
		if eng != null and eng.has_method("track"):
			for entry in event_names:
				var info: Dictionary = entry if typeof(entry) == TYPE_DICTIONARY else {"event": str(entry)}
				var kind := str(info.get("event", ""))
				if kind in LaunchQueue.LAUNCH_EVENTS:
					var props := info.duplicate()
					props.erase("event")
					eng.call("track", kind, props)
		return
	if _is_web_platform() and not _valid_uid(game_uid):
		game_uid = _resolve_web_game_uid()
	var resolved_build := resolve_build_id(build_id)
	if not _valid_uid(game_uid) or not LaunchQueue.valid_build_id(resolved_build) or event_names.is_empty() or event_names.size() > 100:
		progress_failed.emit("Send 1 to 100 launch events with the build ID")
		return
	var events: Array = []
	for entry in event_names:
		var info: Dictionary = entry if typeof(entry) == TYPE_DICTIONARY else {"event": str(entry)}
		var kind := str(info.get("event", ""))
		if kind not in ["session_start", "boot_ok", "first_input", "session_end", "quit"]:
			progress_failed.emit("Choose a launch event: session_start, boot_ok, first_input, session_end or quit. Set report_errors to true to report script errors and unclean exits.")
			return
		var record := {"event": kind, "build_id": resolved_build, "anonymous": anonymous or jwt == ""}
		if kind == "session_end":
			record["seconds"] = clampi(int(info.get("seconds", Time.get_ticks_msec() / 1000)), 0, 86400)
		elif kind in ["boot_ok", "first_input"]:
			record["ms"] = clampi(int(info.get("ms", Time.get_ticks_msec())), 0, 600000)
		events.append(record)
	if not _open_launch_queue() or not _launch.append(events, _is_web_platform()):
		progress_failed.emit("Could not save the launch events on this device")
		return
	# A saved launch cannot prove its player in the next run, so it does not wait.
	var booted := events.any(func(row): return row["event"] == "boot_ok") and _may_count_launches()
	if booted or _launch.ready() or _testing_events():
		flush_standard_events()

## The store counts a launch when it comes with an "events" token. Only a signed-in player who agreed to
## analytics gets one, and only for launch events of this sign-in. Everything else is sent without it.
func _may_count_launches() -> bool:
	return jwt != "" and OS.get_name() != "Web" and has_consent("usage") and not _analytics_anonymous() \
			and _launch.has_fresh() and not analytics_test_mode and _is_player_build()

func _is_player_build() -> bool:
	return not OS.has_feature("editor") and not OS.is_debug_build()

func _launch_token() -> String:
	if Time.get_ticks_msec() < _launch_token_retry:
		return ""
	var gen := _owner_now()
	var reply := await request_scoped_token("events")
	if bool(reply.get("ok", false)):
		return str(reply["token"])
	if gen == _owner_now():
		_launch_token_retry = Time.get_ticks_msec() + 10 * 60 * 1000
	return ""

func _open_launch_queue() -> bool:
	if _is_web_platform() and not _valid_uid(game_uid):
		game_uid = _resolve_web_game_uid()
	if not _valid_uid(game_uid):
		return false
	# Public /public/events rows carry no credentials or user IDs on disk, so partitioning by game_uid
	# allows offline and anonymous events to survive both restarts and account switches.
	var partition := game_uid
	if _launch.path != "" and _launch.path != "user://blazium_launch_%s.jsonl" % partition.sha256_text():
		_cancel_launch_request()
	_launch.provable = jwt != "" and not _analytics_anonymous()
	_launch.agreed = _session_agreed and is_play_session_agreed()
	return _launch.open_queue(partition)

func _current_launch_request(owner: Array) -> bool:
	if owner == _owner_now() + [game_uid, _launch]:
		return true
	if owner[3] == _launch:
		_cancel_launch_request()
	return false

func _testing_events() -> bool:
	return analytics_test_mode or (test_events_in_editor and OS.has_feature("editor"))

func _tick_launch_events() -> void:
	if game_uid == "" or not has_consent("usage") or is_using_engine_analytics():
		return
	if _launch.path == "" and not _open_launch_queue():
		return
	if _launch.ready() or _is_alive_due():
		flush_standard_events()

static func _parse_retry_after(headers: PackedStringArray) -> float:
	for h in headers:
		var colon := h.find(":")
		if colon > 0 and h.substr(0, colon).strip_edges().to_lower() == "retry-after":
			var val := h.substr(colon + 1).strip_edges()
			if val.is_valid_float():
				return maxf(0.0, val.to_float())
	return 0.0

func _finish_launch_batch(batch: Array, reply: Dictionary, retry_after: float = 0.0) -> void:
	var testing := _testing_events()
	# The game hears about its events, not about the sign of life.
	var rows := batch.filter(func(row: Dictionary) -> bool: return row.has("event_id"))
	if not _launch.acknowledge(batch, reply):
		_launch.retry(retry_after)
		if rows.is_empty():
			return
		progress_failed.emit("Analytics events are queued and will be retried")
		return
	var rejected: Array = reply["rejected"]
	if testing:
		for line in _test_lines(batch, reply):
			if line.ends_with(": accepted."):
				print(line)
			else:
				push_warning(line)
	elif not rejected.is_empty() and OS.is_debug_build():
		for bad in rejected:
			var idx := int(bad.get("index", -1))
			var ev_name := str(batch[idx].get("event", "")) if idx >= 0 and idx < batch.size() else ""
			push_warning("BlaziumGames analytics: event '%s' rejected (code %d): %s" % [ev_name, int(bad.get("code", 0)), str(bad.get("message", ""))])
	if rows.is_empty():
		return
	var accepted := maxi(0, int(reply["count"]) - (batch.size() - rows.size()))
	progress_recorded.emit({
		"standard": LaunchQueue.is_launch_only(rows),
		"count": accepted,
		"inserted": int(reply.get("inserted", accepted)),
		"event": batch[0]["event"],
		"rejected": rejected,
	})
	events_flushed.emit(accepted)

# One line for each event of a test: accepted, accepted with a hint such as a misspelled field, or refused.
static func _test_lines(batch: Array, reply: Dictionary) -> PackedStringArray:
	var refused := {}
	for bad in reply.get("rejected", []):
		refused[int(bad.get("index", -1))] = str(bad.get("message", "The service refused it."))
	var hints := {}
	var results = reply.get("results")
	if typeof(results) == TYPE_ARRAY:
		for row in results:
			if typeof(row) != TYPE_DICTIONARY or typeof(row.get("warnings")) != TYPE_ARRAY:
				continue
			for hint in row["warnings"]:
				if typeof(hint) == TYPE_DICTIONARY and str(hint.get("message", "")) != "":
					var at := int(row.get("index", -1))
					if not hints.has(at):
						hints[at] = []
					hints[at].append(str(hint["message"]))
	var lines := PackedStringArray()
	for i in batch.size():
		var line := "[Blazium test] %s: " % str(batch[i].get("event", ""))
		if refused.has(i):
			line += "refused. " + refused[i]
		elif hints.has(i):
			line += "accepted, but " + " ".join(PackedStringArray(hints[i]))
		else:
			line += "accepted."
		lines.append(line)
	return lines

func _is_web_platform() -> bool:
	return OS.get_name() == "Web"

func _web_meta(meta_name: String) -> String:
	if not _is_web_platform() or not Engine.has_singleton("JavaScriptBridge"):
		return ""
	var bridge = Engine.get_singleton("JavaScriptBridge")
	if bridge == null:
		return ""
	var js := "(function(n){try{var m=typeof document!=='undefined'&&document.querySelector('meta[name=\"'+n+'\"]');return m?String(m.content||'').trim():'';}catch(e){return '';}})(%s)" % JSON.stringify(meta_name)
	var raw = bridge.eval(js, true)
	return str(raw).strip_edges() if raw != null else ""

func _web_hostname() -> String:
	if not _is_web_platform() or not Engine.has_singleton("JavaScriptBridge"):
		return ""
	var bridge = Engine.get_singleton("JavaScriptBridge")
	if bridge == null:
		return ""
	var raw = bridge.eval("typeof window!=='undefined'&&window.location?String(window.location.hostname||''):''", true)
	return str(raw).strip_edges().to_lower() if raw != null else ""

func _resolve_web_game_uid() -> String:
	if not _is_web_platform():
		return ""
	if is_inside_tree():
		var bridge = get_node_or_null("/root/BlaziumBridge")
		if bridge != null and typeof(bridge.get("init_data")) == TYPE_DICTIONARY:
			var game_info = bridge.init_data.get("game", {})
			if typeof(game_info) == TYPE_DICTIONARY:
				var from_init := str(game_info.get("uid", "")).strip_edges()
				if _valid_uid(from_init):
					return from_init
	var from_meta := _web_meta("blazium-app-id")
	if _valid_uid(from_meta):
		return from_meta
	var host := _web_hostname()
	if host.ends_with(".play.blazium.online"):
		var sub := host.substr(0, host.length() - ".play.blazium.online".length())
		if _valid_uid(sub):
			return sub
	return ""

func _resolve_web_build_id() -> String:
	if not _is_web_platform():
		return ""
	var from_meta := _web_meta("blazium-build-id")
	if LaunchQueue.valid_build_id(from_meta):
		return from_meta
	if is_inside_tree():
		var bridge = get_node_or_null("/root/BlaziumBridge")
		if bridge != null and typeof(bridge.get("init_data")) == TYPE_DICTIONARY:
			var game_info = bridge.init_data.get("game", {})
			if typeof(game_info) == TYPE_DICTIONARY:
				var b := str(game_info.get("build_id", game_info.get("build_uid", ""))).strip_edges()
				if LaunchQueue.valid_build_id(b):
					return b
	return ""

## Only the autoload counts here. A bridge that the addon made itself does not change how launches are reported:
## a game without the autoload keeps sending them without the player's account.
func _has_web_bridge() -> bool:
	if not _is_web_platform() or not is_inside_tree():
		return false
	var bridge = get_node_or_null("/root/BlaziumBridge")
	return bridge != null and bridge.has_method("is_web_bridged") and bool(bridge.is_web_bridged())

func _is_web_signed_in() -> bool:
	if not _has_web_bridge():
		return false
	var bridge = get_node_or_null("/root/BlaziumBridge")
	if bridge == null or typeof(bridge.get("init_data")) != TYPE_DICTIONARY:
		return false
	var player = bridge.init_data.get("player", null)
	return typeof(player) == TYPE_DICTIONARY and bool(player.get("signed_in", false))

func _flush_web_keepalive() -> bool:
	if not _is_web_platform() or not has_consent("usage") or not _open_launch_queue() or _launch.busy or _launch.pending.is_empty():
		return false
	var bridge = Engine.get_singleton("JavaScriptBridge") if Engine.has_singleton("JavaScriptBridge") else null
	if bridge == null:
		return false
	var hints := _analytics.envelope_hints(_testing_events())
	if _config_version != "":
		hints["config_version"] = _config_version
	if _can_attach_experiments():
		if _experiment_id != "" and _experiment_variant != "":
			hints["experiment_id"] = _experiment_id
			hints["experiment_variant"] = _experiment_variant
		if not _experiments.is_empty():
			hints["experiments"] = _experiments.duplicate(true)
	var snapshot: Dictionary = _launch.snapshot("", true, hints, LaunchQueue.KEEPALIVE_BATCH_LIMIT, false, is_play_session_agreed())
	if snapshot.is_empty():
		return false
	# Keep the batch persisted on disk until acknowledged; if the tab closes mid-flight,
	# the next visit retries with the exact same event_id and the service deduplicates.
	_launch.busy = false
	var batch: Array = snapshot["events"]
	var build := str(batch[0]["build_id"])
	var url := _api() + "/public/events"
	var body_json := JSON.stringify(snapshot)
	var js := "(function(){try{var u=%s,b=%s,h={'Content-Type':'application/json','X-App-Id':%s,'X-Build-Id':%s};" % [
		JSON.stringify(url), JSON.stringify(body_json), JSON.stringify(game_uid), JSON.stringify(build)
	]
	js += "if(typeof fetch==='function'){fetch(u,{method:'POST',headers:h,body:b,keepalive:true,mode:'cors',credentials:'omit'}).catch(function(){});return 1;}"
	if LaunchQueue.is_launch_only(batch) and _has_web_bridge() and _is_web_signed_in():
		var bridge_body := JSON.stringify(LaunchQueue.bridge_request(batch))
		js += "if(typeof navigator!=='undefined'&&typeof navigator.sendBeacon==='function'){return navigator.sendBeacon('/blazium/progress/write',new Blob([%s],{type:'application/json'}))?1:0;}" % JSON.stringify(bridge_body)
	js += "}catch(e){}return 0;})();"
	var eval_res = bridge.eval(js, true)
	return eval_res != null and bool(eval_res)

## Begins a non-blocking send of the persistent analytics queue. New events stay queued during the request.
func flush_standard_events(keepalive: bool = false) -> void:
	if is_using_engine_analytics():
		var eng := _engine_analytics_singleton()
		if eng != null and eng.has_method("flush"):
			eng.call("flush")
		return
	if not has_consent("usage"):
		return
	var web := _is_web_platform()
	if keepalive and web:
		_flush_web_keepalive()
		return
	if not is_inside_tree() or not _open_launch_queue() or _launch.busy or (_launch.pending.is_empty() and not _is_alive_due()):
		return
	var dev := device_uid() if not web and not anonymous_analytics and _analytics.can_create_install_id() else ""
	var hints := _analytics.envelope_hints(_testing_events())
	if _config_version != "":
		hints["config_version"] = _config_version
	if _can_attach_experiments():
		if _experiment_id != "" and _experiment_variant != "":
			hints["experiment_id"] = _experiment_id
			hints["experiment_variant"] = _experiment_variant
		if not _experiments.is_empty():
			hints["experiments"] = _experiments.duplicate(true)
	var owner := _owner_now() + [game_uid, _launch]
	var token := ""
	if _may_count_launches():
		_launch.busy = true
		token = await _launch_token()
		owner[3].busy = false
		if not _current_launch_request(owner):
			return
		if not _may_count_launches():
			token = ""
	var alive_due := token == "" and dev != "" and _is_alive_due()
	var snapshot: Dictionary = _launch.snapshot(dev, web, hints, 0, token != "", is_play_session_agreed())
	if alive_due and _launch.add_alive(snapshot, _sign_of_life(), _session_build_id, hints):
		_next_alive_msec = Time.get_ticks_msec() + ALIVE_MSEC
	if snapshot.is_empty():
		return
	var batch: Array = snapshot["events"]
	if web and LaunchQueue.is_launch_only(batch) and _has_web_bridge() and _is_web_signed_in():
		# Signed-in play-page launches can relay on the play origin; signed-out, embedded and
		# shared plays get 403 from loadPlaySession, so fall through to /public/events.
		var result := await _bridge_call("player.events", LaunchQueue.bridge_request(batch))
		if not _current_launch_request(owner):
			return
		if bool(result.get("ok", false)):
			_finish_launch_batch(batch, _bridge_data(result))
			return
		var err_code := str(result.get("error", {}).get("code", ""))
		if err_code != "AUTH_REQUIRED" and err_code != "NO_HOST":
			_finish_launch_batch(batch, {})
			return
	var http := HTTPRequest.new()
	http.process_mode = Node.PROCESS_MODE_ALWAYS
	_launch_http = http
	http.timeout = 15.0
	http.max_redirects = 0
	http.body_size_limit = 65536
	add_child(http)
	http.request_completed.connect(func(result: int, code: int, reply_headers: PackedStringArray, raw: PackedByteArray) -> void:
		http.queue_free()
		if _launch_http == http:
			_launch_http = null
		if not _current_launch_request(owner):
			return
		var reply := {}
		var retry_after := 0.0
		if result == HTTPRequest.RESULT_SUCCESS and code == 202:
			var parser := JSON.new()
			if parser.parse(raw.get_string_from_utf8()) == OK and typeof(parser.data) == TYPE_DICTIONARY:
				reply = parser.data
		elif result == HTTPRequest.RESULT_SUCCESS and (code == 429 or code == 503):
			retry_after = _parse_retry_after(reply_headers)
		if reply.is_empty() and _testing_events():
			var why := "The service could not be reached."
			if result == HTTPRequest.RESULT_SUCCESS:
				why = "The service answered %d." % code
				var refusal = read_json(raw)
				if typeof(refusal) == TYPE_DICTIONARY and typeof(refusal.get("error")) == TYPE_DICTIONARY and str(refusal["error"].get("message", "")) != "":
					why = str(refusal["error"]["message"])
			push_warning("[Blazium test] %s: not sent. %s" % [str(batch[0].get("event", "")), why])
		_finish_launch_batch(batch, reply, retry_after)
	)
	var headers := PackedStringArray(["Content-Type: application/json", "X-App-Id: " + game_uid, "X-Build-Id: " + str(batch[0].get("build_id", _session_build_id))])
	if token != "":
		headers.append("Authorization: Bearer " + token)
	if http.request(_api() + "/public/events", headers, HTTPClient.METHOD_POST, JSON.stringify(snapshot)) != OK:
		http.queue_free()
		_finish_launch_batch(batch, {})

## Stops queued delivery and removes this project's local analytics queue file.
func clear_analytics_queue() -> bool:
	return clear_standard_events()

## Stops queued delivery and removes this project's local launch and analytics event queue.
func clear_standard_events() -> bool:
	if not _open_launch_queue():
		return false
	var previous := _launch.path
	_cancel_launch_request()
	return not FileAccess.file_exists(previous) or DirAccess.remove_absolute(previous) == OK

func _cancel_launch_request() -> void:
	if is_instance_valid(_launch_http):
		_launch_http.cancel_request()
		_launch_http.queue_free()
	_launch_http = null
	var prev_session := _launch.session
	_launch = LaunchQueue.new()
	_launch.session = prev_session

## Applies a scripted-lobby presence notification. Ignored unless presence_writers includes scripted_lobby.
## The lobby host signs the notice. A caller cannot claim the scripted_lobby writer without that signature.
func apply_lobby_presence(status: String, lobby_id: String, notice_exp: int = 0, notice_sig: String = "") -> void:
	if OS.get_name() == "Web":
		_bridge_call("social.setPresence", {"status": status, "lobby_id": lobby_id})
		return
	if jwt == "" or not _valid_uid(game_uid) or notice_sig == "":
		return
	var token := jwt
	var game := game_uid
	var owner := _owner_now()
	var http := HTTPRequest.new()
	add_child(http)
	if owner != _owner_now():
		http.queue_free()
		return
	http.request_completed.connect(_bind_reply(http, func(_result: int, code: int, _headers: PackedStringArray, raw: PackedByteArray) -> void:
		if token != jwt:
			http.queue_free()
			return
		_note_http(code, token)
		var body := _data(raw)
		if code < 200 or code >= 300 or typeof(body) != TYPE_DICTIONARY:
			return
		var writers: Array = body.get("presence_writers", [])
		if not writers.has("scripted_lobby"):
			return
		_progress({
			"game_id": game,
			"kind": "presence",
			"status": status,
			"lobby_id": lobby_id,
			"notice_exp": notice_exp,
			"notice_sig": notice_sig,
		}, token, game)
	))
	http.request(_api() + "/private/games/" + game.uri_encode() + "/ownership", ["Authorization: Bearer " + token], HTTPClient.METHOD_GET)

func server_unlock_achievement(server_key: String, user_uid: String, slug: String) -> void:
	if OS.get_name() == "Web":
		progress_failed.emit("NOT_SUPPORTED")
		return
	if not OS.has_feature("dedicated_server"):
		return
	_server_progress(server_key, {"user_uid": user_uid, "kind": "achievement", "slug": slug, "event": ""})

func server_set_stat(server_key: String, user_uid: String, slug: String, value: int) -> void:
	if OS.get_name() == "Web":
		progress_failed.emit("NOT_SUPPORTED")
		return
	if not OS.has_feature("dedicated_server"):
		return
	_server_progress(server_key, {"user_uid": user_uid, "kind": "stat", "slug": slug, "event": "", "value": value})

func server_record_event(server_key: String, user_uid: String, event_name: String) -> void:
	if OS.get_name() == "Web":
		progress_failed.emit("NOT_SUPPORTED")
		return
	if not OS.has_feature("dedicated_server"):
		return
	_server_progress(server_key, {"user_uid": user_uid, "kind": "event", "slug": "", "event": event_name})

## Reads one owner's unlocks and stats with a game or private server key.
func server_progress(server_key: String, user_uid: String) -> Dictionary:
	if OS.get_name() == "Web":
		return {"ok": false, "error": "NOT_SUPPORTED"}
	if not OS.has_feature("dedicated_server"):
		return {"ok": false, "error": "Server progress is only available on a dedicated server"}
	if server_key == "" or not _valid_uid(user_uid):
		return {"ok": false, "error": "A server key and player uid are required"}
	var http := HTTPRequest.new()
	add_child(http)
	var err := http.request(_api() + "/server/progress?user_uid=" + user_uid.uri_encode(), ["Authorization: Bearer " + server_key], HTTPClient.METHOD_GET)
	if err != OK:
		http.queue_free()
		return {"ok": false, "error": "Progress read failed"}
	var result: Array = await http.request_completed
	http.queue_free()
	if result.size() < 4:
		return {"ok": false, "error": "Progress read failed"}
	var code: int = result[1]
	_note_http(code, "")
	var parsed = _data(result[3])
	if code < 200 or code >= 300 or typeof(parsed) != TYPE_DICTIONARY:
		return {"ok": false, "error": _error_text(parsed, "Progress read failed")}
	return parsed

func _server_progress(server_key: String, body: Dictionary) -> void:
	if server_key == "" or not _valid_uid(str(body.get("user_uid", ""))):
		progress_failed.emit("A server key and player uid are required")
		return
	var http := HTTPRequest.new()
	add_child(http)
	http.request_completed.connect(func(_result: int, code: int, _headers: PackedStringArray, raw: PackedByteArray) -> void:
		_note_http(code, "")
		var parsed := _data(raw)
		if code < 200 or code >= 300 or typeof(parsed) != TYPE_DICTIONARY:
			progress_failed.emit(_error_text(parsed, "Progress write failed"))
		else:
			progress_recorded.emit(parsed)
		http.queue_free()
	)
	http.request(_api() + "/server/progress", ["Authorization: Bearer " + server_key, "Content-Type: application/json"], HTTPClient.METHOD_POST, JSON.stringify(body))

## token and game are the login and game an earlier check was made for; empty means the current ones.
func _progress(body: Dictionary, token: String = "", game: String = "") -> void:
	if token == "":
		token = jwt
	if game == "":
		game = game_uid
	if token == "" or not _valid_uid(game):
		progress_failed.emit("Sign in before writing progress")
		return
	var owner := _owner_now()
	var http := HTTPRequest.new()
	add_child(http)
	if owner != _owner_now():
		http.queue_free()
		return
	http.request_completed.connect(_bind_reply(http, func(_result: int, code: int, _headers: PackedStringArray, raw: PackedByteArray) -> void:
		_note_http(code, token)
		var parsed := _data(raw)
		if code < 200 or code >= 300 or typeof(parsed) != TYPE_DICTIONARY:
			progress_failed.emit(_error_text(parsed, "Progress write failed"))
		else:
			progress_recorded.emit(parsed)
		http.queue_free()
	))
	http.request(_api() + "/private/player/progress", ["Authorization: Bearer " + token, "Content-Type: application/json"], HTTPClient.METHOD_POST, JSON.stringify(body))

func _part(body: PackedByteArray, boundary: String, name: String, value: String) -> void:
	body.append_array(("--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n" % [boundary, name, value]).to_utf8_buffer())

## Asks for a short-lived token for this game only. audience is "sapi" (Scripted API), "lobby"
## (create, join and read a lobby) or "server" (proof of who the player is, handed to the game's own
## server, which checks it once with its server key). A game never mints a token: it asks, and the service signs one
## for the signed-in player. The reply is {"ok": true, "token", "audience", "game_uid", "expires_at",
## "expires_in", "guest"} or {"ok": false, "code", "error"}. Use it with await. A token is cached until a
## minute before it expires. Only a "server" token is new each time, because a server accepts it once.
## Treat it as a secret: do not log it or save it.
##
## In the browser, a signed-out visitor of a free game with anonymous play on gets a guest Scripted API
## token: "guest" is true and "user_id" is the guest id, which lasts for this play session only.
## Guest calls reach logic marked auth = "guest" or "anonymous"; boards, achievements and stats stay
## with signed-in players.
##
## A native game asks games_service with its login. A browser game has no login: it asks the play
## origin that served it (POST /blazium/token), which proves the play session with its own cookie.
func request_scoped_token(audience: String) -> Dictionary:
	var want := audience.strip_edges().to_lower()
	if want != "sapi" and want != "lobby" and want != "server" and want != "events":
		return _token_failure("bad_audience", "audience must be sapi, lobby, server or events")
	if _is_web_platform() and (want == "server" or (want == "events" and not _is_web_signed_in())):
		return _token_failure("bad_audience", "a browser game asks for sapi or lobby, and for events with a signed-in player")
	var held = _scoped_tokens.get(want, null)
	if typeof(held) == TYPE_DICTIONARY and Time.get_ticks_msec() < int(held.get("until", 0)):
		return held["reply"].duplicate()
	var gens := [_login_gen, _steam_gen, _scoped_gen]
	var url := ""
	var headers := PackedStringArray(["Content-Type: application/json"])
	var body := ""
	var login := ""
	var play_session := false
	if jwt != "":
		if not _valid_uid(game_uid):
			return _token_failure("bad_request", "blazium/game/game_uid must be the project UUID")
		url = _api() + "/private/games/" + game_uid.uri_encode() + "/tokens"
		login = jwt
		headers.append("Authorization: Bearer " + login)
		body = JSON.stringify({"audience": want})
	elif steam_token != "" and _valid_uid(game_uid):
		# A Steam-only player has no Blazium login. The Steam session asks for the same short-lived token
		# once the Steam account is linked to a Blazium account (the service says so if it is not).
		url = _api() + "/steam/" + game_uid.uri_encode() + "/tokens"
		body = JSON.stringify({"token": steam_token, "audience": want})
	elif _is_web_platform():
		play_session = true
		url = _web_token_url()
		if url == "":
			return _token_failure("no_host", "this page cannot ask for a token")
		body = JSON.stringify({"audience": want})
	else:
		return _token_failure("not_logged_on", "sign in before asking for a token")
	if not is_inside_tree():
		return _token_failure("no_host", "the Blazium node is not in the scene tree")
	var http := HTTPRequest.new()
	http.timeout = 15.0
	add_child(http)
	# add_child can run game code that signs someone else in; the headers hold the previous login.
	if gens != [_login_gen, _steam_gen, _scoped_gen]:
		http.queue_free()
		return _token_failure("session_changed", "the sign-in changed while the token was requested")
	var err := http.request(url, headers, HTTPClient.METHOD_POST, body)
	if err != OK:
		http.queue_free()
		return _token_failure("service_unavailable", "the token request could not be sent")
	var result: Array = await http.request_completed
	http.queue_free()
	if gens != [_login_gen, _steam_gen, _scoped_gen]:
		return _token_failure("session_changed", "the sign-in changed while the token was requested")
	if result.size() < 4 or int(result[0]) != HTTPRequest.RESULT_SUCCESS:
		return _token_failure("service_unavailable", "the token service could not be reached")
	var code: int = result[1]
	var parsed = read_json(result[3])
	if code == 401 and play_session:
		# A browser game has no login; the play origin's cookie is the session this refusal ends.
		_session_over()
	else:
		_note_http(code, login)
	# The service wraps its answer: {"success": true, "data": {"token": ...}}. The play origin of a
	# browser game answers without the wrapper. A refusal keeps its text under "error" in both.
	var issued = parsed
	if typeof(parsed) == TYPE_DICTIONARY and typeof(parsed.get("data", null)) == TYPE_DICTIONARY:
		issued = parsed["data"]
	if code < 200 or code >= 300 or typeof(issued) != TYPE_DICTIONARY or str(issued.get("token", "")) == "":
		var key := "http_%d" % code
		if typeof(parsed) == TYPE_DICTIONARY and str(parsed.get("code", "")) != "":
			key = str(parsed["code"])
		return _token_failure(key, _error_text(parsed, "the token was refused"))
	var seconds := int(issued.get("expires_in", 0))
	var reply := {
		"ok": true,
		"token": str(issued["token"]),
		"audience": want,
		"game_uid": str(issued.get("game_uid", game_uid)),
		"expires_at": str(issued.get("expires_at", "")),
		"expires_in": seconds,
		"guest": bool(issued.get("guest", false)),
	}
	if reply["guest"]:
		reply["user_id"] = str(issued.get("user_id", ""))
		if want == "sapi":
			# Kept apart from the cache: start_login() clears the cache, and this token is what bind_guest sends.
			_guest_sapi_token = reply["token"]
			_guest_sapi_until = Time.get_ticks_msec() + maxi(0, seconds) * 1000
	if want == "server":
		return reply # It works once, so it is never kept.
	var margin := 60 if seconds > 120 else int(seconds / 2.0)
	_scoped_tokens[want] = {"reply": reply, "until": Time.get_ticks_msec() + maxi(0, seconds - margin) * 1000}
	return reply.duplicate()

## Drops every cached token, so the next request asks again. Done on sign-in and after a 401.
## A token request still in flight is not cached and is refused to its caller.
func forget_scoped_tokens() -> void:
	_scoped_tokens.clear()
	_scoped_gen += 1

func _token_failure(code: String, message: String) -> Dictionary:
	return {"ok": false, "code": code, "error": message}

func _web_token_url() -> String:
	var bridge = Engine.get_singleton("JavaScriptBridge")
	if bridge == null:
		return ""
	var id := _discord_application_id()
	if id != "":
		return "https://%s.discordsays.com/.proxy/blazium/token" % id
	var origin := str(bridge.eval("window.location.origin", true))
	if not origin.begins_with("https://"):
		return ""
	return origin + "/blazium/token"

## Call with every reply. login is the Blazium login the request was authorized with, taken when the
## request was made, or "" when it sent none (a Steam ticket or session, a server key, no credential).
## Only a 401 for the current login ends it: any other refusal fails that call alone.
func _note_http(code: int, login: String) -> void:
	if code != 401 or login == "" or login != jwt:
		return
	_session_over()

func _session_over() -> void:
	forget_scoped_tokens()
	_reporting = false
	if _session_expired_sent:
		return
	_session_expired_sent = true
	session_expired.emit()

## The JSON in an answer, or null. JSON.parse_string logs "Parse JSON failed" when a proxy answers with a web page.
static func read_json(raw: PackedByteArray) -> Variant:
	var parser := JSON.new()
	return parser.data if parser.parse(raw.get_string_from_utf8()) == OK else null

func _data(raw: PackedByteArray) -> Variant:
	var parsed = read_json(raw)
	if typeof(parsed) == TYPE_DICTIONARY and typeof(parsed.get("data", null)) == TYPE_DICTIONARY:
		return parsed["data"]
	return parsed

func _error_text(body: Variant, fallback: String) -> String:
	if typeof(body) == TYPE_DICTIONARY:
		var err = body.get("error", body.get("message", ""))
		if typeof(err) == TYPE_DICTIONARY:
			return str(err.get("message", fallback))
		if str(err) != "":
			return str(err)
	return fallback

func _valid_uid(uid: String) -> bool:
	var re := RegEx.new()
	re.compile("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
	return re.search(uid) != null
