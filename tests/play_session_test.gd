extends "res://tests/analytics_plugin_test.gd"
## A record of each play session, only after a yes in the consent window that names it.
## Run: blazium --headless --path <project> --script res://tests/play_session_test.gd

const Form := preload("res://addons/blazium_games/blazium_consent_form.gd")
const MARK := "_sessions_agreed"

class PlayerGames:
	extends LocalGames
	func _in_editor() -> bool:
		return false

func _player() -> PlayerGames:
	var g := PlayerGames.new()
	g.api_base = "http://127.0.0.1:%d/api/v1" % _port
	g.game_uid = GAME_UID
	g.analytics_build_id = TEST_BUILD
	g.event_flush_seconds = 0.0
	g.persist_session = false
	g.auto_refresh_config = false
	g.anonymous_analytics = false
	root.add_child(g)
	return g

func _body(conn) -> Dictionary:
	return JSON.parse_string(conn["req"]["body"]) if conn != null else {"events": []}

func _names(body: Dictionary) -> Array:
	return body["events"].map(func(e): return e["event"])

## Sends what waits and answers each request, until nothing waits. Returns the bodies.
func _drain(g: PlayerGames) -> Array:
	var bodies := []
	for _i in 10:
		g._launch.next_send = 0
		g.flush_standard_events()
		var conn = await _wait_req("/public/events", 500)
		if conn == null:
			break
		_check(not str(conn["req"]["body"]).contains(MARK), "the mark on the disk is not sent")
		var body := _body(conn)
		bodies.append(body)
		_reply_http(conn, 202, JSON.stringify({"ok": true, "count": body["events"].size(), "rejected": []}))
		await _wait_until(func() -> bool: return not g._launch.busy)
	return bodies

func _answer(g: PlayerGames, choices: Dictionary) -> void:
	var form := Form.new()
	root.add_child(form)
	form.open(g)
	for cat in choices:
		form._toggles[cat].button_pressed = choices[cat]
	form._save_ticked()
	form.free()

func _main() -> void:
	_server.listen(0, "127.0.0.1")
	_port = _server.get_local_port()
	_window()
	_crash_words()
	await _older_yes()
	await _yes_in_the_window()
	await _signs_of_life()
	await _no_signs()
	await _killed()
	_engine_window()
	_clean_user_files()
	_server.stop()
	if failures == 0:
		print("play session tests ok")
	quit(1 if failures > 0 else 0)

func _window() -> void:
	print("-- the consent window")
	_clean_user_files()
	var g := _player()
	var form := Form.new()
	form.privacy_policy_url = "https://example.com/privacy"
	root.add_child(form)
	var got := []
	form.choices_saved.connect(func(choices): got.append(choices))
	form.cancelled.connect(func(): got.append("cancelled"))
	_check(form.should_ask(g), "asks a player who was never asked")
	form.open(g)
	_check(paused and form.visible and form._toggles["crashes"].has_focus(), "the game is paused and the first choice has the focus")
	_check(form._toggles.values().all(func(t): return not t.button_pressed), "nothing is ticked before the player does it")
	var words := form.find_children("*", "Label", true, false).map(func(l): return l.text)
	_check(Form.texts(g.get_crash_reporter()).values().all(func(t): return t[1] in words) and form.title_text in words and form.intro_text in words, "shows every text")
	form._save_ticked()
	_check(got.size() == 1 and g.is_consent_set() and not g.has_consent("usage") and not g.is_play_session_agreed(), "saved without a tick is a no")
	_check(not paused and not form.is_open() and not form.should_ask(g), "the game goes on, and it does not ask again")
	form.open(g, true)
	form._toggles["usage"].button_pressed = true
	form._cancel()
	_check(got.size() == 2 and str(got[1]) == "cancelled" and not g.has_consent("usage"), "cancel changes nothing")
	form.open(g)
	form._save_all(true)
	_check(g.get_consent() == {"status": "set", "crashes": true, "errors": true, "performance": true, "usage": true} and g.is_play_session_agreed(), "accept all")
	_check(not form.should_ask(g), "these are the newest words")
	var all_yes := {"crashes": true, "errors": true, "performance": true, "usage": true}
	g._analytics.set_consent(all_yes, {"crashes": 2, "errors": 2, "performance": 2, "usage": 2})
	_check(g.is_play_session_agreed() and form.should_ask(g), "a yes to the words before still counts for play sessions, and it asks again")
	form.open(g)
	form._save_all(true)
	_check(g.is_play_session_agreed() and not form.should_ask(g), "the new yes is the newest")
	g.set_consent(true)
	_check(g.is_play_session_agreed(), "the same yes again changes nothing")
	g.set_consent({"usage": false})
	_check(not g.is_play_session_agreed(), "a no ends it")
	g.set_consent({"usage": true})
	_check(g.has_consent("usage") and not g.is_play_session_agreed() and form.should_ask(g), "a yes outside the window does not bring it back")
	form._games = g
	form._save_all(true)
	_check(not g.is_play_session_agreed(), "a window that is not open gives no answer")
	form.open(g)
	form._save_all(true)
	form.free()
	g.free()
	g = _player()
	_check(g.is_play_session_agreed(), "the answer counts after a restart")
	g.free()
	var editor := LocalGames.new()
	root.add_child(editor)
	_check(editor.is_play_session_agreed() != OS.has_feature("editor"), "no record in the editor")
	editor.free()

