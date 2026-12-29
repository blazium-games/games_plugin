# Blazium Games for Godot

Godot 4.1+ addon for [Blazium Games](https://blazium.games), a game publishing platform operated by Divine Games, Inc. It handles sign-in, lobbies, peer connections, Steam sign-in, bug reports, ownership, achievements, stats, persistent analytics and sessions, presence, patch notices, item transfer, and server progress. It does not ship the native library.

For reports of native crashes, add the [native extension](https://github.com/blazium-games/games_godot) beside this addon. It does not replace the addon. For a new project, its `blazium_games_godot-<version>.zip` has both.

## Install

Download `blazium_games-<version>.zip` from [Releases](https://github.com/blazium-games/games_plugin/releases), or copy `addons/blazium_games` from this repository. Enable the plugin and set the project setting `blazium/game/game_uid` to the project id. Works on stock Godot 4.1 and newer, as well as Blazium Engine. Godot 4.1 and 4.2 need addon 1.13.0 or newer. There, a sign-in is not kept between runs (see [Player sign-in outside the launcher](#player-sign-in-outside-the-launcher)).

Blazium Engine 0.9 and newer has a native class with the name `BlaziumGames`, and a script may not use the name of a native class. When the plugin is enabled there, it turns the first line of `blazium_games.gd` into a comment and prints a message. Commit that change. The node, its signals and its functions stay the same, so `$BlaziumGames` works on every engine. When the project goes back to Godot, the plugin restores the line. If you copied the addon and did not enable the plugin, change the first line to `#class_name BlaziumGames` yourself.

On Blazium Engine 0.9 and newer, the plain name `BlaziumGames` in your code means the native class. To name the type of the addon's node on every engine, load it by path:

```gdscript
const Games := preload("res://addons/blazium_games/blazium_games.gd")
@onready var games: Games = $BlaziumGames
```

`server_progress` is the only progress call that uses `await`. Every other call returns through a signal (and `request_scoped_token`, `request_chat_token`, and `merge_status` use `await`). `socket_item`, `unsocket_item`, `set_item_stats`, and `use_item` fail on a player session.

The long guide is [Engines](https://docs.blazium.games/docs/engines).

## Analytics, typed events, sessions and consent

Custom, built-in, and launch events share one persistent disk queue under `user://` and send to `POST /api/v1/public/events` with `X-App-Id` and `X-Build-Id`. No player sign-in or paid plan is required.

- **Build ID auto-detection:** set `analytics_build_id`, export with `.blazium-build.yml`, or configure `blazium/game/build_id`, `application/analytics/build_id`, or `application/config/version`. Callers do not need to pass a build ID on every event.
- **Blazium Engine delegation:** when running on Blazium Engine with its built-in `Analytics` module enabled, the plugin automatically delegates analytics calls to the `Analytics` singleton so events are never sent twice.
- **Durable delivery:** events are written to disk first with a stable 32-hex `event_id` and `partial: true`, survive process restarts and account switches, and flush every 30 seconds, at 50 queued events, on pause, and on quit (using `fetch(..., { keepalive: true })` / `sendBeacon` on Web hide/unload). Each request is capped at 100 events and 256 KiB (48 KiB through the Web play bridge). The local queue retains up to 5 MiB for 7 days and evicts free events before sessions and purchases when full. Retries follow `Retry-After` and exponential backoff with jitter, keeping events on 429/5xx/network failures and dropping only rows the service explicitly rejected.
- **Test mode in the editor:** events go out at once as tests, and the Output panel says for each one whether it was accepted, and names a misspelled field or an unregistered event. A test never counts as a player. Set `test_events_in_editor = false` to turn it off, or `analytics_test_mode = true` to test an exported build.
- **Consent & privacy:** call `set_consent(bool)` or `set_consent({"crashes": ..., "errors": ..., "performance": ..., "usage": ...})`. Choices are saved under `user://`. When `require_analytics_consent` (or `blazium/analytics/require_user_consent`) is enabled, no analytics are stored or sent before a choice is made. The request for the remote settings of your game does not wait for a choice: at the start and every five minutes the addon sends the project ID, the build, the platform, the channel and the language, without an install ID, and saves the settings it gets. After a yes to `usage` it also says whether the player is new and, with `anonymous_analytics = false`, sends a one-way hash of the install ID. The project setting `blazium/config/auto_refresh = false` turns these requests off. No install ID file (`user://blazium_device.cfg`) is created before usage consent. Declining usage consent, calling `reset_install_id()`, or calling `delete_my_data()` immediately deletes the local queue, install ID file, and local analytics state. Blazium Engine 0.9.125 and newer requires consent by default. While you develop, the addon prints one warning per run when an event is dropped because the player was never asked.
- **Consent window of Blazium Engine:** a no in the engine's `TelemetryConsentDialog` always stops the addon in that category and deletes what waits there. This is new in 1.7.3: versions 1.3.0 to 1.7.2 did not read that answer and could go on sending. A later yes through `set_consent()` counts again. From 1.8.0 on, a yes in the window also starts the addon, when the window names what the addon sends. The newest answer counts, from the window or from `set_consent()`. In Blazium Engine 0.9.149 and older the window does not name it, so connect `choices_saved` to `set_consent()` there.
- **Ready-made consent window:** `BlaziumConsentForm` names what your game can send. Without a crash reporter that is no crash dump, no log and no details of the computer. With the [extension for Godot](https://github.com/blazium-games/games_godot), or the crash reporter of Blazium Engine, it names them. A game that gets the extension later asks again, and sends no crash dump before that. If your game calls `set_consent(true)` or `set_consent({"crashes": true})` itself, for example with a saved setting at every start, call `should_ask()` first: such a call counts as a new yes, also to crash dumps. Nothing is ticked before the player does it. `should_ask()` is true for a player who was never asked, and for one who said yes to words that named less. In Blazium Engine, use its own `TelemetryConsentDialog`.

  ```gdscript
  var form := BlaziumConsentForm.new()
  form.privacy_policy_url = "https://example.com/privacy"
  add_child(form)
  if form.should_ask($BlaziumGames):
      form.open($BlaziumGames)
  # From your settings menu, where the player can also close it:
  form.open($BlaziumGames, true)
  ```

- **Play sessions:** from 1.12.0 on, the Sessions page can show each run of the game: when it started, how long it lasted, how it ended and how many errors it had. It needs three things: `anonymous_analytics = false`, a running session (`start_session()` or `auto_manage_sessions`), and a yes to `usage` in the consent window. A yes through `set_consent()`, or one from before 1.12.0, is not enough, because its words did not name the record. The yes starts a new session. About once a minute the addon then says that the game still runs, with the current scene and, with `report_errors`, the number of script errors. This sign is never saved, and it does not count as an event. There are no such records in the editor and in the browser. `is_play_session_agreed()` tells you whether they are on.
- **Launch health of a build:** the [Builds tab](https://docs.blazium.games/docs/crash-reporting#standard-events) counts devices by their random install ID. By default the addon sends none. Set `anonymous_analytics = false`, and the ID goes along for players who accepted `usage`, signed in or not. The service keeps only a hash of it.
- **Launches that count for the store:** the [launch health](https://docs.blazium.games/docs/crash-reporting#launches-that-count-for-the-store) on a store page counts signed-in players only. Set `anonymous_analytics = false`, sign the player in before `start_session()`, and send `boot_ok` (`auto_manage_sessions` does it, or call `record_standard_batch(build_id, ["boot_ok"])`). When the player has agreed with `set_consent`, their launch events carry a short-lived `events` token that proves the sign-in. The token is never written to disk. Everyone else's events are sent as before, and so are events kept from an earlier run or an earlier sign-in. In a browser, in a debug build and with the Blazium Engine's own `Analytics`, no token is sent yet.
- **Settings for a group of players:** when a developer gives a group of players another setting or test, the addon asks for the settings again with the short-lived `events` token of this game (from 1.10.0 on). It does so only when the game has such a setting, the player is signed in and `usage` is accepted with `anonymous_analytics = false`. The service then only counts players who confirmed that they are 18 or older. These values are never saved on the device, and signing out or a no ends them. In Web exports it works from 1.11.0 on, for a player who is signed in on the page.
- **Sessions & device stats:** call `start_session()` / `end_session()` (or set `auto_manage_sessions = true`; when consent is needed, the session starts with the player's yes to `usage`). If a prior run ended without closing, the next `start_session()` emits the previous session's `session_end` using its last known timestamp. Pauses longer than 30 minutes roll over into a new session on resume. Per-level attempts, session count, and total playtime are tracked locally.
- **Typed helpers:**
  - `track(event_name, fields, opts)`
  - `level_start(level, extra)`, `level_complete(level, score, extra)`, `level_fail(level, score, reason, extra)`
  - `currency_earned(currency, amount, item_type, item_id, extra)`, `currency_spent(currency, amount, item_type, item_id, extra)`
  - `item_acquired(item_id, item_type, amount, source, extra)`, `item_used(item_id, item_type, amount, source, extra)`
  - `purchase(currency, amount_cents, item_id, item_type, place, store, transaction_id, extra)`
  - `ad_event(action, ad_type, network, placement, extra)`
  - `error_event(severity, message, where, extra)`
  - `screen(screen_name, extra)`, `ui_action(action_name, screen_name, extra)`
  - `match_start(mode, map_name, extra)`, `match_end(result, score, seconds, extra)`, `tutorial_step(step, step_name, completed, extra)`
  - `set_global_fields(fields)`, `set_player_group(group, experiment, variant)`, `set_config_version(version)`, `flush_events()`
- **Signed-in player-identified route:** set `use_signed_in_events = true` (or pass `{"signed_in": true}` to `track()`) when you explicitly need player-identified progress events routed through `/private/player/progress`.
- **Legacy helpers:** `record_event`, `queue_event`, `record_standard_events` (queues one named launch milestone, default `"session_start"`), `record_standard_batch`, `flush_standard_events`, and `clear_standard_events` remain supported for existing projects.
- **Example scene:** open `examples/analytics_demo.tscn` to test every call interactively.

```gdscript
$BlaziumGames.set_consent({"crashes": true, "errors": true, "performance": true, "usage": true})
$BlaziumGames.start_session() # leave this out with auto_manage_sessions, or two sessions are counted
$BlaziumGames.level_start("forest_1")
$BlaziumGames.level_complete("forest_1", 1250)
$BlaziumGames.currency_earned("gold", 100, "reward", "chest")
$BlaziumGames.flush_events()
```

## Script errors and unclean exits

Turn on `blazium/errors/report` in the project settings, or set `report_errors = true` before the node enters the tree. It is off by default.

- **Script errors** (Godot 4.5 and newer): the file, line, function, call stack and scene. An error in every frame is one entry with a count.
  - **Debug exports** report every script error, such as a wrong index or a call on `null`.
  - **Release exports** report `push_error()` and errors the engine prints while a script runs. The engine leaves out the checks for the other script errors there, so they cannot be counted. Turn on `debug/settings/gdscript/always_track_call_stacks`, because without it release exports have no call stack and the entry is dropped.
- **Unclean exits** (every version): a run that crashed, was ended from outside or lost power is counted at the next start, with its last scene and build. There is no stack.
- **Not captured:** the stack of a native crash. For that, add the [native extension](https://github.com/blazium-games/games_godot) (Godot 4.1 to 4.8). These reports never name the player, the installation or the play session.
- **Consent:** script errors follow `errors`, unclean exits follow `crashes`. The text of an error is sent only after the player accepted `errors` with `set_consent()`. A no deletes what waits on the device for that choice.
- **Sending:** once a minute to `POST /api/v1/public/errors`. A batch keeps its id until the service answered, also after a restart, so it counts once.
- It does nothing in the editor, in the browser player (the page asks the player itself), and with the script error collection of Blazium Engine.

## Custom metrics

Measure numbers of your own, such as shots fired or loading time, and compare them between builds:

```gdscript
$BlaziumGames.set_metric_attributes({"difficulty": "hard"})
$BlaziumGames.count("shots_fired", 1, "count", {"weapon": "bow"})
$BlaziumGames.gauge("enemies_alive", 12)
$BlaziumGames.distribution("level_load_time", 840, "ms")
```

- `count` adds up, `gauge` is a level that goes up and down, and `distribution` gives you percentiles. A metric keeps the kind and the unit it was first sent with.
- Attributes are text, numbers, `true` or `false`, up to 8 for each metric. Use a few fixed values, and never a name, an email or an account ID.
- The values are summed up on the device and sent every 5 minutes to `POST /api/v1/public/metrics`. What could not be sent waits in `user://blazium_metrics.json` for up to 7 days. `flush_metrics()` sends at once.
- **Consent:** metrics follow `performance`. A no deletes what waits on the device. With `require_analytics_consent`, nothing is kept before the player answers.
- **Devices:** the service compares two builds only when it knows of 20 devices in each. For that, set `anonymous_analytics = false`, and the random install ID goes along for players who accept `usage`. Without it you still see every value by build.
- If your game knows that a child is playing, call `set_consent(false)`.
- A call returns `false` when the value is not counted. The Output panel says why, once for each reason.

## Scripted API

`BlaziumSapi.invoke(logic, args, opts)` calls `https://sapi.blazium.online/v1/{game_uid}/{logic}` (`call_logic` is kept as an alias). Results come on `call_completed` and `call_failed`. A signed-in call sends a short-lived token for this game that `BlaziumGames.request_scoped_token("sapi")` asked for; the login token and the Steam session are never sent. A native game asks games_service with its login, or with the Steam session for a Steam-only player. A browser game has no login, so it asks the play origin that served it with `POST /blazium/token`. A 429 or 503 is retried with the same `Idempotency-Key`, also when our host turned the 503 into a 504. Any other 504 is not retried, because the script may already have changed something. A 401 asks for a fresh token once. Pass `{"anonymous": true}` for logic marked `auth = anonymous`.

```gdscript
var reply: Dictionary = await $BlaziumGames.request_scoped_token("lobby")
if reply.ok:
    lobby.create_lobby(reply.token, "")  # "" is the lobby type set for your game. A lobby token works for create, join and read only.
$BlaziumSapi.invoke("score_submit", {"score": 10})
```

When the server refuses `send_chat` with `CHAT_REJECTED`, `BlaziumLobby` emits `chat_rejected(code, message)`. The player stays in the lobby. For compatibility, `lobby_failed(message)` follows with the same text. Show the refusal once. Only show a failed join while waiting for a join. This applies to the addon on its own and to the copy bundled with the Godot extension.

In a browser, `create_lobby` and `join_lobby` go through the page that runs your game, and the same signals report the result. There is nothing to set up for that since 1.16.0: the addon makes the node that talks to the page itself, once for the whole game. In 1.15.0 and older, every call to the page needs the autoload described below. The page uses its own sign-in, so the first argument is not used. The player must be signed in: a guest gets `lobby_failed`. The lobby always has the type set for your game. A create or join that still waits ends without a signal when the game calls `leave_lobby` or another player signs in, so do not only `await lobby.lobby_created`. When your lobby script sets a player's presence, a browser game passes it on with one Scripted API call each time.

**When you update a browser game that has no `BlaziumBridge` autoload to 1.16.0:** calls that ended in `NO_HOST` before now reach the page. If your game makes them, check that you want what they do:

- `unlock_achievement`, `set_stat`, `set_presence` and `transfer_item` write to the account of the signed-in player.
- `start_login()` opens the sign-in window of the page.
- `logout()` signs the player out of the play page, not only out of your game.
- `report_bug` sends the report.
- With `use_signed_in_events = true`, or `{"signed_in": true}` in a `track()` call, events are sent with the player's account.
- Ownership, progress, bug and patch notices, chat tokens, relay servers, lobbies and Scripted API calls get real answers.

**One listener for each page:** the page passes its events to one listener only, and the addon registers itself there when it first needs the page. A listener that your game set with `window.Blazium.godotOnEvent` before is replaced and hears nothing more. One that you set later replaces the addon's, and lobby messages no longer arrive. Use the signals of `BlaziumService` instead.

Add the autoload yourself when your game uses the signals or functions of `BlaziumService`, such as `launch_intent_received`: in **Project Settings > Globals > Autoload**, add `res://addons/blazium_games/blazium_service.gd` with the name `BlaziumBridge`. The addon then uses yours and makes none. With the autoload, launch events of a signed-in browser player are sent with the player's account. Without it they are sent without the account, as before. Config values for a group of players also need the autoload in a browser.

A token lasts minutes, is cached until a minute before it ends, and is dropped on sign-in and on a 401. A `server` token is the exception: your dedicated server accepts it once, so each `request_scoped_token("server")` returns a new one (up to 1.12.1 the same one came back). Ask right before the player joins, at most 30 times a minute. Up to 1.12.3 a signed-in player outside the browser got no token at all, because the addon did not read the answer of the service: update to 1.12.4. Never log or save one.

## Player sign-in outside the launcher

`BlaziumGames.start_login()` works in a game that is not started by the launcher: it asks `login.blazium.online` for a link and a short code, and emits `login_url_received(url)` and `login_code_received(user_code, verification_url)` (show the code on a console or TV, or the link as a QR code). `login_pending(gate)` means the website still has a step for the player; `login_failed(message)` and `session_expired` report the rest. `cancel_login()` stops waiting.

The addon renews the session before it ends (`refresh_session()`, signal `session_refreshed(jwt)`), saves it so `restore_session()` signs a returning player in again (`restore_session_from(token)` if your game keeps the token itself), and `logout()` forgets it. With `persist_session` on, the token is kept only in the operating system's credential store (Secret Service through `secret-tool` on Linux and BSD, the login keychain on macOS, DPAPI for the current user on Windows). Web, Android, iOS, consoles, and desktops without such a store save nothing. Godot 4.1 and 4.2 save nothing either, because they cannot hand the token to the store without showing it in a command line, so the player signs in again after each start. Where nothing is saved, keep the token in the platform's protected storage and use `restore_session_from`. A `user://blazium_session.dat` left by an earlier version is deleted, not read. `request_chat_token()` returns the host, port and a short-lived password for the Blazium IRC server. Scoped tokens from `request_scoped_token` are dropped whenever the session changes, and `start_login()` and `restore_session_from()` also forget a stored Steam session before they wait on the network. `logout()`, `start_login()`, a completed sign-in and both restore calls also close every `BlaziumLobby` socket and drop its admit ticket, and clear the relay servers, ICE session and deferred login on every `BlaziumIce` node, so the next player cannot carry on in the previous player's lobby or voice session. A request still in flight when the sign-in (or, for a call sent with it, the Steam session) changes gets no reply: its `*_ready`, `*_failed`, `item_completed`, `bug_reported`, `progress_recorded` or `events_flushed` signal never fires (a guest bug report is still answered), a 401 in it does not emit `session_expired`, a `logout()` overtaken by a new sign-in does not emit `logged_out`, and a `BlaziumSapi` call is neither retried nor sent again with the next player's token.

## Bug reports

```gdscript
blazium.report_bug("The door on level 3 does not open", "", "", "", log_text, "user://shot.png")
```

- Empty version, system and build arguments are filled in for you. A signed-in player reports as themselves. Without a sign-in the report is sent as a guest, which needs a build ID the service knows.
- From the log text that you pass, the addon removes the names of the user and the computer, the user's home folder, and the values of start options such as `--password` before it sends or stores it. Only whole words are removed. A name of two letters is removed only in the same capitals, and a name of one letter stays. So do `root`, `user` and `localhost`. Leave other personal data out of the text yourself.
- `bug_reported(bug_uid)` means the service stored it, `bug_report_failed(message)` means it did not.
- `bug_report_incomplete(part, reason)` means the `screenshot` or the start of the `log` was left out. The rest is still sent. A picture must be a PNG, JPEG or WebP in the user folder: up to 32 MiB for a signed-in player, 2 MiB for a guest or in the browser.
- When the service cannot be reached, the report waits in `user://blazium_bug_reports` and `bug_report_saved(report_id)` fires instead of `bug_report_failed`. It holds up to five reports for seven days and sends them at the next start, sign-in or successful report. While Blazium Engine runs for a school or a child, they wait until that ends, but no longer than the seven days. A new report that cannot be sent is not kept then, and `bug_report_failed` fires. A player's report is only sent for that player, and the service keeps one ticket however often it is tried. `clear_saved_bug_reports()` deletes them. In the browser nothing is kept.
- After `bug_report_failed`, call `report_bug` again with the same text to try once more. From 1.8.1 on that is the same report, so it can never become two tickets.
- If the player agreed to usage events with `set_consent()`, the report names the current play session (from 1.8.1 on). The ticket then links to the crashes of that session. Without that yes it is left out.

`BlaziumBugForm` is a ready-made form. It takes a picture before it opens, and shows it. The picture and the technical details are only sent when the player ticks them.

The technical details are the scene, the time, the engine and its version, the operating system and its version, the window size, the language, the last lines of the game's log (at most 64 KiB) when the project writes one, and the text that you give to `open()`. When you give a text, the checkbox shows `details_note_text`, which also names the note from the game. From 1.12.3 on, the log starts at the line where the addon marks the start of the game, so the engine's own first lines, such as the graphics card, are left out. After it the form removes names of the computer and the user, user folders, IDs, email and network addresses, the options of web addresses, and what looks like a token or a password, also after a start option such as `--password`. A name of one letter stays. This filter helps, but it cannot know every format: do not write names of players, passwords or other personal data into the log. Up to 1.12.2 the log could name the graphics card, and up to 1.12.0 the form also sent the processor, the graphics card and how long the game had been running.

```gdscript
var form := BlaziumBugForm.new()
add_child(form)
form.open(blazium, "last checkpoint: bridge")
```

Set `form_theme` for your own look. The texts go through `tr()`. It works with touch, mouse, keyboard and gamepad.

## Mods

`blazium_mods.gd` loads the mods that a player put into the `mods` folder of an exported desktop game, or that the Blazium launcher installed there. Nothing is loaded until your game calls it.

**A mod can run code, and the engine has no sandbox for it.** It can do everything that your game can do on the computer of the player. Tell the player before you load mods, and do not load them in ranked play or in a game with anticheat.

```gdscript
var mods := preload("res://addons/blazium_games/blazium_mods.gd").new()

func _ready() -> void:
	if player_wants_mods:      # Your own setting.
		mods.load_all()
		mods.start(self)       # Adds res://mods/<id>/main.tscn of each mod.
```

- A mod is `<id>.pck` with all its files in `res://mods/<id>/`. An optional `mod.json` beside it has `id`, `name`, `version`, `requires` (mods that have to be there) and `after` (mods that have to be loaded before it, when they are there).
- `mods.loaded`, `mods.skipped` (with a reason) and `mods.conflicts` (files that exist more than once, and whose file is used) are lists for your own mod screen.
- A mod cannot replace a file of your game. Set `replace_files` to `true` before `load_all()` to allow it. Then a mod can replace your scripts as well.
- In the editor nothing is found by itself. Give the folders to try it: `mods.load_all(["C:/try/mods"])`.

**Mod kit:** **Project > Tools > Blazium Games: Save Mod Kit...** saves a ZIP file for your modders. It has a small project with an example mod, export presets, and a guide. List files or folders of your game that modders may use in the project setting `blazium/mods/kit_files`. They are copied into the kit as they are, so do not list anything secret. The editor prints each copied file.

## Platform

- Docs: [docs.blazium.games](https://docs.blazium.games) and the map [llms.txt](https://docs.blazium.games/llms.txt)
- Support: [blazium-games/support](https://github.com/blazium-games/support/issues). Status: [status.blazium.games](https://status.blazium.games)

## This repo

A push to `master` publishes `blazium_games-<version>.zip` containing `addons/blazium_games` and `LICENSE`. The addon talks to Blazium over HTTP. It does not load `blazium_api64.dll` or `libblazium_api.so`.

## License

Licensed under the MIT License — see [LICENSE](LICENSE).
