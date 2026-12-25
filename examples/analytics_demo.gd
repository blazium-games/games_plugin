extends Control
## Example scene exercising every BlaziumGames analytics, session and consent call.
## Works in stock Godot 4.3+ and Blazium Engine (delegates to Analytics singleton when active).

const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")
@onready var blazium: GamesScript = $BlaziumGames
@onready var log_output: RichTextLabel = $Margin/Root/LogOutput
@onready var status_label: Label = $Margin/Root/StatusLabel

func _ready() -> void:
	blazium.require_analytics_consent = true
	blazium.consent_changed.connect(_on_consent_changed)
	blazium.progress_recorded.connect(_on_progress_recorded)
	blazium.progress_failed.connect(_on_progress_failed)
	blazium.events_flushed.connect(_on_events_flushed)
	blazium.analytics_data_deleted.connect(_on_data_deleted)
	_build_buttons()
	_refresh_status()
	_log("Ready. Choose consent first; no install ID or queue file exists before consent.")

func _build_buttons() -> void:
	var grid: GridContainer = $Margin/Root/Scroll/Buttons
	var actions := [
		["Accept Consent (4 choices)", _demo_accept_consent],
		["Decline Consent", _demo_decline_consent],
		["Start Session", _demo_start_session],
		["End Session", _demo_end_session],
		["Set Global Fields & Group", _demo_global_context],
		["Level Start", _demo_level_start],
		["Level Complete", _demo_level_complete],
		["Level Fail", _demo_level_fail],
		["Currency Earned", _demo_currency_earned],
		["Currency Spent", _demo_currency_spent],
		["Item Acquired", _demo_item_acquired],
		["Item Used", _demo_item_used],
		["Purchase", _demo_purchase],
		["Ad Event", _demo_ad_event],
		["Error Event", _demo_error_event],
		["Screen & UI Action", _demo_screen_and_ui],
		["Match Start & End", _demo_match],
		["Tutorial Step", _demo_tutorial],
		["Custom track()", _demo_track],
		["Run All Typed Calls", run_all_calls],
		["Flush Events", _demo_flush],
		["Reset Install ID", _demo_reset_install_id],
		["Delete My Data", _demo_delete_my_data],
	]
	for entry in actions:
		var btn := Button.new()
		btn.text = str(entry[0])
		btn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		btn.pressed.connect(entry[1])
		grid.add_child(btn)

## Exercises every typed analytics helper in sequence.
func run_all_calls() -> void:
	_demo_accept_consent()
	_demo_global_context()
	_demo_start_session()
	_demo_tutorial()
	_demo_screen_and_ui()
	_demo_level_start()
	_demo_currency_earned()
	_demo_item_acquired()
	_demo_item_used()
	_demo_currency_spent()
	_demo_purchase()
	_demo_ad_event()
	_demo_error_event()
	_demo_level_fail()
	_demo_level_start()
	_demo_level_complete()
	_demo_match()
	_demo_track()
	_demo_flush()
	_demo_end_session()

func _demo_accept_consent() -> void:
	var state := blazium.set_consent({
		"crashes": true,
		"errors": true,
		"performance": true,
		"usage": true,
	})
	_log("set_consent -> %s" % JSON.stringify(state))
	_refresh_status()

func _demo_decline_consent() -> void:
	var state := blazium.set_consent(false)
	_log("set_consent(false) -> %s" % JSON.stringify(state))
	_refresh_status()

func _demo_global_context() -> void:
	blazium.set_global_fields({"difficulty": "normal", "character": "knight"})
	blazium.set_player_group("cohort_a", "shop_layout", "v2")
	blazium.set_config_version("cfg-2026-12")
	_log("Global fields, player group, and config version updated.")

func _demo_start_session() -> void:
	var sid := blazium.start_session()
	_log("start_session -> %s (stats=%s)" % [sid, JSON.stringify(blazium.get_device_stats())])
	_refresh_status()

func _demo_end_session() -> void:
	blazium.end_session()
	_log("end_session called.")
	_refresh_status()

func _demo_level_start() -> void:
	blazium.level_start("forest_1", {"world": "overworld", "stage": "1"})
	_log("level_start('forest_1')")

