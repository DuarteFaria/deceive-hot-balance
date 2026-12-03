# DIHotBalance

Change a Deceive Inc. dedicated server's balance in the middle of a match, without a restart:

- **Balance changes:** any numeric setting of the community balance profile, for one agent or for everyone, optionally for a set time.
- **Player effects:** max health, damage taken, damage dealt, cooldowns and magazine size for one player, one agent or everyone, optionally timed.
- **Instant actions:** heal, hurt, refill ammo, reset cooldowns, give gadget charges or keycards, add match time.

A small companion exposes all of it as an HTTP API, a CLI and a Python client, so a bot or a stream donation handler can drive it.

## Install the mod

**With Briefcase:** in Briefcase Settings, add this marketplace source:

```text
https://github.com/DuarteFaria/deceive-hot-balance/releases/latest/download/catalog.json
```

Then stop the server, open its **Mods → Available Mods** tab and install **Hot Balance**.

**By hand:** extract `DIHotBalance-windows-x64-<version>.zip` from the latest release into the folder that holds the server's `ue4ss` folder, and add `dihotbalance : 1` to `ue4ss/Mods/mods.txt`.

The server needs a community balance profile (Briefcase always sets one up). Profiles for `apply` go in a `HotProfiles` folder next to the active `CommunityBalanceProfile.json`.

## Run the companion

```powershell
pip install "git+https://github.com/DuarteFaria/deceive-hot-balance#subdirectory=companion"
dihotbalance serve                      # http://127.0.0.1:8787/v1/
dihotbalance serve --host 0.0.0.0 --token <secret>   # reachable from other machines
```

The API is plain HTTP, so the token travels unencrypted: keep it on `127.0.0.1` and run your bot on the server machine, or put a TLS tunnel or reverse proxy in front of it. It finds the Briefcase server that has the mod; pass `--server <server id or folder>` when there are several. Without `serve`, the CLI talks to the mod directly:

```powershell
dihotbalance players
dihotbalance effect player=SomePlayer stat=max_health value=200 duration=60
```

From Python (see [examples/donation_bot.py](examples/donation_bot.py)):

```python
from dihotbalance import Client

client = Client("http://127.0.0.1:8787", token="<secret>")
client.balance(agent="Ace", field="*.Damage", multiply=0.8, duration=180)
```

Over HTTP, `POST /v1/<command>` with the arguments as a JSON object (`GET` works for commands without arguments). Replies are `{"ok": true, "result": ...}` or `{"ok": false, "error": "..."}`.

## Commands

Targets: `player` (name, or the `id` from `players` when bots share a name), `agent` (e.g. `Ace`) or `all: true`. Bots count as players. Timed changes take `duration` (seconds). Giving an `id` replaces the earlier change with the same id. Everything ends when the map changes.

| Command | Arguments | What it does |
|---|---|---|
| `status` | | Map, ruleset, time left, active profile, number of effects |
| `players` | `detail?` | Each spy: name, agent, bot, health, revives, effect ids; `detail: true` adds weapon and cooldown values |
| `effects` | | Active changes and the seconds they have left |
| `balance` | `agent?`, `table?`, `row?`, `field?`, one of `value` / `multiply` / `add`, `duration?`, `id?` | Changes every numeric profile setting that matches. `table`, `row` and `field` are globs (`*` matches anything) over the names in `Community Balance Template/CommunityBalanceProfile.default.json`. Values stay inside the game's allowed ranges. |
| `effect` | target, `stat`, `value` or `multiply`, `duration?`, `id?` | Per-player stat: `max_health`, `magazine` (value or multiply), `cooldown`, `damage_dealt` (multiply ≥ 1), `damage_taken` (multiply ≥ 1) |
| `action` | `action`, target, `amount?`, `resource?` | `heal` (full without `amount`), `hurt` (never below 1 health), `refill`, `reset_cooldowns`, `give` (`resource` such as `Charge_Turret`, `Ammo`, `Keycard_Blue`, and `amount`), `swap` |
| `weapons` | | Every spy weapon on the server, with owner, clip and magazine |
| `action` | `action: "add_time"`, `seconds` | Adds time to the current match phase |
| `teleport` | target, `to` (a player name or id) or `x`, `y`, `z` | Moves living players next to another player or to coordinates (`players` lists everyone's position). Blocked spots are nudged; `moved: false` when none fits. |
| `swap_places` | `player`, `with` | Two living players trade positions |
| `shuffle` | target (usually `all: true`) | Every selected living player moves to where another of them stood; nobody stays put |
| `clear` | `id` or `all: true` | Ends changes early |
| `apply` | `profile` | Switches the server to `HotProfiles/<profile>.json` for good |
| `reload` | | Re-reads the active profile file |
| `profiles` | | Profile names `apply` accepts (companion only) |

## How it works

`balance` rewrites the active profile file, makes the game reload it and pushes it to every player. Players' games keep their weapon's stats until they draw it again, so when a weapon setting changes the mod swaps each player to a gadget and back. Otherwise their game would report its old damage, and the anti-cheat kicks a player whose reported damage is above the server's. The original profile is kept in `Data/base-profile.json` while changes are active and restored when they end, at the end of the match, or on the next start after a crash.

Player effects change that player's live objects on the server and keep them there through respawns and revives. Damage dealt can only go up: the player's game still computes its own damage, and a lower server value would get them kicked.

The mod and the companion talk through `Data/commands.jsonl` and `Data/results.jsonl` in the mod folder.

After a game update, check that `0x938` in `main.lua` is still the profile-sent flag of `ADeceiveIncPlayerController`.

## Develop

```powershell
pip install lupa
python -m unittest discover -s tests
python scripts/package.py 0.1.0 --repo DuarteFaria/deceive-hot-balance            # dist/ zip + catalog.json
python scripts/package.py 0.1.0 --repo DuarteFaria/deceive-hot-balance --install <server folder>
```

Briefcase only installs packages that contain a UE4SS C++ mod, so the package also ships `dlls/main.dll`, built from the empty `native/main.c`. UE4SS logs that it exports no `start_mod` and runs the Lua mod as usual. Build it before packaging, from a Visual Studio developer prompt:

```bat
cl /nologo /LD /O2 native\main.c /Fe:mod\ue4ss\Mods\dihotbalance\dlls\main.dll /link /NOIMPLIB /NOEXP
```

Pushing a `v*` tag runs the tests, builds the DLL and publishes the zip and `catalog.json` as a GitHub release.
