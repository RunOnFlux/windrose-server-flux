#!/bin/bash
# Shared helpers for the Windrose image.
#
# SOURCING THIS FILE MUST STAY SIDE-EFFECT FREE: tests/test-flux.sh sources it directly and
# calls the functions with made-up inputs. Everything that decides something takes its inputs as
# arguments, so the decision can be tested without a server, Wine or Docker.

# ---------------------------------------------------------------------------------------------
# Paths. /home/steam/server-files is the one volume the marketplace spec mounts (`g:`, synced):
# the WHOLE Windows install plus the saves. Everything we write for ourselves lives OUTSIDE it.
# ---------------------------------------------------------------------------------------------
FLUX_SERVER_DIR="${FLUX_SERVER_DIR:-/home/steam/server-files}"
FLUX_EXE_REL="${FLUX_EXE_REL:-R5/Binaries/Win64/WindroseServer-Win64-Shipping.exe}"
FLUX_DESC_REL="${FLUX_DESC_REL:-R5/ServerDescription.json}"
FLUX_GAME_LOG_REL="${FLUX_GAME_LOG_REL:-R5/Saved/Logs/R5.log}"
FLUX_SAVES_REL="${FLUX_SAVES_REL:-R5/Saved/SaveProfiles/Default}"
FLUX_STEAM_APP="${FLUX_STEAM_APP:-4129620}"
# Status file and run state: a plain container path, never the synced volume (written every few
# seconds). Lost when the container is recreated, which is right: it describes THIS process.
FLUX_STATE_DIR="${FLUX_STATE_DIR:-/home/steam/.flux}"
FLUX_STATUS_FILE="${FLUX_STATUS_FILE:-${FLUX_STATE_DIR}/status.json}"
# The supervisor's own log is NOT on the synced volume either: written on every line, it would be
# constant Syncthing traffic. 5 MB, then one rotated copy (flux.log.1).
FLUX_LOG_DIR="${FLUX_LOG_DIR:-/var/log/flux}"
FLUX_LOG="${FLUX_LOG-${FLUX_LOG_DIR}/flux.log}"
FLUX_LOG_MAX_BYTES="${FLUX_LOG_MAX_BYTES:-5242880}"
# Wine's own stderr (err: lines): kept here, not in the container log, so it never buries the game.
FLUX_WINE_LOG="${FLUX_WINE_LOG-${FLUX_LOG_DIR}/wine.log}"
FLUX_GAME_LOG_DIR="${FLUX_GAME_LOG_DIR:-${FLUX_LOG_DIR}/game}"
FLUX_GAME_PROCESS="${FLUX_GAME_PROCESS:-WindroseServer-Win64-Shipping.exe}"
# "planned: <why>" in this file means the supervisor's next restart is the plan working.
FLUX_RESTART_MARKER="${FLUX_RESTART_MARKER:-${FLUX_STATE_DIR}/restart-requested}"
# Present once the game has been sent its one exit signal in this generation.
FLUX_EXIT_FLAG="${FLUX_EXIT_FLAG:-${FLUX_STATE_DIR}/exit-signalled}"
FLUX_GAME_PID_FILE="${FLUX_GAME_PID_FILE:-${FLUX_STATE_DIR}/game.pid}"

# One line, to the container's output and (when FLUX_LOG is set) to flux.log, rotated at
# FLUX_LOG_MAX_BYTES (the old file becomes flux.log.1).
flux_log_raw() {
  printf '%s\n' "$1"
  if [ -n "${FLUX_LOG}" ] && mkdir -p "$(dirname "${FLUX_LOG}")" 2>/dev/null; then
    printf '%s\n' "$1" >>"${FLUX_LOG}" 2>/dev/null || return 0
    flux_rotate_log "${FLUX_LOG}" "${FLUX_LOG_MAX_BYTES}"
  fi
  return 0
}

flux_log() {
  flux_log_raw "$(date -u '+%Y-%m-%dT%H:%M:%SZ') [flux] $*"
}

