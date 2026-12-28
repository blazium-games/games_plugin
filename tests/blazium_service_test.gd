extends SceneTree

## BlaziumService with a fake window.Blazium. No browser and no network.
##
## Run from the repo root (import once first so the global classes are known):
##   blazium --headless --path . --import --quit
##   blazium --headless --path . --script res://tests/blazium_service_test.gd
##
## The service reaches JavaScript only through _js_bridge(). Here it returns a FakeBridge whose
## eval/get_interface/create_callback stand in for JavaScriptBridge, and FakeSdk for window.Blazium.

const ServiceScript := preload("res://addons/blazium_games/blazium_service.gd")
const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")
const LobbyScript := preload("res://addons/blazium_games/blazium_lobby.gd")
const IceScript := preload("res://addons/blazium_games/blazium_ice.gd")

class FakeSdk:
	extends RefCounted
	var version := "1.0.0"
	var init_json := "{}"
	var event_cb = null
	var calls: Array = []
	var replies := {}
	## When true a call is parked in `parked` until the test answers it.
	var hold := false
	var parked: Array = []
	var on_call := Callable()
	func godotCall(method: String, params_json: String, cb) -> void:
		calls.append([method, params_json])
		if on_call.is_valid():
			on_call.call(method)
		if hold or not replies.has(method):
			parked.append(cb)
			return
		cb.call([replies[method]])
	func godotOnEvent(cb) -> void:
		event_cb = cb
	func getInitDataJson() -> String:
		return init_json
	func getServerNowMs() -> float:
		return 1700000123456.0
	func emit_event(name: String, data: Dictionary) -> void:
		event_cb.call([name, JSON.stringify(data)])

class FakeBridge:
	extends RefCounted
	var present := true
	var sdk := FakeSdk.new()
	var callbacks_created := 0
	func eval(_code: String, _global := false):
		# The web engine returns a JavaScript boolean as the integer 1 or 0, not as a bool.
		return 1 if present else 0
	func get_interface(name: String):
		return sdk if present and name == "Blazium" else null
	func create_callback(callable: Callable):
		callbacks_created += 1
		return callable

class TestService:
	extends ServiceScript
	var fake = null
	var args := PackedStringArray()
	func _js_bridge() -> Object:
		return fake
	func _launch_args() -> PackedStringArray:
		return args

## What the addon makes when the game has no BlaziumBridge.
class SharedService:
	extends ServiceScript
	static var fake = null
	static var made := 0
	func _init() -> void:
		made += 1
	func _js_bridge() -> Object:
		return fake

class WebLobby:
	extends LobbyScript
	func _is_web() -> bool:
		return true

var failures := 0

func _check(cond: bool, what: String) -> void:
	if not cond:
		failures += 1
		printerr("FAIL: " + what)

func _init() -> void:
	call_deferred("_main")

func _main() -> void:
	await _desktop()
	await _launch_context_table()
	await _web_ready_by_event()
	await _web_ready_immediately()
	await _web_init_timeouts()
	await _web_calls()
	await _web_events()
	await _web_auth_changed()
	await _web_lobby_and_ice()
	await _web_lobby_node()
	await _web_without_autoload()
	await _web_autoload_wins()
	await _web_own_service_added_later()
	await _web_own_service_during_list()
	await _web_first_call_while_paused()
	await _web_sign_in_without_page()
	await _web_prompt_sign_in_falls_back()
	GamesScript.bridge_script = null
	SharedService.fake = null
	if failures == 0:
		print("blazium service ok")
	else:
		print("blazium service failures: %d" % failures)
	quit(1 if failures > 0 else 0)

func _service(fake = null, args := PackedStringArray()) -> TestService:
	var svc := TestService.new()
	svc.fake = fake
	svc.args = args
	svc.init_timeout = 3.0
	return svc

func _watch(svc: Node) -> Dictionary:
	var seen := {"initialized": [], "auth": [], "overlay": [], "lost": 0, "gained": 0, "wallet": 0, "intent": [], "mute": [], "invalid": 0, "merged": []}
	svc.initialized.connect(func(ok: bool, init: Dictionary): seen["initialized"].append([ok, init]))
	svc.auth_changed.connect(func(info: Dictionary): seen["auth"].append(info))
	svc.overlay_toggled.connect(func(open: bool): seen["overlay"].append(open))
	svc.focus_lost.connect(func(): seen["lost"] += 1)
	svc.focus_gained.connect(func(): seen["gained"] += 1)
	svc.wallet_synced.connect(func(): seen["wallet"] += 1)
	svc.launch_intent_received.connect(func(t: String, p: Dictionary): seen["intent"].append([t, p]))
	svc.audio_host_muted.connect(func(m: bool): seen["mute"].append(m))
	svc.lobby_credentials_invalidated.connect(func(): seen["invalid"] += 1)
	svc.guest_merged.connect(func(s: String): seen["merged"].append(s))
	return seen

const INIT := {
	"host_surface": "blazium_web",
	"player": {"signed_in": false, "locale": "en", "timezone": "UTC"},
	"game": {"uid": "11111111-1111-4111-8111-111111111111", "build_designation": "full", "is_demo": false},
	"launch_context": {"type": "join_lobby", "params": {"lobby_id": "L1"}},
	"capabilities": {"sapi": true, "ice": true, "lobby": true},
	"lobby": {"enabled": true, "ice_enabled": true},
	"server_time_ms": 1700000000000,
}

# ---- Desktop: no bridge, nothing changes -------------------------------------------------------------

func _desktop() -> void:
	var svc := _service()
	var seen := _watch(svc)
	root.add_child(svc)
	_check(not svc.is_web_bridged(), "desktop: not bridged")
	_check(svc.launch_context == {"type": "none", "params": {}}, "desktop: launch context defaults to none")
	await process_frame
	_check(seen["initialized"].size() == 1 and seen["initialized"][0] == [false, {}], "desktop: initialized(false, {}) fires once: %s" % [seen["initialized"]])
	_check(svc.is_initialized(), "desktop: is_initialized")
	_check(not svc.is_processing(), "desktop: no per-frame work")
	var res: Dictionary = await svc.call_service("daily.status", {})
	_check(res.get("ok", true) == false, "desktop: call_service is not ok")
	_check(res["error"]["code"] == "NO_HOST", "desktop: call_service is NO_HOST")
	_check(res["error"].keys().size() == 4 and res["error"].has("retryable") and res["error"].has("details") and res["error"].has("message"), "desktop: error has the four fields")
	await svc.game_ready()
	await svc.gameplay_start("run")
	await svc.gameplay_stop()
	var now := svc.server_now()
	_check(absf(now - Time.get_unix_time_from_system()) < 5.0, "desktop: server_now is the local clock")
	var token: Dictionary = await svc.lobby_token()
	_check(token.get("ok", true) == false and token["error"]["code"] == "NO_HOST", "desktop: lobby_token without BlaziumGames is NO_HOST: %s" % [token])
	_check((await svc.ice_servers("s1")) == [], "desktop: ice_servers without BlaziumGames is []")
	# Focus from engine notifications, once per change.
	svc._notification(Node.NOTIFICATION_APPLICATION_FOCUS_OUT)
	svc._notification(Node.NOTIFICATION_APPLICATION_FOCUS_OUT)
	svc._notification(Node.NOTIFICATION_APPLICATION_FOCUS_IN)
	_check(seen["lost"] == 1 and seen["gained"] == 1, "desktop: focus signals from notifications: %s" % [seen])
	_check(svc.ice_available, "desktop: ice is available")
	svc.free()

