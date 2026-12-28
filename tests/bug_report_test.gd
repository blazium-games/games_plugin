extends SceneTree

## Bug reports: the form that is sent, guests, a picture that cannot be sent, and reports kept on the
## device until the service answers. No real network: a local TCP server answers.
##
## Run from the repo root (import once first):
##   blazium --headless --path . --import --quit
##   blazium --headless --path . --script res://tests/bug_report_test.gd

const GamesScript := preload("res://addons/blazium_games/blazium_games.gd")
const GAME_UID := "11111111-1111-4111-8111-111111111111"
const SHOT := "user://bug_report_test.png"
const WAIT_MS := 3000

class Probe:
	extends GamesScript
	var api_base := ""
	var school: Object = null
	func _api() -> String:
		return api_base
	func _engine_analytics_singleton() -> Object:
		return school if school != null else super()

class School:
	extends RefCounted
	var restricted := true
	func is_restricted_session() -> bool:
		return restricted

var failures := 0
var _server := TCPServer.new()
var _conns: Array = []
var _base := ""

func _check(cond: bool, what: String) -> void:
	if not cond:
		failures += 1
		printerr("FAIL: " + what)

func _init() -> void:
	call_deferred("_main")

func _b64url(text: String) -> String:
	return Marshalls.raw_to_base64(text.to_utf8_buffer()).replace("+", "-").replace("/", "_").replace("=", "")

func _placeholder_jwt(subject: String) -> String:
	return _b64url('{"alg":"none"}') + "." + _b64url('{"exp":2000000000,"sub":"%s"}' % subject) + ".placeholder"

func _games() -> Probe:
	var g := Probe.new()
	g.api_base = _base
	g.game_uid = GAME_UID
	g.analytics_build_id = "build-7"
	root.add_child(g)
	return g

func _watch(g: Node) -> Array:
	var seen := []
	g.bug_reported.connect(func(uid: String): seen.append("sent:" + uid))
	g.bug_report_failed.connect(func(m: String): seen.append("failed:" + m))
	g.bug_report_incomplete.connect(func(part: String, _reason: String): seen.append("incomplete:" + part))
	g.bug_report_saved.connect(func(_id: String): seen.append("saved"))
	return seen

func _main() -> void:
	if _server.listen(0, "127.0.0.1") != OK:
		printerr("HARNESS: TCPServer.listen failed")
		quit(1)
		return
	_base = "http://127.0.0.1:%d/api/v1" % _server.get_local_port()
	var image := Image.create(4, 4, false, Image.FORMAT_RGB8)
	image.save_png(SHOT)
	await _player_and_guest()
	await _tried_again()
	await _parts_left_out()
	await _kept_and_sent_later()
	await _held_for_a_school()
	await _form()
	_log_text()
	_known_names()
	_server.stop()
	DirAccess.remove_absolute(SHOT)
	print("bug report ok" if failures == 0 else "bug report failures: %d" % failures)
	quit(1 if failures > 0 else 0)

func _player_and_guest() -> void:
	var g := _games()
	g.clear_saved_bug_reports()
	var seen := _watch(g)
	g.jwt = _placeholder_jwt("a")
	g.report_bug("Door stuck", "1.2", "", "", "the log", SHOT)
	var conn = await _wait_request("/games/%s/bugs" % GAME_UID)
	_check(conn != null, "player: request arrived")
	var h: Dictionary = conn.req.headers
	_check(str(h.get("authorization", "")) == "Bearer " + g.jwt and h.get("x-app-id") == GAME_UID and h.get("x-build-id") == "build-7", "player: headers %s" % [h.keys()])
	_check(str(h.get("idempotency-key", "")).length() == 32, "player: a retry can be recognised")
	for part in ['name="message"\r\n\r\nDoor stuck', 'name="client_version"\r\n\r\n1.2', 'name="log"\r\n\r\nthe log', 'name="os"\r\n\r\n' + OS.get_name()]:
		_check(str(conn.req.raw).contains(part.to_utf8_buffer().hex_encode()), "player: has " + part)
	_check(str(conn.req.raw).contains(FileAccess.get_file_as_bytes(SHOT).hex_encode()), "player: the picture is whole")
	_respond(conn, 201, '{"data":{"bug_uid":"bug-1"}}')
	await _until(func(): return seen.size() == 1)
	_check(seen == ["sent:bug-1"], "player: %s" % [seen])
	seen.clear()
	g.jwt = ""
	g.report_bug("Guest here")
	conn = await _wait_request("/public/bugs")
	_check(conn != null and not conn.req.headers.has("authorization") and conn.req.headers.get("x-build-id") == "build-7", "guest: public route")
	_respond(conn, 403, '{"error":{"code":4030,"message":"unknown build"}}')
	await _until(func(): return seen.size() == 1)
	_check(seen == ["failed:unknown build"] and g._saved_bugs().is_empty(), "guest: a refusal is passed on and not kept: %s" % [seen])
	g.free()

