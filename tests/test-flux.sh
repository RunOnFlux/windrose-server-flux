#!/bin/bash
# Unit tests: the pure decisions in flux-lib.sh. No Docker, no Wine, no game (needs bash, jq,
# awk). Run from the repository root.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
# shellcheck source=scripts/flux-lib.sh
source scripts/flux-lib.sh
# (A prefix assignment on `source` is undone afterwards, so these are set here.)
FLUX_LOG=""
FLUX_STATE_DIR="${tmp}/state"
FLUX_STATUS_FILE="${FLUX_STATE_DIR}/status.json"

pass=0
fail=0
check() { # description, expected, actual
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'FAIL %s\n  expected: [%s]\n  actual:   [%s]\n' "$1" "$2" "$3"
  fi
}
status() { "$@" >/dev/null 2>&1; echo $?; }

# --- Environment validation ----------------------------------------------------------------------
check "port 7777" "7777" "$(flux_valid_port 7777)"
check "port with zeros" "80" "$(flux_valid_port 0080)"
check "port 0 refused" "1" "$(status flux_valid_port 0)"
check "port 65536 refused" "1" "$(status flux_valid_port 65536)"
check "port word refused" "1" "$(status flux_valid_port abc)"
check "port empty refused" "1" "$(status flux_valid_port '')"
check "max players 10" "10" "$(flux_valid_max_players 10)"
check "max players 0 refused" "1" "$(status flux_valid_max_players 0)"
check "max players abc refused" "1" "$(status flux_valid_max_players abc)"
check "max players 4.5 refused" "1" "$(status flux_valid_max_players 4.5)"
check "max players with a jq injection refused" "1" "$(status flux_valid_max_players '1 | halt')"
check "bool True" "true" "$(flux_valid_bool True)"
check "bool FALSE" "false" "$(flux_valid_bool FALSE)"
check "bool yes refused" "1" "$(status flux_valid_bool yes)"
check "a number setting" "30" "$(flux_uint 30 5)"
check "a number with zeros" "7" "$(flux_uint 007 5)"
check "a text setting falls back" "5" "$(flux_uint abc 5)"
check "an empty setting falls back" "5" "$(flux_uint '' 5)"
check "a negative setting falls back" "5" "$(flux_uint -3 5)"
check "an expression setting falls back" "5" "$(flux_uint '1+1' 5)"
check "PUID 1000" "1000" "$(flux_valid_id 1000)"
check "PUID 0 refused" "1" "$(status flux_valid_id 0)"
check "PUID root-ish 00 refused" "1" "$(status flux_valid_id 00)"
check "PUID text refused" "1" "$(status flux_valid_id steam)"

# --- ServerDescription.json patch ----------------------------------------------------------------
# The shape of the game's file: CRLF, tabs, and the fields we must never touch.
desc="${tmp}/ServerDescription.json"
printf '{\r\n\t"Version": 1,\r\n\t"DeploymentId": "0.10.0.9.32-22d39a16",\r\n\t"ServerDescription_Persistent":\r\n\t{\r\n\t\t"PersistentServerId": "27CFE79B",\r\n\t\t"InviteCode": "fba3990a",\r\n\t\t"IsPasswordProtected": true,\r\n\t\t"Password": "old",\r\n\t\t"ServerName": "oldname",\r\n\t\t"WorldIslandId": "43B99507",\r\n\t\t"MaxPlayerCount": 4,\r\n\t\t"UserSelectedRegion": "EU",\r\n\t\t"P2pProxyAddress": "127.0.0.1",\r\n\t\t"UseDirectConnection": false,\r\n\t\t"DirectConnectionServerAddress": "",\r\n\t\t"DirectConnectionServerPort": 7777,\r\n\t\t"DirectConnectionProxyAddress": "0.0.0.0",\r\n\t\t"AutoLoadLatestBackupIfHasBroken": true,\r\n\t\t"CanLaunchMultipleServerInstances": false\r\n\t}\r\n}' >"${desc}"
field() { printf '%s' "$1" | jq -r "$2"; }
patch() { flux_patch_description "${desc}" "$@" 2>"${tmp}/err"; }

