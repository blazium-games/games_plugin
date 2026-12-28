@tool
extends EditorPlugin

const SETTING := "blazium/game/game_uid"
const BUILD_ID_SETTING := "blazium/game/build_id"
const DISCORD_APP_SETTING := "blazium/discord/application_id"
const SAPI_CHANNEL_SETTING := "blazium/sapi/channel"
const ANALYTICS_CONSENT_SETTING := "blazium/analytics/require_user_consent"
const ANALYTICS_AUTO_SESSIONS_SETTING := "blazium/analytics/auto_sessions"
const ERRORS_SETTING := "blazium/errors/report"
const CONFIG_AUTO_REFRESH_SETTING := "blazium/config/auto_refresh"

const GAMES_SCRIPT := "res://addons/blazium_games/blazium_games.gd"
const ModKit := preload("res://addons/blazium_games/blazium_mod_kit.gd")
const MOD_KIT_MENU := "Blazium Games: Save Mod Kit..."

var _kit_dialog: EditorFileDialog

const CLASS_LINE := "class_name BlaziumGames"
const CLASS_LINE_OFF := "#class_name BlaziumGames"

## Blazium Engine 0.9 and newer has a native class with the name BlaziumGames, and a script may not
## use the name of a native class. So the first line of blazium_games.gd is a comment there. On every
## other engine it stays a global class, and it comes back when a project returns to one.
static func fitted_source(source: String, has_native_class: bool) -> String:
	var from := CLASS_LINE if has_native_class else CLASS_LINE_OFF
	var to := CLASS_LINE_OFF if has_native_class else CLASS_LINE
	# Only the whole line: a longer name is a change of the developer.
	if source.get_slice("\n", 0).strip_edges() != from:
		return source
	return to + source.substr(from.length())

## Writes a copy first, so a full disk never leaves half a script.
static func _replace_file(path: String, text: String) -> bool:
	var copy := path + ".new"
	var file := FileAccess.open(copy, FileAccess.WRITE)
	if file == null:
		return false
	file.store_string(text)
	file.close()
	if FileAccess.get_file_as_string(copy) == text and DirAccess.rename_absolute(ProjectSettings.globalize_path(copy), ProjectSettings.globalize_path(path)) == OK:
		return true
	DirAccess.remove_absolute(ProjectSettings.globalize_path(copy))
	return false

func _fit_class_name() -> void:
	var source := FileAccess.get_file_as_string(GAMES_SCRIPT)
	var fitted := fitted_source(source, ClassDB.class_exists("BlaziumGames"))
	if source == "" or fitted == source:
		return
	if not _replace_file(GAMES_SCRIPT, fitted):
		push_error("blazium_games: cannot write " + GAMES_SCRIPT + ". Change its first line to \"" + fitted.get_slice("\n", 0).strip_edges() + "\".")
		return
	print("blazium_games: changed the first line of blazium_games.gd to fit this engine. Commit the change.")
	# A copy that was loaded before still has the old text.
	var script := load(GAMES_SCRIPT) as GDScript
	if script != null:
		script.source_code = fitted
		script.reload(true)
	var files := get_editor_interface().get_resource_filesystem()
	if files.is_scanning():
		await files.filesystem_changed
	files.update_file(GAMES_SCRIPT)