## A second try after a refusal is the same report, an account the service refuses is never sent as a
## guest, and the play session goes along only after a yes to usage events.
func _tried_again() -> void:
	var g := _games()
	var before := g.get_consent()
	var asked := g.is_consent_set()
	var seen := _watch(g)
	g.jwt = _placeholder_jwt("a")
	g._launch.session = "0123456789abcdef0123456789abcdef"
	g.set_consent({"usage": false})
	g.report_bug("Stuck")
	var conn = await _wait_request("/games/%s/bugs" % GAME_UID)
	var key := str(conn.req.headers.get("idempotency-key"))
	_check(not str(conn.req.body).contains("session_id"), "again: no play session without a yes")
	_respond(conn, 403, '{"error":{"code":4033,"message":"Reports are off for this account"}}')
	await _until(func(): return seen.size() == 1)
	_check(seen == ["failed:Reports are off for this account"] and g._saved_bugs().is_empty() and g._bug_sending.is_empty(), "again: a refused account is told, nothing is kept or sent as a guest: %s" % [seen])
	g.set_consent({"usage": true})
	g._launch.session = "0123456789abcdef0123456789abcdef"
	g.report_bug("Stuck")
	conn = await _wait_request("/bugs")
	_check(str(conn.req.headers.get("idempotency-key")) == key, "again: a second try keeps the id")
	_check(str(conn.req.body).contains('name="session_id"\r\n\r\n0123456789abcdef0123456789abcdef'), "again: the play session after a yes")
	_respond(conn, 201, '{"data":{"bug_uid":"bug-1"}}')
	await _until(func(): return seen.size() == 2)
	g.report_bug("Stuck")
	conn = await _wait_request("/bugs")
	_check(str(conn.req.headers.get("idempotency-key")) != key, "again: a stored report is done, the same text is a new one")
	_respond(conn, 422, '{"error":{"message":"no"}}')
	await _until(func(): return seen.size() == 3)
	key = str(conn.req.headers.get("idempotency-key"))
	g.jwt = _placeholder_jwt("b")
	g.report_bug("Stuck")
	conn = await _wait_request("/bugs")
	_check(str(conn.req.headers.get("idempotency-key")) != key, "again: another player has another report")
	_respond(conn, 503, "{}")
	await _until(func(): return seen.size() == 4)
	_check(seen[3] == "saved" and g._saved_bugs().size() == 1, "again: kept: %s" % [seen])
	g.set_consent({"usage": false})
	g.send_saved_bug_reports()
	conn = await _wait_request("/bugs")
	_check(conn != null and not str(conn.req.body).contains("session_id"), "again: a later no takes the play session out of a waiting report")
	_respond(conn, 201, '{"data":{"bug_uid":"bug-1"}}')
	await _until(func(): return seen.size() == 5)
	if asked:
		g.set_consent(before)
	g.free()

