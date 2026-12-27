extends RefCounted

## What a bug report may take from the log of the game.
##
## The engine writes the graphics card and more before the game starts, in a form that changes with the version. So a
## line of our own marks where the game starts, and nothing before it is ever sent. Without that line no log is sent.
## The rules are the same as in the Unity and Unreal plugins. They help, but they cannot know every format.

const GAME_START := "[Blazium] The game starts here. A bug report never sends a line above this one."
const LIMIT := 64 * 1024
const MAX_LINE := 2000

## The whole line goes, and the indented lines after it.
const LINES := "(?i)command ?line|metadata set|computer ?(name)?[\"']?\\s*[:=]|\\buser[\"']?\\s*[:=]|user ?(name|id)[\"']?\\s*[:=]|(machine|device|login|account|operating ?system) ?id" \
	+ "|\\bcpu\\b.{0,20}[:=]|\\bgpu\\b.{0,20}[:=]|processor|microcode|adapter|graphics card|driver ?(version|date)|using device|physical device"

## The first group stays.
const VALUES: Array[String] = [
	# The options of an address. A name can hold spaces, so up to the end.
	"(?i)(\\?)[\\w.%-]+=[^\"\\r\\n]*",
	"(?i)((?:secret|password|passwd|pwd|passphrase)[\"']?\\s*[:=]\\s*[\"']?)[^\"'&;\\r\\n]+",
	"(?i)((?:token|key|auth\\w*|session(?:_?id)?|ticket|credentials?|cookie|signature|\\bsig|nonce)[\"']?\\s*[:=]\\s*[\"']?)(?:(?:bearer|basic)\\s+)?[^\\s\"',;&]+",
	"(?i)(\\b(?:bearer|basic)\\s+)[\\w\\-.~+/=]{8,}",
	"(?i)()\\beyJ[\\w\\-.=]+",
	"(?i)()[\\w.+%-]+@[\\w-]+(?:\\.[\\w-]+)+",
	"(?i)([\\\\/](?:users|home)[\\\\/]+)[^\\\\/\\r\\n:*?\"<>|]+",
	# Ids, network addresses, and anything else that is long and has digits like a token.
	"(?i)()(?<![0-9a-z])[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}(?![0-9a-z])",
	"(?i)()(?<![0-9a-z])[0-9a-f]{16,}(?![0-9a-z])",
	"()(?<![\\d.])\\d{1,3}(?:\\.\\d{1,3}){3}(?![\\d.])",
	"(?i)()(?<![0-9a-z:])(?:(?:[0-9a-f]{1,4}:){5,7}[0-9a-f]{1,4}|(?:[0-9a-f]{1,4}:){1,6}(?::[0-9a-f]{1,4}){1,6})(?![0-9a-z:])",
	"(?i)()(?<![0-9a-z])(?:[0-9a-f]{2}-){5}[0-9a-f]{2}(?![0-9a-z])",
	"(?i)()(?=[a-z+=-]*\\d)[0-9a-z+=-]{32,}",
	"(?i)()(?=[a-z_+=-]*\\d)[\\w+=-]{48,}",
]

static var _start := -1

## The engine's own log file, or empty when the project writes none.
static func path() -> String:
	var file := str(ProjectSettings.get_setting_with_override("debug/file_logging/log_path"))
	if not bool(ProjectSettings.get_setting_with_override("debug/file_logging/enable_file_logging")) or not file.begins_with("user://"):
		return ""
	return file

## Marks in the log where the game starts. Only the first call counts.
static func mark_start() -> void:
	if _start >= 0 or path() == "":
		return
	var file := FileAccess.open(path(), FileAccess.READ)
	if file == null:
		return
	# The engine writes the file with a delay, so the mark can come later than this. It never comes earlier.
	_start = file.get_length()
	print(GAME_START)

static func last_lines() -> String:
	return end(path(), _start, home(), names())

static func home() -> Array[String]:
	return [OS.get_environment("USERPROFILE"), OS.get_environment("HOME")]

## The names of this computer, its user and its hardware.
static func names() -> Array[String]:
	var found: Array[String] = []
	for name in ["COMPUTERNAME", "HOSTNAME", "USERNAME", "USER", "LOGNAME", "USERDOMAIN"]:
		found.append(OS.get_environment(name))
	if FileAccess.file_exists("/etc/hostname"):
		found.append(FileAccess.get_file_as_string("/etc/hostname"))
	found.append(RenderingServer.get_video_adapter_name())
	found.append(OS.get_processor_name())
	return found

## The last lines after the mark, without what can name a person or open an account.
static func end(log_path: String, from: int, homes: Array[String], known: Array[String]) -> String:
	if log_path == "" or from < 0:
		return ""
	var file := FileAccess.open(log_path, FileAccess.READ)
	if file == null or from > file.get_length():
		return ""
	var game := _find(file, from)
	if game < 0:
		return ""
	var start := maxi(game, file.get_length() - LIMIT)
	file.seek(start)
	var bytes := file.get_buffer(mini(LIMIT, file.get_length() - start))
	# Not from the middle of a line: the first one is the rest of the mark or of another line.
	var line := bytes.find(10)
	return "" if line < 0 else clean(bytes.slice(line + 1).get_string_from_utf8(), homes, known)

static func clean(text: String, homes: Array[String], known: Array[String]) -> String:
	var drop := RegEx.create_from_string(LINES)
	var rules: Array[RegEx] = []
	for folder in homes:
		var slashes := folder.replace("\\", "/").trim_suffix("/")
		if slashes.length() > 3:
			var parts := PackedStringArray()
			for part in slashes.split("/"):
				parts.append("\\Q" + part + "\\E")
			rules.append(RegEx.create_from_string("(?i)()" + "[\\\\/]".join(parts)))
	for name in known:
		if name.strip_edges().length() > 1:
			rules.append(RegEx.create_from_string("(?i)()(?<![0-9a-z])\\Q" + name.strip_edges() + "\\E(?![0-9a-z])"))
	for pattern in VALUES:
		rules.append(RegEx.create_from_string(pattern))
	if not drop.is_valid() or not rules.all(func(rule: RegEx) -> bool: return rule.is_valid()):
		return "" # without the rules no log is sent
	var kept := PackedStringArray()
	var dropped := false
	for whole in text.split("\n"):
		var line := whole.trim_suffix("\r").left(MAX_LINE)
		dropped = drop.search(line) != null or (dropped and (line.begins_with(" ") or line.begins_with("\t")))
		if dropped:
			continue
		for rule in rules:
			line = rule.sub(line, "$1...", true)
		kept.append(line)
	return "\n".join(kept).strip_edges()

## The place after the first mark, or -1.
static func _find(file: FileAccess, from: int) -> int:
	var mark := GAME_START.to_utf8_buffer()
	var at := from
	while at < file.get_length():
		file.seek(at)
		var bytes := file.get_buffer(mini(LIMIT, file.get_length() - at))
		var found := bytes.find(mark[0])
		while found >= 0:
			if bytes.slice(found, found + mark.size()) == mark:
				return at + found + mark.size()
			found = bytes.find(mark[0], found + 1)
		if bytes.size() < LIMIT:
			return -1
		at += LIMIT - mark.size() + 1
	return -1
