#!/bin/bash
# PID 1, and the supervisor of the Windrose server. Also /home/steam/server/init.sh, the name the
# community image this replaces started from, so a spec made for it still starts.
#
# The image this replaces ran the game under `su ... &` and stopped it with `wineserver -k`
# (a SIGINT to wineserver, 2.5 s, exit 143): the game was killed without running its own
# shutdown. Measured on the real game (2026-11-18), SIGINT sent to the Wine process of the game
# itself reaches it as Ctrl+C: the log says `Engine exit requested (reason: ConsoleCtrl
# RequestExit)`, the game writes its exit backup (`Start on exit sync backups` ... `Save backup
# has finished successfully`), shuts the world and its network down, and ends with `Log file
# closed`. That is what this supervisor does on a stop:
#
#   - runs the server as a CHILD, never exec, so a signal to the container is ours to translate
#   - turns SIGTERM/SIGINT from Docker into ONE SIGINT to the game process, waits for it, and
#     falls back to a kill after FLUX_STOP_TIMEOUT seconds (Docker's own deadline on Flux is ten)
#   - starts a new generation in place when the game ends: a crash restarts it WITHOUT touching
#     Steam; a scheduled restart (a `planned:` marker) updates first
#   - ends the container (exit 42) only after FLUX_RESTART_MAX_ATTEMPTS unplanned restarts inside
#     FLUX_RESTART_WINDOW seconds: a server that cannot stay up is the platform's to rebuild
#
# Same shape as runonflux/vrising-server-flux and enshrouded-server-flux.

set -uo pipefail
# shellcheck source=scripts/flux-lib.sh
source "$(dirname "$(readlink -f "$0")")/flux-lib.sh"
# shellcheck source=scripts/flux-wp.sh
source "$(dirname "$(readlink -f "$0")")/flux-wp.sh"

# Numbers from the environment: a value that is not a whole number is replaced by the default.
FLUX_RESTART_MAX_ATTEMPTS="$(flux_uint "${FLUX_RESTART_MAX_ATTEMPTS:-}" 5)"
FLUX_RESTART_WINDOW="$(flux_uint "${FLUX_RESTART_WINDOW:-}" 3600)"
FLUX_RESTART_BACKOFF="$(flux_uint "${FLUX_RESTART_BACKOFF:-}" 5)"
# How long the game may take to save and exit after a STOP before it is killed. Docker's deadline
# on Flux is ten seconds and the sweep after it needs a little too (a stop during loading was
# measured at 4.9 s; one where the game ignores Ctrl+C takes this plus the sweep).
FLUX_STOP_TIMEOUT="$(flux_uint "${FLUX_STOP_TIMEOUT:-}" 6)"
# After the game's log has closed (everything is saved), how long its process may linger.
FLUX_EXIT_LINGER="$(flux_uint "${FLUX_EXIT_LINGER:-}" 1)"
# How long a SCHEDULED restart may take to save and exit: nobody is waiting on it.
FLUX_RESTART_STOP_GRACE="$(flux_uint "${FLUX_RESTART_STOP_GRACE:-}" 60)"
FLUX_INSTALL_ATTEMPTS="$(flux_uint "${FLUX_INSTALL_ATTEMPTS:-}" 3)"
[ "${FLUX_INSTALL_ATTEMPTS}" -lt 1 ] && FLUX_INSTALL_ATTEMPTS=1
FLUX_FIRST_BOOT_WAIT="$(flux_uint "${FLUX_FIRST_BOOT_WAIT:-}" 120)"
# After the file exists: how long the temporary run may take to get to a loaded world before it is stopped.
FLUX_FIRST_BOOT_SETTLE="$(flux_uint "${FLUX_FIRST_BOOT_SETTLE:-}" 120)"
FLUX_DISPLAY="${FLUX_DISPLAY:-:99}"

# The stock image's variables and defaults.
export SERVER_PORT="${SERVER_PORT:-7777}"
export USE_DIRECT_CONNECTION="${USE_DIRECT_CONNECTION:-false}"
export DIRECT_CONNECTION_PROXY_ADDRESS="${DIRECT_CONNECTION_PROXY_ADDRESS:-0.0.0.0}"
export P2P_PROXY_ADDRESS="${P2P_PROXY_ADDRESS:-127.0.0.1}"
export MAX_PLAYERS="${MAX_PLAYERS:-10}"
UPDATE_ON_START="${UPDATE_ON_START:-true}"
GENERATE_SETTINGS="${GENERATE_SETTINGS:-true}"