class FakeExtension:
	extends Object
	var reloads := 0
	func reload_consent() -> void:
		reloads += 1

class ReporterGames:
	extends PlayerGames
	static var reporter := ""
	func get_crash_reporter() -> String:
		return reporter

func _reporter_games() -> ReporterGames:
	var g := ReporterGames.new()
	g.game_uid = GAME_UID
	g.auto_refresh_config = false
	root.add_child(g)
	return g

## A yes to words without a crash dump must not start a crash reporter that sends one.
func _crash_words() -> void:
	print("-- the words fit what sends crashes")
	_clean_user_files()
	var plain: String = Form.texts("")["crashes"][1]
	_check(not plain.contains("dump") and not plain.contains("log") and not plain.contains("graphics"), "plain Godot promises no dump, log or graphics card")
	_check(not Form.texts("extension")["crashes"][1].contains("language") and Form.texts("extension")["errors"] == Form.texts("")["errors"], "the extension names only what it sends")
	_check(Form.texts("engine")["errors"][1] != Form.texts("")["errors"][1] and Form.TEXTS["crashes"][1] == plain, "the engine has its own words")
	_check(["", "extension", "engine"].all(func(by): return Form.texts(by)["performance"] == Form.TEXTS["performance"]) and not Form.TEXTS["performance"][1].contains("graphics"), "the measurements name no graphics card, because none is sent")
	var fake := FakeExtension.new()
	var had_extension := Engine.has_singleton("BlaziumCrash")
	if not had_extension:
		Engine.register_singleton("BlaziumCrash", fake)
	ReporterGames.reporter = ""
	var g := _reporter_games()
	_answer(g, {"crashes": true, "errors": true})
	var form := Form.new()
	_check(g.has_consent("crashes") and not form.should_ask(g), "a yes without a crash reporter")
	g.free()
	g = _reporter_games()
	_check(g.has_consent("crashes") and not form.should_ask(g), "it counts after a restart")
	g.free()
	ReporterGames.reporter = "extension"
	g = _reporter_games()
	_check(not g.has_consent("crashes") and g.has_consent("errors") and form.should_ask(g), "the extension came later: no crash report before the new answer")
	_check(had_extension or fake.reloads == 1, "the extension reads the answer again")
	_answer(g, {"crashes": true, "errors": true})
	_check(g.has_consent("crashes") and not form.should_ask(g), "the new yes counts")
	g.free()
	g = _reporter_games()
	_check(g.has_consent("crashes") and not form.should_ask(g), "and stays")
	g.free()
	print("-- a no stays a no when the extension comes later")
	for from_code in [false, true]:
		_clean_user_files()
		ReporterGames.reporter = ""
		g = _reporter_games()
		_answer(g, {"crashes": from_code, "errors": true})
		if from_code: # A yes to the short words, and the no came after the extension took it back.
			g.free()
			ReporterGames.reporter = "extension"
			g = _reporter_games()
			_check(form.should_ask(g), "the short yes is open")
			g.set_consent({"crashes": false})
		g.free()
		ReporterGames.reporter = "extension"
		g = _reporter_games()
		_check(not g.has_consent("crashes") and not g.is_crash_answer_too_short() and not form.should_ask(g), "not asked again after a no, from code: %s" % from_code)
		g.free()
	ReporterGames.reporter = ""
	if not had_extension:
		Engine.unregister_singleton("BlaziumCrash")
	fake.free()
	form.free()

