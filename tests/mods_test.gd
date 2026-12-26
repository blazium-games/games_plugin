extends SceneTree
## The mod loader and the mod kit, with a mod that this engine exports from the kit.
## Run: godot --headless --path <project> --script res://tests/mods_test.gd

const Mods := preload("res://addons/blazium_games/blazium_mods.gd")
const Kit := preload("res://addons/blazium_games/blazium_mod_kit.gd")

var _bad := 0
var _base := OS.get_user_data_dir().path_join("mods-test")


func _init() -> void:
	_run.call_deferred()


func _check(good: bool, what: String) -> void:
	if not good:
		_bad += 1
		print("FAIL ", what)


func _put(path: String, text: String) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(text)
	file.close()


## A pack with these files, and mod.json beside it when there is one.
func _mod(folder: String, id: String, files: Dictionary, about = null) -> void:
	var dir := _base.path_join(folder)
	DirAccess.make_dir_recursive_absolute(dir)
	var packer := PCKPacker.new()
	packer.pck_start(dir.path_join(id + ".pck"))
	for name in files:
		var source := _base.path_join("source-%d.txt" % str(name).hash())
		_put(source, files[name])
		packer.add_file("res://" + name, source)
	packer.flush()
	if about != null:
		_put(dir.path_join("mod.json"), about if about is String else JSON.stringify(about))


func _ids(rows: Array) -> Array:
	return rows.map(func(row: Dictionary) -> String: return row["id"])


func _reason(mods, id: String) -> String:
	for row in mods.skipped:
		if row["id"] == id:
			return row["reason"]
	return ""


func _run() -> void:
	_check(Mods.mod_folders().is_empty(), "nothing is found by itself in the editor")
	_check(Mods.new().load_all()["loaded"].is_empty(), "nothing is loaded without a folder")

	var game := _base.path_join("listing/game/sub/check.exe")
	_put(game, "")
	_check(Mods.folders_of(game) == PackedStringArray([game.get_base_dir().path_join("mods")]), "only the folder beside the program")
	_put(_base.path_join("listing/installed.path"), game)
	_check(Mods.folders_of(game).has(_base.path_join("listing/mods")), "the folder of the launcher")

	# Order, missing mods, circles and broken files.
	_mod("a/zebra", "zebra", {"mods/zebra/own.txt": "zebra"}, {"id": "zebra", "name": " Zebra ", "version": "2.1"})
	_mod("a/apple", "apple", {"mods/apple/own.txt": "apple", "mods/shared.txt": "apple", "addons/blazium_games/plugin.cfg": "bad"}, {"id": "apple", "requires": ["zebra"]})
	_mod("a", "berry", {"mods/berry/own.txt": "berry", "mods/shared.txt": "berry", ".godot/x.cfg": "x", "project.binary": "x"})
	_mod("a/late", "aaa", {"mods/aaa/own.txt": "aaa"}, {"id": "aaa", "after": ["berry", "not-there"]})
	_mod("a/lost", "lost", {"mods/lost/own.txt": ""}, {"id": "lost", "requires": ["nobody"]})
	_mod("a/lost2", "lost2", {"mods/lost2/own.txt": ""}, {"id": "lost2", "requires": ["lost"]})
	_mod("a/one", "one", {"mods/one/own.txt": ""}, {"id": "one", "requires": ["two"]})
	_mod("a/two", "two", {"mods/two/own.txt": ""}, {"id": "two", "after": ["one"]})
	_mod("a/again", "berry", {"mods/berry/own.txt": "other"})
	_mod("a/plain", "plain", {"mods/plain/own.txt": "plain"}, "{ not json")
	_put(_base.path_join("a/away/mod.json"), JSON.stringify({"id": "../away"}))
	_put(_base.path_join("a/empty/mod.json"), JSON.stringify({"id": "empty"}))
	_put(_base.path_join("a/broken/broken.pck"), "this is no pack")
	_put(_base.path_join("a/bad name/bad name.pck"), "")
	var before := FileAccess.get_file_as_string("res://addons/blazium_games/plugin.cfg")
	var mods := Mods.new()
	var result := mods.load_all(PackedStringArray([_base.path_join("a"), _base.path_join("no-folder")]))
	_check(_ids(mods.loaded) == ["berry", "aaa", "plain", "zebra", "apple"], "the order: %s" % [_ids(mods.loaded)])
	_check(result["loaded"] == mods.loaded and result["skipped"] == mods.skipped, "the answer has the same lists")
	_check(mods.loaded[3]["name"] == "Zebra" and mods.loaded[3]["version"] == "2.1", "name and version come from mod.json")
	for id in ["lost", "lost2", "one", "two", "empty", "broken", "bad name", "berry"]:
		_check(_reason(mods, id) != "", "a reason for %s" % id)
	_check(_reason(mods, "lost").contains("nobody"), "the reason names the missing mod")
	_check(mods.skipped.size() == 10, "ten are left out: %s" % [_ids(mods.skipped)])
	_check(FileAccess.get_file_as_string("res://mods/shared.txt") == "berry", "the first mod keeps its file")
	_check(FileAccess.get_file_as_string("res://addons/blazium_games/plugin.cfg") == before, "a mod cannot replace a file of the game")
	_check(mods.conflicts == [
		{"file": "res://mods/shared.txt", "first": "berry", "second": "apple", "used": "berry"},
		{"file": "res://addons/blazium_games/plugin.cfg", "first": "", "second": "apple", "used": ""},
	], "both conflicts are named: %s" % [mods.conflicts])
	mods.load_all(PackedStringArray([_base.path_join("a")]))
	_check(mods.loaded.size() == 5, "a second call loads nothing twice")

	_mod("b", "swap", {"mods/shared.txt": "swap"})
	var open := Mods.new()
	open.replace_files = true
	open.load_all(PackedStringArray([_base.path_join("b")]))
	_check(FileAccess.get_file_as_string("res://mods/shared.txt") == "swap" and open.conflicts[0]["used"] == "swap", "a mod may replace files when the game allows it")

	_kit()
	print("PASS" if _bad == 0 else "FAIL %d" % _bad)
	quit(1 if _bad else 0)