func _launch_context_table() -> void:
	var cases := [
		[[], "none", {}],
		[["--verbose"], "none", {}],
		[["--blazium-context=daily"], "daily", {}],
		[["--blazium-context=continue"], "continue", {}],
		[["--blazium-context=join_lobby:ABC123"], "join_lobby", {"param": "ABC123", "id": "ABC123", "lobby_id": "ABC123"}],
		[["--blazium-context=custom_level:lvl-9"], "custom_level", {"param": "lvl-9", "id": "lvl-9", "level_id": "lvl-9"}],
		[["--blazium-context=open_popup:promo"], "open_popup", {"param": "promo", "name": "promo", "popup": "promo"}],
		[["--blazium-context=JOIN-LOBBY:x"], "join_lobby", {"param": "x", "id": "x", "lobby_id": "x"}],
		[["--blazium-context=daily:with:colons"], "daily", {"param": "with:colons"}],
		[["--blazium-context={\"type\":\"join_lobby\",\"params\":{\"lobby_id\":\"Z\",\"n\":2}}"], "join_lobby", {"lobby_id": "Z", "n": 2.0}],
		[["--blazium-context={\"type\":\"daily\"}"], "daily", {}],
		[["--blazium-context={\"type\":\"nope\"}"], "none", {}],
		[["--blazium-context={not json"], "none", {}],
		[["--blazium-context=["], "none", {}],
		[["--blazium-context="], "none", {}],
		[["--blazium-context=unknown"], "none", {}],
		[["--blazium-context=unknown:thing"], "none", {}],
		[["--blazium-context=none"], "none", {}],
		[["blazium://join_lobby/ROOM7"], "join_lobby", {"param": "ROOM7", "id": "ROOM7", "lobby_id": "ROOM7"}],
		[["blazium://daily"], "daily", {}],
		[["BLAZIUM://daily/"], "daily", {}],
		[["blazium://custom_level/a%20b?mode=hard&x=1"], "custom_level", {"param": "a b", "id": "a b", "level_id": "a b", "mode": "hard", "x": "1"}],
		[["blazium://open_popup?name=sale"], "open_popup", {"name": "sale", "popup": "sale"}],
		[["blazium://"], "none", {}],
		[["blazium://wat/1"], "none", {}],
		[["\"blazium://daily\""], "daily", {}],
		[["--blazium-context=blazium://join_lobby/Q"], "join_lobby", {"param": "Q", "id": "Q", "lobby_id": "Q"}],
		# The flag wins over a URL, and a bad flag does not hide a good URL.
		[["blazium://daily", "--blazium-context=continue"], "continue", {}],
		[["--blazium-context=bad", "blazium://daily"], "daily", {}],
		[["--blazium-context={\"type\":\"nope\"}", "blazium://continue"], "continue", {}],
	]
	for c in cases:
		var got: Dictionary = ServiceScript.parse_launch_context(PackedStringArray(c[0]))
		_check(got.get("type", "") == c[1] and got.get("params", null) == c[2], "launch context %s -> %s" % [c[0], got])
		_check(got.keys().size() == 2 and got.has("type") and got.has("params"), "launch context shape for %s" % [c[0]])
	# The node reads both the engine args and the user args after `--`.
	var svc := _service(null, PackedStringArray(["--blazium-context=daily"]))
	root.add_child(svc)
	_check(svc.launch_context["type"] == "daily", "node applies parsed launch context")
	svc.free()
	var from_os := TestService.new()
	_check(from_os._launch_args() is PackedStringArray, "default launch args are a PackedStringArray")
	from_os.free()
	await process_frame

# ---- Web: init ----------------------------------------------------------------------------------------

func _web_ready_by_event() -> void:
	var fake := FakeBridge.new()
	var svc := _service(fake)
	var seen := _watch(svc)
	root.add_child(svc)
	_check(not svc.is_web_bridged(), "web: not bridged before init")
	_check(fake.sdk.event_cb != null, "web: event listener is registered with the SDK")
	_check(svc._event_cb != null, "web: the event callback is retained in a member")
	_check(fake.callbacks_created == 1, "web: one callback so far")
	# A call made before init waits for it.
	var out: Array = []
	(func(): out.append(await svc.call_service("time.now"))).call()
	_check(fake.sdk.calls.is_empty(), "web: a call waits for init")
	fake.sdk.emit_event("ready", {"init": INIT})
	_check(svc.is_web_bridged(), "web: bridged after ready")
	_check(seen["initialized"].size() == 1 and seen["initialized"][0][0] == true, "web: initialized(true, init)")
	_check(seen["initialized"][0][1]["host_surface"] == "blazium_web", "web: init is passed through")
	_check(svc.launch_context == {"type": "join_lobby", "params": {"lobby_id": "L1"}}, "web: launch context from init")
	_check(svc.ice_available, "web: ice_available from capabilities and lobby")
	_check(svc.init_data["game"]["uid"] == INIT["game"]["uid"], "web: init_data is kept")
	_check(fake.sdk.calls.size() == 1 and fake.sdk.calls[0][0] == "time.now", "web: the waiting call went out after init")
	# A second ready is ignored.
	fake.sdk.emit_event("ready", {"init": INIT})
	_check(seen["initialized"].size() == 1, "web: initialized fires once")
	fake.sdk.parked[0].call(['{"ok":true,"data":{"server_now_ms":5}}'])
	await process_frame
	_check(out.size() == 1 and out[0] == {"ok": true, "data": {"server_now_ms": 5.0}}, "web: the waiting call returned: %s" % [out])
	svc.free()