s="${FLUX_SERVER_DIR}"
exe="${s}/${FLUX_EXE_REL}"
desc="${s}/${FLUX_DESC_REL}"
game_log="${s}/${FLUX_GAME_LOG_REL}"
launch_marker="${FLUX_STATE_DIR}/launch-marker"

game_pid=""
dd_pid=""
tail_pid=""
ticker_pid=""
scheduler_pid=""
dashboard_pid=""
# The dashboard's port when this generation runs WindrosePlus; wp_dropped once crashes turned it off.
wp_port=""
wp_dropped=0
terminating=0
stop_at=0
generation=0
restart_history=()

mkdir -p "${FLUX_STATE_DIR}" "${FLUX_LOG_DIR}" /tmp/.X11-unix
chmod 1777 /tmp/.X11-unix
rm -f "${FLUX_RESTART_MARKER}" "${FLUX_EXIT_FLAG}" "${FLUX_GAME_PID_FILE}"
flux_state_set state starting
flux_state_set planned_restarts 0
flux_state_set unplanned_restarts 0
flux_state_set generation 0
flux_state_set game_started ""
flux_state_set last_restart_reason ""
flux_state_set windrose_plus off

as_steam() {
  setpriv --reuid=steam --regid=steam --init-groups "$@"
}

# shellcheck disable=SC2329  # invoked by the trap below
term_handler() {
  [ "${terminating}" = "1" ] && return 0
  terminating=1
  stop_at="${SECONDS}"
  flux_state_set state stopping
  flux_status_write
  flux_log "stop requested: asking the server to save and exit (SIGINT, once), no restart will follow"
  local pid
  pid="$(flux_game_pid)"
  [ -n "${pid}" ] && flux_signal_game_once "${pid}"
  [ -n "${dd_pid}" ] && kill "${dd_pid}" 2>/dev/null
  return 0
}
trap term_handler TERM INT

# Sleeps $1 seconds in the background and waits on it: bash runs a trap only between commands, so
# a plain sleep would hold a stop for its whole length.
nap() {
  sleep "$1" &
  wait $!
  return 0
}

# ---------------------------------------------------------------------------------------------
# One-time setup: the steam user as PUID/PGID, ownership of the install.
# ---------------------------------------------------------------------------------------------

setup_user() {
  local uid gid
  uid="$(flux_valid_id "${PUID:-1000}")" || {
    flux_log "WARN PUID='${PUID:-}' is not a usable id (a number other than 0): using 1000"
    uid=1000
  }
  gid="$(flux_valid_id "${PGID:-1000}")" || {
    flux_log "WARN PGID='${PGID:-}' is not a usable id (a number other than 0): using 1000"
    gid=1000
  }
  [ "$(id -u steam)" != "${uid}" ] && usermod -o -u "${uid}" steam
  [ "$(id -g steam)" != "${gid}" ] && groupmod -o -g "${gid}" steam
  mkdir -p "${s}"
  if [ -n "$(find "${s}" ! -uid "${uid}" -print -quit 2>/dev/null)" ]; then
    flux_log "setting ownership of ${s} to ${uid}:${gid}"
    chown -R steam:steam "${s}"
  fi
  chown steam:steam "${FLUX_STATE_DIR}" "${FLUX_LOG_DIR}"
  chown -R steam:steam /home/steam/.wine 2>/dev/null
  return 0
}

# ---------------------------------------------------------------------------------------------
# Install and update, with DepotDownloader (anonymous), as the same user the game runs as.
# ---------------------------------------------------------------------------------------------

