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
	for i in 13800:
		many.append({"event":"first_input", "build_id": "é".repeat(128), "anonymous": false, "ms": i})
	_check(fresh.append(many.slice(0, 6000)), "first multi-byte rows")
	_check(fresh.append(many.slice(6000)), "last multi-byte rows")
	var file := FileAccess.open(fresh.path, FileAccess.READ)
	_check(file.get_length() <= Queue.BYTE_LIMIT, "5 MiB cap")
	file.close()
	_check(fresh.pending[0]["ms"] > 0 and fresh.pending.size() < 13800 and fresh.pending[-1]["ms"] == 13799, "oldest first")
	var payload := fresh.snapshot("é".repeat(49000))
	_check(payload["events"].size() == 2 and JSON.stringify(payload).to_utf8_buffer().size() <= Queue.BATCH_LIMIT, "UTF-8 byte limit")
	DirAccess.remove_absolute(fresh.path)
	print("Launch queue failures: ", failures)
	quit(int(failures != 0))
