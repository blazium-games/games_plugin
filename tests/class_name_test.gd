extends SceneTree

## Run once on stock Godot and once on Blazium Engine 0.9 or newer, after --import with the plugin enabled:
##   godot --headless --path . --script res://tests/class_name_test.gd

const Plugin := preload("res://addons/blazium_games/plugin.gd")
const GAMES := "res://addons/blazium_games/blazium_games.gd"

var failures := 0

func _check(cond: bool, what: String) -> void:
	if cond:
		print("PASS: " + what)
	else:
		failures += 1
		printerr("FAIL: " + what)

func _initialize() -> void:
	var on := "class_name BlaziumGames\nextends Node\n"
	var off := "#class_name BlaziumGames\nextends Node\n"
	_check(Plugin.fitted_source(on, true) == off, "a native class turns the line off")
	_check(Plugin.fitted_source(off, true) == off, "a second start changes nothing")
	_check(Plugin.fitted_source(off, false) == on, "the line comes back on another engine")
	_check(Plugin.fitted_source(on, false) == on, "stock Godot keeps the file")
	_check(Plugin.fitted_source("extends Node\n", true) == "extends Node\n", "another first line is left alone")
	_check(Plugin.fitted_source(on.replace("\n", "\r\n"), true) == off.replace("\n", "\r\n"), "Windows line ends stay")

	var longer := "class_name BlaziumGamesCustom\nextends Node\n"
	_check(Plugin.fitted_source(longer, true) == longer, "a renamed class stays")
	var path := "user://class_name_test.gd"
	_check(Plugin._replace_file(path, on) and Plugin._replace_file(path, off), "the file is written and replaced")
	_check(FileAccess.get_file_as_string(path) == off and not FileAccess.file_exists(path + ".new"), "no copy stays behind")
	DirAccess.remove_absolute(ProjectSettings.globalize_path(path))

	var native := ClassDB.class_exists("BlaziumGames")
	print("native class BlaziumGames: ", native)
	var is_global := false
	for entry in ProjectSettings.get_global_class_list():
		if str(entry["class"]) == "BlaziumGames":
			is_global = true
	_check(is_global != native, "the global name exists only when the engine does not own it")
	var script := load(GAMES) as Script
	_check(script != null and script.can_instantiate(), "blazium_games.gd loads")
	if script != null and script.can_instantiate():
		var node: Node = script.new()
		_check(node.has_method("start_login") and node.has_signal("login_failed"), "the node keeps its functions and signals")
		node.free()
	for file in ["blazium_ice", "blazium_lobby", "blazium_sapi", "blazium_service"]:
		var other := load("res://addons/blazium_games/" + file + ".gd") as Script
		_check(other != null and other.can_instantiate(), file + ".gd loads")
	print("FAILED: %d" % failures if failures > 0 else "ALL PASSED")
	quit(1 if failures > 0 else 0)
