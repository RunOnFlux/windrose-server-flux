# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A **Docker image repo**, not an application: the Windrose dedicated server (Steam app 4129620,
Windows-only) for Flux, `runonflux/windrose-server-flux`. Ubuntu 22.04, Wine 10.0 staging-tkg with
fsync (Kron4ek build, pinned by version AND sha256), DepotDownloader 3.4.0 (pinned the same way), and a
supervisor in bash. Same family as `~/work/vrising-server-flux` and `~/work/enshrouded-server-flux`; read
them for the patterns this one follows. Written from scratch: the community image it replaces
(`indifferentbroccoli/windrose-server-docker`) is GPL-3, do not copy its code. Its CONTRACT is kept so a
server moves by changing the repotag only (see "The contract").

The rule that shapes everything: **the container supervises its own server.** PID 1 is
`flux-entrypoint.sh` (also `/home/steam/server/init.sh` and `/entrypoint.sh`, symlinks). The game is a
child, never `exec`, so a stop can be translated into the one signal it saves on and a finished
generation is followed by the next in place.

## Commands

```bash
./tests/test-flux.sh                                   # unit tests, no Docker
docker build -t windrose-server-flux:local .
docker run --rm -v "$PWD:/mnt" -w /mnt koalaman/shellcheck:stable -x scripts/*.sh scripts/flux-windrose tests/*.sh
GAME_SRC=/path/to/pristine/server-files ./tests/test-image.sh   # boots the real game, ~10 min, 15 GB disk
```

`GAME_SRC` is a 2.9 GB install with a generated world (copy the `/home/steam/server-files` of any run of
the stock image). The test copies it per scenario and never touches it.

## The files

- `scripts/flux-entrypoint.sh`: PID 1. Setup (PUID/PGID), per generation: DepotDownloader, Xvfb, Wine
  prefix, `ServerDescription.json`, then the game in the background, the log tail, a ticker
  (state, status file) and the scheduler. SIGTERM/SIGINT become ONE SIGINT to the game.
- `scripts/flux-scheduler.sh`: the daily restart (`FLUX_RESTART_TIME`), no warning, no wait for players.
- `scripts/flux-lib.sh`: shared helpers. **Sourcing it must stay side-effect free**: the tests source it.
  Every decision takes its inputs as arguments (env to JSON patch, restart-time math, crash budget, planned
  marker, status JSON, backup listing).
- `scripts/flux-windrose`: `flux-windrose status|worlds`, read-only, for the games hub (`docker exec`).
- `tests/test-flux.sh` unit tests; `tests/test-image.sh` end to end on the real game; `tests/cpu-idle.sh` the
  idle CPU measurement it runs inside the container.

## The contract (keep it)

Mount `/home/steam/server-files` (the WHOLE install plus saves; the spec has `commands: []`, so the CMD
starts the server). Env: `PUID PGID USE_DIRECT_CONNECTION SERVER_PORT MAX_PLAYERS SERVER_NAME SERVER_PASSWORD
USER_SELECTED_REGION INVITE_CODE P2P_PROXY_ADDRESS DIRECT_CONNECTION_PROXY_ADDRESS UPDATE_ON_START
GENERATE_SETTINGS`, with the stock defaults (MaxPlayerCount defaults to 10 and is written on every start,
like the stock image). `/home/steam/server/init.sh` must exist. The game exe, its `-log`, `WINEPREFIX=$HOME/.wine`,
`WINEARCH=win64` and `WINEDLLOVERRIDES="mscoree,mshtml=;dwmapi=n,b"` are the stock ones.

## Things that will bite you

All measured on the real game, 2026-11-18.

- **SIGINT to the game process is the graceful stop; SIGTERM and `wineserver -k` are not.** SIGINT gives
  `Engine exit requested (reason: ConsoleCtrl RequestExit)`, the exit backup (`Save backup has finished
  successfully`, fresh `*_Latest.zip`), `Log file closed` in under a second; the process lingers 2 to 3 s more, so
  the supervisor ends it 1 s after `Log file closed` (`FLUX_EXIT_LINGER`). SIGTERM kills it instantly with no
  save. `docker stop` measured 1.7 s, exit 0.
- **Signal the game's own pid, not a wrapper.** `wine <exe>` execs into the game; `launch_game` runs it as
  `( cd ...; exec setpriv ... wine ... ) &` so `$!` IS the game, and the pid is in `/home/steam/.flux/game.pid`
  (`flux_game_pid`). With `xvfb-run` the `$!` is a `sh` that ignores SIGINT.
- **Never send SIGINT twice.** The log says `CTRL-C TO FORCE QUIT`: a second one aborts the exit backup.
  `flux_signal_game_once` uses a flag file per generation, shared by the scheduler, the stop handler and `await_game_exit`.
- **The game ignores Ctrl+C while it is still starting** (a fresh first boot: not honoured in 15 s). A stop while an existing world loads took 4.9 s (game exit 58) and 6.4 s (the 6 s kill) in two runs; nothing is loaded to save. The first-boot
  temporary run therefore waits until the world is loaded (`flux_game_ready`) before stopping it.
