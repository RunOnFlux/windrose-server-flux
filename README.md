# windrose-server-flux

The Windrose dedicated server image for [Flux](https://runonflux.io/): `runonflux/windrose-server-flux`.

Windrose's server is Windows-only (Steam app 4129620). The image runs `WindroseServer-Win64-Shipping.exe`
under Wine (10.0 staging-tkg with fsync, pinned, see the Dockerfile), installed and updated with
DepotDownloader. It keeps the contract of the community image the marketplace deployed before
(`indifferentbroccoli/windrose-server-docker`): the same mount, the same environment variables, the same
`ServerDescription.json` keys, the same `/home/steam/server/init.sh`, so **a server moves onto it by changing
the repotag only**. It was written from scratch, not forked.

## What it adds

| | Previous image | This image |
|---|---|---|
| Wine | 11.0 without fsync: every thread wait goes through wineserver | 10.0 staging-tkg with fsync. Idle (4 slots, nobody online), both images side by side on one host for 60 s: **0.125 cores** summed over the processes (game 0.095, wineserver 0.020) against 0.171 on the previous image (game 0.107, wineserver 0.055); by the container's cgroup `cpu.stat` (everything, supervisor included) 0.140 against 0.173. The previous image's `/dev/shm` has no fsync file. Not measured with players online, which is where waits matter most |
| `docker stop` | `wineserver -k`: the game is killed, exit 143, no shutdown of its own (its R5.log just stops: no `ConsoleCtrl`, no `Log file closed`; measured 2.4 s) | SIGINT to the game: it runs its own exit save and shuts down. **1.7 to 2.3 s** in total over three stops, exit code 0 |
| Game crash | The container ends | Restarted in place (about 35 s), no Steam download, no container restart. More than 5 crashes in an hour (the 6th) end the container (exit 42) so FluxOS can redeploy |
| Scheduled restart | None | `FLUX_RESTART_TIME` (see "Scheduled restart": at the time, not announced) |
| First boot | Kills the temporary run with `wineserver -k` | Lets the temporary run load, then stops it the clean way |
| Install | Every start, `-validate` | The same on a container start; a retry loop (3 attempts, each about a minute when Steam is unreachable); an install that fails over an existing one starts the build you have; `UPDATE_ON_START=false` skips it |
| Pinning a build | No | `FLUX_STEAM_BRANCH` |
| Settings | `--argjson` of the raw variable: a `MAX_PLAYERS` that is not a number crashes the start | Every value is validated; a bad one is warned about and the field is left as it is |
| Hub data | None | `/home/steam/.flux/status.json`, `flux-windrose status`, `flux-windrose worlds` |
| App log | The game's log (Wine's output is discarded) | The game's log, plus the supervisor's lines; Wine's own stderr (`err:` lines) is kept in `/var/log/flux/wine.log`, off the container log |

## Configuration

The stock image's variables, with its defaults:

| Variable | Default | Written to `R5/ServerDescription.json` (`.ServerDescription_Persistent`) |
|---|---|---|
| `PUID` / `PGID` | `1000` | The game runs as user `steam`, remapped to these (the stock image refused to start without them) |
| `USE_DIRECT_CONNECTION` | `false` (Flux sets `true`) | `UseDirectConnection` |
| `SERVER_PORT` | `7777` | `DirectConnectionServerPort`: UDP and the gRPC TCP port |
| `MAX_PLAYERS` | `10` | `MaxPlayerCount` (1 to 1000; anything else is ignored with a warning) |
| `SERVER_NAME` | unset | `ServerName`, only when set |
| `SERVER_PASSWORD` | unset | Set: `IsPasswordProtected=true`, `Password`. Empty: `false` and `""` |
| `INVITE_CODE` | unset | `InviteCode`, only when set |
| `USER_SELECTED_REGION` | unset | `UserSelectedRegion`, only when set |
| `P2P_PROXY_ADDRESS` | `127.0.0.1` | `P2pProxyAddress` |
| `DIRECT_CONNECTION_PROXY_ADDRESS` | `0.0.0.0` | `DirectConnectionProxyAddress` |
| `UPDATE_ON_START` | `true` | `false` skips DepotDownloader when the files are already there |
| `GENERATE_SETTINGS` | `true` | `false` leaves `ServerDescription.json` alone (and does not create it) |

Added by this image:

