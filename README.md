# Hot Balance

Change a Deceive Inc. dedicated server mid-match, with no restart: balance values, per-player stats, instant actions and teleports. Drive it from a command line, an HTTP API or Python, e.g. from a stream donation bot.

## Install

**Briefcase:** add this marketplace source in Settings, stop the server, then install **Hot Balance** from **Mods → Available Mods**.

```text
https://github.com/DuarteFaria/deceive-hot-balance/releases/latest/download/catalog.json
```

**By hand:** extract the release zip next to the server's `ue4ss` folder and add `dihotbalance : 1` to `ue4ss/Mods/mods.txt`.

The server needs a community balance profile; Briefcase always creates one. Profiles for `apply` go in a `HotProfiles` folder next to `CommunityBalanceProfile.json`.

## Use

**Host panel:** it opens in your browser when the server starts, at http://127.0.0.1:8790 on the server machine. Nothing else to install. If a panel tab is already open it reconnects by itself and no new one opens. To stop it opening, put `{"openPanel": false}` in the mod's `Data/config.json` (Briefcase keeps that file across updates).

- Pick a target on the left (a spy, or Everyone), then click a directive: Help, Hinder, Chaos (always everyone) or Match (ignores the target). Each run is confirmed with who it reached, and Running lists what's active, with End now.
- **Create a directive** builds anything else: an effect, an action (heal, hurt, refill, ready gadgets, give), a move (teleport, swap, shuffle) or a balance change for an agent. Run it once, or save it as a directive under Yours. Saved directives live in `HotDirectives.json` next to `HotProfiles` (commands `presets` and `save_presets list=[...]`).
- The top line shows the map, phase, terminals and clock, and hops the match to another map.
- **Profiles** lists the balance profiles in `HotProfiles`: switch to one, upload, download, rename or delete them, save the running profile, or edit one setting by setting in a tree of agents, their weapons, passives and expertises, gadgets and shared systems.

**HTTP API:** the same server answers `POST http://127.0.0.1:8790/v1/<command>` with the arguments as JSON, on this machine only. Read-only commands (`status`, `players`, `effects`, `weapons`, `snapshot`, `profiles`, `presets`) also answer `GET`. Replies are `{"ok": true, "result": ...}` or `{"ok": false, "error": "..."}`.

**Companion** (CLI and Python client), on the server machine:

```powershell
python -m pip install "git+https://github.com/DuarteFaria/deceive-hot-balance#subdirectory=companion"
```

| How | Example |
|---|---|
| CLI | `python -m dihotbalance effect player=SomePlayer stat=max_health value=200 duration=60` |
| Python | `Client().balance(agent="Ace", field="*.Damage", multiply=0.8, duration=180)` |

- The CLI finds the Briefcase server that has the mod. If there are several, pass `--server <id or folder>`.
- `python -m dihotbalance serve --host 0.0.0.0 --token <secret>` serves the API to other machines on port 8791. It is plain HTTP, so put a TLS proxy in front.
- [examples/donation_bot.py](examples/donation_bot.py) maps donation amounts to effects.

## Commands

**Targets:** `player` (a name, or the `id` from `players`, since bots share names), `agent` (e.g. `Ace`) or `all=true`. Bots count as players.
**Timed changes:** add `duration` (seconds). An `id` replaces an earlier change with the same id. Every change ends when the map changes.

**Info**

| Command | What it does |
|---|---|
| `status` | Map, ruleset, time left, active profile |
| `players` | Every spy: id, name, agent, bot, health, revives, position, effects. Add `detail=true` for weapon and cooldown values |
| `effects` | Active changes and their seconds left |
| `weapons` | Every spy weapon with its owner, clip and magazine |
| `profiles` | Profiles `apply` accepts |

**Balance** (every player of that agent)

| Command | What it does |
|---|---|
| `balance agent? table? row? field? value\|multiply\|add` | Changes every numeric profile setting that matches. `table`, `row` and `field` are `*` globs over `CommunityBalanceProfile.default.json`, clamped to the game's allowed ranges |
| `apply profile=NAME` | Switches to `HotProfiles/NAME.json` for good |
| `reload` | Re-reads the active profile file |

**Players**