func _parts_left_out() -> void:
	var g := _games()
	var seen := _watch(g)
	g.jwt = _placeholder_jwt("a")
	for path in ["user://no_such.png", "C:/elsewhere/shot.png", "/elsewhere/shot.png", "user://../x.png"]:
		seen.clear()
		g.report_bug("m", "", "", "", "", path)
		var conn = await _wait_request("/bugs")
		_check(conn != null and seen == ["incomplete:screenshot"] and not str(conn.req.body).contains("screenshot"), "parts: %s is reported and the rest is sent: %s" % [path, seen])
		_respond(conn, 200, '{"data":{"bug_uid":"bug-2"}}')
		await _until(func(): return seen.size() == 2)
	seen.clear()
	g.report_bug("m", "", "", "", "first line\n" + "x".repeat(300) + "\n" + "y".repeat(512 * 1024 - 100) + "\nlast line")
	var big = await _wait_request("/bugs")
	_check(big != null and seen == ["incomplete:log"] and str(big.req.raw).contains("last line".to_utf8_buffer().hex_encode()) and not str(big.req.raw).contains("first line".to_utf8_buffer().hex_encode()), "parts: the end of a long log is sent")
	_respond(big, 200, '{"data":{"bug_uid":"bug-3"}}')
	await _until(func(): return seen.size() == 2)
	g.free()

func _kept_and_sent_later() -> void:
	var g := _games()
	var seen := _watch(g)
	g.jwt = _placeholder_jwt("a")
	g.report_bug("offline", "", "", "", "", SHOT)
	var conn = await _wait_request("/bugs")
	var key := str(conn.req.headers.get("idempotency-key"))
	_respond(conn, 503, '{"error":{"message":"try later"}}')
	await _until(func(): return seen.size() == 1)
	_check(seen == ["saved"] and g._saved_bugs() == [key], "kept: %s %s" % [seen, g._saved_bugs()])
	_check(not FileAccess.get_file_as_string(g._bug_file(key)).contains(g.jwt), "kept: no token on disk")
	g.free()
	# The next start, with somebody else signed in: it stays.
	g = _games()
	seen = _watch(g)
	g.jwt = _placeholder_jwt("b")
	g.send_saved_bug_reports()
	_check(g._bug_sending.is_empty(), "kept: not sent for another player")
	# And with the same player.
	g.jwt = _placeholder_jwt("a")
	g.send_saved_bug_reports()
	g.send_saved_bug_reports()
	conn = await _wait_request("/bugs")
	_check(conn != null and str(conn.req.headers.get("idempotency-key")) == key, "kept: the same key")
	_check(str(conn.req.raw).contains(FileAccess.get_file_as_bytes(SHOT).hex_encode()), "kept: with its picture")
	_respond(conn, 200, '{"data":{"bug_uid":"bug-4"}}')
	await _until(func(): return seen.size() == 1)
	_check(seen == ["sent:bug-4"] and g._saved_bugs().is_empty(), "kept: sent once: %s" % [seen])
	g.free()

