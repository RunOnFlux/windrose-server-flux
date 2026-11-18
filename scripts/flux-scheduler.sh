#!/bin/bash
# The scheduled restart, one per day, started by the supervisor for each generation.
#
#   FLUX_RESTART_TIME           HH:MM, 24 hour, in the container's TZ. Empty = no scheduled restart.
#   FLUX_RESTART_WARN_MINUTES   accepted for compatibility with the other games' specs; it does
#                               nothing here (see below)
#
# A restart is also when the server updates (the supervisor runs DepotDownloader before the
# next start, unless UPDATE_ON_START=false).
#
# THERE IS NO WARNING TO SEND. Windrose has no RCON, no admin console and no broadcast, and
# this image adds no mod that could (no UE4SS, no WindrosePlus). It also has no query port, and
# its log's join/leave lines are not verified, so the scheduler cannot wait for an empty server
# either (README, "Players"): the restart happens AT THE TIME, whoever is online. Pick a quiet
# hour. The save at exit makes it safe, but a player is dropped.
#
# THE RESTART IS SIGINT, the signal `docker stop` is turned into: the game saves and exits, the
# supervisor starts the next generation in place. The marker line starts with `planned:` so the
# supervisor does not count it against the crash budget.

set -uo pipefail
# shellcheck source=scripts/flux-lib.sh
source /opt/flux/flux-lib.sh

target="$(flux_restart_minute_of_day "${FLUX_RESTART_TIME:-}")" || {
  [ -n "${FLUX_RESTART_TIME:-}" ] && flux_log "WARN FLUX_RESTART_TIME='${FLUX_RESTART_TIME}' is not HH:MM; no scheduled restart"
  exit 0
}
[ -n "${FLUX_RESTART_WARN_MINUTES:-}" ] && flux_log "FLUX_RESTART_WARN_MINUTES is set, but Windrose cannot announce anything to players: the restart is not announced"

# The restart, as an absolute time, computed once, so the countdown cannot roll over to
# tomorrow halfway through.
now_h=0 now_m=0 now_s=0
IFS=: read -r now_h now_m now_s <<<"$(date +%H:%M:%S)"
due=$(($(date +%s) + $(flux_seconds_until "${target}" $((10#${now_h} * 60 + 10#${now_m})) $((10#${now_s})))))

flux_log "scheduled restart at ${FLUX_RESTART_TIME} (${TZ:-UTC}), in $(((due - $(date +%s)) / 60)) minutes, with no warning to players (Windrose cannot send one)"

# Sleeps in steps of at most five minutes so a clock that moves is noticed.
while :; do
  left=$((due - $(date +%s)))
  [ "${left}" -le 0 ] && break
  sleep $((left > 300 ? 300 : left))
done

pid="$(flux_game_pid)"
if [ -z "${pid}" ]; then
  flux_log "scheduled restart due, but the server is not running; nothing to restart"
  exit 0
fi
flux_planned_marker "${FLUX_RESTART_TIME}" >"${FLUX_RESTART_MARKER}"
flux_log "scheduled restart: asking the server to save and exit"
flux_signal_game_once "${pid}"
