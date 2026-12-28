extends SceneTree
## Headless tests for BlaziumGames remote config cache, typed getters,
## offline startup defaults, offline cached restarts, ETag/304 handling,
## config_version propagation, and declined-analytics independence.

const RemoteConfigHelper := preload("res://addons/blazium_games/blazium_remote_config.gd")
const BlaziumGamesScript := preload("res://addons/blazium_games/blazium_games.gd")

func _fail(msg: String) -> void:
	printerr("FAIL: " + msg)
	quit(1)

func _check(cond: bool, msg: String) -> void:
	if not cond:
		_fail(msg)

func _init() -> void:
	var uid := "11111111-2222-3333-4444-555555555555"

	# 1. Fresh install offline uses caller defaults.
	var fresh := RemoteConfigHelper.new()
	_check(fresh.open_cache(uid), "open_cache failed")
	fresh.clear_cache()
	_check(fresh.get_string("banner", "Default Welcome") == "Default Welcome", "fresh string default")
	_check(is_equal_approx(fresh.get_number("xp_mult", 1.5), 1.5), "fresh number default")
	_check(fresh.get_int("max_lives", 3) == 3, "fresh int default")
	_check(fresh.get_bool("hard_mode", false) == false, "fresh bool default")
	var def_json: Dictionary = fresh.get_json("shop", {"discount": 0})
	_check(int(def_json.get("discount", -1)) == 0, "fresh json default")
	_check(fresh.get_version() == "", "fresh version empty")

	# 2. Apply server response -> persists to disk and returns typed values including nested JSON.
	var reply := {
		"ok": true,
		"data": {
			"version": "v4",
			"channel": "stable",
			"values": {
				"banner": "Winter Event",
				"xp_mult": 2.5,
				"max_lives": 5,
				"hard_mode": true,
				"shop": {"discount": 25, "featured": ["frost_blade"]},
			},
		},
	}
	var changed := fresh.apply_response(reply, "\"rc-abc123\"")
	_check(changed, "first apply_response must report changed")
	_check(fresh.get_version() == "v4", "version updated to v4")
	_check(fresh.get_etag() == "\"rc-abc123\"", "etag persisted")
	_check(fresh.get_string("banner", "x") == "Winter Event", "typed string read")
	_check(is_equal_approx(fresh.get_number("xp_mult", 1.0), 2.5), "typed number read")
	_check(fresh.get_int("max_lives", 1) == 5, "typed int read")
	_check(fresh.get_bool("hard_mode", false) == true, "typed bool read")
	var shop: Dictionary = fresh.get_json("shop", {})
	_check(int(shop.get("discount", 0)) == 25, "typed json dict read")
	_check(shop.get("featured", []).size() == 1 and str(shop["featured"][0]) == "frost_blade", "typed json array read")
	# Type mismatches safely fall back to defaults.
	_check(fresh.get_number("banner", 9.0) == 9.0, "type mismatch number fallback")
	_check(fresh.get_bool("xp_mult", true) == true, "type mismatch bool fallback")
	# Applying identical response reports unchanged.
	_check(not fresh.apply_response(reply, "\"rc-abc123\""), "identical response must report unchanged")

	# 3. Returning install offline loads the persisted copy from disk without network.
	var restarted := RemoteConfigHelper.new()
	_check(restarted.open_cache(uid), "restarted open_cache failed")
	_check(restarted.get_version() == "v4", "restarted version from disk")
	_check(restarted.get_etag() == "\"rc-abc123\"", "restarted etag from disk")
	_check(restarted.get_string("banner", "Default") == "Winter Event", "restarted cached string")
	_check(restarted.get_bool("hard_mode", false) == true, "restarted cached bool")
	_check(int(restarted.get_json("shop", {}).get("discount", 0)) == 25, "restarted cached json")

	# 4. Declined analytics: URL omits rollout_key/install_id, yet cached config & getters still work.
	var node := BlaziumGamesScript.new()
	node.game_uid = uid
	node.auto_refresh_config = false
	node.require_analytics_consent = true
	node.set_consent(false)
	_check(not node.has_consent("usage"), "usage consent denied")
	_check(node._config_rollout_key() == "", "no rollout key when analytics declined")
	_check(node.get_config_string("banner", "Default") == "Winter Event", "config readable when analytics declined")
	_check(node.get_config_version() == "v4", "config_version populated from disk cache")
	_check(node._config_version == "v4", "analytics _config_version synced from cached config")

	var url := RemoteConfigHelper.build_request_url(
		"https://api.blazium.online/api/v1",
		uid,
		"1.2.0",
		"android",
		"stable",
		"en_US",
		false,
		false,
		""
	)
	_check(url.contains("/public/config?"), "public config path")
	_check(url.contains("app_id=" + uid), "app_id query param")
	_check(url.contains("build_id=1.2.0"), "build_id query param")
	_check(url.contains("platform=android"), "platform query param")
	_check(url.contains("language=en-us"), "language normalized")
	_check(not url.contains("install_id") and not url.contains("rollout_key"), "no install_id or rollout_key when declined")

	# 5. A/B experiment metadata is ignored unless allow_experiments=true (analytics consent granted).
	var ab_reply := {
		"ok": true,
		"data": {
			"version": "v5",
			"channel": "stable",
			"values": {"xp_mult": 2.5},
			"experiment_id": "exp_xp_01",
			"experiment_variant": "turbo",
			"experiments": [
				{"experiment_id": "exp_xp_01", "experiment_variant": "turbo", "is_control": false},
			],
		},
	}
	fresh.apply_response(ab_reply, "\"rc-ab-0\"", false)
	_check(fresh.get_experiment_id() == "", "experiments ignored when allow_experiments is false")
	_check(fresh.get_experiment_variant("exp_xp_01") == "", "variant empty without consent")
	fresh.apply_response(ab_reply, "\"rc-ab-1\"", true)
	_check(fresh.get_experiment_id() == "exp_xp_01", "experiment_id recorded when consented")
	_check(fresh.get_experiment_variant("exp_xp_01") == "turbo", "experiment_variant recorded when consented")

	# A restart knows the test again, because the server may answer 304. The values go when the player says no.
	var returning := RemoteConfigHelper.new()
	_check(returning.open_cache(uid), "open_cache after a restart")
	_check(returning.get_experiment_variant("exp_xp_01") == "turbo", "test known after a restart")
	var player := BlaziumGamesScript.new()
	player.game_uid = uid
	player.auto_refresh_config = false
	player.require_analytics_consent = true
	player.anonymous_analytics = false
	player.set_consent(true)
	_check(player.get_config_number("xp_mult", 1.0) == 2.5, "values of the test with consent")
	_check(player.get_experiment_variant("exp_xp_01") == "turbo", "version of the test with consent")
	_check(player._test_version == "exp_xp_01:turbo", "test version with consent")
	player.set_consent(false)
	_check(player._test_version == "", "no test version after the player said no")
	_check(player.get_active_experiments().is_empty(), "no test after the player said no")
	_check(player.get_config_number("xp_mult", 1.0) == 1.0, "no values of the test after the player said no")
	returning = RemoteConfigHelper.new()
	returning.open_cache(uid)
	_check(returning.get_experiments().is_empty() and not returning.has_key("xp_mult"), "nothing of the test stays on disk")
	player.set_player_group("", "own", "b")
	player.set_consent(false)
	_check(player._test_version == "own:b", "a version that the game set itself stays")
	player.free()

	fresh.clear_experiments()
	_check(fresh.get_experiment_id() == "", "clear_experiments wipes experiment metadata")

	# Cleanup test cache file.
	restarted.clear_cache()
	node.free()
	print("remote config plugin tests ok")
	quit(0)
