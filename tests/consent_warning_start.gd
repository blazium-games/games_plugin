extends Node

## One start of a game that sends events. consent_warning_test.py runs it once for each case.

## Nothing listens there, so an event of the "yes" start goes nowhere.
class LocalGames:
	extends "res://addons/blazium_games/blazium_games.gd"
	func _api() -> String:
		return "http://127.0.0.1:9/api/v1"

func _ready() -> void:
	# A script error above must not leave the game open.
	get_tree().create_timer(20.0).timeout.connect(get_tree().quit)
	var step := OS.get_environment("BLAZIUM_TEST_STEP")
	# Two nodes, because a game can have more than one. The warning is still printed once.
	for i in 2:
		var games: Node = LocalGames.new()
		games.game_uid = "11111111-1111-4111-8111-111111111111"
		games.analytics_build_id = "22222222-2222-4222-8222-222222222222"
		games.auto_refresh_config = false
		games.prefer_engine_analytics = false
		games.require_analytics_consent = step != "not_required"
		games.analytics_test_mode = step == "test_mode"
		add_child(games)
		if step == "yes" or step == "no":
			games.set_consent(step == "yes")
		games.start_session()
		games.level_start("1")
		games.level_complete("1")
		games.level_fail("1")
		games.track("boss_killed")
		games.record_standard_batch("", ["boot_ok"])
	print("consent warning: ", step, " debug=", OS.is_debug_build())
	get_tree().quit()
