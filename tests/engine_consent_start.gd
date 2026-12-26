extends Node

## One start of a game that shows the consent window of Blazium Engine and sends through the addon.
## engine_consent_test.py runs it, is the server and checks what arrives. After each step the game
## sends one event, one metric and one script error.

class LocalGames:
	extends "res://addons/blazium_games/blazium_games.gd"
	func _api() -> String:
		return OS.get_environment("BLAZIUM_TEST_API")

var games: Node
var window: Node

func _press(button: String) -> void:
	window.open_dialog()
	await get_tree().process_frame
	window.find_child(button, true, false).pressed.emit()
	await get_tree().process_frame

func _waiting() -> Array:
	var found: Array = []
	for file in DirAccess.get_files_at("user://"):
		if file.begins_with("blazium_launch_") or file in ["blazium_metrics.json", "blazium_device.cfg"]:
			found.append(file)
	var errors := FileAccess.get_file_as_string("user://blazium_errors.json") if FileAccess.file_exists("user://blazium_errors.json") else ""
	if "\"errors\"" in errors:
		found.append("blazium_errors.json")
	if DirAccess.dir_exists_absolute("user://blazium_runs") and not DirAccess.get_files_at("user://blazium_runs").is_empty():
		found.append("blazium_runs")
	return found

func _ready() -> void:
	# A script error must not leave the game open.
	get_tree().create_timer(60.0).timeout.connect(get_tree().quit)
	window = ClassDB.instantiate("TelemetryConsentDialog")
	add_child(window)
	var engine := Engine.get_singleton("Analytics")
	var steps := OS.get_environment("BLAZIUM_TEST_STEPS").split(",", false)
	if "early_no" in steps:
		await _press("DeclineAllButton") # Before the addon's node is there.
	games = LocalGames.new()
	games.auto_refresh_config = false
	games.anonymous_analytics = false
	games.prefer_engine_analytics = OS.get_environment("BLAZIUM_TEST_SENDER") == "engine"
	games.analytics_test_mode = true
	games.report_errors = true
	add_child(games)
	games._errors.watch_exits = true
	games._errors.refresh_consent()
	for i in steps.size():
		match steps[i]:
			"window_yes": await _press("AcceptAllButton")
			"window_no": await _press("DeclineAllButton")
			"performance_no": engine.set_category_consent("performance", false)
			"addon_yes": games.set_consent(true)
			"addon_no": games.set_consent(false)
		var waiting := _waiting()
		var tag := "%s%d" % [OS.get_environment("BLAZIUM_TEST_START"), i]
		games._errors.api = games._api() + "/" + tag
		var session: String = games.start_session()
		games.level_complete(tag)
		games.count("m_" + tag)
		games.flush_metrics()
		push_error("planned error of the test")
		await get_tree().process_frame
		games._errors.send()
		await get_tree().create_timer(1.0).timeout
		games.flush_events()
		await get_tree().create_timer(0.5).timeout
		var engine_state := {}
		for category in ["crashes", "errors", "performance", "usage"]:
			engine_state[category] = engine.get_category_consent(category)
		print("STEP ", JSON.stringify({"tag": tag, "new_words": window.has_method("is_answer_outdated"), "step": steps[i], "waiting": waiting, "left": _waiting(), "session": session != "", "consent": games.get_consent(), "engine": engine_state}))
	print("start ended")
	get_tree().quit()