out="$(patch 127.0.0.1 '' true 41234 0.0.0.0 '' newname 'pass' 8)"
check "the patch is valid JSON" "0" "$(status jq -e . <<<"${out}")"
check "UseDirectConnection set" "true" "$(field "${out}" .ServerDescription_Persistent.UseDirectConnection)"
check "the port is a number" "number" "$(field "${out}" '.ServerDescription_Persistent.DirectConnectionServerPort|type')"
check "the port is set" "41234" "$(field "${out}" .ServerDescription_Persistent.DirectConnectionServerPort)"
check "MaxPlayerCount is a number" "8" "$(field "${out}" .ServerDescription_Persistent.MaxPlayerCount)"
check "ServerName set" "newname" "$(field "${out}" .ServerDescription_Persistent.ServerName)"
check "password protects" "true" "$(field "${out}" .ServerDescription_Persistent.IsPasswordProtected)"
check "password set" "pass" "$(field "${out}" .ServerDescription_Persistent.Password)"
check "empty InviteCode keeps the file's" "fba3990a" "$(field "${out}" .ServerDescription_Persistent.InviteCode)"
check "empty region keeps the file's" "EU" "$(field "${out}" .ServerDescription_Persistent.UserSelectedRegion)"
check "PersistentServerId untouched" "27CFE79B" "$(field "${out}" .ServerDescription_Persistent.PersistentServerId)"
check "WorldIslandId untouched" "43B99507" "$(field "${out}" .ServerDescription_Persistent.WorldIslandId)"
check "DeploymentId untouched" "0.10.0.9.32-22d39a16" "$(field "${out}" .DeploymentId)"
check "AutoLoad untouched" "true" "$(field "${out}" .ServerDescription_Persistent.AutoLoadLatestBackupIfHasBroken)"
check "CanLaunchMultiple untouched" "false" "$(field "${out}" .ServerDescription_Persistent.CanLaunchMultipleServerInstances)"
check "no stderr on a clean patch" "" "$(cat "${tmp}/err")"
check "the output has no carriage return" "0" "$(printf '%s' "${out}" | grep -c $'\r')"

out="$(patch 127.0.0.1 '' false 7777 0.0.0.0 '' '' '' 10)"
check "empty password turns protection off" "false" "$(field "${out}" .ServerDescription_Persistent.IsPasswordProtected)"
check "empty password is the empty string" "" "$(field "${out}" .ServerDescription_Persistent.Password)"
check "empty name keeps the file's" "oldname" "$(field "${out}" .ServerDescription_Persistent.ServerName)"
out="$(patch 127.0.0.1 newcode true 7777 10.0.0.1 EU2 n 'a "quoted" pa$$ \ word' 10)"
check "InviteCode set" "newcode" "$(field "${out}" .ServerDescription_Persistent.InviteCode)"
check "region set" "EU2" "$(field "${out}" .ServerDescription_Persistent.UserSelectedRegion)"
check "proxy set" "10.0.0.1" "$(field "${out}" .ServerDescription_Persistent.DirectConnectionProxyAddress)"
check "a password with quotes and backslash survives" 'a "quoted" pa$$ \ word' "$(field "${out}" .ServerDescription_Persistent.Password)"

out="$(patch 127.0.0.1 '' true 7777 0.0.0.0 '' '' '' abc)"
check "a bad MAX_PLAYERS does not crash" "0" "$(status jq -e . <<<"${out}")"
check "a bad MAX_PLAYERS leaves the file's value" "4" "$(field "${out}" .ServerDescription_Persistent.MaxPlayerCount)"
check "a bad MAX_PLAYERS is warned about" "1" "$(grep -c 'MAX_PLAYERS' "${tmp}/err")"
out="$(patch 127.0.0.1 '' maybe 99999 0.0.0.0 '' '' '' '5 | error("x")')"
check "bad bool, port and players still produce JSON" "0" "$(status jq -e . <<<"${out}")"
check "a bad bool leaves UseDirectConnection" "false" "$(field "${out}" .ServerDescription_Persistent.UseDirectConnection)"
check "a bad port leaves the port" "7777" "$(field "${out}" .ServerDescription_Persistent.DirectConnectionServerPort)"
check "three warnings" "3" "$(grep -c WARN "${tmp}/err")"
printf '{"Version":1}' >"${tmp}/nodesc.json"
check "a file without ServerDescription_Persistent fails, not silently" "5" "$(flux_patch_description "${tmp}/nodesc.json" 127.0.0.1 '' true 7777 0.0.0.0 '' '' '' 10 >/dev/null 2>&1; echo $?)"
printf 'not json' >"${tmp}/bad.json"
check "a file that is not JSON fails" "1" "$([ "$(status flux_patch_description "${tmp}/bad.json" 127.0.0.1 '' true 7777 0.0.0.0 '' '' '' 10)" != 0 ] && echo 1 || echo 0)"

same="$(flux_patch_description "${desc}" 127.0.0.1 '' false 7777 0.0.0.0 '' '' old 4 2>/dev/null)"
check "settings the file already has are 'same'" "0" "$(status flux_json_same "${desc}" "${same}")"
check "different settings are not" "1" "$(status flux_json_same "${desc}" "$(patch 127.0.0.1 '' true 7777 0.0.0.0 '' '' old 4)")"
check "reading a field" "43B99507" "$(flux_desc_field "${desc}" .ServerDescription_Persistent.WorldIslandId)"
check "reading an absent field" "" "$(flux_desc_field "${desc}" .Nope.Nope)"