func _demo_level_complete() -> void:
	blazium.level_complete("forest_1", 1250, {"world": "overworld", "stage": "1"})
	_log("level_complete('forest_1', 1250)")

func _demo_level_fail() -> void:
	blazium.level_fail("forest_1", 400, "out_of_hp", {"world": "overworld"})
	_log("level_fail('forest_1', 400, 'out_of_hp')")

func _demo_currency_earned() -> void:
	blazium.currency_earned("gold", 250, "reward", "chest_wood", {"balance": 500})
	_log("currency_earned('gold', 250)")

func _demo_currency_spent() -> void:
	blazium.currency_spent("gold", 100, "consumable", "potion_hp", {"balance": 400})
	_log("currency_spent('gold', 100)")

func _demo_item_acquired() -> void:
	blazium.item_acquired("sword_iron", "weapon", 1, "quest_reward")
	_log("item_acquired('sword_iron')")

func _demo_item_used() -> void:
	blazium.item_used("potion_hp", "consumable", 1, "combat")
	_log("item_used('potion_hp')")

func _demo_purchase() -> void:
	blazium.purchase("USD", 499, "starter_pack", "bundle", "main_shop", "blazium", "txn-demo-001")
	_log("purchase('USD', 499, 'starter_pack')")

func _demo_ad_event() -> void:
	blazium.ad_event("shown", "rewarded", "admob", "continue_screen", {"revenue": 0.04, "currency": "USD", "seconds": 30})
	blazium.ad_event("reward", "rewarded", "admob", "continue_screen")
	_log("ad_event('shown'/'reward', 'rewarded')")

func _demo_error_event() -> void:
	blazium.error_event("warning", "Shop catalog fallback used", "shop_panel.gd:42")
	_log("error_event('warning', ...)")

func _demo_screen_and_ui() -> void:
	blazium.screen("main_menu")
	blazium.ui_action("play_clicked", "main_menu")
	_log("screen('main_menu') + ui_action('play_clicked')")

func _demo_match() -> void:
	blazium.match_start("arena_2v2", "citadel", {"players": 4})
	blazium.match_end("win", 3200, 185, {"mode": "arena_2v2", "map": "citadel", "players": 4})
	_log("match_start + match_end")

func _demo_tutorial() -> void:
	blazium.tutorial_step(1, "movement", true)
	_log("tutorial_step(1, 'movement', true)")

func _demo_track() -> void:
	blazium.track("checkpoint_reached", {"zone": "cavern", "hp": 85})
	_log("track('checkpoint_reached', ...)")

func _demo_flush() -> void:
	blazium.flush_events()
	_log("flush_events() triggered.")

func _demo_reset_install_id() -> void:
	var ok := blazium.reset_install_id()
	_log("reset_install_id() -> %s" % str(ok))
	_refresh_status()

func _demo_delete_my_data() -> void:
	var res := blazium.delete_my_data()
	_log("delete_my_data() -> %s" % JSON.stringify(res))
	_refresh_status()

func _on_consent_changed(consent: Dictionary) -> void:
	_log("[signal] consent_changed: %s" % JSON.stringify(consent))
	_refresh_status()

func _on_progress_recorded(body: Dictionary) -> void:
	_log("[signal] progress_recorded: %s" % JSON.stringify(body))

func _on_progress_failed(message: String) -> void:
	_log("[signal] progress_failed: %s" % message)

func _on_events_flushed(count: int) -> void:
	_log("[signal] events_flushed: %d" % count)

func _on_data_deleted(result: Dictionary) -> void:
	_log("[signal] analytics_data_deleted: %s" % JSON.stringify(result))
	_refresh_status()

func _refresh_status() -> void:
	if status_label == null:
		return
	var consent := blazium.get_consent()
	status_label.text = "Build: %s | Session: %s | Engine Analytics: %s | Consent: %s (usage=%s)" % [
		blazium.resolve_build_id(),
		blazium.get_session_id().left(8),
		str(blazium.is_using_engine_analytics()),
		str(consent.get("status", "unset")),
		str(consent.get("usage", false)),
	]

func _log(line: String) -> void:
	if log_output != null:
		log_output.append_text(line + "\n")