# $1 = validate (re-hash every file: the stock image's way, used on a container start and on any
# retry) or fast (only what the manifest says changed: a scheduled restart's update).
# Returns 0 on success, 2 when a stop arrived, 3 for a branch that is not a branch name or that
# Steam does not have (never retried), 1 on failure.
install_game() {
  local mode="$1" branch_args attempt rc line ticks dd_log="${FLUX_LOG_DIR}/depotdownloader.log" t0
  local -a args
  if ! branch_args="$(flux_steam_branch_args "${FLUX_STEAM_BRANCH:-}")"; then
    flux_log "ERROR FLUX_STEAM_BRANCH='${FLUX_STEAM_BRANCH}' is not a branch name; not updating"
    return 3
  fi
  for attempt in $(seq 1 "${FLUX_INSTALL_ATTEMPTS}"); do
    args=(/depotdownloader/DepotDownloader -app "${FLUX_STEAM_APP}" -os windows -dir "${s}")
    # shellcheck disable=SC2206  # "" or "-beta <name>": the name was checked above
    args+=(${branch_args})
    [ "${mode}" = "validate" ] && args+=(-validate)
    flux_log "installing/updating the server with DepotDownloader (app ${FLUX_STEAM_APP}, branch ${FLUX_STEAM_BRANCH:-default}, ${mode}, attempt ${attempt}/${FLUX_INSTALL_ATTEMPTS})"
    t0="${SECONDS}"
    as_steam "${args[@]}" >"${dd_log}" 2>&1 &
    dd_pid=$!
    ticks=0
    while kill -0 "${dd_pid}" 2>/dev/null; do
      nap 1
      [ "${terminating}" = "1" ] && break
      if [ -n "${branch_args}" ] && flux_dd_branch_missing "${dd_log}"; then
        kill "${dd_pid}" 2>/dev/null
        wait "${dd_pid}" 2>/dev/null
        dd_pid=""
        flux_log "ERROR the Steam branch '${FLUX_STEAM_BRANCH}' does not exist for app ${FLUX_STEAM_APP} (DepotDownloader would install the public build instead); not updating"
        return 3
      fi
      ticks=$((ticks + 1))
      if [ $((ticks % 30)) = 0 ] && kill -0 "${dd_pid}" 2>/dev/null; then
        # DepotDownloader redraws its progress with carriage returns: show the last one.
        line="$(tail -c 300 "${dd_log}" 2>/dev/null | tr '\r' '\n' | tail -n 1)"
        flux_log "install: ${line}"
      fi
    done
    wait "${dd_pid}" 2>/dev/null
    rc=$?
    dd_pid=""
    [ "${terminating}" = "1" ] && return 2
    if [ "${rc}" = "0" ] && [ -f "${exe}" ]; then
      flux_log "server files are up to date ($((SECONDS - t0)) s)"
      return 0
    fi
    flux_log "WARN DepotDownloader failed (exit ${rc}): $(tail -n 3 "${dd_log}" 2>/dev/null | tr '\r\n' '  ')"
    mode="validate"
    [ "${attempt}" -lt "${FLUX_INSTALL_ATTEMPTS}" ] && nap 10
    [ "${terminating}" = "1" ] && return 2
  done
  return 1
}

# $1 = validate|fast. Decides whether to install at all, and what a failure means.
update_server() {
  local rc
  if [ "${UPDATE_ON_START}" != "true" ] && [ -f "${exe}" ]; then
    flux_log "UPDATE_ON_START=${UPDATE_ON_START}: not updating the server files"
    return 0
  fi
  [ "${UPDATE_ON_START}" != "true" ] && flux_log "UPDATE_ON_START=${UPDATE_ON_START}, but there is no server install yet: installing"
  install_game "$1"
  rc=$?
  [ "${rc}" = "2" ] && return 2
  [ "${rc}" = "0" ] && return 0
  # A server that already has its files can still run the build it has.
  if [ -f "${exe}" ]; then
    flux_log "WARN could not update from Steam; starting the build already installed"
    return 0
  fi
  flux_log "ERROR could not install the server from Steam"
  return 1
}

# ---------------------------------------------------------------------------------------------
# The display, the Wine prefix, the game.
# ---------------------------------------------------------------------------------------------

start_display() {
  rm -f "/tmp/.X${FLUX_DISPLAY#:}-lock" "/tmp/.X11-unix/X${FLUX_DISPLAY#:}"
  as_steam Xvfb "${FLUX_DISPLAY}" -screen 0 1024x768x16 -nolisten tcp >/dev/null 2>&1 &
  for _ in $(seq 1 50); do
    [ -S "/tmp/.X11-unix/X${FLUX_DISPLAY#:}" ] && return 0
    nap 0.2
  done
  flux_log "WARN Xvfb did not come up in 10 s"
  return 0
}

