#!/bin/bash
# End-to-end test: builds the image and boots it on a REAL copy of the game (about 2.9 GB, from a
# previous run of any Windrose server image, with its world generated). Needs Docker, jq, about
# 15 GB of disk for the copies and ~10 minutes. Nothing is pushed anywhere.
#
#   GAME_SRC=/path/to/server-files ./tests/test-image.sh
#
#   GAME_SRC   (required) a pristine install, never touched: every scenario runs on its own copy
#   WORK_DIR   where the copies go (default: a fresh mktemp -d)
#   IMAGE      image to test (default windrose-server-flux:local, built from this repo)
#   NO_BUILD=1 use IMAGE as it is
#   KEEP=1     keep the copies afterwards
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

: "${GAME_SRC:?set GAME_SRC to a pristine Windrose server install (the contents of /home/steam/server-files)}"
IMAGE="${IMAGE:-windrose-server-flux:local}"
WORK_DIR="${WORK_DIR:-$(mktemp -d)}"
mkdir -p "${WORK_DIR}"
PORT=41234
pass=0
fail=0
containers=()

check() { # description, expected, actual
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1))
    printf 'ok   %s\n' "$1"
  else
    fail=$((fail + 1))
    printf 'FAIL %s\n  expected: [%s]\n  actual:   [%s]\n' "$1" "$2" "$3"
  fi
}
ok() { [ "$1" = "0" ] && echo 0 || echo 1; }

