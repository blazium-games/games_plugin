from pathlib import Path

lobby = Path("addons/blazium_games/blazium_lobby.gd").read_text(encoding="utf-8")
ice = Path("addons/blazium_games/blazium_ice.gd").read_text(encoding="utf-8")
games = Path("addons/blazium_games/blazium_games.gd").read_text(encoding="utf-8")

assert '"game_uid": _game_uid' in lobby
assert '"game_uid": game_uid' in lobby
assert "join_lobby" in lobby
assert "HashingContext.HASH_SHA256" not in ice
assert "set_ice_enabled" in ice
assert "note_lobby" in ice
assert "hold_ice" in ice
assert "_deferred_jwt" in ice
assert "ice_enabled" in lobby
assert "_ask_service" in lobby
create = lobby.split("func create_lobby", 1)[1].split("func join_lobby", 1)[0]
join = lobby.split("func join_lobby", 1)[1].split("var _queued_op", 1)[0]
assert "_connect(" not in create
# In a browser nothing is created or joined, so nothing may report a lobby.
for entry in (create, join):
    assert 'call_deferred("emit_signal", "lobby_failed"' in entry.split('if OS.get_name() == "Web":', 1)[1].split("return", 1)[0]
web = lobby.split("func _web_list", 1)[1].split("\nfunc ", 1)[0]
assert "lobby_created.emit" not in web and "lobby_joined.emit" not in web
assert "_connect(" not in join
ask = lobby.split("func _ask_service", 1)[1].split("func _lobby_error", 1)[0]
assert ask.index("hold_ice(true)") < ask.index("http.request")
assert ask.index("code != 200") < ask.index("_note_ice")
assert ask.index("_note_ice") < ask.index("_connect(")
assert 'data.get("ticket"' in ask
assert '"ticket": _ticket' in lobby
assert '"token": _jwt' not in lobby
assert "lobby_failed" in ask
assert ask.index("http.request") < ask.index("if err != OK")
assert "BlaziumIce.player_id" in lobby
claims = ice.split("static func user_from_jwt", 1)[1].split("static func player_id", 1)[0]
assert claims.index('"user_uid"') < claims.index('"uid"')
assert "blazium_games" in ice
assert 'add_to_group("blazium_games")' in games
assert 'message.get("uid"' in games
assert "base64_to_utf8" not in lobby
assert 'replace("-", "+")' in ice
assert 'replace("_", "/")' in ice
assert "ice_session_id" in ice
fetch = ice.split("func fetch_ice", 1)[1].split("func _on_ice", 1)[0]
assert "_ice_session" not in ice
assert "ERR_BUSY" in fetch
assert "STATE_CLOSED" in lobby
play = games.split("func _tick_playtime", 1)[1].split("func sign_in_with_steam_ticket", 1)[0]
assert play.index("http.request") < play.index("if err != OK")
assert "queue_free" in play[play.index("if err != OK"):]
assert "func leave_lobby" in lobby
assert '"leave_lobby"' in lobby
leave = lobby.split("func leave_lobby", 1)[1].split("func _peers", 1)[0]
assert leave.index('"leave_lobby"') < leave.index("_socket.close()")
assert 'op == "lobby_created"' in lobby
assert 'op == "joined_lobby"' in lobby
assert 'err.get("msg"' in lobby
assert "/private/library/" in games
assert "playtime" in games
assert 'body.get("logged_on"' in games

# Join is its own event. A lobby_id on the reply is not a create.
assert "signal lobby_joined" in lobby
assert "signal peer_joined" in lobby
assert "signal peer_left" in lobby
assert 'op == "peer_joined"' in lobby
assert "peer_joined.emit" in lobby
assert 'op == "peer_left"' in lobby
assert "peer_left.emit" in lobby
assert "lobby_joined.emit" in lobby
assert "_inflight_op" in lobby
for key in ("password", "name", "max_players", "tags"):
    assert f'"{key}"' in create, key
for key in ("password", "name", "max_players"):
    assert f'"{key}"' in join, key
handler = lobby.split("func _on_message", 1)[1]
created_at = handler.index("lobby_created.emit")
created_window = handler[max(0, created_at - 500):created_at]
assert "create_lobby" in created_window or 'op == "lobby_created"' in created_window
join_at = handler.index("lobby_joined.emit")
join_window = handler[max(0, join_at - 500):join_at]
assert "join_lobby" in join_window

plugin = Path("addons/blazium_games/plugin.gd").read_text(encoding="utf-8")
assert "blazium/discord/application_id" in plugin
for src in (games, lobby):
    pin = src.split("func _discord_application_id", 1)[1].split("func _api", 1)[0]
    assert "blazium/discord/application_id" in pin
    assert "host_id != configured" in pin
    assert pin.rfind('return ""') > pin.find("host_id != configured")

# Sign-in can be cancelled, times out, drops the previous socket, and reports expiry once.
assert "signal session_expired" in games
assert "func cancel_login" in games
assert 'login_failed.emit("Sign-in timed out")' in games
assert "session_expired.emit" in games
start = games.split("func start_login", 1)[1].split("func _process", 1)[0]
assert "_socket.close()" in start
assert start.index("_socket.close()") < start.index("WebSocketPeer.new()")
cancel = games.split("func cancel_login", 1)[1].split("\nfunc ", 1)[0]
assert "_socket.close()" in cancel
assert games.count("_note_http(code, ") >= games.count("request_completed.connect")

# Lobby script API: listing, actions, chat, data and pushes each have their own signal.
for name in ("lobby_list_received", "lobby_event", "lobby_state_changed", "chat_received", "action_replied", "action_refused", "lobby_data_received", "lobby_left"):
    assert f"signal {name}" in lobby, name
for name in ("list_lobbies", "subscribe_lobbies", "send_action", "start_game", "send_chat", "get_lobby_data", "current_lobby_id", "my_peer_id", "is_open", "set_ready", "kick"):
    assert f"func {name}(" in lobby, name
send = lobby.split("func _send(", 1)[1].split("\nfunc ", 1)[0]
assert '"action"' in send and '"chat"' in send
assert '"lobby": lobby' in send
handler = lobby.split("func _on_message", 1)[1].split("\nfunc ", 1)[0]
assert handler.index("_pending.has(reply_id)") < handler.index("_queued_op != \"\"")
assert 'op == "authorized"' in handler
assert 'op == "state_changed"' in handler
assert 'begins_with("chat_notif_")' in handler
assert "lobby_event.emit(op, payload)" in handler
assert "_auth_ok" in lobby.split("func is_open", 1)[1].split("\nfunc ", 1)[0]

# Analytics: custom events carry fields, build and device, and can be batched.
assert "func record_event(event_name: String, fields: Dictionary = {}, build_id: String = \"\")" in games
assert "func queue_event(" in games and "func flush_events(" in games
assert '"kind": "events"' in games and '"request_id": request_id' in games
assert "func device_uid(" in games and "user://blazium_device.cfg" in games
assert "func record_standard_batch(" in games
assert '"anonymous": anonymous or jwt == ""' in games

# The login branch is one block: a mis-indented line there breaks the whole addon.
login = games.split('elif action == "jwt" or action == "login_success":', 1)[1].split("\telif ", 1)[0]
for line in login.splitlines()[1:]:
    assert line == "" or line.startswith("\t\t"), repr(line)
print("lobby contract ok")

