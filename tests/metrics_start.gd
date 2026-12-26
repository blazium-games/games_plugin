extends SceneTree

## One start of a game that measures numbers. metrics_engine_test.py runs it several times in separate
## processes and is the server. It uses only the calls of the plugin node, as a game does.

const Games = preload("res://addons/blazium_games/blazium_games.gd")
const Metrics = preload("res://addons/blazium_games/blazium_metrics.gd")

func _fail(what: String) -> void:
	printerr("FAIL: " + what)
	quit(1)

func _initialize() -> void:
	await process_frame
	var step := OS.get_environment("BLAZIUM_TEST_STEP")
	var games: Node = Games.new()
	games.game_uid = "11111111-1111-4111-8111-111111111111"
	games.auto_refresh_config = false
	games.require_analytics_consent = true
	root.add_child(games)
	if games._metrics == null:
		return _fail("no collector")
	games._metrics.api = OS.get_environment("BLAZIUM_TEST_API")
	if step == "second":
		# Nothing is measured. What the first start left behind goes out alone.
		if not FileAccess.file_exists(Metrics.STORE):
			return _fail("nothing waited for the second start")
		for i in 250:
			await create_timer(0.02).timeout
			if not FileAccess.file_exists(Metrics.STORE):
				break
		if FileAccess.file_exists(Metrics.STORE):
			return _fail("the second start did not send what waited")
	else:
		if step == "first" and games.count("shots"):
			return _fail("counted before the player answered")
		games.set_consent({"performance": true})
		for i in 3:
			if not games.count("shots", 2, "count", {"weapon": "bow"}):
				return _fail("count")
		if not (games.gauge("enemies", -4) and games.gauge("enemies", 10.5)):
			return _fail("gauge")
		for value in [12, 15, 18, 21]:
			if not games.distribution("load_time", value, "ms"):
				return _fail("distribution")
		if step == "refuse":
			games.flush_metrics()
			if not FileAccess.file_exists(Metrics.STORE):
				return _fail("nothing stored before the refusal")
			games.set_consent({"performance": false})
			if FileAccess.file_exists(Metrics.STORE):
				return _fail("the refusal left the file")
			if games.count("shots"):
				return _fail("counted after the refusal")
	# The first start ends without a flush. Leaving the game has to store what was measured.
	print("metrics start: %s ok" % step)
	quit(0)