cleanup() {
  local c
  for c in "${containers[@]}"; do docker rm -f "${c}" >/dev/null 2>&1; done
  [ -z "${KEEP:-}" ] && rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

# new_copy <name>: a fresh copy of the pristine install.
new_copy() {
  cp -a "${GAME_SRC}" "${WORK_DIR}/$1" || exit 1
}
# run <name> [docker args...]: starts a container on its copy. The name is also the container's.
run() {
  local name="$1"
  shift
  containers+=("wrt-${name}")
  docker rm -f "wrt-${name}" >/dev/null 2>&1
  docker run -d --name "wrt-${name}" --memory 8g -v "${WORK_DIR}/${name}:/home/steam/server-files" \
    -e SERVER_PORT="${PORT}" -e USE_DIRECT_CONNECTION=true "$@" "${IMAGE}" >/dev/null
}
status() { docker exec "wrt-$1" flux-windrose status 2>/dev/null; }
field() { jq -r "$2" <<<"$(status "$1")" 2>/dev/null; }
# wait_for <name> <jq filter that must print true> <seconds>
wait_for() {
  local _
  for _ in $(seq 1 "$(($3 / 2))"); do
    [ "$(field "$1" "$2")" = "true" ] && return 0
    sleep 2
  done
  return 1
}
logs() { docker logs "wrt-$1" 2>&1; }
# game_logs <name>: a copy of the game's own log folder. It is inside the container, not on the
# volume, so this works for a stopped one too.
game_logs() {
  local out="${WORK_DIR}/$1-logs"
  rm -rf "${out}"
  docker cp "wrt-$1:/var/log/flux/game" "${out}" >/dev/null 2>&1
  printf '%s' "${out}"
}
desc() { tr -d '\r' <"${WORK_DIR}/$1/R5/ServerDescription.json" | jq -r "$2"; }
# bound <name> <port> <table: udp|udp6|tcp|tcp6> <state hex: 07 for a bound UDP socket, 0A for a
# listening TCP one>: how many such sockets the container has, from /proc/net.
bound() {
  docker exec "wrt-$1" awk -v h="$(printf ':%04X' "$2")" -v st="$4" \
    'FNR>1 && substr($2, length($2)-4) == h && $4 == st {n++} END {print n+0}' "/proc/net/$3" 2>/dev/null
}

echo "== build"
if [ -z "${NO_BUILD:-}" ]; then
  docker build -t "${IMAGE}" . >/dev/null || { echo "build failed"; exit 1; }
fi
check "init.sh is the entrypoint alias and executable" "0" "$(docker run --rm --entrypoint sh "${IMAGE}" -c 'test -x /home/steam/server/init.sh && test -x /entrypoint.sh && test -x /usr/local/bin/flux-windrose'; echo $?)"
check "the Wine is the pinned one, with fsync" "0" "$(docker run --rm --entrypoint sh "${IMAGE}" -c 'wine --version | grep -q "^wine-10.0" && wine --version | grep -q Fsync'; echo $?)"
check "the entrypoint is syntactically fine" "0" "$(docker run --rm --entrypoint bash "${IMAGE}" -n /opt/flux/flux-entrypoint.sh; echo $?)"

echo "== 1. first boot on the real world, crash in place, then docker stop"
new_copy a
world="$(desc a .ServerDescription_Persistent.WorldIslandId)"
server_id="$(desc a .ServerDescription_Persistent.PersistentServerId)"
# UPDATE_ON_START=true: the install runs ONCE (a real DepotDownloader -validate over the copy).
run a -e UPDATE_ON_START=true -e MAX_PLAYERS=abc -e SERVER_NAME=fluxtest -e SERVER_PASSWORD=
t0=$(date +%s)
wait_for a '.state == "running"' 240
check "the server reaches running" "running" "$(field a .state)"
echo "     startup (container start to listening): $(($(date +%s) - t0)) s"
# (Printed at the container start and again for every generation.)
check "the banner is in the container log" "1" "$([ "$(logs a | grep -c 'Windrose server image by FluxCloud - https://runonflux.com')" -ge 1 ] && echo 1 || echo 0)"
check "the games promo line is in the container log" "1" "$([ "$(logs a | grep -c 'Host this and 30+ other games in one click: https://runonflux.com/games')" -ge 1 ] && echo 1 || echo 0)"
check "the game's own log reaches the container log" "1" "$([ "$(logs a | grep -c 'IpNetDriver listening on port')" -ge 1 ] && echo 1 || echo 0)"
check "SERVER_PORT is honoured: log says listening on it" "1" "$(logs a | grep -c "IpNetDriver listening on port ${PORT}" | awk '{print ($1>0)}')"
check "UDP bound on SERVER_PORT" "1" "$([ "$(($(bound a ${PORT} udp 07) + $(bound a ${PORT} udp6 07)))" -ge 1 ] && echo 1 || echo 0)"
check "gRPC TCP listening on SERVER_PORT" "1" "$([ "$(($(bound a ${PORT} tcp 0A) + $(bound a ${PORT} tcp6 0A)))" -ge 1 ] && echo 1 || echo 0)"
check "nothing listens on the default 7777" "0" "$(($(bound a 7777 udp 07) + $(bound a 7777 udp6 07) + $(bound a 7777 tcp 0A) + $(bound a 7777 tcp6 0A)))"
check "fsync is active (/dev/shm has the fsync file)" "0" "$(docker exec "wrt-a" sh -c 'ls /dev/shm | grep -q fsync'; echo $?)"
check "the game runs as steam, not root" "steam" "$(docker exec wrt-a sh -c 'ps -o user= -p "$(cat /home/steam/.flux/game.pid)"' | tr -d ' ')"
check "a bad MAX_PLAYERS did not stop the server" "running" "$(field a .state)"
check "empty SERVER_PASSWORD: not protected" "false" "$(desc a .ServerDescription_Persistent.IsPasswordProtected)"
check "ServerName from the environment" "fluxtest" "$(desc a .ServerDescription_Persistent.ServerName)"
check "the port is in the file" "${PORT}" "$(desc a .ServerDescription_Persistent.DirectConnectionServerPort)"
check "WorldIslandId unchanged" "${world}" "$(desc a .ServerDescription_Persistent.WorldIslandId)"
check "PersistentServerId unchanged" "${server_id}" "$(desc a .ServerDescription_Persistent.PersistentServerId)"
check "the world loaded (waiting for the first account)" "1" "$(grep -c 'WaitingForFirstAccount' "$(game_logs a)/R5.log" | awk '{print ($1>0)}')"
check "status.json is not on the synced volume" "1" "$([ ! -e "${WORK_DIR}/a/status.json" ] && [ ! -e "${WORK_DIR}/a/.flux" ] && docker exec wrt-a test -f /home/steam/.flux/status.json && echo 1 || echo 0)"
check "the game's log folder is a link out of the synced volume" "/var/log/flux/game" "$(readlink "${WORK_DIR}/a/R5/Saved/Logs")"
check "no game log on the synced volume" "" "$(find "${WORK_DIR}/a/R5/Saved" -name 'R5*.log' -print -quit)"
check "flux.log is not on the synced volume" "1" "$(docker exec wrt-a test -s /var/log/flux/flux.log && [ -z "$(find "${WORK_DIR}/a" -name 'flux.log*' -print -quit)" ] && echo 1 || echo 0)"
check "status: game version from ServerDescription" "$(desc a .DeploymentId)" "$(field a .game_version)"
check "status: world id" "${world}" "$(field a .world_id)"
check "status: players is null (not derivable, see README)" "null" "$(field a .players)"
check "worlds: the world id" "${world}" "$(docker exec wrt-a flux-windrose worlds | jq -r .world_id)"
check "worlds: lists the game's backups" "1" "$([ "$(docker exec wrt-a flux-windrose worlds | jq '.backups|length')" -ge 1 ] && echo 1 || echo 0)"
installs_before="$(logs a | grep -c 'installing/updating the server with DepotDownloader')"
echo "     idle CPU, 60 s, fsync Wine:"
docker cp "$(dirname "$0")/cpu-idle.sh" wrt-a:/tmp/cpu-idle.sh 2>/dev/null && docker exec wrt-a bash /tmp/cpu-idle.sh 60 | sed 's/^/       /'

# kill -9 the game
pid="$(docker exec wrt-a cat /home/steam/.flux/game.pid)"
docker exec wrt-a kill -9 "${pid}"
sleep 4
wait_for a '.generation == 2 and .state == "running"' 180
check "after kill -9: the container is still up" "true" "$(docker inspect -f '{{.State.Running}}' wrt-a)"
check "after kill -9: the game is back (generation 2)" "2" "$(field a .generation)"
check "after kill -9: restarted by the supervisor (new pid)" "1" "$([ "$(docker exec wrt-a cat /home/steam/.flux/game.pid)" != "${pid}" ] && echo 1 || echo 0)"
check "after kill -9: reason is unplanned" "unplanned: the server ended on its own (exit 137)" "$(field a .last_restart_reason)"
check "after kill -9: counted as unplanned" "1" "$(field a .unplanned_restarts)"
check "after kill -9: no second Steam download" "${installs_before}" "$(logs a | grep -c 'installing/updating the server with DepotDownloader')"
check "after kill -9: the container never restarted" "0" "$(docker inspect -f '{{.RestartCount}}' wrt-a)"
check "after kill -9: same world" "${world}" "$(desc a .ServerDescription_Persistent.WorldIslandId)"

t0=$(date +%s.%N)
docker stop wrt-a >/dev/null
t1=$(date +%s.%N)
took="$(awk "BEGIN{printf \"%.1f\", ${t1}-${t0}}")"
echo "     docker stop took ${took} s"
check "docker stop is inside Docker's 10 s" "1" "$(awk "BEGIN{print (${took} < 10)}")"
check "docker stop exit code is 0" "0" "$(docker inspect -f '{{.State.ExitCode}}' wrt-a)"
check "the game was asked once, with Ctrl+C" "1" "$(grep -c 'Engine exit requested (reason: ConsoleCtrl RequestExit)' "$(game_logs a)/R5.log")"
check "the game saved on the way out" "1" "$([ "$(grep -c 'Save backup has finished successfully' "$(game_logs a)/R5.log")" -ge 1 ] && echo 1 || echo 0)"
check "the game closed its log" "1" "$(tail -n 3 "$(game_logs a)/R5.log" | grep -c 'Log file closed')"
check "the stop is not a crash (no restart after it)" "1" "$(logs a | tail -n 3 | grep -c 'stopped on request')"
docker rm -f wrt-a >/dev/null

echo "== 2. a stock image's world boots untouched, then a scheduled restart"
new_copy b
before_zip="$(find "${WORK_DIR}/b/R5/Saved/SaveProfiles" -name '*_Latest.zip' -printf '%f %s\n' | sort)"
restart_at="$(date -u -d '+3 min' +%H:%M)"
run b -e UPDATE_ON_START=true -e FLUX_RESTART_TIME="${restart_at}" -e TZ=UTC -e FLUX_RESTART_WARN_MINUTES=5
wait_for b '.state == "running"' 240
check "the stock world boots" "running" "$(field b .state)"
check "same WorldIslandId" "${world}" "$(field b .world_id)"
check "same PersistentServerId" "${server_id}" "$(desc b .ServerDescription_Persistent.PersistentServerId)"
check "the scheduler is armed" "1" "$(logs b | grep -c "scheduled restart at ${restart_at} (UTC)")"
echo "     waiting for ${restart_at} UTC ..."
wait_for b '.planned_restarts == 1 and .state == "running"' 420
check "the scheduled restart happened, in place" "1" "$(field b .planned_restarts)"
check "its marker starts with planned:" "planned: scheduled restart at ${restart_at}" "$(field b .last_restart_reason)"
check "it was not counted as a crash" "0" "$(field b .unplanned_restarts)"
check "the container was not restarted" "0" "$(docker inspect -f '{{.RestartCount}}' wrt-b)"
check "the game saved before the restart" "1" "$(cat "$(game_logs b)"/R5-backup-*.log | grep -c 'Save backup has finished successfully' | awk '{print ($1>0)}')"
check "the restart updated first (fast, no re-hash)" "1" "$(logs b | grep -c 'fast, attempt 1')"
check "it is back as generation 2" "2" "$(field b .generation)"
check "world unchanged after the restart" "${world}" "$(desc b .ServerDescription_Persistent.WorldIslandId)"
check "server id unchanged after the restart" "${server_id}" "$(desc b .ServerDescription_Persistent.PersistentServerId)"
# Not file by file: RocksDB compacts and deletes .sst files on any start. What a lost database looks like
# is no tables, or a CURRENT that names a manifest which is not there.
check "the world's database is still whole" "ok" "$(cd "${WORK_DIR}/b/R5/Saved/SaveProfiles/Default/RocksDB_v2" &&
  find . -name CURRENT | { n=0; while read -r c; do d="$(dirname "${c}")"
    [ -f "${d}/$(tr -d '\r\n' <"${c}")" ] && [ -n "$(find "${d}" -name '*.sst' -print -quit)" ] || { echo "broken ${d}"; exit; }
    n=$((n + 1)); done; [ "${n}" -gt 0 ] && echo ok; })"
