extends SceneTree

## Which refused Scripted API calls are sent again. Our host sends a 504 in place of the service's 503 and
## names the 503 in x-do-orig-status. Any other 504 can come after the script changed something. Run:
##   godot --headless --path . --script res://tests/sapi_retry_test.gd

const Sapi := preload("res://addons/blazium_games/blazium_sapi.gd")

class LocalSapi:
	extends Sapi
	var local := ""
	func _base() -> String:
		return local

var failures := 0
var server := TCPServer.new()
var conns: Array = []
var status := ""
var body := "{}"
var messages: Array = []
var keys: Array = []
var outcome: Array = []

func _init() -> void:
	call_deferred("_main")

func _check(cond: bool, what: String) -> void:
	print(("PASS: " if cond else "FAIL: ") + what)
	if not cond:
		failures += 1

func _process(_delta: float) -> bool:
	while server.is_connection_available():
		conns.append({"peer": server.take_connection(), "text": ""})
	for conn in conns.duplicate():
		var peer: StreamPeerTCP = conn["peer"]
		peer.poll()
		if peer.get_status() == StreamPeerTCP.STATUS_CONNECTED and peer.get_available_bytes() > 0:
			conn["text"] += peer.get_utf8_string(peer.get_available_bytes())
		if not str(conn["text"]).ends_with("{}"):
			continue
		for line in str(conn["text"]).split("\r\n"):
			if line.to_lower().begins_with("idempotency-key:"):
				keys.append(line)
		peer.put_data(("HTTP/1.1 " + status + "\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" % [body.length(), body]).to_utf8_buffer())
		conns.erase(conn)
	return false

func _call(sapi: Node, answer: String) -> void:
	status = answer
	keys.clear()
	outcome.clear()
	sapi.invoke("submit", {}, {"anonymous": true})
	var until := Time.get_ticks_msec() + 20000
	while outcome.is_empty() and Time.get_ticks_msec() < until:
		await process_frame

func _main() -> void:
	if server.listen(0, "127.0.0.1") != OK:
		print("FAIL: the local service did not listen")
		quit(1)
		return
	ProjectSettings.set_setting("blazium/game/game_uid", "11111111-1111-4111-8111-111111111111")
	var sapi := LocalSapi.new()
	sapi.local = "http://127.0.0.1:%d" % server.get_local_port()
	sapi.max_retries = 2
	sapi.call_failed.connect(func(_logic, code, _key, message, _request_id) -> void:
		outcome.append(code)
		messages.append(message))
	sapi.call_completed.connect(func(_logic, code, _data, _request_id) -> void: outcome.append(code))
	root.add_child(sapi)

	await _call(sapi, "503 Service Unavailable")
	_check(keys.size() == 3 and outcome == [503], "a 503 is tried again up to the limit, %d requests" % keys.size())
	await _call(sapi, "504 Gateway Timeout\r\nx-do-orig-status: 503")
	_check(keys.size() == 3 and outcome == [504], "a 504 in place of a 503 has the same limit, %d requests" % keys.size())
	_check(keys.size() == 3 and keys[0] == keys[1] and keys[0] == keys[2], "every try has the same Idempotency-Key")
	await _call(sapi, "504 Gateway Timeout")
	_check(keys.size() == 1 and outcome == [504], "a 504 of the host is sent once, %d requests" % keys.size())
	await _call(sapi, "504 Gateway Timeout\r\nx-do-orig-status: 504")
	_check(keys.size() == 1 and outcome == [504], "a 504 of the service is sent once, %d requests" % keys.size())
	body = "<!DOCTYPE html><html><body>upstream timeout</body></html>"
	messages.clear()
	await _call(sapi, "504 Gateway Timeout\r\nContent-Type: text/html")
	_check(keys.size() == 1 and outcome == [504] and messages == ["the answer (HTTP 504) was not from the Scripted API"], "a web page in place of an answer gives a clear message: %s" % [messages])
	sapi.queue_free()
	server.stop()
	quit(1 if failures > 0 else 0)
