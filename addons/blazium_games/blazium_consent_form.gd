class_name BlaziumConsentForm
extends CanvasLayer

## The consent window for games made with the official Godot. It names what this game can send: without a
## crash reporter it promises no crash dump. Put it anywhere in the scene tree and call open():
##
##   var form := BlaziumConsentForm.new()
##   form.privacy_policy_url = "https://example.com/privacy"
##   add_child(form)
##   if form.should_ask($BlaziumGames):
##       form.open($BlaziumGames)
##
## Nothing is ticked before the player does it. Only a yes in this window (or in the engine's own) makes
## a record of each play session, because only the window knows which words the player read. Every text
## goes through tr(). A translation must say the same as the English text.
## It works with a mouse, touch, a keyboard and a gamepad.

signal choices_saved(choices: Dictionary)
signal cancelled

const AnalyticsHelper := preload("res://addons/blazium_games/blazium_analytics.gd")

## The approved words. When one covers more than before, raise AnalyticsHelper.WINDOW_TEXT together with
## the engine. What a crash report holds depends on who makes it, see texts(). A yes to "performance" in this
## window is only for blazium_metrics.gd: Blazium Engine takes that answer from its own window alone.
const TEXTS := {
	"crashes": ["Crash reports", "If the game crashed or did not close properly, report it with the last scene, the time, your system and the versions of the game and the engine."],
	"errors": ["Script errors", "Send script errors: the error text, where in the game's code it happened, the scene, how often and when, your system and the versions of the game and the engine."],
	"performance": ["Performance metrics", "Send summaries of what the game measures, such as loading times or frame rate, with the scene, the time, your system, the build of the game and a random number for this run, to help find slowdowns. If you also allow usage and launch health, the summaries carry the random ID of this installation."],
	"usage": ["Usage & launch health", "Send play sessions, launch health, and gameplay events with a random ID for this installation. Crash reports you send get the same ID, so a crash can be matched to its play session. If you are signed in, the game can also count your launch for its store page."],
}
## With the crash reporter of the Blazium Games extension for Godot (BlaziumCrash).
const EXTENSION_CRASHES := "After a crash or a freeze, send the crash dump, cleaned log lines and details about your computer: processor, graphics card and driver. Also report when the game did not close properly."
## With the crash reporter of Blazium Engine: the same words as in its TelemetryConsentDialog.
const ENGINE_CRASHES := "After a crash or a freeze, send the crash dump, cleaned log lines and details about your computer: language, window size and whether the window was in front, processor, graphics card and driver. Also report when the game did not close properly."
const ENGINE_ERRORS := "Send script error reports with the recent scene. They can include the same details about your computer."

@export var form_theme: Theme
## Pauses the game while the window is open.
@export var pause_game := true
@export var title_text := "Diagnostic & Usage Data"
@export_multiline var intro_text := "Choose what optional data this game may send to help improve stability and performance. You can change these choices anytime in Settings."
## The link is shown when this is an http or https address.
@export var privacy_policy_url := ""

var _games: Node
var _root: Control
var _toggles := {}
var _was_paused := false
var _can_cancel := false

func _init() -> void:
	layer = 121
	process_mode = Node.PROCESS_MODE_ALWAYS
	visible = false

func is_open() -> bool:
	return _root != null

## True when the player was never asked, or said yes to words that named less than these.
func should_ask(games: Node) -> bool:
	if not games.is_consent_set() or games.is_crash_answer_too_short():
		return true
	var consent: Dictionary = games.get_consent()
	return TEXTS.keys().any(func(cat: String) -> bool: return bool(consent[cat]) and games.get_consent_text_version(cat) < AnalyticsHelper.WINDOW_TEXT)

## The words for each category in this game: [name, description].
static func texts(crash_reporter: String) -> Dictionary:
	var words := TEXTS.duplicate(true)
	if crash_reporter == "engine":
		words["crashes"][1] = ENGINE_CRASHES
		words["errors"][1] = ENGINE_ERRORS
	elif crash_reporter == "extension":
		words["crashes"][1] = EXTENSION_CRASHES
	return words

## Opens the window. games is the BlaziumGames node that keeps the answer. Set from_settings when the
## player opened it from your settings menu: then it can be closed without an answer.
func open(games: Node, from_settings: bool = false) -> void:
	if is_open() or games == null or not is_inside_tree():
		return
	_games = games
	_can_cancel = from_settings
	_was_paused = get_tree().paused
	if pause_game:
		get_tree().paused = true
	_build()
	visible = true
	_toggles["crashes"].grab_focus()