func _web_ready_immediately() -> void:
	var fake := FakeBridge.new()
	fake.sdk.init_json = JSON.stringify(INIT)
	var svc := _service(fake)
	var seen := _watch(svc)
	root.add_child(svc)
	_check(svc.is_web_bridged(), "web: init already present is applied at once")
	_check(seen["initialized"].size() == 1 and seen["initialized"][0][0] == true, "web: initialized(true) at once")
	# Discord and Telegram never get ICE, whatever the capabilities say.
	var tg := FakeBridge.new()
	var init2 := INIT.duplicate(true)
	init2["host_surface"] = "telegram"
	tg.sdk.init_json = JSON.stringify(init2)
	var svc2 := _service(tg)
	root.add_child(svc2)
	_check(not svc2.ice_available, "web: no ICE on telegram")
	# A launch context of an unknown type is none.
	var bad := FakeBridge.new()
	var init3 := INIT.duplicate(true)
	init3["launch_context"] = {"type": "bogus", "params": {"a": 1}}
	bad.sdk.init_json = JSON.stringify(init3)
	var svc3 := _service(bad)
	root.add_child(svc3)
	_check(svc3.launch_context == {"type": "none", "params": {}}, "web: unknown launch type is none")
	svc.free()
	svc2.free()
	svc3.free()

func _web_init_timeouts() -> void:
	# No window.Blazium at all.
	var none := FakeBridge.new()
	none.present = false
	var svc := _service(none)
	var seen := _watch(svc)
	root.add_child(svc)
	_check(svc.is_processing(), "timeout: polls for the SDK")
	svc._process(1.0)
	svc._process(1.0)
	_check(seen["initialized"].is_empty(), "timeout: nothing before the timeout")
	var out: Array = []
	(func(): out.append(await svc.call_service("hub.status"))).call()
	svc._process(1.5)
	_check(seen["initialized"].size() == 1 and seen["initialized"][0] == [false, {}], "timeout: initialized(false, {}) after the timeout: %s" % [seen["initialized"]])
	_check(out.size() == 1 and out[0]["error"]["code"] == "NO_HOST", "timeout: a waiting call is released with NO_HOST: %s" % [out])
	_check(not svc.is_web_bridged(), "timeout: not bridged")
	_check(not svc.ice_available, "timeout: no ice on the web without the SDK")
	svc._process(1.0)
	_check(seen["initialized"].size() == 1, "timeout: fires once")
	# The SDK shows up late but inside the timeout.
	var late := FakeBridge.new()
	late.present = false
	var svc2 := _service(late)
	var seen2 := _watch(svc2)
	root.add_child(svc2)
	svc2._process(1.0)
	late.present = true
	svc2._process(0.1)
	late.sdk.emit_event("ready", {"init": INIT})
	_check(seen2["initialized"].size() == 1 and seen2["initialized"][0][0] == true, "timeout: an SDK that appears in time is used")
	# The SDK is there but never sends init.
	var silent := FakeBridge.new()
	var svc3 := _service(silent)
	var seen3 := _watch(svc3)
	root.add_child(svc3)
	svc3._process(2.9)
	_check(seen3["initialized"].is_empty(), "timeout: still waiting at 2.9 s")
	svc3._process(0.2)
	_check(seen3["initialized"] == [[false, {}]], "timeout: silent SDK gives initialized(false, {})")
	# Late init after the timeout is ignored: everything stays a no-op.
	silent.sdk.emit_event("ready", {"init": INIT})
	_check(not svc3.is_web_bridged() and seen3["initialized"].size() == 1, "timeout: a late ready does not switch the bridge on")
	var res: Dictionary = await svc3.call_service("hub.status")
	_check(res["error"]["code"] == "NO_HOST" and silent.sdk.calls.is_empty(), "timeout: calls are no-ops after the timeout")
	svc.free()
	svc2.free()
	svc3.free()

# ---- Web: call_service ---------------------------------------------------------------------------------

func _web_calls() -> void:
	var fake := FakeBridge.new()
	fake.sdk.init_json = JSON.stringify(INIT)
	var svc := _service(fake)
	root.add_child(svc)
	fake.sdk.replies["daily.status"] = '{"ok":true,"data":{"claimed":false,"streak":3}}'
	fake.sdk.replies["hub.bootstrap"] = '{"ok":true}'
	fake.sdk.replies["economy.spend"] = '{"ok":false,"error":{"code":"RATE_LIMITED","message":"slow down","retryable":true,"details":{"retry_after":2}}}'
	fake.sdk.replies["quests.list"] = '{"ok":false,"error":{"code":"AUTH_REQUIRED"}}'
	fake.sdk.replies["bad.json"] = 'not json'
	fake.sdk.replies["bad.shape"] = '[1,2]'
	fake.sdk.replies["bad.error"] = '{"ok":false,"error":"flat"}'
	var res: Dictionary = await svc.call_service("daily.status", {"x": 1})
	_check(res == {"ok": true, "data": {"claimed": false, "streak": 3.0}}, "call: success maps to {ok, data}: %s" % [res])
	_check(fake.sdk.calls[0][0] == "daily.status" and JSON.parse_string(fake.sdk.calls[0][1]) == {"x": 1.0}, "call: method and params JSON reach the SDK")
	res = await svc.call_service("hub.bootstrap")
	_check(res.get("ok", false) == true and res.has("data") and res["data"] == null, "call: ok without data has data null: %s" % [res])
	_check(fake.sdk.calls[1][1] == "{}", "call: default params are {}")
	res = await svc.call_service("economy.spend")
	_check(res == {"ok": false, "error": {"code": "RATE_LIMITED", "message": "slow down", "retryable": true, "details": {"retry_after": 2.0}}}, "call: error maps with all four fields: %s" % [res])
	res = await svc.call_service("quests.list")
	_check(res == {"ok": false, "error": {"code": "AUTH_REQUIRED", "message": "", "retryable": false, "details": null}}, "call: missing error fields get defaults: %s" % [res])
	res = await svc.call_service("bad.json")
	_check(res["ok"] == false and res["error"]["code"] == "SERVER_ERROR", "call: a result that is not JSON is SERVER_ERROR")
	res = await svc.call_service("bad.shape")
	_check(res["ok"] == false and res["error"]["code"] == "SERVER_ERROR", "call: a result of the wrong shape is SERVER_ERROR")
	res = await svc.call_service("bad.error")
	_check(res["ok"] == false and res["error"]["message"] == "flat", "call: a plain-string error is kept as the message")
	_check(svc._callbacks.is_empty() and svc._pending.is_empty(), "call: nothing is left behind after calls")
	# Callback retention: a parked call keeps its callback referenced until it answers.
	fake.sdk.hold = true
	var out: Array = []
	(func(): out.append(await svc.call_service("daily.claim"))).call()
	_check(svc._callbacks.size() == 1, "call: callback is retained while the call is open")
	fake.sdk.parked[0].call(['{"ok":true,"data":1}'])
	await process_frame
	_check(out == [{"ok": true, "data": 1.0}] and svc._callbacks.is_empty(), "call: callback is released when it answers: %s" % [out])
	# A second answer to the same call is ignored.
	fake.sdk.parked[0].call(['{"ok":true,"data":2}'])
	_check(svc._pending.is_empty(), "call: a second answer is ignored")
	# No answer: TIMEOUT.
	svc.call_timeout = 0.1
	fake.sdk.parked.clear()
	var late: Array = []
	(func(): late.append(await svc.call_service("daily.claim"))).call()
	var waited := 0
	while late.is_empty() and waited < 120:
		await process_frame
		waited += 1
	_check(late.size() == 1 and late[0]["error"]["code"] == "TIMEOUT" and late[0]["error"]["retryable"] == true, "call: no answer gives TIMEOUT: %s" % [late])
	_check(svc._callbacks.is_empty() and svc._pending.is_empty(), "call: nothing is left behind after a timeout")
	# Lifecycle helpers use the lifecycle methods.
	fake.sdk.hold = false
	fake.sdk.calls.clear()
	fake.sdk.replies["lifecycle.ready"] = '{"ok":true}'
	fake.sdk.replies["lifecycle.gameplayStart"] = '{"ok":true}'
	fake.sdk.replies["lifecycle.gameplayStop"] = '{"ok":true}'
	await svc.game_ready()
	await svc.gameplay_start("run")
	await svc.gameplay_stop()
	var names: Array = []
	for c in fake.sdk.calls:
		names.append(c[0])
	_check(names == ["lifecycle.ready", "lifecycle.gameplayStart", "lifecycle.gameplayStop"], "call: lifecycle methods: %s" % [names])
	_check(JSON.parse_string(fake.sdk.calls[1][1]) == {"mode": "run"}, "call: gameplay_start passes the mode")
	_check(absf(svc.server_now() - 1700000123.456) < 0.001, "call: server_now comes from the SDK in seconds")
	svc.free()