check "the game's backup is still there" "1" "$([ -n "${before_zip}" ] && [ -n "$(find "${WORK_DIR}/b/R5/Saved/SaveProfiles" -name '*_Latest.zip' -print -quit)" ] && echo 1 || echo 0)"
docker rm -f wrt-b >/dev/null

echo "== 3. a branch name that is not one: refused, the installed build still runs"
new_copy c
run c -e UPDATE_ON_START=true -e 'FLUX_STEAM_BRANCH=beta -validate'
wait_for c '.state == "running"' 240
check "an invalid FLUX_STEAM_BRANCH is reported" "1" "$(logs c | grep -c "is not a branch name; not updating")"
check "and the installed build runs" "running" "$(field c .state)"
docker rm -f wrt-c >/dev/null

echo "== 3b. a well-formed branch that Steam does not have: DepotDownloader alone would install the PUBLIC build"
new_copy c2
manifests_before="$(cd "${WORK_DIR}/c2/.DepotDownloader" && md5sum ./*.manifest)"
run c2 -e UPDATE_ON_START=true -e FLUX_STEAM_BRANCH=nosuchbranchxyz
wait_for c2 '.state == "running"' 240
check "the missing branch is refused" "1" "$(logs c2 | grep -c "branch 'nosuchbranchxyz' does not exist")"
check "the install's manifests are untouched" "${manifests_before}" "$(cd "${WORK_DIR}/c2/.DepotDownloader" && md5sum ./*.manifest)"
check "the installed build runs" "running" "$(field c2 .state)"
docker rm -f wrt-c2 >/dev/null