# --- Steam branch --------------------------------------------------------------------------------
check "default branch adds no arguments" "" "$(flux_steam_branch_args default)"
check "empty branch is the default" "" "$(flux_steam_branch_args '')"
check "public is the default" "" "$(flux_steam_branch_args public)"
check "a branch is passed as -beta" "-beta some-branch_1.2" "$(flux_steam_branch_args some-branch_1.2)"
check "a branch with a space is refused" "1" "$(status flux_steam_branch_args 'a -validate')"
check "a branch starting with a dash is refused" "1" "$(status flux_steam_branch_args '-dir')"
check "a branch with a quote is refused" "1" "$(status flux_steam_branch_args "a'b")"

printf 'Using app branch: nope.\nWarning: Depot 4129621 does not have branch named "nope". Trying public branch.\n' >"${tmp}/dd1.log"
printf 'Using app branch: beta.\nGot depot key for 4129621 result: OK\n' >"${tmp}/dd2.log"
check "DepotDownloader's fallback to the public branch is recognised" "0" "$(status flux_dd_branch_missing "${tmp}/dd1.log")"
check "a branch that exists is not flagged" "1" "$(status flux_dd_branch_missing "${tmp}/dd2.log")"
check "a missing log is not flagged" "1" "$(status flux_dd_branch_missing "${tmp}/none.log")"

# --- Restart time --------------------------------------------------------------------------------
check "05:00 is minute 300" "300" "$(flux_restart_minute_of_day 05:00)"
check "5:07 is minute 307" "307" "$(flux_restart_minute_of_day 5:07)"
check "23:59 is the last minute" "1439" "$(flux_restart_minute_of_day 23:59)"
check "00:08 is not octal" "8" "$(flux_restart_minute_of_day 00:08)"
check "24:00 is refused" "1" "$(status flux_restart_minute_of_day 24:00)"
check "05:60 is refused" "1" "$(status flux_restart_minute_of_day 05:60)"
check "empty means no restart" "1" "$(status flux_restart_minute_of_day '')"
check "a cron line is refused" "1" "$(status flux_restart_minute_of_day '0 5 * * *')"
check "an hour ahead" "3600" "$(flux_seconds_until 300 240 0)"
check "the seconds already past count" "3570" "$(flux_seconds_until 300 240 30)"
check "earlier today means tomorrow" "82800" "$(flux_seconds_until 300 360 0)"
check "due this very minute means tomorrow" "86370" "$(flux_seconds_until 300 300 30)"
check "exactly now means tomorrow" "86400" "$(flux_seconds_until 300 300 0)"

# --- Crash budget and the planned marker ---------------------------------------------------------
check "old restarts age out" "900 950" "$(flux_restarts_in_window 1000 200 100 700 900 950)"
check "no history" "" "$(flux_restarts_in_window 1000 200)"
check "the planned marker starts with planned:" "planned: scheduled restart at 05:00" "$(flux_planned_marker 05:00)"
check "the scheduler's marker is not counted" "1" "$(status flux_restart_counts "$(flux_planned_marker 05:00)")"
check "a crash is counted" "0" "$(status flux_restart_counts 'unplanned: the server ended on its own (exit 137)')"
check "an unmarked reason is counted" "0" "$(status flux_restart_counts 'whatever')"
check "5 restarts with a limit of 5 is not spent" "1" "$(status flux_budget_spent 5 5)"
check "6 restarts with a limit of 5 is spent" "0" "$(status flux_budget_spent 6 5)"
# The supervisor's loop, in miniature: five crashes in a window is fine, the sixth ends it.
hist=()
verdict=ok
for t in 1000 1010 1020 1030 1040 1050; do
  read -r -a hist <<<"$(flux_restarts_in_window "${t}" 3600 "${hist[@]}")"
  hist+=("${t}")
  flux_budget_spent "${#hist[@]}" 5 && verdict="spent at ${t}"
done
check "the sixth crash in the window ends the container" "spent at 1050" "${verdict}"
hist=()
verdict=ok
for t in 1000 5000 9000 13000 17000 21000 25000; do
  read -r -a hist <<<"$(flux_restarts_in_window "${t}" 3600 "${hist[@]}")"
  hist+=("${t}")
  flux_budget_spent "${#hist[@]}" 5 && verdict="spent at ${t}"
done
check "crashes spread over hours never spend it" "ok" "${verdict}"