func _older_yes() -> void:
	print("-- a yes without the window")
	_clean_user_files()
	_clear_conns()
	var g := _player()
	g.set_consent(true)
	g.start_session()
	g._next_alive_msec = 0
	var bodies := await _drain(g)
	_check(bodies.size() == 1 and _names(bodies[0]) == ["session_start"] and not bodies[0].has("sessions_agreed"), "the events are sent as before, without a sign of life: %s" % [bodies])
	g.free()

func _yes_in_the_window() -> void:
	print("-- the yes starts a new session")
	_clean_user_files()
	_clear_conns()
	var g := _player()
	g.set_consent(true)
	var first := g.start_session()
	g.level_start("1")
	_answer(g, {"usage": true})
	var second := g.get_session_id()
	_check(second != first and g._session_active, "a new session runs")
	g.level_start("2")
	_check(FileAccess.get_file_as_string(_queue_path()).contains(MARK), "the disk knows which events belong to the record")
	var bodies := await _drain(g)
	var before := bodies.filter(func(b): return not b.has("sessions_agreed"))
	var after := bodies.filter(func(b): return b.get("sessions_agreed") == true)
	var rows := func(list: Array) -> Array:
		var all := []
		for body in list:
			all.append_array(body["events"])
		return all
	var old: Array = rows.call(before)
	var new: Array = rows.call(after)
	_check(old.map(func(e): return e["event"]) == ["session_start", "level_start", "session_end"] and old.all(func(e): return e["session_id"] == first), "what came before the yes is not part of a record: %s" % [old])
	_check(new.map(func(e): return e["event"]) == ["session_start", "level_start"] and new.all(func(e): return e["session_id"] == second and e.get("device_uid") == g.device_uid()), "what came after it is: %s" % [new])
	_answer(g, {"usage": true})
	_check(g.get_session_id() == second, "a second yes keeps the session")
	g.auto_manage_sessions = true
	_answer(g, {"usage": false})
	_check(not g._session_active and not FileAccess.file_exists(_queue_path()) and not FileAccess.file_exists(GamesScript.DEVICE_FILE), "a no deletes what waits")
	_answer(g, {"usage": true})
	_check(g._session_active and g._session_agreed, "with automatic sessions the first yes starts one")
	g.free()

	# A game with a consent screen of its own answers through set_consent().
	_clean_user_files()
	g = PlayerGames.new()
	g.api_base = "http://127.0.0.1:%d/api/v1" % _port
	g.game_uid = GAME_UID
	g.analytics_build_id = TEST_BUILD
	g.persist_session = false
	g.auto_refresh_config = false
	g.require_analytics_consent = true
	g.auto_manage_sessions = true
	root.add_child(g)
	_check(not g._session_active and not FileAccess.file_exists(_queue_path()), "own screen: nothing starts before the answer")
	g.set_consent(false)
	_check(not g._session_active, "own screen: nothing starts after a no")
	g.set_consent(true)
	var began: String = g.get_session_id()
	await process_frame
	_check(g._session_active and not g._session_agreed, "own screen: a yes starts the session, without a record of it")
	g.set_consent(true)
	await process_frame
	_check(g.get_session_id() == began and g._launch.pending.map(func(e): return e["event"]) == ["session_start", "boot_ok"], "own screen: only one start: %s" % [g._launch.pending])
	g.free()