# The prefix is not baked into the image (1.4 GB on every node's pull): the first start of a
# container creates it. Bounded: without the mscoree/mshtml overrides (the image's ENV has them)
# wineboot waits forever on a Mono download prompt.
ensure_prefix() {
  [ -d "${WINEPREFIX:-/home/steam/.wine}/drive_c" ] && return 0
  flux_log "creating the Wine prefix"
  DISPLAY="${FLUX_DISPLAY}" as_steam timeout 120 wineboot --init >/dev/null 2>&1 &
  wait $!
  return 0
}

# Starts the game. Sets game_pid and the run state. The log is the game's own R5.log; Wine's
# stderr goes to wine.log, off the container log.
# R5/Saved/Logs, off the synced volume. Owned by steam, links and new folders included: one
# root-owned entry and setup_user would chown the whole install on every start.
game_logs_off_sync() {
  local logs
  logs="${s}/$(dirname "${FLUX_GAME_LOG_REL}")"
  flux_logs_off_sync "${logs}" "${FLUX_GAME_LOG_DIR}" \
    || flux_log "WARN the game's log folder could not be moved off the synced volume"
  chown -R steam:steam "${FLUX_GAME_LOG_DIR}"
  chown -h steam:steam "${logs}" "$(dirname "${logs}")" "$(dirname "$(dirname "${logs}")")"
}

launch_game() {
  game_logs_off_sync
  : >"${launch_marker}"
  rm -f "${FLUX_EXIT_FLAG}"
  [ -n "${FLUX_WINE_LOG}" ] && printf '=== %s generation %s ===\n' "$(date -u +%FT%TZ)" "${generation}" >>"${FLUX_WINE_LOG}"
  (
    cd "${s}" || exit 1
    exec setpriv --reuid=steam --regid=steam --init-groups \
      env DISPLAY="${FLUX_DISPLAY}" wine "${FLUX_EXE_REL}" -log
  ) >>"${FLUX_WINE_LOG:-/dev/null}" 2>&1 &
  game_pid=$!
  printf '%s\n' "${game_pid}" >"${FLUX_GAME_PID_FILE}"
  flux_state_set game_started "$(date +%s)"
}

# Waits until the game process is gone, and returns its exit status. Once the game has been
# asked to exit it is given a deadline: FLUX_STOP_TIMEOUT counted from the stop request when the
# container is stopping, $1 seconds counted from the first sight of the exit flag when the
# scheduler asked (nobody is waiting on that). It is killed when the deadline passes, or
# FLUX_EXIT_LINGER seconds after its log closed: the save at exit comes before that line, and
# the process lingers a few seconds longer in Wine's teardown (measured 2026-11-18).
await_game_exit() {
  local grace="$1" sched_from=0 closed_at=0 limit from
  while kill -0 "${game_pid}" 2>/dev/null; do
    if [ "${terminating}" = "1" ]; then
      # (The trap may have run before the pid file existed: once per generation, whoever gets there.)
      flux_signal_game_once "${game_pid}"
      limit="${FLUX_STOP_TIMEOUT}" from="${stop_at}"
    elif [ -e "${FLUX_EXIT_FLAG}" ]; then
      [ "${sched_from}" = "0" ] && sched_from="${SECONDS}"
      limit="${grace}" from="${sched_from}"
    else
      nap 1
      continue
    fi
    if [ "${closed_at}" = "0" ] && flux_game_log_closed "${game_log}" "${launch_marker}"; then
      closed_at="${SECONDS}"
    fi
    if [ "${closed_at}" != "0" ] && [ $((SECONDS - closed_at)) -ge "${FLUX_EXIT_LINGER}" ]; then
      flux_log "the game has saved and closed its log; ending its process"
      kill -KILL "${game_pid}" 2>/dev/null
    elif [ $((SECONDS - from)) -ge "${limit}" ]; then
      flux_log "WARN the server was asked to stop ${limit}s ago and has not; killing it"
      kill -KILL "${game_pid}" 2>/dev/null
    fi
    nap 0.2
  done
  wait "${game_pid}" 2>/dev/null
  return $?
}

# ---------------------------------------------------------------------------------------------
# WindrosePlus (opt-in, scripts/flux-wp.sh)
# ---------------------------------------------------------------------------------------------

# Runs a flux-wp.sh function as the steam user: everything it writes is on the owner's volume, where
# a symlink must not steer a write by root. Its log lines go to the container log.
wp_as_steam() {
  # shellcheck disable=SC2016  # expanded by the inner shell
  as_steam env FLUX_LOG="" bash -c 'source /opt/flux/flux-lib.sh; source /opt/flux/flux-wp.sh; "$@"' flux-wp "$@"
}