# ---- Web: events ----------------------------------------------------------------------------------------

func _web_events() -> void:
	var fake := FakeBridge.new()
	fake.sdk.init_json = JSON.stringify(INIT)
	var svc := _service(fake)
	var seen := _watch(svc)
	root.add_child(svc)
	fake.sdk.emit_event("overlay.changed", {"open": true})
	fake.sdk.emit_event("overlay.changed", {"open": false})
	_check(seen["overlay"] == [true, false], "event: overlay.changed")
	fake.sdk.emit_event("focus.lost", {})
	fake.sdk.emit_event("focus.lost", {})
	fake.sdk.emit_event("focus.gained", {})
	_check(seen["lost"] == 1 and seen["gained"] == 1, "event: focus.lost and focus.gained once per change")
	fake.sdk.emit_event("lifecycle.hidden", {})
	fake.sdk.emit_event("lifecycle.visible", {})
	_check(seen["lost"] == 2 and seen["gained"] == 2, "event: lifecycle.hidden/visible follow the same state")
	svc._notification(Node.NOTIFICATION_APPLICATION_FOCUS_OUT)
	_check(seen["lost"] == 2, "event: engine focus is ignored while the SDK is bridged")
	fake.sdk.emit_event("wallet.updated", {})
	_check(seen["wallet"] == 1, "event: wallet.updated")
	fake.sdk.emit_event("launch.intent", {"type": "daily", "params": {"a": "b"}})
	fake.sdk.emit_event("launch.intent", {"type": "custom_level"})
	_check(seen["intent"] == [["daily", {"a": "b"}], ["custom_level", {}]], "event: launch.intent: %s" % [seen["intent"]])
	# The host sends open_popup {name} and join_lobby {id}; the alias keys are added.
	seen["intent"].clear()
	fake.sdk.emit_event("launch.intent", {"type": "open_popup", "params": {"name": "daily"}})
	fake.sdk.emit_event("launch.intent", {"type": "join_lobby", "params": {"id": "R1"}})
	_check(seen["intent"] == [["open_popup", {"name": "daily", "popup": "daily"}], ["join_lobby", {"id": "R1", "lobby_id": "R1"}]], "event: launch.intent aliases: %s" % [seen["intent"]])
	fake.sdk.emit_event("audio.host_mute", {"muted": true})
	fake.sdk.emit_event("audio.host_mute", {"muted": false})
	_check(seen["mute"] == [true, false], "event: audio.host_mute")
	fake.sdk.emit_event("lobby.credentials_invalidated", {})
	_check(seen["invalid"] == 1, "event: lobby.credentials_invalidated")
	# Unknown and malformed events are ignored.
	fake.sdk.emit_event("net.offline", {})
	fake.sdk.emit_event("something.new", {"a": 1})
	svc._on_js_event(["overlay.changed", "not json"])
	svc._on_js_event([])
	_check(seen["overlay"] == [true, false, false], "event: bad data is an empty dictionary")
	svc.free()

func _web_auth_changed() -> void:
	var fake := FakeBridge.new()
	fake.sdk.init_json = JSON.stringify(INIT)
	var svc := _service(fake)
	var seen := _watch(svc)
	root.add_child(svc)
	var games := GamesScript.new()
	root.add_child(games)
	var lobby := LobbyScript.new()
	root.add_child(lobby)
	var ice := IceScript.new()
	root.add_child(ice)
	games._scoped_tokens["sapi"] = {"reply": {"ok": true}, "until": Time.get_ticks_msec() + 60000}
	lobby._ticket = "ticket-placeholder"
	lobby._lobby_id = "L1"
	ice.ice_servers = [{"urls": ["stun:old"]}]
	ice.ice_session_id = "old-session"
	games._guest_sapi_token = "guest-token-placeholder"
	games._guest_sapi_until = Time.get_ticks_msec() + 60000
	var epoch := GamesScript.session_epoch
	var scoped_gen: int = games._scoped_gen
	var order: Array = []
	svc.auth_changed.connect(func(_info): order.append(["auth", GamesScript.session_epoch]))
	fake.sdk.emit_event("auth.changed", {"signed_in": true, "user_id": "user-1", "merged_guest": {"status": "done", "guest_id": "g1"}})
	_check(GamesScript.session_epoch == epoch + 1, "auth: session_epoch moved")
	_check(games._scoped_tokens.is_empty() and games._scoped_gen == scoped_gen + 1, "auth: scoped tokens are dropped")
	_check(games._guest_sapi_token == "", "auth: the held guest token is dropped")
	_check(order == [["auth", epoch + 1]], "auth: state is cleared before auth_changed fires: %s" % [order])
	_check(seen["auth"] == [{"signed_in": true, "user_id": "user-1", "merged_guest": {"status": "done", "guest_id": "g1"}}], "auth: auth_changed carries the info: %s" % [seen["auth"]])
	_check(seen["merged"] == ["done"], "auth: guest_merged from merged_guest")
	_check(svc.init_data["player"]["signed_in"] == true and svc.init_data["player"]["uid"] == "user-1", "auth: init_data player follows")
	_check(lobby._ticket == "" and lobby._lobby_id == "" and ice.ice_servers.is_empty() and ice.ice_session_id == "", "auth: lobby and ice nodes forgot their session")
	_check(ice._epoch == GamesScript.session_epoch, "auth: ice nodes follow the new epoch")
	lobby._ticket = "ticket-placeholder"
	ice.ice_session_id = "old-session"
	fake.sdk.emit_event("auth.changed", {"signed_in": false})
	_check(GamesScript.session_epoch == epoch + 2 and seen["merged"].size() == 1, "auth: sign-out bumps again and merges nothing")
	games.free()
	# With no BlaziumGames node the epoch and groups are still handled.
	var before := GamesScript.session_epoch
	fake.sdk.emit_event("auth.changed", {"signed_in": true})
	_check(GamesScript.session_epoch == before + 1, "auth: epoch moves without a BlaziumGames node")
	_check(lobby._ticket == "" and ice.ice_session_id == "", "auth: lobby and ice forget without a BlaziumGames node")
	lobby.free()
	ice.free()
	svc.free()
	await process_frame