func close() -> void:
	if not is_open():
		return
	_root.queue_free()
	_root = null
	_toggles = {}
	visible = false
	if pause_game and is_inside_tree():
		get_tree().paused = _was_paused

func _exit_tree() -> void:
	if is_open() and pause_game:
		get_tree().paused = _was_paused
	close()

func _save(choices: Dictionary) -> void:
	if not is_open() or not is_instance_valid(_games):
		return
	close()
	choices_saved.emit(_games._set_consent_from_window(choices))

func _save_all(yes: bool) -> void:
	var choices := {}
	for cat in TEXTS:
		choices[cat] = yes
	_save(choices)

func _save_ticked() -> void:
	var choices := {}
	for cat in _toggles:
		choices[cat] = _toggles[cat].button_pressed
	_save(choices)

func _cancel() -> void:
	close()
	cancelled.emit()

func _input(event: InputEvent) -> void:
	if is_open() and _can_cancel and event.is_action_pressed("ui_cancel"):
		get_viewport().set_input_as_handled()
		_cancel()

func _build() -> void:
	_root = Control.new()
	_root.theme = form_theme
	_root.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(_root)
	var shade := ColorRect.new()
	shade.color = Color(0, 0, 0, 0.58)
	shade.set_anchors_preset(Control.PRESET_FULL_RECT)
	_root.add_child(shade)
	var panel := PanelContainer.new()
	_root.add_child(panel)
	var margin := MarginContainer.new()
	for side in ["left", "top", "right", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 16)
	panel.add_child(margin)
	# The buttons stay in view on a small screen. Only the texts scroll.
	var outer := VBoxContainer.new()
	outer.add_theme_constant_override("separation", 12)
	margin.add_child(outer)
	var scroll := ScrollContainer.new()
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	scroll.follow_focus = true
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	outer.add_child(scroll)
	var column := VBoxContainer.new()
	column.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	column.add_theme_constant_override("separation", 10)
	scroll.add_child(column)
	column.add_child(_label(title_text))
	column.add_child(_label(intro_text))
	column.add_child(HSeparator.new())
	var now: Dictionary = _games.get_consent()
	var words := texts(_games.get_crash_reporter())
	for cat in words:
		var toggle := CheckButton.new()
		toggle.text = words[cat][0]
		if "autowrap_mode" in toggle:  # From Godot 4.3 on.
			toggle.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		toggle.custom_minimum_size = Vector2(0, 44)
		toggle.button_pressed = bool(now.get(cat, false))
		column.add_child(toggle)
		column.add_child(_label(words[cat][1]))
		_toggles[cat] = toggle
	var url := privacy_policy_url.strip_edges()
	if url.begins_with("https://") or url.begins_with("http://"):
		var link := LinkButton.new()
		link.text = "Privacy Policy"
		link.uri = url
		link.focus_mode = Control.FOCUS_ALL
		column.add_child(link)
	var row := HFlowContainer.new()
	row.add_theme_constant_override("h_separation", 8)
	row.add_theme_constant_override("v_separation", 8)
	outer.add_child(row)
	row.add_child(_button("Decline all", _save_all.bind(false)))
	row.add_child(_button("Save choices", _save_ticked))
	row.add_child(_button("Accept all", _save_all.bind(true)))
	if _can_cancel:
		row.add_child(_button("Cancel", _cancel))
	var fit := func() -> void:
		var area := _root.size
		var width := minf(560.0, area.x - 24.0)
		# The texts wrap, so the height they need is known only at this width.
		panel.size = Vector2(width, 0)
		var needed := column.get_combined_minimum_size().y + outer.get_combined_minimum_size().y + 48.0
		panel.size = Vector2(width, minf(needed, area.y - 24.0))
		panel.position = (area - panel.size) / 2.0
	_root.resized.connect(fit)
	column.minimum_size_changed.connect(fit, CONNECT_DEFERRED)
	fit.call()

func _label(text: String) -> Label:
	var label := Label.new()
	label.text = text
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	return label

func _button(text: String, action: Callable) -> Button:
	var button := Button.new()
	button.text = text
	button.custom_minimum_size = Vector2(116, 44)
	button.pressed.connect(action)
	return button