# Puts the mod in or takes its loader out, before each generation. Sets wp_port.
setup_windrose_plus() {
  wp_port=""
  if ! flux_wp_enabled || [ "${wp_dropped}" = "1" ]; then
    wp_as_steam flux_wp_disable "${s}"
    [ "${wp_dropped}" = "1" ] || flux_state_set windrose_plus off
    return 0
  fi
  if wp_port="$(wp_as_steam flux_wp_prepare "${s}" "${SERVER_PORT}")"; then
    flux_state_set windrose_plus on
  else
    wp_port=""
    wp_as_steam flux_wp_disable "${s}"
    flux_state_set windrose_plus failed
  fi
  return 0
}

# The web dashboard, beside the game. It is never part of the game's health: it is restarted when
# it ends (a few times), and killed with the generation.
dashboard() {
  local tries=0 started=0 log="${FLUX_LOG_DIR}/dashboard.log" child=""
  trap '[ -n "${child}" ] && kill -KILL "${child}" 2>/dev/null; exit 0' TERM
  while [ "${tries}" -lt 5 ]; do
    flux_rotate_log "${log}" 2097152
    # exec, so that ${child} is pwsh itself and not a shell around it.
    (
      exec setpriv --reuid=steam --regid=steam --init-groups \
        env HOME=/home/steam WINDROSEPLUS_CATALOG_BUILD=0 "${FLUX_WP_PWSH}" -NoProfile -NonInteractive \
        -File "${s}/windrose_plus/server/windrose_plus_server.ps1" -GameDir "${s}"
    ) >>"${log}" 2>&1 &
    child=$!
    started=${SECONDS}
    wait "${child}"
    # Only repeated quick ends count: one a week is not a dashboard that cannot run.
    [ $((SECONDS - started)) -ge 600 ] && tries=0
    tries=$((tries + 1))
    flux_log "WARN the WindrosePlus dashboard ended (${tries}/5): $(tail -n 2 "${log}" 2>/dev/null | tr '\r\n' '  ')"
    sleep 10 &
    wait $!
  done
  flux_state_set windrose_plus dashboard_down
  flux_log "ERROR the WindrosePlus dashboard keeps ending; leaving it stopped until the next server restart (see ${log})"
}

# Kills what a generation leaves: the helpers, Wine's server and services, the display.
sweep_generation() {
  local pid
  for pid in "${dashboard_pid}" "${scheduler_pid}" "${ticker_pid}" "${tail_pid}"; do
    [ -n "${pid}" ] && kill "${pid}" 2>/dev/null
  done
  dashboard_pid="" scheduler_pid="" ticker_pid="" tail_pid=""
  timeout 2 setpriv --reuid=steam --regid=steam --init-groups wineserver -k >/dev/null 2>&1
  pkill -KILL -u steam 2>/dev/null
  rm -f "${FLUX_GAME_PID_FILE}"
  flux_state_set game_started ""
}

# While a generation runs: moves `starting` to `running` once THIS generation's log says the game
# listens, keeps the status file fresh, and trims wine.log.
ticker() {
  local n=0 size
  while :; do
    if [ "$(flux_state_get state)" = "starting" ] && [ ! -e "${FLUX_EXIT_FLAG}" ] \
      && flux_game_ready "${game_log}" "${launch_marker}"; then
      flux_state_set state running
      flux_log "the server is up (world loaded; port ${SERVER_PORT}) ($((SECONDS - gen_t0)) s after launch)"
      flux_status_write
    fi
    # The status file: every 30 s (each write runs a few jq/awk processes, which are a visible
    # share of an idle server's CPU), and at every state change.
    [ $((n % 6)) = 0 ] && flux_status_write
    n=$((n + 1))
    if [ $((n % 12)) = 1 ] && [ -n "${FLUX_WINE_LOG}" ]; then
      size="$(stat -c %s "${FLUX_WINE_LOG}" 2>/dev/null || echo 0)"
      [ "${size}" -gt 20971520 ] && : >"${FLUX_WINE_LOG}"
    fi
    sleep 5
  done
}

# ---------------------------------------------------------------------------------------------
# ServerDescription.json
# ---------------------------------------------------------------------------------------------