# ---- Web: lobby token and ICE ------------------------------------------------------------------------------

func _web_lobby_and_ice() -> void:
	var fake := FakeBridge.new()
	fake.sdk.init_json = JSON.stringify(INIT)
	var svc := _service(fake)
	root.add_child(svc)
	fake.sdk.replies["lobby.token"] = '{"ok":true,"data":{"token":"lobby-placeholder","expires_in":300,"guest":false}}'
	var res: Dictionary = await svc.lobby_token()
	_check(res == {"ok": true, "token": "lobby-placeholder", "expires_in": 300, "guest": false, "audience": "lobby"}, "lobby_token: web success: %s" % [res])
	fake.sdk.replies["lobby.token"] = '{"ok":false,"error":{"code":"AUTH_REQUIRED","message":"sign in","retryable":false}}'
	res = await svc.lobby_token()
	_check(res["ok"] == false and res["error"]["code"] == "AUTH_REQUIRED", "lobby_token: a guest gets AUTH_REQUIRED: %s" % [res])
	fake.sdk.replies["lobby.token"] = '{"ok":true,"data":{}}'
	res = await svc.lobby_token()
	_check(res["ok"] == false and res["error"]["code"] == "SERVER_ERROR", "lobby_token: a reply without a token is SERVER_ERROR")
	fake.sdk.replies["lobby.iceServers"] = '{"ok":true,"data":{"ice_servers":[{"urls":["stun:x"]}]}}'
	var servers: Array = await svc.ice_servers("sess-1")
	_check(servers == [{"urls": ["stun:x"]}], "ice_servers: dictionary reply: %s" % [servers])
	_check(JSON.parse_string(fake.sdk.calls[fake.sdk.calls.size() - 1][1]) == {"session_id": "sess-1"}, "ice_servers: session id is sent")
	fake.sdk.replies["lobby.iceServers"] = '{"ok":true,"data":[{"urls":["turn:y"]}]}'
	servers = await svc.ice_servers("sess-1")
	_check(servers == [{"urls": ["turn:y"]}], "ice_servers: array reply")
	fake.sdk.replies["lobby.iceServers"] = '{"ok":false,"error":{"code":"FEATURE_OFF"}}'
	_check((await svc.ice_servers("sess-1")) == [], "ice_servers: an error gives []")
	svc.ice_available = false
	var calls_before: int = fake.sdk.calls.size()
	_check((await svc.ice_servers("sess-1")) == [] and fake.sdk.calls.size() == calls_before, "ice_servers: no call when ICE is not available")
	svc.free()
	# Desktop mapping of a token refusal.
	var mapped: Dictionary = ServiceScript.desktop_token_error({"ok": false, "code": "not_logged_on", "error": "sign in"})
	_check(mapped["error"]["code"] == "AUTH_REQUIRED" and mapped["error"]["message"] == "sign in", "desktop: not_logged_on maps to AUTH_REQUIRED")
	mapped = ServiceScript.desktop_token_error({"ok": false, "code": "service_unavailable", "error": "down"})
	_check(mapped["error"]["code"] == "NETWORK" and mapped["error"]["retryable"] == true, "desktop: service_unavailable maps to NETWORK")
	mapped = ServiceScript.desktop_token_error({"ok": false, "code": "http_409", "error": "Lobbies are off for this game"})
	_check(mapped["error"]["code"] == "FEATURE_OFF" and mapped["error"]["retryable"] == false, "desktop: a feature that is off maps to FEATURE_OFF")
	# Desktop: the BlaziumGames node supplies the lobby token (a signed-out game gets AUTH_REQUIRED).
	var dsvc := _service()
	root.add_child(dsvc)
	var games := GamesScript.new()
	root.add_child(games)
	var dres: Dictionary = await dsvc.lobby_token()
	_check(dres["ok"] == false and dres["error"]["code"] == "AUTH_REQUIRED", "desktop: lobby_token delegates to request_scoped_token: %s" % [dres])
	games.free()
	dsvc.free()

# ---- Web: the lobby node and the page's lobby socket --------------------------------------------------------

