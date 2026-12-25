extends "res://tests/analytics_plugin_test.gd"
## In the editor, events go out at once as tests and the service's answer is printed for each.
## Run with an editor build: godot --headless --path <project> --script res://tests/editor_test_mode_test.gd

class EditorGames:
	extends LocalGames
	func _init() -> void:
		pass

func _game(port: int) -> EditorGames:
	var g := EditorGames.new()
	g.api_base = "http://127.0.0.1:%d/api/v1" % port
	g.game_uid = GAME_UID
	g.analytics_build_id = TEST_BUILD
	g.event_flush_seconds = 0.0
	root.add_child(g)
	g.set_consent(true)
	return g

func _main() -> void:
	_server.listen(0, "127.0.0.1")
	_port = _server.get_local_port()
	_clean_user_files()
	var g := _game(_port)
	g.level_complete("1", 10)
	var sent = await _wait_req("/public/events")
	_check(sent != null, "one event goes out at once")
	if sent != null:
		var body: Dictionary = JSON.parse_string(sent["req"]["body"])
		_check(body.get("editor_test") == true, "it is marked as a test")
		_reply_http(sent, 202, JSON.stringify({"ok": true, "count": 1, "rejected": []}))
	for i in 10:
		await process_frame
	g.test_events_in_editor = false
	g.level_complete("1", 10)
	_check(await _wait_req("/public/events") == null, "with the setting off it waits like a player's events")
	g.queue_free()

	var batch := [{"event": "level_1"}, {"event": "level_complete"}, {"event": "boss_killed"}]
	var lines := GamesScript._test_lines(batch, {
		"rejected": [{"index": 2, "code": 4158, "message": "boss_killed is not registered."}],
		"results": [{"index": 0, "ok": true}, {"index": 1, "ok": true, "warnings": [{"field": "scroe", "message": "level_complete has no field scroe. Did you mean score?"}]}],
	})
	_check(lines == PackedStringArray([
		"[Blazium test] level_1: accepted.",
		"[Blazium test] level_complete: accepted, but level_complete has no field scroe. Did you mean score?",
		"[Blazium test] boss_killed: refused. boss_killed is not registered.",
	]), "each event gets its line: %s" % [lines])
	_check(GamesScript._test_lines(batch, {"rejected": [], "results": null}).size() == 3, "an answer without results is fine")
	_server.stop()
	if failures == 0:
		print("editor test mode tests ok")
	quit(1 if failures > 0 else 0)