## In a restricted session of Blazium Engine nothing that waits is sent, at no occasion. Afterwards it is.
func _held_for_a_school() -> void:
	var g := _games()
	var seen := _watch(g)
	g.report_bug("before school")
	var conn = await _wait_request("/public/bugs")
	var key := str(conn.req.headers.get("idempotency-key"))
	_respond(conn, 503, "{}")
	await _until(func(): return seen.size() == 1)
	var old := "0123456789abcdef0123456789abcdef"
	var row: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(g._bug_file(key)))
	row["time"] = Time.get_unix_time_from_system() - 7 * 24 * 60 * 60 - 60
	var file := FileAccess.open(g._bug_file(old), FileAccess.WRITE)
	file.store_string(JSON.stringify(row))
	file.close()
	_check(g._saved_bugs().size() == 2, "school: a young and an old report wait")
	g.free()
	g = Probe.new()
	g.api_base = _base
	g.game_uid = GAME_UID
	g.analytics_build_id = "build-7"
	g.school = School.new()
	root.add_child(g)
	seen = _watch(g)
	await process_frame
	_check(g._bug_sending.is_empty() and g._saved_bugs() == [key], "school: the start sends nothing and deletes what is too old")
	g.logged_in.emit("")
	g.steam_signed_in.emit("", "")
	_check(g._bug_sending.is_empty(), "school: a sign-in sends nothing")
	g.report_bug("in school")
	conn = await _wait_request("/public/bugs")
	_check(conn != null and str(conn.req.headers.get("idempotency-key")) != key, "school: a new report is sent")
	_respond(conn, 201, '{"data":{"bug_uid":"bug-5"}}')
	await _until(func(): return seen.size() == 1)
	_check(g._bug_sending.is_empty() and g._saved_bugs() == [key], "school: a report that arrived takes nothing with it")
	g._process(1.1)
	_check(g._bug_sending.is_empty(), "school: still waiting")
	g.report_bug("no connection in school")
	conn = await _wait_request("/public/bugs")
	var second := str(conn.req.headers.get("idempotency-key"))
	_respond(conn, 503, '{"error":{"message":"try later"}}')
	await _until(func(): return seen.size() == 2)
	_check(seen[1] == "failed:try later" and g._saved_bugs() == [key], "school: a new report that cannot be sent is not kept, and the player is told: %s" % [seen])
	g.report_bug("no connection in school")
	conn = await _wait_request("/public/bugs")
	_check(conn != null and str(conn.req.headers.get("idempotency-key")) == second, "school: another try is the same report")
	_respond(conn, 422, '{"error":{"message":"no"}}')
	await _until(func(): return seen.size() == 3)
	g.school.restricted = false
	g._process(1.1)
	conn = await _wait_request("/public/bugs")
	_check(conn != null and str(conn.req.headers.get("idempotency-key")) == key, "school: sent afterwards with the same key")
	_respond(conn, 201, '{"data":{"bug_uid":"bug-6"}}')
	await _until(func(): return seen.size() == 4)
	g._process(1.1)
	_check(seen == ["sent:bug-5", "failed:try later", "failed:no", "sent:bug-6"] and g._saved_bugs().is_empty() and g._bug_sending.is_empty(), "school: sent once: %s" % [seen])
	g.free()

func _form() -> void:
	var g := _games()
	g.jwt = _placeholder_jwt("a")
	var form: CanvasLayer = load("res://addons/blazium_games/blazium_bug_form.gd").new()
	root.add_child(form)
	var got := []
	form.sent.connect(func(uid: String): got.append(uid))
	form.closed.connect(func(): got.append("closed"))
	await form.open(g, "opened the chest")
	_check(form.is_open() and paused and form._message.has_focus(), "form: open, the game is paused, the text field has the focus")
	form._send.pressed.emit()
	_check(not form._busy, "form: an empty message is not sent")
	form._message.text = "Cannot leave the room"
	form._send.pressed.emit()
	form._send.pressed.emit()
	var conn = await _wait_request("/bugs")
	_check(conn != null and not str(conn.req.body).contains("chest") and form._send.disabled, "form: details need the player's yes, and one press is one report")
	_respond(conn, 422, '{"error":{"message":"Too short"}}')
	await _until(func(): return not form._busy)
	_check(form._status.text == "Too short" and form._message.text != "" and not form._send.disabled, "form: a refusal keeps the text")
	form._send.pressed.emit()
	conn = await _wait_request("/bugs")
	g.bug_report_was_saved = true
	g.bug_reported.emit("an older report")
	g.bug_report_was_saved = false
	_check(form._busy and got.is_empty(), "form: an older report does not answer for this one")
	g._new_login_session()
	await _until(func(): return not form._busy)
	_check(form._status.text == form.account_text, "form: a new sign-in does not leave it waiting")
	_respond(conn, 200, '{"data":{"bug_uid":"bug-8"}}')
	var fields := []
	for line in form._technical_details().split("\n"):
		if line == "":
			break
		fields.append(line.get_slice(": ", 0))
	_check(fields == ["scene", "time", "engine", "system", "window", "language"], "form: only these details are sent: %s" % [fields])
	# Before Godot 4.3 the words stand beside the box, because a tick box cannot wrap them there.
	var words: String = form._details.text
	if words == "":
		words = form._details.get_parent().get_child(1).text
	_check(fields.all(func(field: String) -> bool: return words.contains(field)), "form: the tick box names every detail")
	var empty: Texture2D = form._details.get_theme_icon("unchecked")
	_check(empty.get_image().get_pixel(0, 0).get_luminance() > 0.5, "form: an empty tick box has a light frame")
	form._root.size = Vector2(360, 640)
	await process_frame
	await process_frame
	var panel: Control = form._root.get_child(1)
	_check(panel.position.x >= 0.0 and panel.position.x + panel.size.x <= 360.0, "form: it fits into a narrow window: %s, %s" % [panel.position, panel.size])
	_check(words == form.details_note_text and form.details_note_text.contains("a note from the game") and form.details_text.contains("operating system and its version") and form.details_note_text.contains("operating system and its version") and not form.details_text.contains("note"), "form: the tick box names the text of the game")
	form._details.button_pressed = true
	form._send.pressed.emit()
	conn = await _wait_request("/bugs")
	_check(conn != null and str(conn.req.body).contains("opened the chest") and str(conn.req.body).contains("engine: "), "form: details are sent")
	_respond(conn, 200, '{"data":{"bug_uid":"bug-9"}}')
	await _until(func(): return not form._busy)
	_check(got == ["bug-9"] and not form._send.visible and form._cancel.has_focus(), "form: thanks the player")
	form._cancel.pressed.emit()
	_check(got == ["bug-9", "closed"] and not form.is_open() and not paused, "form: the game goes on")
	var own := ImageTexture.create_from_image(Image.create(20, 20, false, Image.FORMAT_RGBA8))
	form.form_theme = Theme.new()
	form.form_theme.set_icon("unchecked", "CheckBox", own)
	await form.open(g)
	_check(form._details.get_theme_icon("unchecked") == own, "form: the tick box of the game's own theme stays")
	form.free()
	paused = false
	g.free()

