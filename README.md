# Hot Balance

Change a Deceive Inc. server in the middle of a match, no restart needed: balance values, per-player stats, instant actions and teleports. You can run it from the browser panel, the command line, an HTTP API or Python, so a stream donation bot can trigger things too.

## Install

- **With Briefcase:** add this URL under **Marketplace catalog sources**, stop the server, then install **Hot Balance** from **Mods → Available Mods**. The same catalog also has [Wildcards](https://github.com/DuarteFaria/deceive-wildcards).

  ```text
  https://raw.githubusercontent.com/DuarteFaria/deceive-mods/main/catalog.json
  ```

- **By hand:** extract the release zip next to the server's `ue4ss` folder and add `dihotbalance : 1` to `ue4ss/Mods/mods.txt`.

The server needs a community balance profile. Briefcase always creates one. Put any profiles you want to switch to with `apply` in a `HotProfiles` folder next to `CommunityBalanceProfile.json`.

## Use

### Host panel

The panel opens in your browser when the server starts, at http://127.0.0.1:8790 on the server machine. There's nothing else to install. If you already have a panel tab open, it reconnects instead of opening a new one. To stop it opening, put `{"openPanel": false}` in the mod's `Data/config.json`. Briefcase keeps that file when the mod updates.

- **Run a directive:** pick a target on the left (a spy, or Everyone), then click a directive. They're grouped into Help, Hinder, Chaos (always hits everyone) and Match (ignores the target). Each run tells you who it reached, and **Running** lists everything active, with an **End now** button.
- **Create a directive** for anything else: an effect, an action (heal, hurt, refill, ready gadgets, give), a move (teleport, swap, shuffle) or a balance change for an agent. Run it once, or save it under **Yours**. Saved directives are kept in `HotDirectives.json` next to `HotProfiles` (API commands `presets` and `save_presets list=[...]`).
- **The top bar** shows the map, phase, terminals and clock, and lets you hop the match to another map.
- **Profiles** lists the balance profiles in `HotProfiles`. You can switch to one, upload, download, rename or delete them, save the running profile, or edit one setting at a time in a tree of agents, weapons, passives, expertises, gadgets and shared systems.

### HTTP API

The panel's server also takes `POST http://127.0.0.1:8790/v1/<command>` with the arguments as JSON, from the same machine only. Read-only commands (`status`, `players`, `effects`, `weapons`, `snapshot`, `profiles`, `presets`) also work with `GET`. Replies look like `{"ok": true, "result": ...}` or `{"ok": false, "error": "..."}`.

### Companion (CLI and Python)

Install it on the server machine:

```powershell
python -m pip install "git+https://github.com/DuarteFaria/deceive-hot-balance#subdirectory=companion"
```

| How | Example |
|---|---|
| CLI | `python -m dihotbalance effect player=SomePlayer stat=max_health value=200 duration=60` |
| Python | `Client().balance(agent="Ace", field="*.Damage", multiply=0.8, duration=180)` |

- The CLI finds the Briefcase server that has the mod. If you have more than one, pass `--server <id or folder>`.
- `python -m dihotbalance serve --host 0.0.0.0 --token <secret>` opens the API to other machines on port 8791. It's plain HTTP, so put a TLS proxy in front of it.
- [examples/donation_bot.py](examples/donation_bot.py) turns donation amounts into effects.

## Commands

**Targets:** `player` (a name, or the `id` from `players`, since bots share names), `agent` (like `Ace`) or `all=true`. Bots count as players.

**Timed changes:** add `duration` in seconds. Giving a change an `id` replaces any earlier change with the same id. Every change ends when the map changes.

**Info**

| Command | What it does |
|---|---|
| `status` | Map, ruleset, time left, active profile |
| `players` | Every spy: id, name, agent, bot, health, revives, position, effects. Add `detail=true` for weapon and cooldown values |
| `effects` | Active changes and how many seconds they have left |
| `weapons` | Every spy weapon with its owner, clip and magazine |
| `profiles` | Profiles you can `apply` |

**Balance** (hits every player on that agent)

| Command | What it does |
|---|---|
| `balance agent? table? row? field? value\|multiply\|add` | Changes every number in the profile that matches. `table`, `row` and `field` are `*` patterns over `CommunityBalanceProfile.default.json`, kept within the game's allowed ranges |
| `apply profile=NAME` | Switches to `HotProfiles/NAME.json` permanently |
| `reload` | Reads the active profile file again |

**Players**

| Command | What it does |
|---|---|
| `effect stat=max_health\|magazine value\|multiply` | Sets or scales the stat |
| `effect stat=cooldown multiply` | Scales gadget and ability cooldowns |
| `effect stat=damage_dealt\|damage_taken multiply` | Scales damage, up only (at least 1) |
| `action action=heal amount?` | Heals. Without `amount`, it's a full heal |
| `action action=hurt amount` | Real damage, but never below 1 health |
| `action action=refill` / `reset_cooldowns` | Fills the clip, or makes gadgets ready |
| `action action=give resource amount` | Adds charges, like `Charge_Turret`, `Ammo` or `Keycard_Blue`. Raises the maximum if they're already full |
| `action action=add_time seconds` | Adds time to the current phase (no target) |
| `teleport to=PLAYER` or `teleport x y z` | Moves players next to someone, or to coordinates |
| `swap_places player with` | Two players trade places |
| `shuffle` | Everyone targeted moves to someone else's spot |
| `clear id` or `clear all=true` | Ends changes early |

**Map hop** (experimental)

| Command | What it does |
|---|---|
| `snapshot` | Shows what a hop would carry over |
| `hop map=LEVEL` | Moves a running match to another map, like `LVL_Silverreef`. One hop at a time |

A hop saves the match, changes the map and rebuilds the match there. Players' games reconnect on their own, and everyone's playing again about 15 seconds later.

What carries over:
- **The phase** (up to an open vault) and the time left.
- **Terminals already done.** They get completed again on the new map.
- **Each player's loadout:** agent, skin, wraps, weapon variant, gadgets, abilities and deck.
- **Everything players picked up:** powerup modules, keycards, intel, ammo and charges.
- **Health and revives.**
- **Who's out.** Humans go down again, and the same number of bots get taken out.

What doesn't:
- **Extraction.** A hop during extraction comes back as an open vault, with no package carrier and no car.
- **Positions.** Everyone spawns fresh on the new map.

## Limits

- **You can't lower one player's damage.** Their own game calculates it, and anti-cheat kicks anyone whose damage is higher than the server's.
- **Weapon changes in the profile briefly swap players to a gadget and back.** That's how their game picks up the new stats, so it can interrupt a fight.
- **Only one turret can be out at a time,** no matter how many charges a player has.
- **You can't swap weapons or agents mid-match.** The game only hooks up the HUD and passive to a weapon at spawn.
- **Teleporting someone mid-action** (hacking, climbing, carrying the package) hasn't been tested.

## How it works

- `balance` rewrites the active profile, makes the game reload it and sends it to every player. While changes are active, the original is saved in `Data/base-profile.json`. It's restored when the changes end, on a map change, or after a crash.
- Player effects edit that player's objects on the server and reapply through respawns and revives.
- The panel and the companion talk to the Lua mod through `Data/commands.jsonl` and `Data/results.jsonl` in the mod folder.
- The panel is `dlls/main.dll`, built from `native/main.c`, with the page in `native/panel.html`. UE4SS loads it, finds no `start_mod`, logs a warning and unloads it. The DLL keeps itself loaded before that happens, so it keeps serving. It never touches the game, only sockets and those two files. It logs to `Data/panel.log`.
- After a game update, check that offset `0x938` in `main.lua` still points to `ADeceiveIncPlayerController`'s profile-sent flag.

## Develop

```powershell
pip install lupa
python -m unittest discover -s tests                                  # unit tests
python scripts/package.py 0.1.2 --repo DuarteFaria/deceive-hot-balance --install <server folder>
powershell -File scripts\live-test.ps1 -Player <name> [-Only 2,9]       # guided in-match test
```

Build the panel DLL from a Visual Studio developer prompt. The panel tests are skipped without it.

```bat
rc /nologo /fo native\panel.res native\panel.rc
cl /nologo /LD /O2 native\main.c native\panel.res /Fe:mod\ue4ss\Mods\dihotbalance\dlls\main.dll /link /NOIMPLIB /NOEXP
```

Pushing a `v*` tag runs the tests, builds the DLL and publishes the release.

## Credits

The agent, weapon, passive and expertise names in the profile editor come from [Briefcase](https://github.com/EnoPM) by EnoPM (MIT License, Copyright (c) 2026 EnoPM).
