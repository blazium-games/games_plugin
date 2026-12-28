class_name BlaziumBugForm
extends CanvasLayer

## A ready-made "Report a bug" form. It takes a picture of the game before it opens and shows it. It is
## only sent when the player ticks it. Put it anywhere in the scene tree and call open():
##
##   var form := BlaziumBugForm.new()
##   add_child(form)
##   form.open(blazium_games)
##
## Set form_theme for your own look. Every text below goes through tr(), so a translation with the
## English text as its key is enough. It works with a mouse, touch, a keyboard and a gamepad.

signal closed
signal sent(bug_uid: String)

const SHOT_PATH := "user://blazium_bug_shot.jpg"
const LogText := preload("blazium_log_text.gd")

@export var form_theme: Theme
## Pauses the game while the form is open.
@export var pause_game := true
@export var title_text := "Report a bug"
@export var hint_text := "What happened, and what did you expect?"
@export var picture_text := "Send this picture"
@export var details_text := "Send technical details (scene, time, engine, operating system and its version, window size, language, last log lines)"
## Shown instead of details_text when open() gets a text of the game.
@export var details_note_text := "Send technical details (scene, time, engine, operating system and its version, window size, language, last log lines, and a note from the game)"
@export var send_text := "Send"
@export var cancel_text := "Cancel"
@export var close_text := "Close"
@export var sending_text := "Sending..."
@export var sent_text := "Thank you. The report was sent."
@export var saved_text := "There is no connection. The report is kept on this device and is sent later."
@export var account_text := "The account changed. Send the report again."
@export var no_picture_text := "The picture could not be sent. The report is sent without it."

var _games: Node
var _extra := ""
var _shot := ""
var _was_paused := false
var _busy := false
var _account := []
var _fields: Control
var _root: Control
var _message: TextEdit
var _picture: CheckBox
var _details: CheckBox
var _status: Label
var _send: Button
var _cancel: Button

func _init() -> void:
	layer = 120
	process_mode = Node.PROCESS_MODE_ALWAYS
	visible = false

func is_open() -> bool:
	return _root != null

## Opens the form. games is the BlaziumGames node that sends the report. extra is text of your own,
## such as the last things the player did. It is only sent when the player agrees to the details.
func open(games: Node, extra: String = "") -> void:
	if is_open() or games == null or not is_inside_tree():
		return
	_games = games
	_extra = extra
	_busy = false
	var root := Control.new()
	_root = root
	var picture := await _take_picture()
	# Closed again while the picture was taken.
	if _root != root:
		return
	_was_paused = get_tree().paused
	if pause_game:
		get_tree().paused = true
	_build(picture)
	_games.bug_reported.connect(_on_sent)
	_games.bug_report_failed.connect(_on_failed)
	_games.bug_report_saved.connect(_on_saved)
	_games.bug_report_incomplete.connect(_on_incomplete)
	visible = true
	_message.grab_focus()

func close() -> void:
	if not is_open():
		return
	if not visible:
		_root.free()
		_root = null
		return
	if is_instance_valid(_games) and _games.bug_reported.is_connected(_on_sent):
		_games.bug_reported.disconnect(_on_sent)
		_games.bug_report_failed.disconnect(_on_failed)
		_games.bug_report_saved.disconnect(_on_saved)
		_games.bug_report_incomplete.disconnect(_on_incomplete)
	_forget_picture()
	_root.queue_free()
	_root = null
	visible = false
	if pause_game:
		get_tree().paused = _was_paused
	closed.emit()

func _exit_tree() -> void:
	close()

func _forget_picture() -> void:
	if _shot != "":
		DirAccess.remove_absolute(_shot)
	_shot = ""

## The picture is taken before the form is drawn, and made small enough for a guest report (2 MiB).
func _take_picture() -> Image:
	_shot = ""
	if DisplayServer.get_name() == "headless":
		return null
	await RenderingServer.frame_post_draw
	if not is_inside_tree() or not is_open():
		return null
	var image := get_viewport().get_texture().get_image()
	if image == null or image.is_empty():
		return null
	if image.is_compressed() and image.decompress() != OK:
		return null
	image.convert(Image.FORMAT_RGB8)
	var longest := maxi(image.get_width(), image.get_height())
	if longest > 1600:
		var scale := 1600.0 / longest
		image.resize(maxi(1, int(image.get_width() * scale)), maxi(1, int(image.get_height() * scale)), Image.INTERPOLATE_BILINEAR)
	if image.save_jpg(SHOT_PATH, 0.8) != OK:
		return null
	_shot = SHOT_PATH
	return image