| Command | What it does |
|---|---|
| `effect stat=max_health\|magazine value\|multiply` | Sets or scales the stat |
| `effect stat=cooldown multiply` | Scales gadget and ability cooldowns |
| `effect stat=damage_dealt\|damage_taken multiply` | Scales damage, upward only (≥ 1) |
| `action action=heal amount?` | Heals; a full heal without `amount` |
| `action action=hurt amount` | Real damage, never below 1 health |
| `action action=refill` / `reset_cooldowns` | Fills the clip or makes gadgets ready |
| `action action=give resource amount` | Adds charges, e.g. `Charge_Turret`, `Ammo`, `Keycard_Blue`; raises the maximum when full |
| `action action=add_time seconds` | Adds time to the match phase (no target) |
| `teleport to=PLAYER` or `teleport x y z` | Moves players next to someone or to coordinates |
| `swap_places player with` | Two players trade positions |
| `shuffle` | Everyone selected moves to another one's spot |
| `clear id` or `clear all=true` | Ends changes early |

**Map hop** (experimental)

| Command | What it does |
|---|---|
| `snapshot` | What a hop would carry over |
| `hop map=LEVEL` | Moves a running match to another map, e.g. `LVL_Silverreef`. One hop at a time |

A hop saves the match, changes map, and rebuilds it there. Players' games reconnect by themselves, and you're playing again about 15 s after `hop`. What carries over:

- **The phase,** up to an open vault, and the time left.
- **Terminals done:** they're completed again on the new map's terminals.
- **Each player's loadout:** agent, skin, wraps, weapon variant, gadgets, abilities and deck.
- **What players picked up:** powerup modules, keycards, intel, ammo and charges.
- **Health and revives.**
- **Who is out.** Humans go down again, and as many bots as were out are taken out.

Not carried over:

- **Extraction:** a hop during extraction comes back as an open vault, without the package carrier or the car.
- **Positions:** everyone spawns fresh on the new map.

## Limits

- **Damage dealt can't go down for one player.** Their own game computes their damage, and the anti-cheat kicks a player whose damage is above the server's.
- **Weapon changes in the profile swap players to a gadget and back.** That's how their game picks up the new stats, so the swap briefly interrupts a fight.
- **Only one turret can be out at a time,** however many charges a player has.
- **Weapons and agents can't be swapped mid-match.** Players' games wire their HUD and passive to the weapon only at spawn.
- **Teleport is untested mid-action** (hacking, climbing, carrying the package).

## How it works

- `balance` rewrites the active profile, makes the game reload it and pushes it to every player. While changes are active the original is kept in `Data/base-profile.json`, and it's restored when they end, on map change, or after a crash.
- Player effects edit that player's objects on the server and keep them in place through respawns and revives.
- The panel and the companion talk to the Lua mod through `Data/commands.jsonl` and `Data/results.jsonl` in the mod folder.
- The panel is `dlls/main.dll`, built from `native/main.c` with the page in `native/panel.html`. UE4SS loads it, finds no `start_mod`, logs a warning and unloads it; the DLL pins itself first so it keeps serving. It never calls into the game: only sockets and those two files. It logs to `Data/panel.log`.
- After a game update, check that offset `0x938` in `main.lua` is still `ADeceiveIncPlayerController`'s profile-sent flag.

## Develop

```powershell
pip install lupa
python -m unittest discover -s tests                                  # unit tests
python scripts/package.py 0.1.2 --repo DuarteFaria/deceive-hot-balance --install <server folder>
powershell -File scripts\live-test.ps1 -Player <name> [-Only 2,9]       # guided in-match test
```

Build the panel DLL from a Visual Studio developer prompt (the panel tests skip without it):

```bat
rc /nologo /fo native\panel.res native\panel.rc
cl /nologo /LD /O2 native\main.c native\panel.res /Fe:mod\ue4ss\Mods\dihotbalance\dlls\main.dll /link /NOIMPLIB /NOEXP
```

Pushing a `v*` tag runs the tests, builds the DLL and publishes the release.

## Credits

The agent, weapon, passive and expertise names in the profile editor come from [Briefcase](https://github.com/EnoPM) by EnoPM (MIT License, Copyright (c) 2026 EnoPM).