## What the form takes from the log. All names and values are invented.
func _log_text() -> void:
	var text: GDScript = load("res://addons/blazium_games/blazium_log_text.gd")
	var file := "user://bug_report_log.txt"
	var homes: Array[String] = ["C:\\Homes\\ann.lee", ""]
	var names: Array[String] = ["ANNS-DESK", "Ann Lee", "", "Invented Card 5", "Invented Chip 9"]
	var boot := "\n".join(["Engine v4.8.stable - https://example.test", "Vulkan 1.4.312 - Forward+ - Using Device #0: Invented - Invented Card 5",
		"OpenGL API 3.3.0 Invented 560.94 - Compatibility - Using Device: Invented - Invented Card 5", "Command line: --password", "  opensesame",
		"Computer name: ANNS-DESK", "Device ID: a1b2c3d4e5f60718293a4b5c6d7e8f90", ""])
	var mark: String = text.GAME_START + "\n"
	var game := "\n".join(["opened the chest", "ERROR: Invalid call. Nonexistent function 'open' in base 'Nil'.", "   at: _ready (res://door_03.gd:41)",
		"door 3 at (12.5, -3.25, 100.0), code 126, 2026-12-27 03:21:12"])
	var later := "\n".join(["", "saved C:\\Homes\\ann.lee\\save.dat for Ann Lee on anns-desk", "again c:/homes/ANN.LEE/save.dat",
		"copied E:\\Users\\ann.lee\\a.dat to /home/annlee/a.dat and /users/ann lee/b.dat", "GET https://example.test/v1/me?access_token=opensesame&x=1",
		"Authorization: Bearer opensesame1234", "session eyJhbGciOiJub25lIn0.eyJzdWIiOiJhbm4ifQ.opensesame", "api_key = 'opensesame', password: open sesame", "userId: ann",
		"joined 203.0.113.7, mail ann.lee@example.test, steam 76561190000000001, fe80::1ff:fe23:4567:890a, 0a-1b-2c-3d-4e-5f",
		"device a1b2c3d4e5f60718293a4b5c6d7e8f90 on Invented Card 5", "opaque Zq8Xw2Lm5Np7Rt1Vb4Kc9Hd3Gf6Js0Ya end"])
	var save := func(content: String) -> void:
		var out := FileAccess.open(file, FileAccess.WRITE)
		out.store_string(content)
		out.close()
	var safe := func(what: String, content: String) -> void:
		for value in ["ann", "opensesame", "open sesame", "a1b2c3d4e5", "Invented", "203.0.113", "eyJ", "76561190", "fe23", "0a-1b", "Zq8X", "560.94"]:
			_check(content.findn(value) < 0, "log: %s holds %s" % [what, value])

	save.call(boot + mark + game)
	_check(text.end(file, 0, homes, names) == game, "log: a short log has only the lines of the game, unchanged")
	_check(text.end(file, -1, homes, names) == "" and text.end(file, boot.length() + 1, homes, names) == "" and text.end(file, 1000000, homes, names) == "", "log: nobody knows where the game starts")
	save.call(boot + game)
	_check(text.end(file, 0, homes, names) == "", "log: without the mark no log is sent")

	save.call(boot + mark + game + later)
	var got: String = text.end(file, boot.length(), homes, names)
	safe.call("a short log", got)
	_check(got.begins_with(game) and got.contains("saved ...\\save.dat for ... on ...") and got.ends_with("opaque ... end"), "log: the rest stays")

	save.call(boot + "x".repeat(text.LIMIT - boot.length() - 20) + mark + game)
	_check(text.end(file, 0, homes, names) == game, "log: a mark across two reads")
	save.call(boot + mark + "another line\n".repeat(20000) + game + later)
	got = text.end(file, boot.length(), homes, names)
	safe.call("a long log", got)
	_check(got.length() > text.LIMIT / 2 and got.length() <= text.LIMIT and got.begins_with("another line\n") and got.contains(game), "log: the last lines, from the start of a line")

	got = text.clean(boot + game, homes, names)
	safe.call("the start block", got)
	_check(got.ends_with(game) and text.clean("x".repeat(5000), homes, names).length() <= 2000, "log: the lines of the game stay, and a very long line is cut")
	DirAccess.remove_absolute(file)
	_check(text.end(file, 0, homes, names) == "", "log: no file")

	# The log of this very run, when the project writes one.
	got = text.last_lines()
	for name in text.names():
		_check(name.strip_edges().length() < 2 or got.findn(name.strip_edges()) < 0, "log: the log of this run names the computer, the user or the hardware")