func _web_lobby_node() -> void:
	var fake := FakeBridge.new()
	fake.sdk.init_json = JSON.stringify(INIT)
	var svc := _service(fake)
	svc.name = "BlaziumBridge"
	root.add_child(svc)
	var lobby := WebLobby.new()
	root.add_child(lobby)
	var seen: Array = []
	lobby.lobby_created.connect(func(id): seen.append(["created", id]))
	lobby.lobby_joined.connect(func(id): seen.append(["joined", id]))
	lobby.seated.connect(func(peers): seen.append(["seated", peers]))
	lobby.lobby_loading.connect(func(): seen.append(["loading"]))
	lobby.lobby_failed.connect(func(m): seen.append(["failed", m]))
	lobby.lobby_event.connect(func(ev, p): seen.append(["event", ev, p]))
	lobby.lobby_state_changed.connect(func(s): seen.append(["state", s]))
	lobby.peer_joined.connect(func(id): seen.append(["peer_joined", id]))
	lobby.chat_received.connect(func(sender, text, _meta): seen.append(["chat", sender, text]))
	lobby.action_replied.connect(func(a, res): seen.append(["replied", a, res]))
	lobby.action_refused.connect(func(a, code, m): seen.append(["refused", a, code, m]))
	lobby.lobby_data_received.connect(func(d): seen.append(["data", d]))
	lobby.lobby_left.connect(func(): seen.append(["left"]))
	var said := func(message: Dictionary) -> void: fake.sdk.emit_event("lobby.message", message)

	# A player who is not signed in. The answer comes after the call, so that a game can await it.
	fake.sdk.replies["lobby.create"] = '{"ok":false,"error":{"code":"AUTH_REQUIRED","message":"sign in to use lobbies"}}'
	lobby.create_lobby("", "")
	_check(seen.is_empty(), "web lobby: nothing is emitted inside the call")
	await process_frame
	_check(seen == [["failed", "sign in to use lobbies"]], "web lobby: a refusal: %s" % [seen])
	seen.clear()

	# Create: the server's messages pass by first, and the game hears of the lobby once.
	fake.sdk.replies.erase("lobby.create")
	lobby.create_lobby("", "", {"name": "Room", "max_players": 4})
	await process_frame
	var asked: Array = fake.sdk.calls[fake.sdk.calls.size() - 1]
	_check(asked[0] == "lobby.create" and JSON.parse_string(asked[1]) == {"name": "Room", "max_players": 4.0}, "web lobby: create asks the page: %s" % [asked])
	said.call({"id": "1", "ok": true, "payload": {"op": "authorized", "user_id": "me"}})
	said.call({"id": "2", "ok": true, "payload": {"state": "lobby_loading"}})
	said.call({"id": "2", "ok": true, "payload": {"lobby_id": "L1", "peers": ["me"]}})
	said.call({"id": "n1", "op": "lobby_created", "payload": {"lobby_id": "L1"}})
	_check(seen == [["loading"]] and lobby.my_peer_id() == "me" and lobby.is_open(), "web lobby: only the loading notice before the answer: %s" % [seen])
	fake.sdk.parked.pop_back().call(['{"ok":true,"data":{"lobby_id":"L1","peers":["me"]}}'])
	said.call({"id": "n2", "op": "lobby_created", "payload": {"lobby_id": "L1"}})
	_check(seen == [["loading"], ["created", "L1"], ["seated", ["me"]]] and lobby.current_lobby_id() == "L1", "web lobby: created once: %s" % [seen])
	seen.clear()

	# What the script and the other players send.
	said.call({"id": "n3", "op": "peer_joined", "payload": {"peer_id": "other"}})
	said.call({"id": "n4", "op": "state_changed", "payload": {"state": "in_game"}})
	said.call({"id": "n5", "op": "race_start", "payload": {"seed": "7"}})
	said.call({"id": "chat_notif_6", "ok": true, "payload": {"sender": "other", "message": "gl"}})
	_check(seen == [["peer_joined", "other"], ["state", "in_game"], ["event", "race_start", {"seed": "7"}], ["chat", "other", "gl"]], "web lobby: notices: %s" % [seen])
	seen.clear()

	# Replies go to the request that asked. Another request on the page is not this node's.
	fake.sdk.replies["lobby.send"] = '{"ok":true,"data":{"request_id":"7","lobby":"L1"}}'
	lobby.send_action("move", {})
	said.call({"id": "7", "ok": true, "payload": {"place": "a"}})
	lobby.send_action("move", {})
	said.call({"id": "7", "ok": false, "err": {"code": "BUSY", "msg": "busy"}})
	fake.sdk.replies["lobby.data"] = '{"ok":true,"data":{"request_id":"8","lobby":"L1"}}'
	lobby.get_lobby_data()
	_check(seen.size() == 2, "web lobby: the page's receipt is not the data: %s" % [seen])
	said.call({"id": "8", "ok": true, "payload": {"public_data": {}}})
	fake.sdk.replies["lobby.chat"] = '{"ok":true,"data":{"request_id":"9","lobby":"L1"}}'
	lobby.send_chat("hi")
	said.call({"id": "9", "ok": false, "err": {"code": "CHAT_REJECTED", "msg": "no"}})
	said.call({"id": "99", "ok": false, "err": {"code": "BUSY", "msg": "not ours"}})
	_check(seen == [["replied", "move", {"place": "a"}], ["refused", "move", "BUSY", "busy"], ["data", {"public_data": {}}], ["failed", "no"]], "web lobby: replies: %s" % [seen])
	seen.clear()

	# The page keeps one seat, as the lobby server does: a second lobby is refused until the page left the first.
	var seat := {"taken": true}
	fake.sdk.on_call = func(method: String) -> void:
		if method == "lobby.forget":
			seat["taken"] = false
		elif method == "lobby.join":
			fake.sdk.replies[method] = '{"ok":false,"error":{"code":"ALREADY_IN_LOBBY","message":"already in a lobby"}}' if seat["taken"] else '{"ok":true,"data":{"lobby_id":"L2","peers":["a","me"]}}'
			seat["taken"] = true
	fake.sdk.replies["lobby.forget"] = '{"ok":true,"data":{}}'
	lobby.join_lobby("", "L2")
	await process_frame
	_check(seen == [["failed", "already in a lobby"]] and lobby.current_lobby_id() == "L1", "web lobby: a second lobby is refused: %s" % [seen])
	seen.clear()
	# Leaving, then a join with a password.
	lobby.leave_lobby()
	_check(seen == [["left"]] and lobby.current_lobby_id() == "" and not lobby.is_open(), "web lobby: leaving forgets the lobby: %s" % [seen])
	seen.clear()
	lobby.join_lobby("", "L2", {"password": "pw"})
	await process_frame
	asked = fake.sdk.calls[fake.sdk.calls.size() - 1]
	_check(asked[0] == "lobby.join" and JSON.parse_string(asked[1]) == {"lobby_id": "L2", "password": "pw"}, "web lobby: join asks the page: %s" % [asked])
	_check(seen == [["joined", "L2"], ["seated", ["a", "me"]]] and lobby.current_lobby_id() == "L2", "web lobby: joined: %s" % [seen])
	seen.clear()

	# The connection ends by itself.
	fake.sdk.emit_event("lobby.closed", {})
	fake.sdk.emit_event("lobby.closed", {})
	_check(seen == [["failed", "Connection lost"]] and lobby.current_lobby_id() == "", "web lobby: a lost connection is said once: %s" % [seen])
	seen.clear()

	# Leaving while a join waits, and in the same frame as the call.
	fake.sdk.on_call = Callable()
	fake.sdk.replies.erase("lobby.join")
	lobby.join_lobby("", "L4")
	await process_frame
	var waiting = fake.sdk.parked.pop_back()
	lobby.leave_lobby()
	waiting.call(['{"ok":true,"data":{"lobby_id":"L4","peers":[]}}'])
	var asked_before: int = fake.sdk.calls.size()
	lobby.join_lobby("", "L5")
	lobby.leave_lobby()
	await process_frame
	_check(fake.sdk.calls.size() == asked_before + 1 and fake.sdk.calls[asked_before][0] == "lobby.forget", "web lobby: a call that was left in the same frame never starts")
	_check(seen == [["left"], ["left"]] and lobby.current_lobby_id() == "", "web lobby: left stays the last word: %s" % [seen])
	seen.clear()

	# Leaving while a chat message is on its way.
	fake.sdk.replies.erase("lobby.chat")
	lobby.send_chat("bye")
	waiting = fake.sdk.parked.pop_back()
	lobby.leave_lobby()
	waiting.call(['{"ok":false,"error":{"code":"NETWORK"}}'])
	_check(seen == [["left"]], "web lobby: a call that was left says nothing: %s" % [seen])
	seen.clear()

	# A seat that comes after the page gave up.
	said.call({"id": "n8", "op": "seated", "payload": {"lobby_id": "L6", "peers": ["me"]}})
	_check(seen == [["joined", "L6"], ["seated", ["me"]]] and lobby.current_lobby_id() == "L6", "web lobby: a late seat names its lobby: %s" % [seen])
	lobby.leave_lobby()
	seen.clear()

	# Another player signs in while calls wait. Nothing of the first one reaches the game.
	for method in ["lobby.send", "lobby.chat", "lobby.data"]:
		fake.sdk.replies.erase(method)
	lobby.send_action("move", {})
	lobby.send_chat("hi")
	lobby.get_lobby_data()
	lobby.join_lobby("", "L3")
	await process_frame
	fake.sdk.emit_event("auth.changed", {"signed_in": true, "user_id": "user-2"})
	said.call({"id": "n9", "op": "race_start", "payload": {}})
	fake.sdk.parked.pop_back().call(['{"ok":true,"data":{"lobby_id":"L3","peers":[]}}'])
	for i in 3:
		fake.sdk.parked.pop_back().call(['{"ok":false,"error":{"code":"NETWORK"}}'])
	_check(seen.is_empty() and lobby.current_lobby_id() == "", "web lobby: a new player starts without a lobby: %s" % [seen])
	lobby.free()
	svc.free()
	await process_frame

