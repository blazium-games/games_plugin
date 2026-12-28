import re
from pathlib import Path

service = Path("addons/blazium_games/blazium_service.gd").read_text(encoding="utf-8")
games = Path("addons/blazium_games/blazium_games.gd").read_text(encoding="utf-8")
plugin = Path("addons/blazium_games/plugin.gd").read_text(encoding="utf-8")
cfg = Path("addons/blazium_games/plugin.cfg").read_text(encoding="utf-8")

major, minor = re.search(r'(?m)^version="(\d+)\.(\d+)\.\d+"$', cfg).groups()
assert (int(major), int(minor)) >= (1, 2), "plugin.cfg is 1.2.0 or newer"

# ---- BlaziumService public API (bridge contract section 6) ----
assert "class_name BlaziumService" in service
assert re.search(r"(?m)^class_name BlaziumService\nextends Node$", service)
for sig in [
    "signal initialized(ok: bool, init: Dictionary)",
    "signal auth_changed(info: Dictionary)",
    "signal overlay_toggled(open: bool)",
    "signal focus_lost",
    "signal focus_gained",
    "signal wallet_synced",
    "signal launch_intent_received(intent_type: String, params: Dictionary)",
    "signal audio_host_muted(muted: bool)",
    "signal lobby_credentials_invalidated",
    "signal guest_merged(status: String)",
]:
    assert sig in service, sig
for fn in [
    "func call_service(method: String, params := {}, timeout := 0.0) -> Dictionary:",
    "func server_now() -> float:",
    "func prompt_sign_in(reason := \"\") -> void:",
    "func gameplay_start(mode := \"\") -> void:",
    "func gameplay_stop() -> void:",
    "func game_ready() -> void:",
    "func lobby_token() -> Dictionary:",
    "func ice_servers(session_id: String) -> Array:",
    "func is_web_bridged() -> bool:",
]:
    assert fn in service, fn
assert "var ice_available" in service
assert "var launch_context" in service

# Games add the autoload themselves because the plugin manages none.
assert "add_autoload_singleton" not in plugin
assert 'BlaziumBridge="*res://addons/blazium_games/blazium_service.gd"' in service

# ---- Web bridging: callback retention, one JavaScript seam, never blocks ----
assert "func _js_bridge() -> Object:" in service
assert service.count('Engine.get_singleton("JavaScriptBridge")') == 1, "one seam to JavaScriptBridge"
assert "JavaScriptBridge." not in service.replace("Engine.get_singleton(\"JavaScriptBridge\")", "").replace("JavaScriptBridge is", ""), "no direct JavaScriptBridge calls"
assert "create_callback" in service
assert "var _event_cb" in service and "_callbacks[id] = cb" in service, "callbacks are kept referenced"
assert "godotOnEvent" in service and "godotCall" in service and "getInitDataJson" in service and "getServerNowMs" in service
assert "var init_timeout := 3.0" in service
assert "initialized.emit(false, {})" in service
assert "TIMEOUT" in service and "NO_HOST" in service

# Result shape and error codes.
for code in ["AUTH_REQUIRED", "NOT_SUPPORTED", "RATE_LIMITED", "NETWORK", "TIMEOUT", "FEATURE_OFF", "BAD_REQUEST", "SERVER_ERROR", "GUEST_MERGED", "UPGRADE_FAILED", "NO_HOST"]:
    assert f'"{code}"' in service, code
for field in ['"code"', '"message"', '"retryable"', '"details"']:
    assert field in service

# Every SDK event of the contract is mapped.
for event in ["ready", "overlay.changed", "auth.changed", "focus.lost", "focus.gained", "lifecycle.hidden", "lifecycle.visible",
              "wallet.updated", "launch.intent", "audio.host_mute", "lobby.credentials_invalidated"]:
    assert f'"{event}"' in service, event

# Desktop: focus from engine notifications, launch context from the command line, ICE through the addon.
assert "NOTIFICATION_APPLICATION_FOCUS_IN" in service and "NOTIFICATION_APPLICATION_FOCUS_OUT" in service
assert "OS.get_cmdline_args()" in service and "OS.get_cmdline_user_args()" in service
assert '"--blazium-context="' in service or 'CONTEXT_ARG := "--blazium-context="' in service
assert 'URL_SCHEME := "blazium://"' in service
assert 'request_scoped_token("lobby")' in service
assert "fetch_ice(" in service
assert "adopt_bridge_session()" in service

# ---- BlaziumGames: guest merge ----
assert "signal guest_merged(status: String, guest_id: String)" in games
assert "func adopt_bridge_session() -> void:" in games
adopt = games.split("func adopt_bridge_session", 1)[1].split("func _drop_guest_token", 1)[0]
assert "_end_account_session()" in adopt, "adopting a bridge session ends the previous account like a sign-in change"
end = games.split("func _end_account_session", 1)[1].split("func _drop_steam_session", 1)[0]
assert "session_epoch += 1" in end and "forget_scoped_tokens()" in end
assert '"blazium_lobby", "forget_session"' in end and '"blazium_ice", "forget_session"' in end

assert '"action": "bind_guest"' in games and '"token": _guest_sapi_token' in games and '"device_uid": device_uid()' in games
on_message = games.split("func _on_message", 1)[1].split("## ---- Session for a player", 1)[0]
assert '"guest_bound"' in on_message and '"guest_bind_failed"' in on_message
conn = on_message.split('action == "login_pending"', 1)[0]
assert "getlogin" in conn and "_bind_guest_message()" in conn and conn.index("getlogin") < conn.index("_bind_guest_message()")
jwt_branch = on_message.split('action == "jwt"', 1)[1].split('elif action == "error"', 1)[0]
assert 'message.get("merged_guest"' in jwt_branch and "guest_merged.emit(" in jwt_branch
assert jwt_branch.index("_drop_guest_token()") < jwt_branch.index("logged_in.emit(jwt)")

# The guest token is a secret: held in memory only, never printed or saved.
for line in games.splitlines():
    if "_guest_sapi_token" in line:
        assert "print" not in line and "store_" not in line and "push_" not in line, line
assert "func merge_status() -> Dictionary:" in games
ms = games.split("func merge_status", 1)[1].split("func _tick_playtime", 1)[0]
assert '"/runtime/games/" + game_uid.uri_encode() + "/auth/merge-status"' in ms
assert 'var token := jwt' in ms and '"Authorization: Bearer " + token' in ms

# request_scoped_token prefers the login jwt over the Steam session and the web play token.
rst = games.split("func request_scoped_token", 1)[1].split("func forget_scoped_tokens", 1)[0]
assert rst.index('if jwt != ""') < rst.index("elif steam_token") < rst.index("elif _is_web_platform()")
assert "_guest_sapi_token = reply" in rst

# The addon signs in over the websocket only; there is no polling body to extend.
assert "/api/v1/session" not in games and '"guest_token"' not in games

# Web player calls go through the bridge. Server and mint-key calls stay refused.
logout = games.split("func logout", 1)[1].split("\nfunc ", 1)[0]
assert 'await _bridge_call("auth.logout", {})' in logout
assert logout.index('_bridge_call("auth.logout"') < logout.index("_end_account_session()")
notices = games.split("func bug_notices", 1)[1].split("\nfunc ", 1)[0]
assert "bug_notices_failed.emit" in notices
assert '_bridge_call("bugs.notices"' in notices
assert 'progress_failed.emit("NOT_SUPPORTED")' in games
assert 'item_failed.emit("NOT_SUPPORTED")' in games
assert 'return {"ok": false, "error": "NOT_SUPPORTED"}' in games

print("service contract ok")