echo "== 4. the crash budget: a second crash inside the window ends the container with 42"
new_copy d
run d -e UPDATE_ON_START=false -e FLUX_RESTART_MAX_ATTEMPTS=1 -e FLUX_RESTART_BACKOFF=1
wait_for d '.state == "running"' 240
pid="$(docker exec wrt-d cat /home/steam/.flux/game.pid)"
docker exec wrt-d kill -9 "${pid}"
# (The pid file is gone between generations: wait for the new pid, not merely for a different one.)
for _ in $(seq 1 60); do
  now="$(docker exec wrt-d cat /home/steam/.flux/game.pid 2>/dev/null)"
  [ -n "${now}" ] && [ "${now}" != "${pid}" ] && [ "$(field d .generation)" = "2" ] && break
  sleep 1
done
check "one crash is within the budget" "true" "$(docker inspect -f '{{.State.Running}}' wrt-d)"
docker exec wrt-d kill -9 "$(docker exec wrt-d cat /home/steam/.flux/game.pid)"
for _ in $(seq 1 30); do [ "$(docker inspect -f '{{.State.Running}}' wrt-d)" = "false" ] && break; sleep 1; done
check "the second ends the container" "false" "$(docker inspect -f '{{.State.Running}}' wrt-d)"
check "with exit code 42" "42" "$(docker inspect -f '{{.State.ExitCode}}' wrt-d)"
docker rm -f wrt-d >/dev/null

