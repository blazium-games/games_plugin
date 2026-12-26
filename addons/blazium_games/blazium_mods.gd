extends RefCounted
## Loads the mods that the player put into the "mods" folder of an installed game.
## Nothing is loaded until the game calls load_all(). A mod can run code, and the engine
## has no sandbox for it, so ask the player first and never load mods in ranked play.
##
##     var mods := preload("res://addons/blazium_games/blazium_mods.gd").new()
##     mods.load_all()
##     mods.start(self)
##
## A mod is "<id>.pck" with all its files in res://mods/<id>/. A "mod.json" beside it is optional:
##
##     {"id": "blue_hat", "name": "Blue hat", "version": "1.0", "requires": ["hats"], "after": ["coats"]}

const START_SCENE := "res://mods/%s/main.tscn"
const MANIFEST := "mod.json"
const MANIFEST_MAX := 65536
const PACK_MAGIC := 0x43504447
const PACK_FILES_MAX := 200000

## False keeps the files of the game when a mod has a file with the same name. True lets a mod
## replace them, also the scripts of the game.
var replace_files := false
## Each loaded mod in the order of loading: {id, name, version, path}.
var loaded: Array[Dictionary] = []
## Each mod that was not loaded: {id, path, reason}.
var skipped: Array[Dictionary] = []
## Each file that exists more than once: {file, first, second, used}. "" stands for the game.
var conflicts: Array[Dictionary] = []

var _owners := {}


## The folders of an exported desktop game that can hold mods: "mods" beside the program, and the
## one of the Blazium launcher, one level above "game". Empty in the editor, on phones and on the web.
static func mod_folders() -> PackedStringArray:
	if OS.has_feature("editor") or not (OS.has_feature("windows") or OS.has_feature("linux") or OS.has_feature("macos")):
		return PackedStringArray()
	return folders_of(OS.get_executable_path())


static func folders_of(program: String) -> PackedStringArray:
	var folder := program.get_base_dir()
	var found := PackedStringArray([folder.path_join("mods")])
	for level in 4:
		var above := folder.get_base_dir()
		if folder.get_file() == "game" and FileAccess.file_exists(above.path_join("installed.path")):
			found.append(above.path_join("mods"))
			break
		folder = above
	return found


## Loads every mod in these folders and in their direct subfolders. A second call only adds
## mods that are new, because the engine cannot unload a pack.
func load_all(folders: PackedStringArray = mod_folders()) -> Dictionary:
	skipped.clear()
	var waiting := {}
	for folder in folders:
		if not DirAccess.dir_exists_absolute(folder):
			continue
		_find(folder, waiting)
		for name in DirAccess.get_directories_at(folder):
			_find(folder.path_join(name), waiting)
	for mod in _sorted(waiting):
		_load(mod)
	return {"loaded": loaded, "skipped": skipped, "conflicts": conflicts}


func is_loaded(id: String) -> bool:
	return loaded.any(func(mod: Dictionary) -> bool: return mod["id"] == id)


## Adds the start scene of each loaded mod that has one, in the order of loading.
func start(parent: Node) -> Array[Node]:
	var nodes: Array[Node] = []
	for mod in loaded:
		var path: String = START_SCENE % mod["id"]
		if mod.get("started", false) or not ResourceLoader.exists(path):
			continue
		var scene := load(path) as PackedScene
		if scene == null:
			continue
		mod["started"] = true
		var node := scene.instantiate()
		parent.add_child(node)
		nodes.append(node)
	return nodes


func _find(folder: String, waiting: Dictionary) -> void:
	var about := {}
	var manifest := folder.path_join(MANIFEST)
	if FileAccess.file_exists(manifest):
		about = _read_manifest(manifest)
		if about.has("reason"):
			_skip("", manifest, about["reason"])
			about = {}
		elif not FileAccess.file_exists(folder.path_join(about["id"] + ".pck")):
			_skip(about["id"], manifest, "%s.pck is not beside mod.json" % about["id"])
			about = {}
	for file in DirAccess.get_files_at(folder):
		if file.get_extension().to_lower() != "pck":
			continue
		var id := file.get_basename()
		var path := folder.path_join(file)
		if not _is_id(id):
			_skip(id, path, "the name may only have letters, digits, _ and -")
		elif waiting.has(id):
			_skip(id, path, "there is another mod with this name")
		elif not is_loaded(id):
			var mod := {"id": id, "name": id, "version": "", "requires": [], "after": []}
			if about.get("id", "") == id:
				mod = about
			mod["path"] = path
			waiting[id] = mod