func _enter_tree() -> void:
	_fit_class_name()
	if not ProjectSettings.has_setting(SETTING):
		ProjectSettings.set_setting(SETTING, "")
	ProjectSettings.set_initial_value(SETTING, "")
	ProjectSettings.add_property_info({
		"name": SETTING,
		"type": TYPE_STRING,
		"hint": PROPERTY_HINT_PLACEHOLDER_TEXT,
		"hint_string": "Game uid from blazium.games",
	})
	if not ProjectSettings.has_setting(BUILD_ID_SETTING):
		ProjectSettings.set_setting(BUILD_ID_SETTING, "")
	ProjectSettings.set_initial_value(BUILD_ID_SETTING, "")
	ProjectSettings.add_property_info({
		"name": BUILD_ID_SETTING,
		"type": TYPE_STRING,
		"hint": PROPERTY_HINT_PLACEHOLDER_TEXT,
		"hint_string": "Optional build UID or external_id (defaults to .blazium-build.yml or version)",
	})
	if not ProjectSettings.has_setting(DISCORD_APP_SETTING):
		ProjectSettings.set_setting(DISCORD_APP_SETTING, "")
	ProjectSettings.set_initial_value(DISCORD_APP_SETTING, "")
	ProjectSettings.add_property_info({
		"name": DISCORD_APP_SETTING,
		"type": TYPE_STRING,
		"hint": PROPERTY_HINT_PLACEHOLDER_TEXT,
		"hint_string": "Discord application id allowed to proxy this game",
	})
	if not ProjectSettings.has_setting(SAPI_CHANNEL_SETTING):
		ProjectSettings.set_setting(SAPI_CHANNEL_SETTING, "stable")
	ProjectSettings.set_initial_value(SAPI_CHANNEL_SETTING, "stable")
	ProjectSettings.add_property_info({
		"name": SAPI_CHANNEL_SETTING,
		"type": TYPE_STRING,
		"hint": PROPERTY_HINT_PLACEHOLDER_TEXT,
		"hint_string": "Release channel for Scripted API calls",
	})
	if not ProjectSettings.has_setting(ANALYTICS_CONSENT_SETTING):
		ProjectSettings.set_setting(ANALYTICS_CONSENT_SETTING, false)
	ProjectSettings.set_initial_value(ANALYTICS_CONSENT_SETTING, false)
	ProjectSettings.add_property_info({
		"name": ANALYTICS_CONSENT_SETTING,
		"type": TYPE_BOOL,
	})
	if not ProjectSettings.has_setting(ERRORS_SETTING):
		ProjectSettings.set_setting(ERRORS_SETTING, false)
	ProjectSettings.set_initial_value(ERRORS_SETTING, false)
	ProjectSettings.add_property_info({
		"name": ERRORS_SETTING,
		"type": TYPE_BOOL,
	})
	if not ProjectSettings.has_setting(ANALYTICS_AUTO_SESSIONS_SETTING):
		ProjectSettings.set_setting(ANALYTICS_AUTO_SESSIONS_SETTING, false)
	ProjectSettings.set_initial_value(ANALYTICS_AUTO_SESSIONS_SETTING, false)
	ProjectSettings.add_property_info({
		"name": ANALYTICS_AUTO_SESSIONS_SETTING,
		"type": TYPE_BOOL,
	})
	if not ProjectSettings.has_setting(CONFIG_AUTO_REFRESH_SETTING):
		ProjectSettings.set_setting(CONFIG_AUTO_REFRESH_SETTING, true)
	ProjectSettings.set_initial_value(CONFIG_AUTO_REFRESH_SETTING, true)
	ProjectSettings.add_property_info({
		"name": CONFIG_AUTO_REFRESH_SETTING,
		"type": TYPE_BOOL,
	})

	if not ProjectSettings.has_setting(ModKit.FILES_SETTING):
		ProjectSettings.set_setting(ModKit.FILES_SETTING, PackedStringArray())
	ProjectSettings.set_initial_value(ModKit.FILES_SETTING, PackedStringArray())
	ProjectSettings.add_property_info({
		"name": ModKit.FILES_SETTING,
		"type": TYPE_PACKED_STRING_ARRAY,
	})
	add_tool_menu_item(MOD_KIT_MENU, _ask_mod_kit)

func _exit_tree() -> void:
	remove_tool_menu_item(MOD_KIT_MENU)
	if _kit_dialog != null:
		_kit_dialog.queue_free()
		_kit_dialog = null

func _ask_mod_kit() -> void:
	if _kit_dialog == null:
		_kit_dialog = ClassDB.instantiate("EditorFileDialog")
		_kit_dialog.file_mode = EditorFileDialog.FILE_MODE_SAVE_FILE
		_kit_dialog.access = EditorFileDialog.ACCESS_FILESYSTEM
		_kit_dialog.add_filter("*.zip", "ZIP")
		_kit_dialog.file_selected.connect(_write_mod_kit)
		get_editor_interface().get_base_control().add_child(_kit_dialog)
	_kit_dialog.current_file = "mod-kit.zip"
	_kit_dialog.popup_file_dialog()

func _write_mod_kit(path: String) -> void:
	var result: Dictionary = ModKit.write(path, ProjectSettings.get_setting(ModKit.FILES_SETTING, PackedStringArray()))
	if not result["ok"]:
		push_error("blazium_games: no mod kit was saved: %s." % result["error"])
		return
	print("blazium_games: saved the mod kit %s with %d files of the game." % [path, result["files"].size()])
	for file in result["files"]:
		print("  " + file)