func _build(picture: Image) -> void:
	_root.theme = form_theme
	_root.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(_root)
	var shade := ColorRect.new()
	shade.color = Color(0, 0, 0, 0.6)
	shade.set_anchors_preset(Control.PRESET_FULL_RECT)
	_root.add_child(shade)
	var panel := PanelContainer.new()
	_root.add_child(panel)
	var margin := MarginContainer.new()
	for side in ["left", "top", "right", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 16)
	panel.add_child(margin)
	# The buttons and the answer stay in view on a small screen. Only the fields scroll.
	var outer := VBoxContainer.new()
	outer.add_theme_constant_override("separation", 12)
	margin.add_child(outer)
	var scroll := ScrollContainer.new()
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	scroll.follow_focus = true
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	outer.add_child(scroll)
	_fields = scroll
	var column := VBoxContainer.new()
	column.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	column.size_flags_vertical = Control.SIZE_EXPAND_FILL
	column.add_theme_constant_override("separation", 12)
	scroll.add_child(column)
	column.add_child(_label(title_text))
	_message = TextEdit.new()
	_message.placeholder_text = tr(hint_text)
	_message.wrap_mode = TextEdit.LINE_WRAPPING_BOUNDARY
	_message.custom_minimum_size = Vector2(0, 110)
	_message.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_message.gui_input.connect(_on_message_input)
	column.add_child(_message)
	if picture != null:
		var preview := TextureRect.new()
		preview.texture = ImageTexture.create_from_image(picture)
		preview.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
		preview.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
		preview.custom_minimum_size = Vector2(0, 140)
		preview.modulate.a = 0.25
		column.add_child(preview)
		_picture = _check(column, picture_text, false)
		_picture.toggled.connect(func(on: bool) -> void: preview.modulate.a = 1.0 if on else 0.25)
	else:
		_picture = null
	_details = _check(column, details_note_text if _extra != "" else details_text, false)
	_status = _label("")
	outer.add_child(_status)
	var row := HBoxContainer.new()
	row.alignment = BoxContainer.ALIGNMENT_END
	row.add_theme_constant_override("separation", 12)
	outer.add_child(row)
	_cancel = _button(cancel_text, close)
	row.add_child(_cancel)
	_send = _button(send_text, _on_send)
	row.add_child(_send)
	var fit := func() -> void:
		var size := _root.size
		var width := minf(560.0, size.x - 24.0)
		var height := minf(560.0 if picture != null else 380.0, size.y - 24.0)
		panel.size = Vector2(width, height)
		panel.position = (size - panel.size) / 2.0
	_root.resized.connect(fit)
	fit.call()

func _label(text: String) -> Label:
	var label := Label.new()
	label.text = text
	label.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	return label

func _button(text: String, action: Callable) -> Button:
	var button := Button.new()
	button.text = text
	button.custom_minimum_size = Vector2(110, 48)
	button.pressed.connect(action)
	return button

func _check(column: Control, text: String, on: bool) -> CheckBox:
	var box := CheckBox.new()
	box.button_pressed = on
	box.custom_minimum_size = Vector2(0, 44)
	if "autowrap_mode" in box:  # From Godot 4.3 on.
		box.text = text
		box.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		column.add_child(box)
		_show_empty_box(box)
		return box
	# A long text that cannot wrap would push the form off a small screen.
	var row := HBoxContainer.new()
	var words := _label(text)
	words.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	words.mouse_filter = Control.MOUSE_FILTER_PASS
	words.gui_input.connect(func(event: InputEvent) -> void:
		if event is InputEventMouseButton and event.pressed and event.button_index == MOUSE_BUTTON_LEFT:
			box.button_pressed = not box.button_pressed)
	row.add_child(box)
	row.add_child(words)
	column.add_child(row)
	_show_empty_box(box)
	return box