# ---- Web: the bridge that the addon makes itself ---------------------------------------------------------------

func _shared_fake() -> FakeBridge:
	var fake := FakeBridge.new()
	fake.sdk.init_json = JSON.stringify(INIT)
	fake.sdk.replies["lobby.create"] = '{"ok":true,"data":{"lobby_id":"L1","peers":["me"]}}'
	fake.sdk.replies["lobby.join"] = '{"ok":true,"data":{"lobby_id":"L1","peers":["me"]}}'
	fake.sdk.replies["lobby.forget"] = '{"ok":true,"data":{}}'
	SharedService.fake = fake
	SharedService.made = 0
	GamesScript.bridge_script = SharedService
	return fake

func _heard(lobby: Node) -> Array:
	var seen: Array = []
	lobby.lobby_created.connect(func(id): seen.append(["created", id]))
	lobby.lobby_joined.connect(func(id): seen.append(["joined", id]))
	lobby.lobby_failed.connect(func(m): seen.append(["failed", m]))
	lobby.chat_received.connect(func(_sender, text, _meta): seen.append(["chat", text]))
	return seen

func _methods(fake: FakeBridge) -> Array:
	return fake.sdk.calls.map(func(c): return c[0])

func _frames(count: int) -> void:
	for i in count:
		await process_frame

func _web_without_autoload() -> void:
	# Outside a browser nothing is made.
	GamesScript.bridge_script = null
	var lobby := WebLobby.new()
	var seen := _heard(lobby)
	root.add_child(lobby)
	lobby.create_lobby("", "")
	await _frames(3)
	_check(seen == [["failed", "NO_HOST"]] and root.get_node_or_null("BlaziumSharedBridge") == null, "no autoload: no bridge outside a browser: %s" % [seen])
	seen.clear()

	# Two lobby nodes and the main node ask in the same frame: one bridge, and each call is sent once.
	var fake := _shared_fake()
	var second := WebLobby.new()
	var second_seen := _heard(second)
	root.add_child(second)
	var games := GamesScript.new()
	root.add_child(games)
	lobby.create_lobby("", "")
	second.join_lobby("", "L1")
	games._bridge_call("player.progress")
	await _frames(4)
	_check(SharedService.made == 1 and get_nodes_in_group("blazium_service").size() == 1 and root.get_node_or_null("BlaziumSharedBridge") != null, "no autoload: one shared bridge, made %d" % SharedService.made)
	var methods := _methods(fake)
	methods.sort()
	_check(methods == ["lobby.create", "lobby.join", "player.progress"], "no autoload: each call once: %s" % [methods])
	_check(seen == [["created", "L1"]] and second_seen == [["joined", "L1"]], "no autoload: both lobby nodes get their answer: %s %s" % [seen, second_seen])
	fake.sdk.emit_event("lobby.message", {"id": "chat_notif_1", "ok": true, "payload": {"sender": "other", "message": "gl"}})
	_check(seen.count(["chat", "gl"]) == 1 and second_seen.count(["chat", "gl"]) == 1, "no autoload: a message comes once for each node: %s %s" % [seen, second_seen])
	_check(not games._has_web_bridge(), "no autoload: launches are reported as before")

	# The bridge outlives the node that asked for it first, and another player signs in.
	lobby.free()
	var epoch := GamesScript.session_epoch
	fake.sdk.emit_event("auth.changed", {"signed_in": true, "user_id": "user-2"})
	_check(GamesScript.session_epoch == epoch + 1 and second.current_lobby_id() == "", "no autoload: a new player starts without a lobby")
	second.free()
	games.free()
	root.get_node("BlaziumSharedBridge").free()

	# Leaving while the bridge is made: the page is never asked for a lobby.
	fake = _shared_fake()
	lobby = WebLobby.new()
	seen = _heard(lobby)
	root.add_child(lobby)
	lobby.create_lobby("", "")
	(func(): lobby.leave_lobby()).call_deferred()
	await _frames(4)
	_check(not _methods(fake).has("lobby.create") and seen.is_empty(), "no autoload: a create that was left is not sent: %s %s" % [_methods(fake), seen])
	lobby.free()
	root.get_node("BlaziumSharedBridge").free()
	await process_frame

func _web_autoload_wins() -> void:
	# An autoload that is there already, and one with another name.
	for title in ["BlaziumBridge", "MyBridge"]:
		var unused := _shared_fake()
		var fake := FakeBridge.new()
		fake.sdk.init_json = unused.sdk.init_json
		fake.sdk.replies = unused.sdk.replies
		var svc := _service(fake)
		svc.name = title
		root.add_child(svc)
		var lobby := WebLobby.new()
		var seen := _heard(lobby)
		root.add_child(lobby)
		lobby.create_lobby("", "")
		await _frames(3)
		_check(SharedService.made == 0 and seen == [["created", "L1"]] and unused.sdk.calls.is_empty(), "%s: used, and no second bridge: %s" % [title, seen])
		lobby.free()
		svc.free()
	# An autoload that enters after the node which asked, in the same frame.
	var late_fake := _shared_fake()
	var early := WebLobby.new()
	var early_seen := _heard(early)
	root.add_child(early)
	early.create_lobby("", "")
	var late := _service(late_fake)
	late.name = "BlaziumBridge"
	(func(): root.add_child(late)).call_deferred()
	await _frames(4)
	_check(SharedService.made == 0 and early_seen == [["created", "L1"]], "an autoload that enters later in the start is used: %s" % [early_seen])
	early.free()
	late.free()
	await process_frame