func _kit() -> void:
	_check(not Kit.write(_base.path_join("no.zip"), PackedStringArray(["res://../secret.txt"]))["ok"], "no file from outside the project")
	_check(not Kit.write(_base.path_join("no.zip"), PackedStringArray(["res://"]))["ok"], "not the whole project")
	_check(not Kit.write(_base.path_join("no.zip"), PackedStringArray(["res://nothing.gd"]))["ok"], "a wrong name is an error")
	_check(not FileAccess.file_exists(_base.path_join("no.zip")), "an error leaves no file")

	var zip := _base.path_join("kit.zip")
	var made: Dictionary = Kit.write(zip, PackedStringArray(["res://examples", "res://tests/mods_test.gd"]))
	_check(made["ok"] and "res://examples/analytics_demo.tscn" in made["files"], "the kit is saved with the chosen files")
	var reader := ZIPReader.new()
	reader.open(zip)
	var kit := _base.path_join("kit")
	for name in reader.get_files():
		if name.ends_with("/"):
			continue
		_check(not name.contains("..") and not name.begins_with("/"), "a plain name: " + name)
		_put(kit.path_join(name), reader.read_file(name).get_string_from_utf8())
	reader.close()
	var about = JSON.parse_string(FileAccess.get_file_as_string(kit.path_join("mod.json")))

	# What a modder does: export the example in the editor, and put it into the game.
	var place := _base.path_join("c/mods/example_mod")
	DirAccess.make_dir_recursive_absolute(place)
	var output := []
	OS.execute(OS.get_executable_path(), ["--headless", "--path", kit, "--import"], output, true)
	OS.execute(OS.get_executable_path(), ["--headless", "--path", kit, "--export-pack", "Linux", place.path_join("example_mod.pck")], output, true)
	_put(place.path_join("mod.json"), JSON.stringify(about))
	var files := Mods.pack_files(place.path_join("example_mod.pck"))
	_check(files.size() > 0 and not Array(files).any(func(file: String) -> bool: return not file.begins_with("res://mods/example_mod/")), "the export has only files of the mod: %s" % [files])
	if files.is_empty():
		print("\n".join(output).right(3000))
	var mods := Mods.new()
	mods.load_all(PackedStringArray([_base.path_join("c/mods")]))
	_check(_ids(mods.loaded) == ["example_mod"] and mods.conflicts.is_empty(), "the exported mod loads")
	var nodes := mods.start(root)
	_check(nodes.size() == 1 and nodes[0].name == "ExampleMod" and nodes[0].get_script() != null, "its scene starts with its script")
	_check(mods.start(root).is_empty(), "it starts once")