echo "== 5. a stop during the install is a clean stop (exit 0, quickly)"
mkdir -p "${WORK_DIR}/e"
run e -e UPDATE_ON_START=true
sleep 6
check "the install is running" "installing" "$(field e .state)"
t0=$(date +%s.%N)
docker stop wrt-e >/dev/null
t1=$(date +%s.%N)
took="$(awk "BEGIN{printf \"%.1f\", ${t1}-${t0}}")"
echo "     docker stop took ${took} s"
check "stopped in time" "1" "$(awk "BEGIN{print (${took} < 10)}")"
check "exit code 0" "0" "$(docker inspect -f '{{.State.ExitCode}}' wrt-e)"
check "the supervisor says it stopped on request" "1" "$(logs e | grep -c 'stopped on request')"
docker rm -f wrt-e >/dev/null

echo "== 6. a stop while the game is still loading (it does not honour Ctrl+C yet)"
new_copy f
run f -e UPDATE_ON_START=false
for _ in $(seq 1 120); do grep -q 'starting the server (generation 1' < <(logs f) && break; sleep 1; done
sleep 8
check "it is still loading" "starting" "$(field f .state)"
t0=$(date +%s.%N)
docker stop wrt-f >/dev/null
t1=$(date +%s.%N)
took="$(awk "BEGIN{printf \"%.1f\", ${t1}-${t0}}")"
echo "     docker stop during loading took ${took} s"
check "stopped inside Docker's 10 s" "1" "$(awk "BEGIN{print (${took} < 10)}")"
check "exit code 0" "0" "$(docker inspect -f '{{.State.ExitCode}}' wrt-f)"
docker rm -f wrt-f >/dev/null