func _web_own_service_added_later() -> void:
	var fake := _shared_fake()
	var lobby := WebLobby.new()
	var seen := _heard(lobby)
	root.add_child(lobby)
	lobby.create_lobby("", "")
	await _frames(3)
	var shared := root.get_node("BlaziumSharedBridge")
	var old_cb = fake.sdk.event_cb
	# One call still waits when the game adds its own.
	lobby.send_chat("hi")
	var waiting = fake.sdk.parked.pop_back()
	var own := _service(fake)
	own.name = "BlaziumBridge"
	root.add_child(own)
	await _frames(2)
	_check(is_instance_valid(shared) and get_nodes_in_group("blazium_service") == [own], "own service: the shared one waits for its last answer")
	seen.clear()
	# The page still knows both callbacks and calls both.
	var message := JSON.stringify({"id": "chat_notif_1", "ok": true, "payload": {"sender": "other", "message": "gl"}})
	for cb in [old_cb, fake.sdk.event_cb]:
		cb.call(["lobby.message", message])
	_check(seen == [["chat", "gl"]], "own service: a message comes once: %s" % [seen])
	var epoch := GamesScript.session_epoch
	waiting.call(['{"ok":false,"error":{"code":"RATE_LIMITED"}}'])
	_check(seen == [["chat", "gl"], ["failed", "RATE_LIMITED"]], "own service: the waiting call gets its answer: %s" % [seen])
	for cb in [old_cb, fake.sdk.event_cb]:
		cb.call(["auth.changed", '{"signed_in":true}'])
	_check(GamesScript.session_epoch == epoch + 1, "own service: a new player is noticed once")
	await _frames(2)
	_check(not is_instance_valid(shared), "own service: the shared one is gone")
	lobby.free()
	own.free()
	await process_frame

func _web_own_service_during_list() -> void:
	# list_lobbies() makes two calls. The game adds its own service while the first one waits.
	var fake := _shared_fake()
	fake.sdk.replies["lobby.config"] = '{"ok":true,"data":{"lobbies":[{"lobby_id":"L1"}]}}'
	var lobby := WebLobby.new()
	var lists: Array = []
	lobby.lobby_list_received.connect(func(rows): lists.append(rows))
	root.add_child(lobby)
	lobby._web_list()
	await _frames(3)
	var shared := root.get_node("BlaziumSharedBridge")
	var first = fake.sdk.parked.pop_back()
	fake.sdk.hold = true
	var own := _service(fake)
	own.name = "BlaziumBridge"
	root.add_child(own)
	await _frames(2)
	first.call(['{"ok":true,"data":{"token":"t"}}'])
	await _frames(3)
	_check(_methods(fake) == ["lobby.token", "lobby.config"] and is_instance_valid(shared), "own service during a list: the shared one stays for the second call: %s" % [_methods(fake)])
	if not fake.sdk.parked.is_empty():
		fake.sdk.parked.pop_back().call([fake.sdk.replies["lobby.config"]])
	_check(lists == [[{"lobby_id": "L1"}]], "own service during a list: the list arrives: %s" % [lists])
	await _frames(3)
	_check(not is_instance_valid(shared), "own service during a list: then the shared one is gone")
	lobby.free()
	own.free()
	await process_frame

func _web_first_call_while_paused() -> void:
	# The bridge looks for the page for a moment. That has to end while the game is paused.
	var fake := _shared_fake()
	fake.present = false
	var lobby := WebLobby.new()
	var seen := _heard(lobby)
	root.add_child(lobby)
	paused = true
	lobby.create_lobby("", "")
	await _frames(3)
	root.get_node("BlaziumSharedBridge").init_timeout = 0.05
	var until := Time.get_ticks_msec() + 3000
	while seen.is_empty() and Time.get_ticks_msec() < until:
		await process_frame
	paused = false
	_check(seen.size() == 1 and seen[0][0] == "failed", "paused: a call on a page without the SDK gets its answer: %s" % [seen])
	lobby.free()
	root.get_node("BlaziumSharedBridge").free()
	await process_frame

func _web_sign_in_without_page() -> void:
	# A page without the SDK. The bridge falls back to the sign-in of the node, which must not ask the bridge again.
	var fake := _shared_fake()
	fake.present = false
	var games := GamesScript.new()
	root.add_child(games)
	var failed: Array = []
	games.login_failed.connect(func(m: String): failed.append(m))
	await _frames(2)
	games._web_sign_in()
	await _frames(2)
	var shared = root.get_node("BlaziumSharedBridge")
	shared._process(5.0)
	await _frames(1)
	_check(failed == ["NO_HOST"], "sign-in without a page fails once: %s" % [failed])
	# With a page the player is asked there.
	shared.free()
	fake = _shared_fake()
	fake.sdk.replies["auth.promptSignIn"] = '{"ok":true,"data":{"started":true}}'
	games._web_sign_in()
	await _frames(3)
	_check(_methods(fake) == ["auth.promptSignIn"] and failed.size() == 1, "sign-in asks the page: %s" % [_methods(fake)])
	games.free()
	root.get_node("BlaziumSharedBridge").free()
	await process_frame

func _web_prompt_sign_in_falls_back() -> void:
	var fake := FakeBridge.new()
	fake.sdk.init_json = JSON.stringify(INIT)
	var svc := _service(fake)
	root.add_child(svc)
	fake.sdk.replies["auth.promptSignIn"] = '{"ok":true,"data":{"started":true}}'
	await svc.prompt_sign_in("save progress")
	_check(JSON.parse_string(fake.sdk.calls[fake.sdk.calls.size() - 1][1]) == {"reason": "save progress"}, "prompt_sign_in: reason is passed")
	var games := GamesScript.new()
	root.add_child(games)
	var started: Array = []
	games.login_failed.connect(func(message: String): started.append(message))
	# A host that answers (even with a refusal other than NO_HOST) leaves the game's own login alone.
	fake.sdk.replies["auth.promptSignIn"] = '{"ok":false,"error":{"code":"RATE_LIMITED"}}'
	await svc.prompt_sign_in("x")
	_check(started.is_empty(), "prompt_sign_in: a host refusal does not start the addon login")
	# NO_HOST (no host page) falls back to the addon's own sign-in. The game uid is unset here, so
	# start_login reports that instead of opening a socket.
	fake.sdk.replies["auth.promptSignIn"] = '{"ok":false,"error":{"code":"NO_HOST"}}'
	await svc.prompt_sign_in("x")
	_check(started.size() == 1, "prompt_sign_in: NO_HOST falls back to the addon login: %s" % [started])
	svc.free()
	var dsvc := _service()
	root.add_child(dsvc)
	await dsvc.prompt_sign_in("x")
	_check(started.size() == 2, "prompt_sign_in: desktop starts the addon login")
	dsvc.free()
	games.free()