## The empty box of Godot's default theme is dark on dark. A theme with a box of its own keeps it.
func _show_empty_box(box: CheckBox) -> void:
	var icon := box.get_theme_icon("unchecked")
	if icon != ThemeDB.get_default_theme().get_icon("unchecked", "CheckBox"):
		return
	var side := maxi(icon.get_width(), 16)
	var image := Image.create(side, side, false, Image.FORMAT_RGBA8)
	image.fill(Color(0.7, 0.7, 0.7))
	var line := maxi(1, roundi(side / 12.0))
	image.fill_rect(Rect2i(line, line, side - 2 * line, side - 2 * line), Color(0.1, 0.1, 0.1))
	box.add_theme_icon_override("unchecked", ImageTexture.create_from_image(image))

## Tab and the gamepad must be able to leave the text field.
func _on_message_input(event: InputEvent) -> void:
	var step := 0
	if event is InputEventKey and event.keycode == KEY_TAB and event.pressed:
		step = -1 if event.shift_pressed else 1
	elif event is InputEventJoypadButton and event.pressed:
		step = 1 if event.button_index == JOY_BUTTON_DPAD_DOWN else -1 if event.button_index == JOY_BUTTON_DPAD_UP else 0
	if step == 0:
		return
	var next := _message.find_next_valid_focus() if step > 0 else _message.find_prev_valid_focus()
	if next != null:
		next.grab_focus()
	_message.accept_event()

func _input(event: InputEvent) -> void:
	if visible and is_open() and event.is_action_pressed("ui_cancel"):
		get_viewport().set_input_as_handled()
		close()

func _on_send() -> void:
	if _busy:
		return
	if _message.text.strip_edges() == "":
		_status.text = hint_text
		_message.grab_focus()
		return
	_busy = true
	_account = _signed_in()
	_send.disabled = true
	_status.text = sending_text
	var log := _technical_details() if _details.button_pressed else ""
	var shot := _shot if _picture != null and _picture.button_pressed else ""
	_games.report_bug(_message.text.strip_edges().left(4000), "", "", "", log, shot)

func _finish(text: String) -> void:
	_busy = false
	_status.text = text if _status.text != no_picture_text else tr(text) + "\n" + tr(no_picture_text)
	_fields.visible = false
	_status.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_send.visible = false
	_cancel.text = close_text
	_cancel.grab_focus()

## An answer for a player who signed out never comes, so the form must not wait for it.
func _signed_in() -> Array:
	return [_games.get("_login_gen"), _games.get("_steam_gen")]

func _process(_delta: float) -> void:
	if _busy and is_instance_valid(_games) and _signed_in() != _account:
		_on_failed(account_text)

## False for the answer to an older report that had been waiting on this device.
func _mine() -> bool:
	return _busy and _games.get("bug_report_was_saved") != true

func _on_sent(bug_uid: String) -> void:
	if not _mine():
		return
	_finish(sent_text)
	sent.emit(bug_uid)

func _on_saved(_report_id: String) -> void:
	if _mine():
		_finish(saved_text)

func _on_incomplete(part: String, _reason: String) -> void:
	if _busy and part == "screenshot":
		_status.text = no_picture_text

func _on_failed(message: String) -> void:
	if not _mine():
		return
	_busy = false
	_send.disabled = false
	_status.text = message
	_send.grab_focus()

## details_text names each of these, and so does the privacy policy. Change all of them together.
func _technical_details() -> String:
	var scene := get_tree().current_scene
	var lines := PackedStringArray([
		"scene: " + (scene.scene_file_path if scene != null else ""),
		"time: " + Time.get_datetime_string_from_system(true) + "Z",
		"engine: " + str(Engine.get_version_info().get("string", "")),
		"system: %s %s" % [OS.get_name(), OS.get_version()],
		"window: %s" % [get_viewport().get_visible_rect().size],
		"language: " + OS.get_locale(),
	])
	if _extra != "":
		lines.append("")
		lines.append(_extra)
	var tail: String = LogText.last_lines()
	if tail != "":
		lines.append("")
		lines.append(tail)
	return "\n".join(lines)
