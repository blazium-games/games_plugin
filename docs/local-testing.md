# Local testing

`games_plugin` is pure GDScript (Godot 4.1+). It has no binary and does not load the native library.

Copy `addons/blazium_games` into a Godot project, enable the plugin, and set `blazium/game/game_uid` to the game id. You can also open `examples/analytics_demo.tscn` to exercise the analytics, session, and consent helpers interactively.

## Contract tests (Python)

```sh
python tests/lobby_contract_test.py
python tests/sapi_contract_test.py
python tests/service_contract_test.py
python tests/analytics_contract_test.py
python tests/class_name_contract_test.py
```

## Headless Godot / Blazium tests

Run from this repository root with Godot 4.3+ or Blazium Engine. Godot 4.1 and 4.2 have no `--import`: use `--editor --quit-after 200` in its place, or `python3 tests/run_engine_tests.py <engine>`, which picks the right one:

```sh
godot --headless --path . --import --quit
godot --headless --path . --script res://tests/launch_queue_test.gd
godot --headless --path . --script res://tests/class_name_test.gd
godot --headless --path . --script res://tests/analytics_plugin_test.gd
godot --headless --path . --script res://tests/play_session_test.gd
godot --headless --path . --script res://tests/metrics_test.gd
godot --headless --path . --script res://tests/event_flush_account_test.gd
godot --headless --path . --script res://tests/account_reply_generation_test.gd
```

`python tests/metrics_engine_test.py <path to the engine>` starts the engine several times in a project of its own and is the server. CI runs it with the official Godot.
