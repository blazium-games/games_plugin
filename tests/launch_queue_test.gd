extends SceneTree

## Run this from an imported test project with the addon installed.
## The fixture uses a dedicated user directory and never posts to a remote host.

const Queue = preload("res://addons/blazium_games/standard_event_queue.gd")

var failures := 0

func _check(ok: bool, what: String) -> void:
	if not ok:
		failures += 1
		printerr("FAIL: " + what)

func _initialize() -> void:
	_check(Queue.valid_build_id("0.9.83+test-release") and Queue.valid_build_id("a".repeat(64)), "registered build formats")
	_check(not Queue.valid_build_id("bad\n") and not Queue.valid_build_id("a".repeat(65)) and not Queue.valid_build_id("a b"), "reject unsupported header values")
	var web_queue := Queue.new()
	_check(web_queue.open_queue("web-launch-" + web_queue.session), "Web play queue")
	var previous: Array = []
	for i in 50:
		previous.append({"event":"quit", "build_id":"old", "anonymous":true})
	_check(web_queue.append(previous, true), "queue earlier release offline")
	_check(web_queue.append([{"event":"session_start", "build_id":"new", "anonymous":true}], true), "new Web release")
	var current: Array = web_queue.snapshot("", true)["events"]
	_check(current.size() == 1 and current[0]["build_id"] == "new", "older Web rows cannot block this build")
	_check(web_queue.acknowledge(current, {"ok":true, "count":1, "rejected":[]}), "new Web acknowledgement")
	_check(web_queue.pending.size() == 50 and web_queue.snapshot("", true).is_empty() and not web_queue.ready(), "old rows retained without a busy loop")
	_check(web_queue.append([{"event":"session_start", "build_id":"old", "anonymous":true}], true), "earlier release played again")
	_check(web_queue.snapshot("", true)["events"].size() == 51, "resume original Web build")
	DirAccess.remove_absolute(web_queue.path)
	var q := Queue.new()
	var owner := "launch-queue-test-" + q.session
	_check(q.open_queue(owner), "new queue")
	var entries := []
	for i in 100:
		entries.append({"event": "first_input", "build_id": "A", "anonymous": true, "ms": i})
	_check(q.append(entries), "persist first batch")
	_check(q.ready(), "automatic threshold")
	var restart := Queue.new()
	_check(restart.open_queue(owner) and restart.ready(), "retry at startup")
	var batch: Array = restart.snapshot("")["events"]
	_check(batch.size() == 100 and batch[0]["session_id"] == q.session, "original session and 100-row cap")
	_check(restart.append([{"event": "quit", "build_id": "B", "anonymous": true}]), "append during send")
	_check(not restart.acknowledge(batch, {"ok": true, "count": 99, "rejected": []}), "no incomplete acknowledgment")
	var bad := {"index": 2, "code": 4158, "message": "bad test event"}
	_check(not restart.acknowledge(batch, {"ok": true, "count": 98, "rejected": [bad, bad]}), "no duplicate acknowledgment")
	_check(restart.acknowledge(batch, {"ok": true, "count": 99, "rejected": [bad]}), "complete partial acknowledgment")
	_check(restart.pending.size() == 1 and restart.pending[0]["event"] == "quit", "later append kept")
	restart.retry()
	_check(not restart.ready() and restart.next_send >= Time.get_ticks_msec() + 900, "backoff")
	var stale: Dictionary = restart.pending[0].duplicate()
	stale["client_time"] = int(Time.get_unix_time_from_system()) - 8 * 86400
	var corrupt: Dictionary = restart.pending[0].duplicate()
	corrupt["client_time"] = ["bad"]
	var leaked: Dictionary = restart.pending[0].duplicate()
	leaked["device_uid"] = "must never be forwarded"
	var incomplete: Dictionary = restart.pending[0].duplicate()
	incomplete.erase("build_id")
	var injected: Dictionary = restart.pending[0].duplicate()
	injected["build_id"] = "line\\r\\nbreak".c_unescape()
	_check(restart._replace([stale, corrupt, leaked, incomplete, injected]), "persist malformed rows")
	var fresh := Queue.new()
	_check(fresh.open_queue(owner) and fresh.pending.is_empty(), "seven-day expiration and damaged file")
	var many: Array = []
	for i in 23500:
		many.append({"event":"first_input", "build_id": "v".repeat(64), "anonymous": false, "ms": i})
	_check(fresh.append(many.slice(0, 6000)), "first multi-byte rows")
	_check(fresh.append(many.slice(6000)), "last multi-byte rows")
	var file := FileAccess.open(fresh.path, FileAccess.READ)
	_check(file.get_length() <= Queue.BYTE_LIMIT, "5 MiB cap")
	file.close()
	_check(fresh.pending[0]["ms"] > 0 and fresh.pending.size() < 23500 and fresh.pending[-1]["ms"] == 23499, "oldest first")
	var mixed := Queue.new()
	mixed.path = "user://launch_queue_mixed.jsonl"
	mixed.pending = [
		{"event": "session_start", "build_id": "v1", "anonymous": true, "event_id": "a".repeat(32), "session_id": "d".repeat(32), "client_time": int(Time.get_unix_time_from_system())},
		{"event": "session_start", "build_id": "v1", "anonymous": false, "event_id": "b".repeat(32), "session_id": "d".repeat(32), "client_time": int(Time.get_unix_time_from_system())},
	]
	var named: Array = mixed.snapshot("c".repeat(32))["events"]
	_check(named[0].get("install_id") == "c".repeat(32) and not named[0].has("device_uid"), "a signed-out launch carries the install ID")
	_check(named[1].get("device_uid") == "c".repeat(32) and not named[1].has("install_id"), "a signed-in launch carries the device")
	_check(not mixed.pending[0].has("install_id") and not mixed.pending[1].has("device_uid"), "no ID in the saved queue")
	mixed.busy = false
	var bare: Array = mixed.snapshot("")["events"]
	_check(not bare[0].has("install_id") and not bare[1].has("device_uid"), "no ID without one")
	var web := fresh.snapshot("never-on-web", true)
	var bridge := Queue.bridge_request(web["events"])
	_check(bridge["launch_batch"] and bridge["partial"] and bridge["build_id"] == "v".repeat(64), "Web launch relay")
	_check(bridge["events"][0]["anonymous"] and not bridge["events"][0].has("device_uid") and not bridge["events"][0].has("install_id") and not fresh.pending[0]["anonymous"], "anonymous Web snapshot")
	_check(JSON.stringify(bridge).to_utf8_buffer().size() < 65536, "Web envelope limit")
	fresh.retry()
	var payload := fresh.snapshot("é".repeat(49000))
	_check(payload["events"].size() == 2 and JSON.stringify(payload).to_utf8_buffer().size() <= Queue.BATCH_LIMIT, "UTF-8 byte limit")
	DirAccess.remove_absolute(fresh.path)
	print("Launch queue failures: ", failures)
	quit(int(failures != 0))