func _until(cond: Callable) -> void:
	var start := Time.get_ticks_msec()
	while not cond.call() and Time.get_ticks_msec() - start < WAIT_MS:
		await process_frame

func _wait_request(marker: String):
	var start := Time.get_ticks_msec()
	while Time.get_ticks_msec() - start < WAIT_MS:
		_poll_net()
		for c in _conns:
			if c.replied or c.req == null:
				continue
			if str(c.req.path).split("?")[0].ends_with(marker):
				return c
		await process_frame
	return null

func _poll_net() -> void:
	while _server.is_connection_available():
		_conns.append({"peer": _server.take_connection(), "buf": PackedByteArray(), "req": null, "replied": false})
	for c in _conns:
		if c.replied or c.req != null:
			continue
		var peer: StreamPeerTCP = c.peer
		peer.poll()
		if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			continue
		var available := peer.get_available_bytes()
		if available <= 0:
			continue
		var got: Array = peer.get_data(available)
		if int(got[0]) != OK:
			continue
		var buf: PackedByteArray = c.buf
		buf.append_array(got[1])
		c.buf = buf
		c.req = _parse_request(buf)

func _parse_request(buf: PackedByteArray):
	var split := buf.hex_encode().find("0d0a0d0a")
	if split < 0:
		return null
	split /= 2
	var text := buf.slice(0, split).get_string_from_utf8()
	var lines := text.substr(0, split).split("\r\n")
	var parts := lines[0].split(" ")
	if parts.size() < 2:
		return null
	var headers := {}
	for i in range(1, lines.size()):
		var colon := lines[i].find(":")
		if colon > 0:
			headers[lines[i].substr(0, colon).strip_edges().to_lower()] = lines[i].substr(colon + 1).strip_edges()
	var length := int(headers.get("content-length", "0"))
	var raw := buf.slice(split + 4)
	if raw.size() < length:
		return null
	return {"method": parts[0], "path": parts[1], "headers": headers, "raw": raw.hex_encode(), "body": raw.get_string_from_ascii()}