# The game writes ServerDescription.json only once it has run. Run it, wait for the file, stop it.
first_boot_generate() {
  flux_log "first boot: ServerDescription.json does not exist yet; starting the server once to create it"
  wp_as_steam flux_wp_disable "${s}"
  launch_game
  for _ in $(seq 1 "${FLUX_FIRST_BOOT_WAIT}"); do
    [ -f "${desc}" ] && break
    kill -0 "${game_pid}" 2>/dev/null || break
    [ "${terminating}" = "1" ] && break
    nap 1
  done
  if [ -f "${desc}" ]; then
    flux_log "ServerDescription.json created"
    # The game ignores Ctrl+C while it is still starting up (measured 2026-11-18: a signal sent
    # the moment the file appeared was not honoured in 15 s, on a fresh install). Let it get to
    # the point where the world is loaded first, so its exit is the clean one.
    for _ in $(seq 1 "${FLUX_FIRST_BOOT_SETTLE}"); do
      flux_game_ready "${game_log}" "${launch_marker}" && break
      kill -0 "${game_pid}" 2>/dev/null || break
      [ "${terminating}" = "1" ] && break
      nap 1
    done
  else
    flux_log "WARN ServerDescription.json was not created"
  fi
  # A stop of the temporary run: the same one as always.
  flux_signal_game_once "$(flux_game_pid)"
  await_game_exit 15
  sweep_generation
  [ -f "${desc}" ]
}

patch_description() {
  local new tmp
  [ "${GENERATE_SETTINGS}" = "false" ] && {
    flux_log "GENERATE_SETTINGS=false: leaving ServerDescription.json alone"
    return 0
  }
  if [ ! -f "${desc}" ]; then
    [ "${terminating}" = "1" ] && return 0
    first_boot_generate || {
      flux_log "ERROR the server did not create ServerDescription.json: starting it anyway"
      return 0
    }
    [ "${terminating}" = "1" ] && return 0
  fi
  if ! new="$(flux_patch_description "${desc}" "${P2P_PROXY_ADDRESS}" "${INVITE_CODE:-}" \
    "${USE_DIRECT_CONNECTION}" "${SERVER_PORT}" "${DIRECT_CONNECTION_PROXY_ADDRESS}" \
    "${USER_SELECTED_REGION:-}" "${SERVER_NAME:-}" "${SERVER_PASSWORD:-}" "${MAX_PLAYERS}")" \
    || [ -z "${new}" ]; then
    flux_log "ERROR ServerDescription.json could not be patched (is it valid JSON?): starting with it as it is"
    return 0
  fi
  if flux_json_same "${desc}" "${new}"; then
    flux_log "ServerDescription.json already has these settings"
    return 0
  fi
  tmp="${desc}.flux-tmp"
  printf '%s\n' "${new}" >"${tmp}" && chown steam:steam "${tmp}" && mv -f "${tmp}" "${desc}"
  flux_log "ServerDescription.json patched from the environment"
}

# ---------------------------------------------------------------------------------------------
# One generation
# ---------------------------------------------------------------------------------------------

# $1 = validate|fast|none: how to update first. Returns 0 when the game was launched, 2 when a
# stop arrived, 1 when there is nothing to run.
start_generation() {
  generation=$((generation + 1))
  flux_state_set generation "${generation}"
  rm -f "${FLUX_RESTART_MARKER}"
  if [ "$1" != "none" ]; then
    flux_state_set state installing
    flux_status_write
    update_server "$1"
    case $? in
      2) return 2 ;;
      1) return 1 ;;
    esac
  fi
  [ "${terminating}" = "1" ] && return 2
  flux_state_set state starting
  flux_status_write
  start_display
  ensure_prefix
  [ "${terminating}" = "1" ] && return 2
  patch_description
  [ "${terminating}" = "1" ] && return 2
  setup_windrose_plus
  start_display_if_gone
  flux_banner "Windrose"
  flux_log "starting the server (generation ${generation}, image ${FLUX_IMAGE_VERSION:-dev}, wine ${FLUX_WINE_VERSION:-unknown}), port ${SERVER_PORT}"
  [ "${terminating}" = "1" ] && return 2
  gen_t0="${SECONDS}"
  launch_game
  tail -n 0 -F "${game_log}" 2>/dev/null &
  tail_pid=$!
  ticker &
  ticker_pid=$!
  /opt/flux/flux-scheduler.sh &
  scheduler_pid=$!
  if [ -n "${wp_port}" ]; then
    flux_log "WindrosePlus $(flux_wp_version) is on: live map and console on port ${wp_port}"
    dashboard &
    dashboard_pid=$!
  fi
  flux_status_write
  return 0
}