echo "== 7. WindrosePlus: map and console on, a clean stop, off again, dropped after crashes"
new_copy g
WPP=34567
wp() { curl -s -m 40 -H "X-RCON-Password: $(jq -r .rcon.password "${WORK_DIR}/g/windrose_plus.json")" "$@"; }
wp_up() { local _; for _ in $(seq 1 60); do [ "$(curl -s -m 3 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${WPP}/api/health")" = "200" ] && return 0; sleep 2; done; return 1; }
run g -e UPDATE_ON_START=false -e WINDROSE_PLUS_ENABLED=true -e WINDROSE_PLUS_DASHBOARD_PORT=${WPP} -p 127.0.0.1:${WPP}:${WPP}
wait_for g '.state == "running"' 300
check "with the mod: the server reaches running" "running" "$(field g .state)"
check "status says the mod is on" "on" "$(field g .windrose_plus)"
wp_up
check "the dashboard answers from outside the container" "0" "$?"
check "the dashboard did not fall back to localhost" "0" "$(docker exec wrt-g grep -c 'this PC only' /var/log/flux/dashboard.log)"
check "no password, no status" "401" "$(curl -s -m 10 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${WPP}/api/status")"
sleep 20
check "the mod in the game reports its version" "$(docker exec wrt-g cat /opt/windroseplus/VERSION)" "$(wp "http://127.0.0.1:${WPP}/api/status" | jq -r .server.windrose_plus)"
check "a console command makes the round trip into the game" "ok" "$(wp -H 'Content-Type: application/json' -d '{"command":"wp.status"}' "http://127.0.0.1:${WPP}/api/rcon" | jq -r .status)"
# The games hub sends the password in the body, with no header.
body_rcon() { curl -s -m 40 -H 'Content-Type: application/json' -d "$(jq -cn --arg p "$1" '{command:"wp.status",password:$p}')" "${@:2}" "http://127.0.0.1:${WPP}/api/rcon"; }
check "a command with the password in the body makes the round trip" "ok" "$(body_rcon "$(jq -r .rcon.password "${WORK_DIR}/g/windrose_plus.json")" | jq -r .status)"
check "a wrong password in the body is refused" "401" "$(body_rcon nope -o /dev/null -w '%{http_code}')"
check "the live map page is served" "200" "$(wp -o /dev/null -w '%{http_code}' "http://127.0.0.1:${WPP}/livemap")"
pw="$(jq -r .rcon.password "${WORK_DIR}/g/windrose_plus.json")"
check "the password is not in the container log" "0" "$(logs g | grep -cF "${pw}")"
check "the mod is on the volume (not a vacuous check)" "1" "$([ -f "${WORK_DIR}/g/windrose_plus.json" ] && echo 1)"
check "nothing on the volume belongs to root" "" "$(find "${WORK_DIR}/g" -uid 0 -print -quit)"
check "the dashboard runs as steam" "steam" "$(docker exec wrt-g sh -c 'ps -o user= -C pwsh' | head -1 | tr -d ' ')"
echo "     idle CPU, 60 s, with WindrosePlus:"
docker cp "$(dirname "$0")/cpu-idle.sh" wrt-g:/tmp/cpu-idle.sh && docker exec wrt-g bash /tmp/cpu-idle.sh 60 | sed 's/^/       /'
t0=$(date +%s.%N)
docker stop wrt-g >/dev/null
t1=$(date +%s.%N)
took="$(awk "BEGIN{printf \"%.1f\", ${t1}-${t0}}")"
echo "     docker stop took ${took} s"
check "with the mod: stopped inside 10 s" "1" "$(awk "BEGIN{print (${took} < 10)}")"
check "with the mod: exit code 0" "0" "$(docker inspect -f '{{.State.ExitCode}}' wrt-g)"
check "with the mod: the game closed its log" "1" "$(tail -n 3 "$(game_logs g)/R5.log" | grep -c 'Log file closed')"
docker rm -f wrt-g >/dev/null

run g -e UPDATE_ON_START=false
wait_for g '.state == "running"' 300
check "switched off: runs" "running" "$(field g .state)"
check "switched off: status says so" "off" "$(field g .windrose_plus)"
check "switched off: the loader is gone" "1" "$([ ! -e "${WORK_DIR}/g/R5/Binaries/Win64/dwmapi.dll" ] && echo 1 || echo 0)"
check "switched off: no dashboard" "0" "$(docker exec wrt-g sh -c 'ps -C pwsh -o pid= | wc -l')"
check "switched off: the settings stay" "${pw}" "$(jq -r .rcon.password "${WORK_DIR}/g/windrose_plus.json")"
docker rm -f wrt-g >/dev/null

run g -e UPDATE_ON_START=false -e WINDROSE_PLUS_ENABLED=true -e WINDROSE_PLUS_DASHBOARD_PORT=${WPP} -e FLUX_RESTART_BACKOFF=1
for n in 1 2 3; do
  wait_for g ".generation == ${n} and .state == \"running\"" 300
  docker exec wrt-g kill -9 "$(docker exec wrt-g cat /home/steam/.flux/game.pid)"
done
wait_for g '.generation == 4 and .state == "running"' 300
check "after three crashes the mod is left out" "disabled_after_crashes" "$(field g .windrose_plus)"
check "and the server runs without it" "running" "$(field g .state)"
check "and its loader is gone" "1" "$([ ! -e "${WORK_DIR}/g/R5/Binaries/Win64/dwmapi.dll" ] && echo 1 || echo 0)"
docker rm -f wrt-g >/dev/null

echo
printf '%d passed, %d failed\n' "${pass}" "${fail}"
[ "${fail}" = "0" ]