# Moves $1 to $1.1 (replacing the previous one) once it is larger than $2 bytes.
flux_rotate_log() {
  local size
  size="$(stat -c %s "$1" 2>/dev/null || echo 0)"
  if [ "${size}" -gt "$2" ] 2>/dev/null; then
    mv -f "$1" "$1.1" 2>/dev/null
  fi
  return 0
}

# The game's own log folder is a link to $2, outside the volume: the volume is synced to the
# standby, and Syncthing rewrote the whole log there every time the game appended to it.
# $1 = the game's log folder. A folder already there is moved across first; if that fails it
# stays. Called before every launch, since a restore can bring a real folder back.
flux_logs_off_sync() {
  local link="$1" target="$2" aside old rc=0
  mkdir -p "${target}" "$(dirname "${link}")" || return 1
  if [ -d "${link}" ] && [ ! -L "${link}" ]; then
    [ ! "${link}" -ef "${target}" ] || return 1
    aside="$(mktemp -u "${link}.old-flux-XXXXXX")"
    mv -T "${link}" "${aside}" || return 1
  fi
  [ "$(readlink "${link}")" = "${target}" ] || ln -sfn "${target}" "${link}" || return 1
  # What was set aside moves over now, or on a later start when there is room.
  for old in "${link}".old-flux-??????; do
    [ -d "${old}" ] && [ ! -L "${old}" ] || continue
    if flux_move_logs "${old}" "${target}"; then
      rm -rf "${old}" || rc=1
    else
      rc=1
    fi
  done
  return "${rc}"
}

# The start-up banner, through the normal log path (docker logs, the panel's log). ASCII only.
# $1 = the game's name.
flux_banner() {
  local rule='====================================================================='
  flux_log_raw "${rule}"
  flux_log_raw " $1 server image by FluxCloud - https://runonflux.com"
  flux_log_raw " Host this and 30+ other games in one click: https://runonflux.com/games"
  flux_log_raw "${rule}"
}

# ---------------------------------------------------------------------------------------------
# Environment validation. Each takes the raw value; prints the value to use (nothing when the
# value is not usable) and returns 1 for a value that is not usable.
# ---------------------------------------------------------------------------------------------