func _respond(conn, code: int, body: String) -> void:
	var reason := "OK" if code < 300 else "Error"
	var payload := body.to_utf8_buffer()
	var head := "HTTP/1.1 %d %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % [code, reason, payload.size()]
	var peer: StreamPeerTCP = conn.peer
	peer.put_data(head.to_utf8_buffer())
	peer.put_data(payload)
	conn.replied = true

## The same examples as in the test of the engine. All names and values are invented.
func _known_names() -> void:
	var text: GDScript = load("res://addons/blazium_games/blazium_log_text.gd")
	var homes: Array[String] = ["D:\\Profiles\\Mari Gold", "/root"]
	var names: Array[String] = ["Mari", "Mari Gold", "Marigold", "al", "x", "MARI-DESKTOP", "root", "user", "localhost", "Jörg"]
	for pair in [
		["Hello marigold, on Mari-Desktop.", "Hello ..., on ...."],
		["marigolds grow, Marigold_2 too", "marigolds grow, ..._2 too"],
		["/root/Main user://logs/game.log localhost", "/root/Main user://logs/game.log localhost"],
		["al sent x to Al, also AL and pal", "... sent x to Al, also AL and pal"],
		["Jörg met Jörgen and Jörgö", "... met Jörgen and Jörgö"],
		["open D:\\Profiles\\Mari Gold\\save.dat", "open ...\\save.dat"],
		["open d:/profiles/mari gold/save.dat", "open .../save.dat"],
		["{\"p\":\"D:\\\\Profiles\\\\Mari Gold\\\\x\"}", "{\"p\":\"...\\\\x\"}"],
		["D:/Profiles/Marigolden/x", "D:/Profiles/Marigolden/x"],
		["game --password hunter2 --level 3", "game --password ... --level 3"],
		["game --token abc -secret def", "game --token ... -secret ..."],
		["--api-key 'a b' --auth_token \"c d\"", "--api-key ... --auth_token ..."],
		["[\"--token\", \"abc\", \"--fullscreen\"]", "[\"--token\", ..., \"--fullscreen\"]"],
		["--password=hunter2", "--password=..."],
		["--password=ab,cd --level 3", "--password=... --level 3"],
		["--password ab,cd,ef", "--password ..."],
		["[--token, abc, --level, 3]", "[--token, ..., --level, 3]"],
		["--token=abc,--level=3", "--token=...,--level=3"],
		["--password:abc --level 3", "--password:... --level 3"],
		["--token: not found", "--token: not found"],
		["--password \"open sesame\nnext line", "--password ...\nnext line"],
		["--password='open sesame", "--password=..."],
		["--token --fullscreen", "--token --fullscreen"],
		["--keyboard fr --monkey 2", "--keyboard fr --monkey 2"],
		["Unexpected token - password reset failed", "Unexpected token - password reset failed"],
		["cpu: 9, userId: 5, door 3", "cpu: 9, userId: 5, door 3"],
	]:
		var got: String = text.clean_names(pair[0], homes, names)
		_check(got == pair[1], "names: %s became %s" % [pair[0], got])
	var form: String = text.clean("started with --password hunter2 --level 3 by Al, also x\nopen root/Main", homes, names)
	_check(form == "started with --password ... --level 3 by ..., also x\nopen .../Main", "names: the form sends %s" % form)
	var g: Node = load("res://addons/blazium_games/blazium_games.gd").new()
	_check(g._bug_log("game --password hunter2\nsteam 76561190000000001") == "game --password ...\nsteam <steam_id>", "names: report_bug cleans the log of the game")
	g.free()