# --- Port connections (the TCP tables) -----------------------------------------------------------
printf '  sl  local_address rem_address   st\n   0: 0100007F:A112 0100007F:8CBE 01 0:0 00:0 0 0\n   1: 0100007F:A112 0100007F:8CC0 01 0:0 00:0 0 0\n   2: 00000000:A112 00000000:0000 0A 0:0 00:0 0 0\n   3: 0100007F:1F90 0100007F:A112 01 0:0 00:0 0 0\n' >"${tmp}/tcp"
printf '  sl  local_address remote_address   st\n   0: 00000000000000000000000000000000:A112 00000000000000000000000000000000:0000 0A 0:0 00:0 0 0\n   1: 0000000000000000FFFF00000100007F:A112 0000000000000000FFFF00000100007F:9000 01 0:0 00:0 0 0\n' >"${tmp}/tcp6"
check "established connections to the port, both tables" "3" "$(flux_port_connections 41234 "${tmp}/tcp" "${tmp}/tcp6")"
check "a listener alone is not a connection" "0" "$(flux_port_connections 7777 "${tmp}/tcp" "${tmp}/tcp6")"
check "a missing table is zero" "0" "$(flux_port_connections 41234 "${tmp}/none" "${tmp}/none2")"

# --- This generation's log -----------------------------------------------------------------------
log="${tmp}/R5.log"
marker="${tmp}/marker"
printf 'old run\n[2026.11.18-10.41.32:816][604]Log file closed, 11/18/26 10:41:32\nIpNetDriver listening on port 1\n' >"${log}"
: >"${marker}"
touch -d '2 minutes ago' "${log}"
touch -d '1 minute ago' "${marker}"
check "an old log that says listening is not this generation's" "1" "$(status flux_game_ready "${log}" "${marker}")"
check "an old log that is closed is not this generation's" "1" "$(status flux_game_log_closed "${log}" "${marker}")"
printf 'LogInit: starting\n' >"${log}"
touch "${log}"
check "a new log that does not listen yet" "1" "$(status flux_game_ready "${log}" "${marker}")"
printf 'LogNet: Name:GameNetDriver Def:GameNetDriver R5NetDriver_1 IpNetDriver listening on port 41234\n' >>"${log}"
check "a new log that listens" "0" "$(status flux_game_ready "${log}" "${marker}")"
printf 'LogInit: starting\n[2026.11.18-11.01.18:160][ 71]R5LogDataKeeper: [000071] IR5DataKeeperStateLogger::LogSetState Server. Change state LoadedIslandData => WaitingForFirstAccount in 359.000 ms\n' >"${log}"
touch "${log}"
check "a P2P log (no listening line) that loaded the world is ready" "0" "$(status flux_game_ready "${log}" "${marker}")"
printf 'LogNet: Name:GameNetDriver Def:GameNetDriver R5NetDriver_1 IpNetDriver listening on port 41234\n' >"${log}"
touch "${log}"
check "a new log that has not closed" "1" "$(status flux_game_log_closed "${log}" "${marker}")"
printf 'LogExit: Exiting.\n[2026.11.18-10.41.32:816][604]Log file closed, 11/18/26 10:41:32\n' >>"${log}"
check "a new log that closed" "0" "$(status flux_game_log_closed "${log}" "${marker}")"

# --- Exit signal: once ---------------------------------------------------------------------------
# (A background job of a script starts with SIGINT ignored; `env --default-signal` undoes that.)
env --default-signal=INT sleep 30 &
victim=$!
FLUX_EXIT_FLAG="${tmp}/flag"
flux_signal_game_once "${victim}"
check "the first signal is sent" "0" "$?"
sleep 0.3
check "and the process got it" "1" "$(status kill -0 "${victim}")"
env --default-signal=INT sleep 30 &
victim=$!
flux_signal_game_once "${victim}"
check "a second signal in the same generation is not sent" "1" "$?"
sleep 0.3
check "so the second process is still alive" "0" "$(status kill -0 "${victim}")"
kill "${victim}" 2>/dev/null
check "no pid, no signal" "1" "$(rm -f "${FLUX_EXIT_FLAG}"; status flux_signal_game_once '')"