- **Stop path budget: Docker's default 10 s.** `FLUX_STOP_TIMEOUT=6` then `kill -KILL`, the sweep is
  `wineserver -k` with `timeout 2` then `pkill -u steam`. Everything in the stop path waits with `nap`
  (`sleep & wait $!`), because bash runs a trap only between commands.
- **`wineboot` hangs on a Mono download prompt without `WINEDLLOVERRIDES=mscoree,mshtml=`** (2+ minutes, measured).
  The ENV is in the Dockerfile and prefix creation is wrapped in `timeout 120`. Do not make it depend on the launch line.
- **The Wine must have fsync**: `ls /dev/shm | grep fsync` in the container. Wine 11 and TKG >= 10.16 are
  ntsync-only and Flux cannot pass `/dev/ntsync`. Idle CPU, 4 slots, nobody online, both images side by side for 60 s:
  ours 0.125 cores in total (game 0.095, wineserver 0.020), stock (Wine 11.0, no fsync) 0.171 (game 0.107, wineserver 0.055).
  An earlier figure of 0.40 + 0.30 for the stock image was NOT reproduced; fsync's gain with players online is unmeasured. Container cgroup `cpu.stat`: ours 0.140, stock 0.173. The gap between 0.125 and 0.140 is the supervisor's own jq/awk spawns, which is why the status file is rewritten every 30 s, not 5.
- **`running` comes only from THIS generation's log.** The old R5.log still says `IpNetDriver listening` until the
  game rotates it; `flux_game_ready` compares mtime with a marker touched just before the launch. It accepts
  `WaitingForFirstAccount` as well as the `listening` line, because with `UseDirectConnection=false` the game opens no
  socket of its own.
- **The gRPC listener is in `/proc/net/tcp6`** (dual stack), not `tcp`. `ss` is not in the image.
- **The log tail is `tail -n 0 -F`**: R5.log is renamed to `R5-backup-<time>.log` on each start and recreated. Those
  backups are 90 to 160 KB each (measured); the game itself keeps the 10 newest. `R5/.sentry-native` + `Saved` together were
  0.9 MB, so there is no crash-report cleanup either.
- **`ServerDescription.json` has CRLF and tabs**: `tr -d '\r'` before jq. Only the env-driven keys are written; the
  game's own (`PersistentServerId`, `WorldIslandId`, `DeploymentId`, `AutoLoadLatestBackupIfHasBroken`,
  `CanLaunchMultipleServerInstances`) never. Values are validated in shell and only then passed to jq (`--argjson`
  of a raw `MAX_PLAYERS` is how the stock image crashes). Nothing is written when the file already matches.
- **First boot**: the file does not exist until the game ran once. The temporary run uses the file's defaults
  (`UseDirectConnection` false, so it pings regional gateways and takes about 45 s to write the file on a fresh install).
- **DepotDownloader 3.4.0 falls back to the PUBLIC branch** when `-beta <name>` (alias of `-branch`) names a branch Steam does not have: it only logs `Warning: Depot ... does not have branch named`, then installs. `flux_dd_branch_missing` + the install loop end the run on that line; never remove it, a typo would un-pin a server.
- **Steam**: a container start runs `DepotDownloader -validate` (stock behaviour, 7 s over an intact install, 35 to 38 s
  for a full 2.9 GB download); a scheduled restart runs it without `-validate`; a crash never runs it. A failure over an
  existing install starts what is there (no network: about 1 minute per attempt, 3 attempts). `FLUX_STEAM_BRANCH` is passed through as `-beta <branch>` (characters checked, name not).
- **Players cannot be counted** (no query port; join/leave lines in R5.log never seen: no client was ever connected).
  Candidate lines from the binary, to check with a real client before building anything on them:
  `None. UE Login. AccountId {}`, `None. On BL connect. Client '{}'. AccountId {}`, `Disconnecting finished. AccountId {}`,
  `Account was disconnected. AccountId {}`, `OnBLDisconnect from game client. Coop Account said farewell`,
  `PlayerState has AccountId. Ue init has finished.`; the shutdown dump `Connected Accounts / Reserved Accounts /
  Disconnected Accounts` is a list of `{:2}. {}` lines. Until verified, `players` stays null and the scheduled restart does not wait.
- **flux.log is not on the synced volume** (`/var/log/flux`, 5 MB then one `.1`), nor is the status file (`/home/steam/.flux`).
  `flux_banner` prints the FluxCloud banner at container start and at every generation; its text is tested.
- **No mods unless asked for**: no RCON DLLs. WindrosePlus (with UE4SS) is the one exception, opt-in with
  `WINDROSE_PLUS_ENABLED=true` (`scripts/flux-wp.sh`, README "WindrosePlus"). It must never keep the game down, and
  everything it writes on the volume is written as `steam` (a symlink there must not steer a root write).
- **The scheduled CI run publishes only with something to apply** (`.github/ci/needs-rebuild.sh`): urgent security updates,
  or commits on main since the published `:latest` that touch the image inputs. Wine and DepotDownloader are pinned tarballs,
  not apt: moving either is a deliberate bump of the version AND the sha256, then a real test.