# The first-boot run's sweep killed the display with everything else.
start_display_if_gone() {
  [ -S "/tmp/.X11-unix/X${FLUX_DISPLAY#:}" ] && pgrep -x Xvfb >/dev/null 2>&1 && return 0
  start_display
}

# ---------------------------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------------------------

flux_banner "Windrose"
flux_log "flux-entrypoint starting (image ${FLUX_IMAGE_VERSION:-dev}, wine ${FLUX_WINE_VERSION:-unknown}, steam branch ${FLUX_STEAM_BRANCH:-default})"
setup_user

# What the next start does about Steam: the first one validates (the stock image's way), a
# scheduled restart updates without re-hashing, a crash does not touch Steam at all.
next_update="validate"
gen_t0="${SECONDS}"

while true; do
  if [ "${terminating}" = "1" ]; then
    flux_log "stopped on request before the server started"
    flux_state_set state stopped
    exit 0
  fi
  start_generation "${next_update}"
  started=$?
  if [ "${started}" = "2" ]; then
    flux_log "stopped on request before the server started"
    sweep_generation
    flux_state_set state stopped
    exit 0
  elif [ "${started}" != "0" ]; then
    flux_log "ERROR the server could not be prepared; ending the container (42)"
    flux_state_set state stopped
    exit 42
  fi

  await_game_exit "${FLUX_RESTART_STOP_GRACE}"
  rc=$?
  reason=""
  [ -f "${FLUX_RESTART_MARKER}" ] && reason="$(cat "${FLUX_RESTART_MARKER}" 2>/dev/null)"
  sweep_generation
  rm -f "${FLUX_RESTART_MARKER}"

  if [ "${terminating}" = "1" ]; then
    flux_log "stopped on request (server exited ${rc}, $((SECONDS - stop_at)) s after the request)"
    flux_state_set state stopped
    flux_status_write
    exit 0
  fi

  [ -z "${reason}" ] && reason="unplanned: the server ended on its own (exit ${rc})"
  flux_state_set last_restart_reason "${reason}"
  flux_state_set state restarting

  if flux_restart_counts "${reason}"; then
    flux_state_set unplanned_restarts $(($(flux_state_get unplanned_restarts 0) + 1))
    now="$(date -u +%s)"
    read -r -a restart_history <<<"$(flux_restarts_in_window "${now}" "${FLUX_RESTART_WINDOW}" "${restart_history[@]}")"
    restart_history+=("${now}")
    # Before the budget: with a small FLUX_RESTART_MAX_ATTEMPTS the mod still has to be tried without.
    wp_limit="${FLUX_WP_CRASH_LIMIT}"
    [ "${FLUX_RESTART_MAX_ATTEMPTS}" -lt "${wp_limit}" ] && wp_limit="${FLUX_RESTART_MAX_ATTEMPTS}"
    if [ -n "${wp_port}" ] && [ "${wp_dropped}" = "0" ] && [ "${#restart_history[@]}" -ge "${wp_limit}" ]; then
      wp_dropped=1
      flux_state_set windrose_plus disabled_after_crashes
      flux_log "WARN ${#restart_history[@]} crashes with WindrosePlus on: leaving it out until the container is restarted"
    fi
    if flux_budget_spent "${#restart_history[@]}" "${FLUX_RESTART_MAX_ATTEMPTS}"; then
      flux_log "${reason}: ${#restart_history[@]} crashes within ${FLUX_RESTART_WINDOW}s (more than the ${FLUX_RESTART_MAX_ATTEMPTS} allowed), so restarting it here is not working. Ending the container so the platform can rebuild or move it (42)."
      flux_state_set state stopped
      flux_status_write
      exit 42
    fi
    next_update="none"
  else
    flux_state_set planned_restarts $(($(flux_state_get planned_restarts 0) + 1))
    next_update="fast"
  fi
  flux_status_write
  flux_log "${reason}: restarting the server in place in ${FLUX_RESTART_BACKOFF}s"
  nap "${FLUX_RESTART_BACKOFF}"
done