# --- Status JSON ---------------------------------------------------------------------------------
st="$(flux_status_json running 0.10.0.9.32-22d39a16 6608847723523526671 125 'unplanned: x (exit 3)' 2 3 4 41234 fba3990a 43B99507 1 1763463600)"
check "status: valid" "0" "$(status jq -e . <<<"${st}")"
check "status: state" "running" "$(field "${st}" .state)"
check "status: game version" "0.10.0.9.32-22d39a16" "$(field "${st}" .game_version)"
check "status: build is a string (manifest ids exceed 2^53)" "6608847723523526671" "$(field "${st}" .build)"
check "status: uptime" "125" "$(field "${st}" .uptime_seconds)"
check "status: reason" "unplanned: x (exit 3)" "$(field "${st}" .last_restart_reason)"
check "status: planned count" "2" "$(field "${st}" .planned_restarts)"
check "status: unplanned count" "3" "$(field "${st}" .unplanned_restarts)"
check "status: port" "41234" "$(field "${st}" .port)"
check "status: WindrosePlus is off unless said" "off" "$(field "${st}" .windrose_plus)"
check "status: players is null, never a guess" "null" "$(field "${st}" .players)"
check "status: connections" "1" "$(field "${st}" .port_connections)"
check "status: time" "2025-11-18T11:00:00Z" "$(field "${st}" .updated_at)"
st="$(flux_status_json installing '' '' '' '' 0 0 1 '' '' '' '' 1763463600)"
check "status: empty values are null" "null null null null null" "$(field "${st}" '[.game_version,.build,.uptime_seconds,.invite_code,.port_connections]|map(tostring)|join(" ")')"
check "status: installing" "installing" "$(field "${st}" .state)"
# collected from the run state and the server's own files
srv="${tmp}/srv"
mkdir -p "${srv}/R5" "${srv}/.DepotDownloader"
cp "${desc}" "${srv}/R5/ServerDescription.json"
: >"${srv}/.DepotDownloader/1004_111.manifest"
: >"${srv}/.DepotDownloader/4129621_6608847723523526671.manifest"
check "build id skips the redistributable depot" "6608847723523526671" "$(flux_build_id "${srv}")"
check "build id of an empty install" "1" "$(status flux_build_id "${tmp}/none")"
FLUX_SERVER_DIR="${srv}"
flux_state_set state restarting
flux_state_set last_restart_reason "planned: scheduled restart at 05:00"
flux_state_set planned_restarts 1
col="$(flux_status_collect)"
check "collected: state from the run state" "restarting" "$(field "${col}" .state)"
check "collected: version from ServerDescription" "0.10.0.9.32-22d39a16" "$(field "${col}" .game_version)"
check "collected: world id" "43B99507" "$(field "${col}" .world_id)"
check "collected: no game process, no uptime" "null" "$(field "${col}" .uptime_seconds)"
check "collected: planned" "1" "$(field "${col}" .planned_restarts)"
check "status file is written" "restarting" "$(FLUX_STATUS_FILE="${tmp}/state/status.json" flux_status_write; jq -r .state "${tmp}/state/status.json")"

# --- Worlds --------------------------------------------------------------------------------------
sv="${srv}/${FLUX_SAVES_REL}"
mkdir -p "${sv}/RocksDB_v2/0.10.0/Worlds/43B99507" "${sv}/RocksDB_v2_Backups/Worlds/43B99507" "${sv}/RocksDB_v2/0.10.0/Worlds/OTHER"
head -c 1000 /dev/zero >"${sv}/RocksDB_v2/0.10.0/Worlds/43B99507/data"
head -c 500 /dev/zero >"${sv}/RocksDB_v2/0.10.0/Worlds/OTHER/data"
head -c 300 /dev/zero >"${sv}/RocksDB_v2_Backups/Worlds/43B99507/43B99507_0.10.0_Latest.zip"
head -c 200 /dev/zero >"${sv}/RocksDB_v2_Backups/Worlds/43B99507/43B99507_0.10.0_2026.zip"
touch -d '@1763463600' "${sv}/RocksDB_v2_Backups/Worlds/43B99507/43B99507_0.10.0_Latest.zip"
w="$(flux_worlds_json "${srv}")"
check "worlds: valid" "0" "$(status jq -e . <<<"${w}")"
check "worlds: id" "43B99507" "$(field "${w}" .world_id)"
# (du -sb counts folder entries too on some coreutils: compared with the active world's own du.)
check "worlds: only the active world is counted" "$(du -sb "${sv}/RocksDB_v2/0.10.0/Worlds/43B99507" | cut -f1)" "$(field "${w}" .world_bytes)"
check "worlds: only *_Latest.zip are listed" "1" "$(field "${w}" '.backups|length')"
check "worlds: backup path is relative" "${FLUX_SAVES_REL}/RocksDB_v2_Backups/Worlds/43B99507/43B99507_0.10.0_Latest.zip" "$(field "${w}" '.backups[0].path')"
check "worlds: backup size" "300" "$(field "${w}" '.backups[0].bytes')"
check "worlds: backup mtime" "1763463600" "$(field "${w}" '.backups[0].mtime')"
check "worlds: backup time" "2025-11-18T11:00:00Z" "$(field "${w}" '.backups[0].modified')"
w="$(flux_worlds_json "${tmp}/none")"
check "worlds: nothing installed is still valid JSON" "null 0" "$(field "${w}" '[(.world_id|tostring), (.backups|length)]|join(" ")')"