func _read_manifest(path: String) -> Dictionary:
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null or file.get_length() > MANIFEST_MAX:
		return {"reason": "mod.json cannot be read"}
	var json := JSON.new()
	if json.parse(file.get_as_text()) != OK or not json.data is Dictionary:
		return {"reason": "mod.json is not valid JSON"}
	var data: Dictionary = json.data
	if not data.get("id") is String or not _is_id(data["id"]):
		return {"reason": "mod.json needs an id of letters, digits, _ and -"}
	var mod := {"id": data["id"], "name": data["id"], "version": ""}
	for key in ["name", "version"]:
		if data.get(key) is String and data[key].strip_edges() != "":
			mod[key] = data[key].strip_edges().left(100)
	for key in ["requires", "after"]:
		mod[key] = []
		if data.has(key) and not data[key] is Array:
			return {"reason": "%s in mod.json has to be a list" % key}
		for other in data.get(key, []):
			if not other is String or not _is_id(other):
				return {"reason": "%s in mod.json has a name that is not valid" % key}
			mod[key].append(other)
	return mod


## Mods that others need come first. Without a rule the order is by name, so it is the same
## on every computer.
func _sorted(waiting: Dictionary) -> Array:
	# Take out what misses a mod, again and again, because another mod can need that one.
	var changed := true
	while changed:
		changed = false
		for id in waiting.keys():
			for other in waiting[id]["requires"]:
				if not waiting.has(other) and not is_loaded(other):
					_skip(id, waiting[id]["path"], "it needs the mod %s" % other)
					waiting.erase(id)
					changed = true
					break
	var order := []
	var ids := waiting.keys()
	ids.sort()
	while not ids.is_empty():
		var next := ""
		for id in ids:
			if not (waiting[id]["requires"] + waiting[id]["after"]).any(func(other: String) -> bool: return other in ids):
				next = id
				break
		if next == "":
			for id in ids:
				_skip(id, waiting[id]["path"], "its order in mod.json goes in a circle, or it waits for a mod in one")
			break
		ids.erase(next)
		order.append(waiting[next])
	return order


func _load(mod: Dictionary) -> void:
	for other in mod["requires"]:
		if not is_loaded(other):
			_skip(mod["id"], mod["path"], "it needs the mod %s" % other)
			return
	var files := pack_files(mod["path"])
	var twice: Array[Dictionary] = []
	for file in files:
		if _owners.has(file) or FileAccess.file_exists(file):
			var first: String = _owners.get(file, "")
			twice.append({"file": file, "first": first, "second": mod["id"], "used": mod["id"] if replace_files else first})
	if not ProjectSettings.load_resource_pack(mod["path"], replace_files):
		_skip(mod["id"], mod["path"], "the engine cannot read the pack")
		return
	for file in files:
		if replace_files or not (_owners.has(file) or twice.any(func(row: Dictionary) -> bool: return row["file"] == file)):
			_owners[file] = mod["id"]
	conflicts.append_array(twice)
	loaded.append({"id": mod["id"], "name": mod["name"], "version": mod["version"], "path": mod["path"]})


func _skip(id: String, path: String, reason: String) -> void:
	skipped.append({"id": id, "path": path, "reason": reason})
	push_warning("blazium_games: the mod %s was not loaded: %s." % [path, reason])


static func _is_id(id: String) -> bool:
	if id == "" or id.length() > 64:
		return false
	for letter in id:
		if not letter in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-":
			return false
	return true


## The files in a pack, without those that every project has. Empty when the list is encrypted
## or in a format that this version does not know.
static func pack_files(path: String) -> PackedStringArray:
	var found := PackedStringArray()
	var file := FileAccess.open(path, FileAccess.READ)
	if file == null or file.get_32() != PACK_MAGIC:
		return found
	var format := file.get_32()
	if format < 2 or format > 4:
		return found
	file.seek(20)
	if file.get_32() & 1:
		return found
	file.get_64()
	if format >= 3:
		file.seek(file.get_64())
	else:
		file.seek(file.get_position() + 64)
	var count := file.get_32()
	if count > PACK_FILES_MAX:
		return found
	for i in count:
		var size := file.get_32()
		if size > 4096 or file.get_position() + size > file.get_length():
			return found
		var name := file.get_buffer(size).get_string_from_utf8().trim_prefix("res://")
		file.seek(file.get_position() + 36)
		if name != "" and name != "project.binary" and not name.begins_with(".godot/"):
			found.append("res://" + name)
	return found