func _signs_of_life() -> void:
	print("-- signs of life")
	_clean_user_files()
	_clear_conns()
	var g := _player()
	_answer(g, {"usage": true, "errors": true})
	var sid := g.start_session()
	var scene := Node.new()
	scene.name = "Level"
	root.add_child(scene)
	current_scene = scene
	await _drain(g)
	_check(g._next_alive_msec > Time.get_ticks_msec() + 50000, "the first one waits a minute")
	var heard := []
	g.progress_recorded.connect(func(_d): heard.append("recorded"))
	g.events_flushed.connect(func(_n): heard.append("flushed"))
	g.progress_failed.connect(func(m): heard.append(m))
	paused = true
	g._launch.next_send = 0
	g._next_alive_msec = 0
	var conn = await _wait_req("/public/events", 5000)
	var body := _body(conn)
	_check(_names(body) == ["session_alive"] and body.get("sessions_agreed") == true and body.get("partial") == true, "it goes out alone, also in a paused game: %s" % [body])
	if conn != null:
		var sign: Dictionary = body["events"][0]
		_check(sign["session_id"] == sid and sign["properties"] == {"scene": "Level"}, "it names the session and the scene: %s" % [sign])
		_check(sign.keys().size() == 4 and sign.has("client_time"), "and nothing else, no ID of the installation")
		_check(conn["req"]["headers"].get("x-build-id") == TEST_BUILD, "with the build")
		_reply_http(conn, 503, "{}")
	await _wait_until(func() -> bool: return not g._launch.busy)
	paused = false
	_check(g._launch.pending.is_empty() and g._next_alive_msec > Time.get_ticks_msec() + 50000, "a sign that was lost is not kept")
	_check(heard.is_empty(), "the game hears nothing about it: %s" % [heard])
	g._errors = GamesScript.ErrorReporter.new()
	g._errors.count_error("ERROR", [{"file": "res://a.gd", "line": 1, "function": "f"}])
	g._errors.count_error("ERROR", [{"file": "res://a.gd", "line": 1, "function": "f"}])
	g.level_start("1")
	g._next_alive_msec = 0
	var bodies := await _drain(g)
	_check(bodies.size() == 1 and _names(bodies[0]) == ["level_start", "session_alive"] and int(bodies[0]["events"][1]["properties"]["errors"]) == 2, "with other events it takes the same request: %s" % [bodies])
	_check(heard == ["recorded", "flushed"], "the game hears about its own event: %s" % [heard])
	g._errors.free()
	scene.free()
	g.free()

func _no_signs() -> void:
	print("-- no sign of life")
	for why in ["anonymous", "asleep", "ended", "browser", "declined"]:
		_clean_user_files()
		_clear_conns()
		var g := _player()
		_answer(g, {"usage": true})
		g.start_session()
		await _drain(g)
		match why:
			"anonymous": g.anonymous_analytics = true
			"asleep": g.notification(Node.NOTIFICATION_APPLICATION_PAUSED)
			"ended": g.end_session()
			"browser": g.mock_web = true
			"declined": g.set_consent(false)
		g._next_alive_msec = 0
		_check(not g._is_alive_due(), "none when " + why)
		var bodies := await _drain(g)
		_check(bodies.all(func(b): return not "session_alive" in _names(b)), "none is sent when " + why)
		g.free()

func _killed() -> void:
	print("-- a run that did not end by itself")
	for agreed in [true, false]:
		_clean_user_files()
		_clear_conns()
		var g := _player()
		if agreed:
			_answer(g, {"usage": true})
		else:
			g.set_consent(true)
		var sid := g.start_session()
		await _drain(g)
		g._session_active = false # Nothing is written when the system ends the game.
		g.free()
		g = _player()
		_answer(g, {"usage": true})
		g.start_session()
		var bodies := await _drain(g)
		var ended := bodies.filter(func(b): return "session_end" in _names(b))
		_check(ended.size() == 1 and ended[0]["events"][0]["session_id"] == sid and ended[0]["events"][0].get("ending") == "recovered", "the next run says so: %s" % [bodies])
		_check(ended.size() == 1 and ended[0].has("sessions_agreed") == agreed, "it belongs to the record only when that run did")
		g.free()

func _engine_window() -> void:
	print("-- the window of Blazium Engine")
	_clean_user_files()
	_write_window_answer(1, "accepted", 2)
	var taken := AnalyticsHelper.new()
	_check(taken.take_window_answer() and taken.get_window_text("usage") == 2, "a yes there has the same words")
	DirAccess.remove_absolute(AnalyticsHelper.ENGINE_CONSENT_FILE)