# --- the game's log folder: a link out of the synced volume ---------------------------------------
gl="$(mktemp -d)"
mkdir -p "${gl}/R5/Saved/Logs" && echo old >"${gl}/R5/Saved/Logs/R5.log"
flux_logs_off_sync "${gl}/R5/Saved/Logs" "${gl}/local/game"
check "Saved/Logs is a link to the local folder" "${gl}/local/game" "$(readlink "${gl}/R5/Saved/Logs")"
check "the older log was moved there" "old" "$(cat "${gl}/local/game/R5.log")"
flux_logs_off_sync "${gl}/R5/Saved/Logs" "${gl}/local/game"
check "a second run leaves no link inside the folder" "1" "$(find "${gl}/local/game" -mindepth 1 | wc -l)"
flux_logs_off_sync "${gl}/new/R5/Saved/Logs" "${gl}/local/game"
check "a volume with no Saved yet gets the link" "${gl}/local/game" "$(readlink "${gl}/new/R5/Saved/Logs")"
mkdir -p "${gl}/S2/Logs" && echo keep >"${gl}/S2/Logs/a" && : >"${gl}/file"
flux_logs_off_sync "${gl}/S2/Logs" "${gl}/file/game"
check "a target that cannot be made leaves the logs where they were" "keep" "$(cat "${gl}/S2/Logs/a")"
rm -rf "${gl}"

# --- flux.log: local, rotated; the start-up banner -----------------------------------------------
lt="$(mktemp -d)"
rule='====================================================================='
want="$(printf '%s\n %s server image by FluxCloud - https://runonflux.com\n Host this and 30+ other games in one click: https://runonflux.com/games\n%s' "${rule}" "Windrose" "${rule}")"
banner_out="$(FLUX_LOG="${lt}/logs/flux.log" flux_banner "Windrose")"
check "the banner is exactly the FluxCloud text" "${want}" "${banner_out}"
check "the banner is ASCII only" "0" "$(printf '%s' "${banner_out}" | LC_ALL=C grep -c -P '[^\x00-\x7F]')"
check "the banner goes to flux.log too" "${want}" "$(cat "${lt}/logs/flux.log")"
check "flux.log lives in /var/log/flux (not the volume) by default" "/var/log/flux/flux.log" "$(unset FLUX_LOG FLUX_LOG_DIR; source scripts/flux-lib.sh; echo "${FLUX_LOG}")"
check "the status file is outside the synced volume by default" "/home/steam/.flux/status.json" "$(unset FLUX_STATE_DIR FLUX_STATUS_FILE; source scripts/flux-lib.sh; echo "${FLUX_STATUS_FILE}")"
check "an empty FLUX_LOG writes no file" "" "$(FLUX_LOG="" flux_log hello >/dev/null; ls "${lt}/none" 2>/dev/null)"
for i in $(seq 1 40); do FLUX_LOG="${lt}/logs/flux.log" FLUX_LOG_MAX_BYTES=500 flux_log "line number ${i} padding padding padding" >/dev/null; done
check "flux.log rotates to one .1" "1" "$([ -s "${lt}/logs/flux.log.1" ] && echo 1 || echo 0)"
check "and the live file stays under the cap" "1" "$([ "$(stat -c %s "${lt}/logs/flux.log")" -le 600 ] && echo 1 || echo 0)"
check "no second rotated copy" "1" "$(status test -e "${lt}/logs/flux.log.2")"
rm -rf "${lt}"

