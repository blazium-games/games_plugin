extends SceneTree
## A saved sign-in goes to the password store of the system, and never onto a command line.
## A stand-in for secret-tool takes the place of the real store, so this runs on Linux only.
## Godot 4.1 and 4.2 cannot hand a text to another program. There, nothing is saved.
## Run: godot --headless --path <project> --script res://tests/session_store_test.gd

const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")
const TOKEN := "placeholder.login.token"
const TOOL := """#!/bin/sh
echo "$*" >> "%s/calls"
case "$1" in
store) cat > "%s/secret" ;;
lookup) cat "%s/secret" ;;
clear) rm -f "%s/secret" ;;
esac
"""

var _bad := 0


func _init() -> void:
	_run.call_deferred()


func _check(good: bool, what: String) -> void:
	if not good:
		_bad += 1
		print("FAIL ", what)


func _run() -> void:
	if OS.get_name() != "Linux":
		print("PASS: only on Linux")
		quit()
		return
	var folder := OS.get_user_data_dir().path_join("store").replace(" ", "-")
	DirAccess.make_dir_recursive_absolute(folder)
	var tool := folder.path_join("secret-tool")
	var file := FileAccess.open(tool, FileAccess.WRITE)
	file.store_string(TOOL % [folder, folder, folder, folder])
	file.close()
	OS.execute("chmod", ["+x", tool])
	OS.set_environment("PATH", folder + ":" + OS.get_environment("PATH"))

	var games := GamesScript.new()
	games.auto_refresh_config = false
	games.game_uid = "11111111-1111-4111-8111-111111111111"
	games.persist_session = true
	games.jwt = TOKEN
	games._save_session()
	if Engine.get_version_info()["hex"] >= 0x040300:
		_check(games._session_store() == "secret-tool", "the store is found")
		_check(FileAccess.get_file_as_string(folder.path_join("secret")) == TOKEN, "the store gets the sign-in")
		_check(games._load_session() == TOKEN, "the next start reads it")
		games._forget_saved_session()
		_check(not FileAccess.file_exists(folder.path_join("secret")), "signing out removes it")
		var calls := FileAccess.get_file_as_string(folder.path_join("calls"))
		_check(calls.contains("store") and calls.contains("clear") and not calls.contains(TOKEN), "the sign-in is on no command line")
	else:
		_check(games._session_store() == "" and games._load_session() == "", "there is no store")
		_check(not FileAccess.file_exists(folder.path_join("calls")), "nothing is saved or asked")
	games.free()
	print("PASS" if _bad == 0 else "FAIL %d" % _bad)
	quit(1 if _bad else 0)