| Variable | Default | |
|---|---|---|
| `FLUX_STEAM_BRANCH` | unset | Passed to DepotDownloader as `-beta <branch>` (accepted by 3.4.0 as an alias of `-branch`). Branch names are not invented here. DepotDownloader on its own installs the PUBLIC build, with only a warning, when the branch does not exist (measured), which would silently un-pin a server: the supervisor ends the run on that warning. A value that is not a branch name, or that Steam does not have, logs an error, skips the update and runs the installed build (a first install with such a value fails with exit 42). Branches with a password are not supported |
| `FLUX_RESTART_TIME` | empty (off) | Daily restart, `HH:MM`, 24 hour, in `TZ` |
| `FLUX_RESTART_WARN_MINUTES` | | Accepted so a spec written for the other games works; it does nothing (Windrose cannot announce anything) |
| `TZ` | UTC | Timezone of `FLUX_RESTART_TIME` |
| `FLUX_RESTART_MAX_ATTEMPTS` / `FLUX_RESTART_WINDOW` | `5` / `3600` | Unplanned restarts allowed per window before the container ends with 42 |
| `FLUX_RESTART_BACKOFF` | `5` | Seconds before a crashed server is started again |
| `FLUX_STOP_TIMEOUT` | `6` | Seconds a stopping server may take to save before it is killed (Docker's own deadline on Flux is 10) |
| `FLUX_RESTART_STOP_GRACE` | `60` | The same for a scheduled restart, where nobody is waiting |
| `FLUX_EXIT_LINGER` | `1` | Seconds the game's process may linger after its log closed (it has saved by then) before it is ended |
| `FLUX_INSTALL_ATTEMPTS` | `3` | DepotDownloader attempts per install |
| `FLUX_FIRST_BOOT_WAIT` / `FLUX_FIRST_BOOT_SETTLE` | `120` / `120` | First boot: seconds to wait for `ServerDescription.json`, then for the world to load before the temporary run is stopped |

A `FLUX_*` number that is not a whole number is replaced by its default.

Fields the game owns are never touched: `PersistentServerId`, `WorldIslandId`, `DeploymentId`,
`AutoLoadLatestBackupIfHasBroken`, `CanLaunchMultipleServerInstances`. A start whose environment already
matches the file writes nothing (no Syncthing churn).

Volume: `/home/steam/server-files` holds the whole Windows install plus the saves (the Flux spec mounts
`g:/home/steam/server-files`). Everything this image writes for itself is outside it:
`/home/steam/.flux/` (status, run state) and `/var/log/flux/` (`flux.log` 5 MB then one `.1`, `wine.log`,
`depotdownloader.log`, and the game's own log in `game/`: `R5/Saved/Logs` on the volume is a link
there, so the standby node never gets the log; WindrosePlus's own `windrose_plus_data/logs` is a link to
`windroseplus/` the same way). Both are lost when the container is recreated. Before going back to an image
from before these links, delete them (`R5/Saved/Logs`, `windrose_plus_data/logs`): it would write no log, and could not install WindrosePlus. The Wine prefix is created in the container on its first start (13 to 15 s).

## How a stop works (measured on the real game, 2026-11-18)

| Signal | Result |
|---|---|
| SIGINT to the game's Wine process | The game logs `Engine exit requested (reason: ConsoleCtrl RequestExit)`, writes its exit backup (`Start on exit sync backups`, `Save backup has finished successfully`, a fresh `*_Latest.zip`), closes the world and the network, logs `Log file closed`. Under a second from signal to log closed; the process lingers 2 to 3 s more in Wine's teardown, so the supervisor ends it 1 s after the log closed |
| SIGTERM | The process dies at once. No shutdown, no exit backup |
| `wineserver -k` (the previous image) | The same as SIGTERM, plus Wine's services |

So `docker stop` (SIGTERM to PID 1) becomes **one** SIGINT to the game process, then the sweep. A second SIGINT is the
game's own "CTRL-C TO FORCE QUIT", so the supervisor never sends two. The game must be signalled itself: a shell around it
(like `xvfb-run`) ignores SIGINT. While the game is still loading it does not save on Ctrl+C: a stop 8 s into the load of an existing world took 4.9 s once (the game exited by itself, code 58, nothing loaded to save) and 6.4 s once (the 6 s kill), and on a fresh install's first boot the signal was not honoured in 15 s, so the `FLUX_STOP_TIMEOUT` kill applies. The game keeps its own backups (`RocksDB_v2_Backups`, every 60 s).

## Restarts

- **Crash or kill** (`kill -9` measured: exit 137): restarted in place after `FLUX_RESTART_BACKOFF`, **without
  touching Steam**, about 35 s to listening. Counts against the budget; the reason in the status file starts with `unplanned:`.
- **Scheduled restart**: the scheduler writes `planned: scheduled restart at HH:MM` and sends the one SIGINT. A `planned:`
  restart never counts against the budget. It is also when the server updates (DepotDownloader without `-validate`, a few
  seconds), unless `UPDATE_ON_START=false`.
- **Budget spent** (more than `FLUX_RESTART_MAX_ATTEMPTS` crashes in `FLUX_RESTART_WINDOW` seconds, so the 6th by default): the container exits 42.
- A stop is never a crash: exit 0.

## Scheduled restart

Windrose has no RCON, no admin console and no broadcast, and the opt-in WindrosePlus (below) adds no
broadcast either. So **players cannot be warned in game**, and `FLUX_RESTART_WARN_MINUTES` does nothing. The restart happens **at
the set time, whoever is online**: the save at exit makes it safe, but connected players are dropped and reconnect after
about 35 s. Pick a quiet hour.

## WindrosePlus: live map and console (opt-in)

Off by default. `WINDROSE_PLUS_ENABLED=true` installs [WindrosePlus](https://github.com/HumanGenome/WindrosePlus)
(MIT) with its UE4SS loader into the volume, and runs its web dashboard (live map, console) on
`WINDROSE_PLUS_DASHBOARD_PORT` (default `8780`, TCP, plain HTTP: publish it, and put it behind HTTPS). Versions are
pinned by checksum in the Dockerfile (mod 1.3.31); nothing is downloaded at start.

| | |
|---|---|
| Password | Generated into `windrose_plus.json` (`rcon.password`) on the volume, never an environment variable. An owner's own value is kept |
| `rcon.enabled`, `server.http_port` | Written by the supervisor on every start. To turn the console off, turn the mod off |
| Turning it off | The loader (`dwmapi.dll`) is removed; the settings and Lua mods stay |
| Crashes | 3 unplanned restarts inside the window (or `FLUX_RESTART_MAX_ATTEMPTS`, if lower) leave the mod out until the container restarts |
| Status | `windrose_plus`: `off`, `on`, `failed`, `dashboard_down` or `disabled_after_crashes` |
| Not offered | Multipliers (they need the PAK builder), kick and ban (need a native component), character repair |

Measured 2026-12-27, game 0.10.0.9.32, nobody online: it loads, the dashboard answers, a console command reaches the
game and the stop still saves; idle CPU 0.03 to 0.08 core more than without it (three runs on one host), and about 150 MB more
for the dashboard. **Not measured: the map with a player in the world** (its terrain is written when one joins).
The image is about 200 MB larger for everyone.

## Players

The number of players online is **not available** from this image: `players` is `null` in the status file.

- There is no query port (no A2S): `ServerDescription.json` has no such setting and the game opens none.
- `R5.log` was searched on the real game. At idle it only has the state line `Server. Change state LoadedIslandData =>
  WaitingForFirstAccount`. The game binary contains messages that look like join/leave lines
  (`None. UE Login. AccountId {}`, `None. On BL connect. Client '{}'. AccountId {}`, `Disconnecting finished. AccountId {}`,
  `Account was disconnected. AccountId {}`, `OnBLDisconnect from game client. Coop Account said farewell`) but **no client
  was ever connected** in these tests, so none of them was seen in a real log and their exact format and verbosity are unverified. A
  parser built on them could miss a leave line and report players that left, which is worse than saying nothing.
- `port_connections` in the status file is the count of TCP connections ESTABLISHED to `SERVER_PORT` (the gRPC listener
  is a dual-stack socket, so `/proc/net/tcp6` is read as well as `tcp`). It is a diagnostic. A raw TCP connect to the
  port is counted, the game logs nothing for it, and whether a connected player holds such a connection is **unverified**.

## For the games hub

`/home/steam/.flux/status.json` (refreshed every 30 s and on every state change; also `flux-windrose status`, which computes it
fresh):

```json
{"state": "running", "game_version": "0.10.0.9.32-22d39a16", "build": "6608847723523526671",
 "uptime_seconds": 125, "last_restart_reason": "unplanned: the server ended on its own (exit 137)",
 "planned_restarts": 0, "unplanned_restarts": 1, "generation": 2, "port": 41234,
 "invite_code": "fba3990a", "world_id": "43B995...", "players": null, "port_connections": 0,
 "updated_at": "2026-11-18T10:54:42Z"}
```

`state` is `installing`, `starting`, `running` (the log of THIS start says the world is loaded), `restarting`, `stopping` or
`stopped`. `game_version` is `DeploymentId`. `build` is the Steam manifest id of the game's depot, from
`.DepotDownloader`. `uptime_seconds` is the game process's, null when it is not running.

`flux-windrose worlds` (read-only): `{"world_id", "world_bytes", "backups_bytes", "backups": [{"path", "mtime", "modified",
"bytes"}]}`, the backups being the game's own `*_Latest.zip` under `RocksDB_v2_Backups`.

## Development

```bash
./tests/test-flux.sh                       # pure logic, no Docker
docker build -t windrose-server-flux:local .
docker run --rm -v "$PWD:/mnt" -w /mnt koalaman/shellcheck:stable -x scripts/*.sh scripts/flux-windrose tests/*.sh
GAME_SRC=/path/to/a/pristine/server-files ./tests/test-image.sh   # boots the real game, ~10 minutes
```

CI (`.github/workflows/build.yml`) runs the unit tests on every push and pull request and publishes `:latest` and `:<commit>`
on a push to `main` and weekly, only when `.github/ci/needs-rebuild.sh` finds something to apply. It needs
`DOCKERHUB_USERNAME` and `DOCKERHUB_TOKEN`.