# $1 = a port. Prints it without leading zeros when it is 1..65535.
flux_valid_port() {
  local v="$1"
  [[ "${v}" =~ ^[0-9]{1,5}$ ]] || return 1
  v=$((10#${v}))
  [ "${v}" -ge 1 ] && [ "${v}" -le 65535 ] || return 1
  printf '%s' "${v}"
}

# $1 = a player count. Prints it when it is a whole number from 1 to 1000.
flux_valid_max_players() {
  local v="$1"
  [[ "${v}" =~ ^[0-9]{1,4}$ ]] || return 1
  v=$((10#${v}))
  [ "${v}" -ge 1 ] && [ "${v}" -le 1000 ] || return 1
  printf '%s' "${v}"
}

# $1 = a boolean, true or false in any case. Prints it lower case.
flux_valid_bool() {
  case "${1,,}" in
    true) printf 'true' ;;
    false) printf 'false' ;;
    *) return 1 ;;
  esac
}

# $1 = a setting that must be a whole number, $2 = the default. Prints the number, or the default
# when the value is empty or not a number (a bad FLUX_* setting must never break an arithmetic test).
flux_uint() {
  if [[ "$1" =~ ^[0-9]{1,9}$ ]]; then
    printf '%s' "$((10#$1))"
  else
    printf '%s' "$2"
  fi
}

# $1 = a PUID/PGID. Prints it when it is a number that is not 0 (the game does not run as root).
flux_valid_id() {
  [[ "$1" =~ ^[0-9]{1,9}$ ]] || return 1
  [ "$((10#$1))" -ne 0 ] || return 1
  printf '%s' "$((10#$1))"
}

# ---------------------------------------------------------------------------------------------
# ServerDescription.json. The game's file has CRLF line ends and tabs; it is read with
# `tr -d '\r'`. ONLY the fields below are ever written, and only when the matching variable says
# so: PersistentServerId, WorldIslandId, DeploymentId, AutoLoadLatestBackupIfHasBroken and
# CanLaunchMultipleServerInstances are the game's, never touched.
# ---------------------------------------------------------------------------------------------

# Reads the file ($1) from stdin's place: prints the patched JSON on stdout, one warning per
# unusable value on stderr. Arguments, in order (all the raw environment values):
#   $1 file  $2 P2P_PROXY_ADDRESS  $3 INVITE_CODE  $4 USE_DIRECT_CONNECTION  $5 SERVER_PORT
#   $6 DIRECT_CONNECTION_PROXY_ADDRESS  $7 USER_SELECTED_REGION  $8 SERVER_NAME
#   $9 SERVER_PASSWORD  ${10} MAX_PLAYERS
# An unusable boolean, port or player count is reported and the field is left as the file has it
# (a value that is not a number must never reach jq as one: that is how the stock image crashes).
flux_patch_description() {
  local file="$1" proxy="$2" invite="$3" direct="$4" port="$5" dcproxy="$6" region="$7"
  local name="$8" password="$9" maxp="${10}" v
  local direct_json=null port_json=null maxp_json=null
  if [ -n "${direct}" ]; then
    if v="$(flux_valid_bool "${direct}")"; then
      direct_json="${v}"
    else
      flux_log "WARN USE_DIRECT_CONNECTION='${direct}' is not true or false: leaving UseDirectConnection as it is" >&2
    fi
  fi
  if [ -n "${port}" ]; then
    if v="$(flux_valid_port "${port}")"; then
      port_json="${v}"
    else
      flux_log "WARN SERVER_PORT='${port}' is not a port (1-65535): leaving DirectConnectionServerPort as it is" >&2
    fi
  fi
  if [ -n "${maxp}" ]; then
    if v="$(flux_valid_max_players "${maxp}")"; then
      maxp_json="${v}"
    else
      flux_log "WARN MAX_PLAYERS='${maxp}' is not a number from 1 to 1000: leaving MaxPlayerCount as it is" >&2
    fi
  fi
  tr -d '\r' <"${file}" | jq --tab \
    --arg proxy "${proxy}" --arg invite "${invite}" --arg dcproxy "${dcproxy}" \
    --arg region "${region}" --arg name "${name}" --arg password "${password}" \
    --argjson direct "${direct_json}" --argjson port "${port_json}" --argjson maxp "${maxp_json}" '
    .ServerDescription_Persistent as $p
    | if ($p | type) != "object" then error("no ServerDescription_Persistent object") else . end
    | (if $proxy   != "" then .ServerDescription_Persistent.P2pProxyAddress = $proxy else . end)
    | (if $invite  != "" then .ServerDescription_Persistent.InviteCode = $invite else . end)
    | (if $direct  != null then .ServerDescription_Persistent.UseDirectConnection = $direct else . end)
    | (if $port    != null then .ServerDescription_Persistent.DirectConnectionServerPort = $port else . end)
    | (if $dcproxy != "" then .ServerDescription_Persistent.DirectConnectionProxyAddress = $dcproxy else . end)
    | (if $region  != "" then .ServerDescription_Persistent.UserSelectedRegion = $region else . end)
    | (if $name    != "" then .ServerDescription_Persistent.ServerName = $name else . end)
    | (if $password != ""
       then .ServerDescription_Persistent.IsPasswordProtected = true
            | .ServerDescription_Persistent.Password = $password
       else .ServerDescription_Persistent.IsPasswordProtected = false
            | .ServerDescription_Persistent.Password = "" end)
    | (if $maxp    != null then .ServerDescription_Persistent.MaxPlayerCount = $maxp else . end)'
}

# $1 = the file, $2 = a jq path expression. Prints the value (nothing when absent).
flux_desc_field() {
  [ -r "$1" ] || return 0
  tr -d '\r' <"$1" 2>/dev/null | jq -r "$2 // empty" 2>/dev/null
}

# $1 = file, $2 = new JSON text. Succeeds (and writes nothing) when both hold the same data.
flux_json_same() {
  local a b
  a="$(tr -d '\r' <"$1" 2>/dev/null | jq -cS . 2>/dev/null)" || return 1
  b="$(printf '%s' "$2" | jq -cS . 2>/dev/null)" || return 1
  [ -n "${a}" ] && [ "${a}" = "${b}" ]
}

# ---------------------------------------------------------------------------------------------
# Steam branch. Optional: passed to DepotDownloader as `-beta <branch>` for a customer who pins
# a build. `default`/`public`/empty are the normal branch. Names are NOT checked against Steam,
# only against characters that could be read as another option.
# ---------------------------------------------------------------------------------------------

# $1 = the requested branch. Prints the DepotDownloader arguments (nothing for the default
# branch). Returns 1 for a value that is not a branch name.
flux_steam_branch_args() {
  local branch="${1:-}"
  case "${branch}" in
    default | public | '') return 0 ;;
  esac
  if [[ ! "${branch}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; then
    return 1
  fi
  printf -- '-beta %s' "${branch}"
}

# $1 = DepotDownloader's log. Succeeds when it says the requested branch does not exist. It does
# NOT stop there: measured with DepotDownloader 3.4.0 (2026-11-18), `-beta nosuchbranch` logs
# `Warning: Depot ... does not have branch named "nosuchbranch". Trying public branch.` and goes on
# to install the PUBLIC build: a typo would silently un-pin a server. The supervisor ends the run
# when it sees this. (A branch with a password reads the same: those are not supported.)
flux_dd_branch_missing() {
  [ -r "$1" ] && grep -q 'does not have branch named' "$1"
}

# ---------------------------------------------------------------------------------------------
# The scheduled restart.
# ---------------------------------------------------------------------------------------------

# $1 = "HH:MM" (24 hour). Prints the minutes after midnight. Returns 1 for anything else,
# including an empty value, which means "no scheduled restart".
flux_restart_minute_of_day() {
  local value="$1" h m
  [[ "${value}" =~ ^([0-9]{1,2}):([0-9]{2})$ ]] || return 1
  h=$((10#${BASH_REMATCH[1]}))
  m=$((10#${BASH_REMATCH[2]}))
  [ "${h}" -le 23 ] && [ "${m}" -le 59 ] || return 1
  printf '%s' $((h * 60 + m))
}

# $1 = minute of the day the restart is set for, $2 = the current minute of the day,
# $3 = the current second of that minute. Prints how many seconds until the next restart. A
# restart due this very minute is tomorrow's: otherwise a server that restarts at 05:00 and is
# back at 05:00:40 restarts again.
flux_seconds_until() {
  local target="$1" now_min="$2" now_sec="${3:-0}" delta
  delta=$(((target - now_min) * 60 - now_sec))
  [ "${delta}" -le 0 ] && delta=$((delta + 86400))
  printf '%s' "${delta}"
}

# ---------------------------------------------------------------------------------------------
# The supervisor's restart budget: a server that keeps dying is not fixed by restarting it in
# the same container forever.
# ---------------------------------------------------------------------------------------------

# $1 = now (epoch seconds), $2 = window in seconds, $3.. = the times of earlier restarts.
# Prints the restarts that are still inside the window, space separated.
flux_restarts_in_window() {
  local now="$1" window="$2" t kept=()
  shift 2
  for t in "$@"; do
    [ "${t}" -gt $((now - window)) ] && kept+=("${t}")
  done
  printf '%s' "${kept[*]}"
}

# $1 = why the last generation ended. Only a server that ended on its own counts against the
# budget: a line that starts with `planned:` is the plan working (a scheduled restart).
flux_restart_counts() {
  case "$1" in
    planned:*) return 1 ;;
    *) return 0 ;;
  esac
}

# $1 = the scheduled restart's HH:MM. The marker line the scheduler writes.
flux_planned_marker() {
  printf 'planned: scheduled restart at %s' "$1"
}

# $1 = how many restarts are in the window now (this one included), $2 = the limit. Succeeds when
# the budget is spent and the container should end.
flux_budget_spent() {
  [ "$1" -gt "$2" ]
}

# ---------------------------------------------------------------------------------------------
# What is installed and what the server says about itself.
# ---------------------------------------------------------------------------------------------

# $1 = the install dir. Prints the Steam manifest id DepotDownloader recorded for the game's own
# depot (the Steamworks redistributable depot, 1004, is skipped); nothing when unknown.
flux_build_id() {
  local f base
  for f in "$1"/.DepotDownloader/*_*.manifest; do
    [ -f "${f}" ] || continue
    base="${f##*/}"
    case "${base}" in 1004_*) continue ;; esac
    base="${base%.manifest}"
    printf '%s' "${base#*_}"
    return 0
  done
  return 1
}

# $1 = the log file, $2 = a marker file. Succeeds when the game's log is one this generation
# wrote (newer than the marker, which is touched just before the launch) and says the world is
# loaded: the data keeper reached `WaitingForFirstAccount` (also true with UseDirectConnection=false,
# where the game opens no socket of its own), or the game listens on its port. An old R5.log from
# the last run says both too, which is why the marker matters.
flux_game_ready() {
  [ -f "$1" ] && [ "$1" -nt "$2" ] \
    && grep -q -E 'IpNetDriver listening on port|Change state [A-Za-z]+ => WaitingForFirstAccount' "$1" 2>/dev/null
}

# $1 = the log file, $2 = a marker file. Succeeds when this generation's log has closed: the
# game wrote everything it was going to write on its way out (the save at exit comes before it).
flux_game_log_closed() {
  [ -f "$1" ] && [ "$1" -nt "$2" ] && tail -n 5 "$1" 2>/dev/null | grep -q '^\[.*\]Log file closed'
}

# $1 = the port. Prints how many TCP connections are ESTABLISHED to it (IPv4 and IPv6 tables).
# The game's gRPC listener is a dual-stack socket, so it appears in tcp6. A DIAGNOSTIC for the
# hub, not a player count: see README, "Players".
flux_port_connections() {
  local hex n=0 f c
  hex="$(printf '%04X' "$1")"
  for f in "${2:-/proc/net/tcp}" "${3:-/proc/net/tcp6}"; do
    [ -r "${f}" ] || continue
    c="$(awk -v h=":${hex}" 'NR>1 && $4=="01" && substr($2, length($2)-4) == h {n++} END {print n+0}' "${f}")"
    n=$((n + c))
  done
  printf '%s' "${n}"
}

# ---------------------------------------------------------------------------------------------
# The status file for the games hub.
# ---------------------------------------------------------------------------------------------

# Prints the status JSON. Arguments, in order:
#   $1 state (installing|starting|running|restarting|stopping)
#   $2 game version (DeploymentId, may be empty)  $3 build (manifest id, may be empty)
#   $4 seconds the current game process has been up (empty when it is not running)
#   $5 last restart reason (may be empty)  $6 planned restarts  $7 unplanned restarts
#   $8 generation  $9 port  ${10} invite code (may be empty)  ${11} world id (may be empty)
#   ${12} established TCP connections to the port (may be empty)
#   ${13} epoch seconds now  ${14} WindrosePlus: off, on, failed, dashboard_down or disabled_after_crashes
# "players" is always null: Windrose has no query port and its log's join/leave lines are not
# verified (README, "Players"). Empty values become null.
flux_status_json() {
  jq -n --arg state "$1" --arg version "$2" --arg build "$3" --arg up "$4" --arg reason "$5" \
    --arg planned "$6" --arg unplanned "$7" --arg gen "$8" --arg port "$9" --arg invite "${10}" \
    --arg world "${11}" --arg conns "${12}" --arg now "${13}" --arg wp "${14:-off}" '
    def s: if . == "" then null else . end;
    def n: if . == "" then null else tonumber end;
    {state: $state,
     game_version: ($version | s), build: ($build | s),
     uptime_seconds: ($up | n),
     last_restart_reason: ($reason | s),
     planned_restarts: ($planned | n), unplanned_restarts: ($unplanned | n),
     generation: ($gen | n), port: ($port | n),
     invite_code: ($invite | s), world_id: ($world | s),
     players: null, port_connections: ($conns | n),
     windrose_plus: $wp,
     updated_at: ($now | tonumber | todate)}'
}

# ---------------------------------------------------------------------------------------------
# World backup helpers (read-only).
# ---------------------------------------------------------------------------------------------

# $1 = the install dir. Prints JSON: the world id, the size in bytes of the world's live folder
# and of its backup folder, and the game's own `*_Latest.zip` backups with mtime and size.
flux_worlds_json() {
  local dir="$1" desc world saves live="" bdir="" live_bytes="" bk_bytes="" list="" f
  desc="${dir}/${FLUX_DESC_REL}"
  saves="${dir}/${FLUX_SAVES_REL}"
  world="$(flux_desc_field "${desc}" '.ServerDescription_Persistent.WorldIslandId')"
  if [ -n "${world}" ]; then
    live="$(find "${saves}/RocksDB_v2" -type d -path "*/Worlds/${world}" 2>/dev/null | head -1)"
    bdir="$(find "${saves}/RocksDB_v2_Backups" -type d -path "*/Worlds/${world}" 2>/dev/null | head -1)"
  fi
  [ -n "${live}" ] && live_bytes="$(du -sb "${live}" 2>/dev/null | cut -f1)"
  [ -n "${bdir}" ] && bk_bytes="$(du -sb "${bdir}" 2>/dev/null | cut -f1)"
  while IFS= read -r f; do
    [ -n "${f}" ] || continue
    list+="$(stat -c '%Y %s %n' "${f}")"$'\n'
  done < <(find "${saves}/RocksDB_v2_Backups" -type f -name '*_Latest.zip' 2>/dev/null | sort)
  jq -n --arg world "${world}" --arg live "${live_bytes}" --arg bk "${bk_bytes}" \
    --arg root "${dir}" --arg list "${list}" '
    def n: if . == "" then null else tonumber end;
    {world_id: (if $world == "" then null else $world end),
     world_bytes: ($live | n), backups_bytes: ($bk | n),
     backups: [ $list | split("\n")[] | select(length > 0)
                | capture("^(?<m>[0-9]+) (?<s>[0-9]+) (?<p>.*)$")
                | {path: (.p | ltrimstr($root + "/")),
                   mtime: (.m | tonumber), modified: (.m | tonumber | todate),
                   bytes: (.s | tonumber)} ]}'
}

# ---------------------------------------------------------------------------------------------
# The running server.
# ---------------------------------------------------------------------------------------------

# Prints the pid of the running game process, recorded by the supervisor in FLUX_GAME_PID_FILE
# when it launched it (`wine <exe>` execs into the game, so the launched pid IS the game, not a
# shell around it). Nothing when there is none or it is gone.
flux_game_pid() {
  local pid
  pid="$(cat "${FLUX_GAME_PID_FILE}" 2>/dev/null)"
  [[ "${pid}" =~ ^[0-9]+$ ]] && kill -0 "${pid}" 2>/dev/null && printf '%s' "${pid}"
}

# Sends the game its exit signal (SIGINT, which Wine delivers as Ctrl+C: the game runs its save at
# exit) ONCE per generation. A second SIGINT is the game's "CTRL-C TO FORCE QUIT" and would cut
# that save short. $1 = the pid. Returns 0 when it sent the signal, 1 when it had already been
# sent (or there was nothing to send it to).
flux_signal_game_once() {
  [ -n "$1" ] || return 1
  [ -e "${FLUX_EXIT_FLAG}" ] && return 1
  mkdir -p "$(dirname "${FLUX_EXIT_FLAG}")" 2>/dev/null
  : >"${FLUX_EXIT_FLAG}" 2>/dev/null
  kill -INT "$1" 2>/dev/null
}

# ---------------------------------------------------------------------------------------------
# Run state: a few one-line files in FLUX_STATE_DIR, written by the supervisor and read by the
# status writer, the scheduler and `flux-windrose status` (separate processes).
# ---------------------------------------------------------------------------------------------

# $1 = key, $2 = value.
flux_state_set() {
  mkdir -p "${FLUX_STATE_DIR}" 2>/dev/null
  printf '%s\n' "$2" >"${FLUX_STATE_DIR}/$1.tmp" 2>/dev/null && mv -f "${FLUX_STATE_DIR}/$1.tmp" "${FLUX_STATE_DIR}/$1" 2>/dev/null
  return 0
}

# $1 = key, $2 = default.
flux_state_get() {
  local v
  v="$(head -n 1 "${FLUX_STATE_DIR}/$1" 2>/dev/null)" || v=""
  printf '%s' "${v:-${2:-}}"
}

# Prints the status JSON for what is true now, from the run state and the server's own files.
flux_status_collect() {
  local desc="${FLUX_SERVER_DIR}/${FLUX_DESC_REL}" up="" started now port pid conns=""
  now="$(date +%s)"
  started="$(flux_state_get game_started "")"
  pid="$(flux_game_pid)"
  [ -n "${pid}" ] && [ -n "${started}" ] && up=$((now - started))
  port="$(flux_desc_field "${desc}" '.ServerDescription_Persistent.DirectConnectionServerPort')"
  [ -n "${port}" ] && [ -n "${pid}" ] && conns="$(flux_port_connections "${port}")"
  flux_status_json "$(flux_state_get state stopped)" \
    "$(flux_desc_field "${desc}" '.DeploymentId')" "$(flux_build_id "${FLUX_SERVER_DIR}")" \
    "${up}" "$(flux_state_get last_restart_reason "")" \
    "$(flux_state_get planned_restarts 0)" "$(flux_state_get unplanned_restarts 0)" \
    "$(flux_state_get generation 0)" "${port}" \
    "$(flux_desc_field "${desc}" '.ServerDescription_Persistent.InviteCode')" \
    "$(flux_desc_field "${desc}" '.ServerDescription_Persistent.WorldIslandId')" \
    "${conns}" "${now}" "$(flux_state_get windrose_plus off)"
}

# Writes the status file (atomically). Quiet: a status file that cannot be written must never
# stop the server.
flux_status_write() {
  local json
  json="$(flux_status_collect 2>/dev/null)" || return 0
  mkdir -p "${FLUX_STATE_DIR}" 2>/dev/null
  printf '%s\n' "${json}" >"${FLUX_STATUS_FILE}.tmp" 2>/dev/null && mv -f "${FLUX_STATUS_FILE}.tmp" "${FLUX_STATUS_FILE}" 2>/dev/null
  chmod 0644 "${FLUX_STATUS_FILE}" 2>/dev/null
  return 0
}

# Moves one log file off the synced volume. The copy goes under a temporary name and only a whole
# one takes the real name, so the original is never deleted on a partial copy; nothing is copied
# without room for it (and FLUX_MOVE_SPARE_KB to spare), so a migration cannot fill the volume the
# game saves to. A newer file already at $2 keeps its name. $1 = the file, $2 = where it goes.
flux_move_log() {
  local src="$1" dst="$2" part="$2.part" need avail
  [ ! "${src}" -ef "${dst}" ] || return 1
  # Copied and then not removable (root-owned, moving as the game user) would be copied again on
  # every start: left until ownership is fixed.
  [ -w "$(dirname "${src}")" ] || return 1
  # An older file (a restore) does not take a newer one's name: it is kept beside it.
  if [ -e "${dst}" ] && [ "${dst}" -nt "${src}" ]; then
    dst="${dst}.prev"
    part="${dst}.part"
  fi
  mkdir -p "$(dirname "${dst}")" || return 1
  need=$((($(stat -c %s "${src}") + 1023) / 1024))
  avail="$(df -Pk "$(dirname "${dst}")" | awk 'NR == 2 {print $4}')"
  [ "${avail:-0}" -gt $((need + ${FLUX_MOVE_SPARE_KB:-65536})) ] || return 1
  if cp -p "${src}" "${part}" && { [ ! -e "${dst}" ] || mv --backup=numbered "${dst}" "${dst}.prev"; } && mv -f "${part}" "${dst}"; then
    rm -f "${src}"
  else
    rm -f "${part}"
    return 1
  fi
}

# Every file of the log folder $1 into $2, one at a time (flux_move_log). Stops at the first that
# cannot move: it and the rest stay where they are.
flux_move_logs() {
  local f left
  [ ! "$1" -ef "$2" ] || return 1
  while IFS= read -r -d '' f; do
    flux_move_log "${f}" "$2/${f#"$1"/}" || return 1
  done < <(find "$1" -type f -print0)
  # The caller deletes the folder: only when a listing that worked finds nothing left in it.
  left="$(find "$1" -type f -print -quit)" || return 1
  [ -z "${left}" ]
}
