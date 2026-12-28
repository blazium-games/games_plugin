@tool
extends RefCounted
## Writes the mod kit of a game: a small project with an example mod, as a ZIP file.
## The editor plugin calls it from Project > Tools.

const FILES_SETTING := "blazium/mods/kit_files"
const ID := "example_mod"

const PROJECT := """config_version=5

[application]

config/name=%s
run/main_scene="res://mods/example_mod/main.tscn"

[rendering]

renderer/rendering_method=%s
textures/vram_compression/import_etc2_astc=true
"""

const SCENE := """[gd_scene load_steps=2 format=3]

[ext_resource type="Script" path="res://mods/example_mod/main.gd" id="1"]

[node name="ExampleMod" type="Node"]
script = ExtResource("1")
"""

const SCRIPT := """extends Node
## The game starts this scene after it loaded the mod.


func _ready() -> void:
	print("The example mod runs.")
"""

const PRESET := """[preset.%d]

name="%s"
platform="%s"
runnable=true
export_filter="all_resources"
include_filter=""
exclude_filter=%s
export_path=""

[preset.%d.options]

binary_format/architecture="x86_64"
"""

const README := """# Mod kit for %s

A mod can run code on the computer of a player. Use only what you wrote or trust.

1. Open this folder in %s. The mod needs the same engine version as the game.
2. Pick a name that no other mod has, with letters, digits, _ and -, for example ana_blue_hat. Rename the folder mods/example_mod to it. The editor changes the paths when you rename it there.
3. Write the same name as "id" in mod.json. The other lines are optional: "requires" lists mods that yours needs, and "after" lists mods that have to be loaded before yours.
4. Keep all your files in mods/<name>. The scene main.tscn in it starts the mod.
5. Open Project > Export, choose Windows or Linux, and click Export PCK/ZIP. Save the file as <name>.pck.
6. To try it, put <name>.pck and mod.json into a folder mods/<name> beside the program of the game.

Do not use class_name in a mod, because the game does not know that name. Load the script by its path.
%s
How to publish a mod: https://docs.blazium.games/docs/mods
"""


## Writes the kit. Files are res:// paths of files or folders of the game that modders may have.
## Returns {ok, error, files}.
static func write(path: String, files: PackedStringArray) -> Dictionary:
	var chosen := PackedStringArray()
	for file in files:
		if file.strip_edges() == "":
			continue
		var clean := file.strip_edges().simplify_path()
		if not clean.begins_with("res://") or clean.contains("..") or clean.trim_prefix("res://") == "":
			return {"ok": false, "error": "%s is not a file or folder in this project" % file, "files": []}
		if FileAccess.file_exists(clean):
			_add(clean, chosen)
		elif DirAccess.dir_exists_absolute(clean):
			_add_folder(clean, chosen)
		else:
			return {"ok": false, "error": "%s does not exist" % file, "files": []}
	for file in chosen:
		if file.begins_with("res://mods/%s/" % ID) or file in ["res://project.godot", "res://export_presets.cfg", "res://mod.json", "res://README.md"]:
			return {"ok": false, "error": "%s has the name of a file of the kit" % file, "files": []}

	var game := str(ProjectSettings.get_setting("application/config/name", "")).strip_edges()
	if game == "":
		game = "this game"
	var version := Engine.get_version_info()
	var engine := "%s %d.%d" % ["Blazium Engine, based on Godot" if ClassDB.class_exists("BlaziumGames") else "Godot", version["major"], version["minor"]]
	# The game has its files already, so the mod must not bring its own copies. mod.json lies beside the pack.
	var left_out := PackedStringArray(["mod.json", "README.md"])
	for file in chosen:
		left_out.append(file.trim_prefix("res://"))
	var presets := ""
	var systems := [["Windows", "Windows Desktop"], ["Linux", "Linux"]]
	for i in systems.size():
		presets += PRESET % [i, systems[i][0], systems[i][1], var_to_str(",".join(left_out)), i] + "\n"
	var about_files := ""
	if not chosen.is_empty():
		about_files = "\nThe other files in this kit belong to the game, so that your mod can use them. They are left out of the export. Changes to them do not reach the game.\n"
	var texts := {
		"project.godot": PROJECT % [var_to_str("Mod for " + game), var_to_str(str(ProjectSettings.get_setting("rendering/renderer/rendering_method", "forward_plus")))],
		"export_presets.cfg": presets,
		"mod.json": JSON.stringify({"id": ID, "name": "Example mod", "version": "1.0", "requires": [], "after": []}, "\t", false) + "\n",
		"README.md": README % [game, engine, about_files],
		"mods/%s/main.tscn" % ID: SCENE,
		"mods/%s/main.gd" % ID: SCRIPT,
	}
	var zip := ZIPPacker.new()
	if zip.open(path) != OK:
		return {"ok": false, "error": "cannot write %s" % path, "files": []}
	var good := true
	for name in texts:
		good = _put(zip, name, str(texts[name]).to_utf8_buffer()) and good
	for file in chosen:
		good = _put(zip, file.trim_prefix("res://"), FileAccess.get_file_as_bytes(file)) and good
	good = zip.close() == OK and good
	return {"ok": good, "error": "" if good else "cannot write %s" % path, "files": chosen}


static func _put(zip: ZIPPacker, name: String, bytes: PackedByteArray) -> bool:
	return zip.start_file(name) == OK and (bytes.is_empty() or zip.write_file(bytes) == OK) and zip.close_file() == OK


static func _add(file: String, chosen: PackedStringArray) -> void:
	for name in [file, file + ".import", file + ".uid"]:
		if FileAccess.file_exists(name) and not name in chosen:
			chosen.append(name)


static func _add_folder(folder: String, chosen: PackedStringArray) -> void:
	for name in DirAccess.get_files_at(folder):
		_add(folder.path_join(name), chosen)
	for name in DirAccess.get_directories_at(folder):
		if not name.begins_with("."):
			_add_folder(folder.path_join(name), chosen)
