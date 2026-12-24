@tool
extends EditorPlugin

const SETTING := "blazium/game/game_uid"
const BUILD_ID_SETTING := "blazium/game/build_id"
const DISCORD_APP_SETTING := "blazium/discord/application_id"
const SAPI_CHANNEL_SETTING := "blazium/sapi/channel"
const ANALYTICS_CONSENT_SETTING := "blazium/analytics/require_user_consent"
const ANALYTICS_AUTO_SESSIONS_SETTING := "blazium/analytics/auto_sessions"

func _enter_tree() -> void:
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
	if not ProjectSettings.has_setting(ANALYTICS_AUTO_SESSIONS_SETTING):
		ProjectSettings.set_setting(ANALYTICS_AUTO_SESSIONS_SETTING, false)
	ProjectSettings.set_initial_value(ANALYTICS_AUTO_SESSIONS_SETTING, false)
	ProjectSettings.add_property_info({
		"name": ANALYTICS_AUTO_SESSIONS_SETTING,
		"type": TYPE_BOOL,
	})

func _exit_tree() -> void:
	pass