# --- WindrosePlus (flux-wp.sh) --------------------------------------------------------------------
# shellcheck source=scripts/flux-wp.sh
source scripts/flux-wp.sh
check "wp off by default" "1" "$(WINDROSE_PLUS_ENABLED='' status flux_wp_enabled)"
check "wp on only with true" "1" "$(WINDROSE_PLUS_ENABLED=yes status flux_wp_enabled)"
check "wp on" "0" "$(WINDROSE_PLUS_ENABLED=true status flux_wp_enabled)"
check "wp port default" "8780" "$(flux_wp_port '' 7777)"
check "wp port rolled" "34567" "$(flux_wp_port 34567 7777)"
check "wp port same as the game's refused" "1" "$(status flux_wp_port 7777 7777)"
check "wp port word refused" "1" "$(status flux_wp_port abc 7777)"
w="$(mktemp -d)"
printf 'CheatManagerEnablerMod : 1\r\nKeybinds : 1\r\nMyMod : 1\r\nWindrosePlus : 0\r\n' >"${w}/mods.txt"
flux_wp_mods_txt "${w}/mods.txt"
check "wp mods.txt: samples off, ours on once, the owner's kept" "CheatManagerEnablerMod : 0|Keybinds : 0|MyMod : 1|WindrosePlus : 1|HeightmapExporter : 1|" "$(tr -d '\r' <"${w}/mods.txt" | grep . | tr '\n' '|')"
cp "${w}/mods.txt" "${w}/again"; flux_wp_mods_txt "${w}/mods.txt"
check "wp mods.txt: a second pass changes nothing" "0" "$(status cmp "${w}/mods.txt" "${w}/again")"
flux_wp_config "${w}/c.json" 34567 generated
check "wp config: seeded" "34567 true generated" "$(jq -r '"\(.server.http_port) \(.rcon.enabled) \(.rcon.password)"' "${w}/c.json")"
printf '\xEF\xBB\xBF{"rcon":{"password":"mine","enabled":false},"multipliers":{"xp":2}}\r\n' >"${w}/c.json"
flux_wp_config "${w}/c.json" 40000 generated
check "wp config: the owner's password and settings are kept" "40000 true mine 2" "$(jq -r '"\(.server.http_port) \(.rcon.enabled) \(.rcon.password) \(.multipliers.xp)"' "${w}/c.json")"
m="$(stat -c %Y.%i "${w}/c.json")"; flux_wp_config "${w}/c.json" 40000 other
check "wp config: nothing written without a change" "${m}" "$(stat -c %Y.%i "${w}/c.json")"
printf '{"rcon":{"password":"changeme"}}' >"${w}/c.json"; flux_wp_config "${w}/c.json" 40000 generated
printf '{"rcon":{"password":12345}}' >"${w}/n.json"; flux_wp_config "${w}/n.json" 40000 generated
check "wp config: a numeric password becomes text" "string 12345" "$(jq -r '.rcon.password | "\(type) \(.)"' "${w}/n.json")"
check "wp config: changeme is replaced" "generated" "$(jq -r .rcon.password "${w}/c.json")"
printf '{broken' >"${w}/c.json"
check "wp config: invalid JSON refused" "1" "$(status flux_wp_config "${w}/c.json" 40000 generated)"
check "wp config: and left alone" "{broken" "$(cat "${w}/c.json")"
check "wp password is 24 characters" "24" "$(flux_wp_password | tr -d '\n' | wc -c)"
# A fake image payload and install: copy, keep the owner's files, disable.
FLUX_WP_SRC="${w}/src"; FLUX_LOG=""
mkdir -p "${w}/src/loader/ue4ss/Mods/shared" "${w}/src/mod/Scripts" "${w}/src/mod/Mods" "${w}/src/server" "${w}/src/tools" "${w}/src/config" "${w}/s/R5/Binaries/Win64"
for f in loader/dwmapi.dll loader/ue4ss/UE4SS.dll loader/ue4ss/Mods/mods.txt UE4SS-settings.ini mod/Scripts/main.lua mod/enabled.txt server/windrose_plus_server.ps1 config/a.default.ini HeightmapExporter.dll; do echo x >"${w}/src/${f}"; done
echo 9.9.9 >"${w}/src/VERSION"
check "wp prepare prints the port" "34567" "$(WINDROSE_PLUS_DASHBOARD_PORT=34567 flux_wp_prepare "${w}/s" 7777 2>/dev/null)"
check "wp prepare installed everything" "0" "$(status flux_wp_installed "${w}/s")"
echo mine >"${w}/s/R5/Binaries/Win64/ue4ss/Mods/WindrosePlus/Mods/own.lua"
echo 10.0.0 >"${w}/src/VERSION"
flux_wp_copy "${w}/s"
check "wp update keeps the owner's Lua mods" "mine" "$(cat "${w}/s/R5/Binaries/Win64/ue4ss/Mods/WindrosePlus/Mods/own.lua")"
flux_wp_disable "${w}/s"
check "wp disable removes the loader" "1" "$(status test -e "${w}/s/R5/Binaries/Win64/dwmapi.dll")"
check "wp disable keeps the settings" "0" "$(status test -e "${w}/s/windrose_plus.json")"
check "wp disabled is not installed (it is restored next time)" "1" "$(status flux_wp_installed "${w}/s")"
mkdir -p "${w}/u/R5/Binaries/Win64"; echo own >"${w}/u/R5/Binaries/Win64/dwmapi.dll"; flux_wp_disable "${w}/u"
check "wp disable never touches a loader it did not install" "0" "$(status test -e "${w}/u/R5/Binaries/Win64/dwmapi.dll")"
# A copy that fails half way leaves no loader behind.
rm "${w}/src/HeightmapExporter.dll"; rm -rf "${w}/h"; mkdir -p "${w}/h/R5/Binaries/Win64"
check "wp a failed copy is a failed prepare" "1" "$(status flux_wp_prepare "${w}/h" 7777)"
check "wp a failed copy leaves no loader" "1" "$(status test -e "${w}/h/R5/Binaries/Win64/dwmapi.dll")"
echo x >"${w}/src/HeightmapExporter.dll"
mkdir -p "${w}/l/R5/Binaries/Win64/ue4ss/Mods/WindrosePlus"; ln -s ../gone "${w}/l/R5/Binaries/Win64/ue4ss/Mods/WindrosePlus/Mods"
check "wp a dangling Mods link from another image does not block the install" "0" "$(status flux_wp_copy "${w}/l")"
echo old >"${w}/l/R5/Binaries/Win64/ue4ss/Mods/shared/stale.lua"; flux_wp_copy "${w}/l"
check "wp the loader's shared files follow the image" "1" "$(status test -e "${w}/l/R5/Binaries/Win64/ue4ss/Mods/shared/stale.lua")"
flux_wp_disable "${w}/l"; echo own >"${w}/l/R5/Binaries/Win64/dwmapi.dll"; flux_wp_disable "${w}/l"
check "wp a loader put there after a disable is the owner's" "0" "$(status test -e "${w}/l/R5/Binaries/Win64/dwmapi.dll")"
check "wp prepare without a game install fails" "1" "$(status flux_wp_prepare "${w}/empty" 7777)"
rm -rf "${w}"

# --- flux-windrose -------------------------------------------------------------------------------
check "flux-windrose with no command is a usage error" "64" "$(scripts/flux-windrose >/dev/null 2>&1; echo $?)"
check "flux-windrose worlds on an empty dir is JSON" "0" "$(status jq -e .backups < <(FLUX_SERVER_DIR="${tmp}/none" scripts/flux-windrose worlds))"
check "flux-windrose status prints JSON" "stopped" "$(FLUX_STATE_DIR="${tmp}/nostate" FLUX_SERVER_DIR="${tmp}/none" scripts/flux-windrose status | jq -r .state)"

# --- a log moves off the volume whole, or not at all ----------------------------------------------
mt="$(mktemp -d)"
mkdir -p "${mt}/old/sub" && echo line >"${mt}/old/sub/a.log"
FLUX_MOVE_SPARE_KB=999999999999 flux_move_logs "${mt}/old" "${mt}/new"
check "without room nothing moves" "line" "$(cat "${mt}/old/sub/a.log")"
check "and no partial copy is left" "0" "$(find "${mt}" -name 'a.log*' -path '*/new/*' | wc -l)"
flux_move_logs "${mt}/old" "${mt}/new"
check "with room the file moves" "line 0" "$(cat "${mt}/new/sub/a.log") $(find "${mt}/old" -type f | wc -l)"
echo stale >"${mt}/old/sub/a.log" && touch -d '2000-01-01' "${mt}/old/sub/a.log"
flux_move_logs "${mt}/old" "${mt}/new"
check "an older file does not replace a newer one" "line" "$(cat "${mt}/new/sub/a.log")"
rm -rf "${mt}"

# --- a move never loses a log ----------------------------------------------------------------------
mt="$(mktemp -d)"
echo keep >"${mt}/a.log"
check "a file is never moved onto itself" "1 keep" "$(status flux_move_log "${mt}/a.log" "${mt}/a.log") $(cat "${mt}/a.log")"
echo first >"${mt}/b.log" && touch -d '2000-01-01' "${mt}/b.log"
echo second >"${mt}/c.log"
flux_move_log "${mt}/c.log" "${mt}/b.log"
check "a newer file keeps the copy it replaces" "second first" "$(cat "${mt}/b.log") $(cat "${mt}/b.log.prev")"
rm -rf "${mt}"

mt="$(mktemp -d)"
for run in 1 2 3; do
  echo "run${run}" >"${mt}/src" && touch -d "2000-01-0${run}" "${mt}/src"
  flux_move_log "${mt}/src" "${mt}/a.log"
done
check "a name reused again and again keeps every copy" "run1 run2 run3" "$(cat "${mt}"/a.log* | sort | tr '\n' ' ' | sed 's/ $//')"
rm -rf "${mt}"

# --- the link comes first; what cannot move waits, and an older file is kept ------------------------
mt="$(mktemp -d)"
echo old >"${mt}/src" && touch -d '2000-01-01' "${mt}/src" && echo new >"${mt}/dst"
flux_move_log "${mt}/src" "${mt}/dst"
check "an older file is kept beside the newer one" "new old" "$(cat "${mt}/dst") $(cat "${mt}/dst.prev")"
rm -rf "${mt}"

# --- only what the move itself set aside is touched: not a name somebody made by hand --------------
mt="$(mktemp -d)"
mkdir -p "${mt}/S/Logs.old-keepme" && echo mine >"${mt}/S/Logs.old-keepme/a.log"
flux_logs_off_sync "${mt}/S/Logs" "${mt}/local"
check "a folder somebody named Logs.old-keepme stays on the volume" "mine" "$(cat "${mt}/S/Logs.old-keepme/a.log" 2>/dev/null)"
rm -rf "${mt}"

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
[ "${fail}" = "0" ]
