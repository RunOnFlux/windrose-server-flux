#!/bin/bash
# WindrosePlus (https://github.com/HumanGenome/WindrosePlus, MIT): the live map and the console,
# opt-in with WINDROSE_PLUS_ENABLED=true. Sourced by the supervisor after flux-lib.sh; sourcing it
# has no side effects.
#
# Everything comes from the image (pinned in the Dockerfile): the UE4SS loader, the Lua mod, the
# HeightmapExporter DLL the map's terrain comes from, and the PowerShell dashboard. Nothing is
# downloaded at start. Windrose+'s own installer and PAK builder are not run: only the map and the
# console are offered, and neither needs a rebuilt game PAK.
#
# The rule: the mod never keeps the game down. Anything that goes wrong here starts the game
# without it, and repeated crashes drop it for the rest of the container's life.

FLUX_WP_SRC="${FLUX_WP_SRC:-/opt/windroseplus}"
FLUX_WP_PWSH="${FLUX_WP_PWSH:-/opt/pwsh/pwsh}"
FLUX_WP_DEFAULT_PORT=8780
# Unplanned restarts inside the crash window after which the mod is left out. Below the crash
# budget (5), so a server the mod breaks comes back before the container ends.
# shellcheck disable=SC2034  # read by the supervisor
FLUX_WP_CRASH_LIMIT=3

# The loader's sample mods do nothing on a dedicated server, and Windrose+'s installer turns them
# off: with them on the game crashed seconds after launch about one start in four (its authors').
FLUX_WP_SAMPLE_MODS="CheatManagerEnablerMod|ConsoleCommandsMod|ConsoleEnablerMod|SplitScreenMod|LineTraceMod|BPML_GenericFunctions|BPModLoaderMod|Keybinds"

flux_wp_enabled() { [ "${WINDROSE_PLUS_ENABLED:-false}" = "true" ]; }

flux_wp_version() { head -n 1 "${FLUX_WP_SRC}/VERSION" 2>/dev/null; }

# $1 = WINDROSE_PLUS_DASHBOARD_PORT, $2 = the game's port. Prints the dashboard's port, or nothing
# (status 1) when there is none to use. The game listens on TCP on its own port too.
flux_wp_port() {
  local port
  port="$(flux_valid_port "${1:-${FLUX_WP_DEFAULT_PORT}}")" || return 1
  [ "${port}" = "$(flux_valid_port "$2")" ] && return 1
  printf '%s' "${port}"
}

# $1 = mods.txt. Sample mods off, ours on; every other line is the owner's and is kept.
flux_wp_mods_txt() {
  local file="$1" name
  [ -f "${file}" ] || : >"${file}"
  sed -i -E "s/^([[:space:]]*(${FLUX_WP_SAMPLE_MODS})[[:space:]]*:[[:space:]]*)1/\10/" "${file}"
  for name in WindrosePlus HeightmapExporter; do
    if grep -qE "^[[:space:]]*${name}[[:space:]]*:" "${file}"; then
      sed -i -E "s/^([[:space:]]*${name}[[:space:]]*:[[:space:]]*)0/\11/" "${file}"
    else
      printf '\n%s : 1\n' "${name}" >>"${file}"
    fi
  done
}

# $1 = windrose_plus.json, $2 = the dashboard port, $3 = the password to use when the file has
# none of its own. Keeps every other setting. Writes only on a change (the volume is synced).
# Fails, leaving the file alone, when it is not a JSON object.
flux_wp_config() {
  local file="$1" port="$2" password="$3" current="{}" new
  if [ -s "${file}" ]; then
    current="$(sed '1s/^\xEF\xBB\xBF//' "${file}" | tr -d '\r')"
  fi
  new="$(jq --argjson port "${port}" --arg pw "${password}" '
    if type != "object" then error("not an object") else . end
    | .server.http_port = $port
    | .rcon.enabled = true
    | if (.rcon.password // "" | tostring) as $p | $p == "" or $p == "changeme"
      then .rcon.password = $pw
      # Text always: the dashboard hands the mod a string, and the mod compares it with the file.
      else .rcon.password |= tostring end' <<<"${current}" 2>/dev/null)" || return 1
  [ -n "${new}" ] || return 1
  if [ -s "${file}" ] && flux_json_same "${file}" "${new}"; then
    return 0
  fi
  printf '%s\n' "${new}" >"${file}.flux-tmp" && mv -f "${file}.flux-tmp" "${file}"
}

flux_wp_password() {
  head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24
}

# $1 = the install dir. True when this image's loader and mod are already in place.
flux_wp_installed() {
  local s="$1" win="$1/R5/Binaries/Win64"
  [ "$(head -n 1 "${s}/windrose_plus/.flux-version" 2>/dev/null)" = "$(flux_wp_version)" ] \
    && [ -f "${win}/dwmapi.dll" ] && [ -f "${win}/ue4ss/UE4SS.dll" ] \
    && [ -f "${win}/ue4ss/Mods/WindrosePlus/Scripts/main.lua" ] \
    && [ -f "${s}/windrose_plus/server/windrose_plus_server.ps1" ]
}

# $1 = the install dir. Copies the loader, the mod and the dashboard into it. The owner's Lua mods
# (ue4ss/Mods/WindrosePlus/Mods), mods.txt lines and windrose_plus.json are kept; the loader's own
# files (UE4SS-settings.ini, Mods/shared) follow the image, as Windrose+'s installer does.
# Run as the steam user: the volume is the owner's, and a symlink there must not steer a root write.
flux_wp_copy() {
  local s="$1" src="${FLUX_WP_SRC}" win="$1/R5/Binaries/Win64" mods mod
  mods="${win}/ue4ss/Mods"
  mod="${mods}/WindrosePlus"
  [ -d "${win}" ] || return 1
  # .flux-managed first: from here on a disable takes the loader out, however far the copy got.
  # .flux-version last: a copy cut short is redone at the next start.
  mkdir -p "${s}/windrose_plus" && : >"${s}/windrose_plus/.flux-managed" || return 1
  rm -f "${s}/windrose_plus/.flux-version" "${win}/dwmapi.dll"
  mkdir -p "${mods}" "${mod}" "${mods}/HeightmapExporter/dlls" "${s}/windrose_plus/config" \
    "${s}/windrose_plus_data/logs" "${s}/windrose_plus_data/rcon" || return 1
  cp -f "${src}/loader/ue4ss/UE4SS.dll" "${win}/ue4ss/UE4SS.dll" || return 1
  cp -f "${src}/UE4SS-settings.ini" "${win}/ue4ss/UE4SS-settings.ini" || return 1
  [ -f "${mods}/mods.txt" ] || cp "${src}/loader/ue4ss/Mods/mods.txt" "${mods}/mods.txt" || return 1
  rm -rf "${mods}/shared"
  cp -R "${src}/loader/ue4ss/Mods/shared" "${mods}/shared" || return 1
  rm -rf "${mod}/Scripts"
  cp -R "${src}/mod/Scripts" "${mod}/Scripts" || return 1
  cp -f "${src}/mod/enabled.txt" "${mod}/enabled.txt" || return 1
  # (A link left by another image to a folder that is gone counts as no folder.)
  if [ ! -e "${mod}/Mods" ]; then
    rm -f "${mod}/Mods"
    cp -R "${src}/mod/Mods" "${mod}/Mods" || return 1
  fi
  cp -f "${src}/HeightmapExporter.dll" "${mods}/HeightmapExporter/dlls/main.dll" || return 1
  printf '1\n' >"${mods}/HeightmapExporter/enabled.txt"
  flux_wp_mods_txt "${mods}/mods.txt" || return 1
  rm -rf "${s}/windrose_plus/server" "${s}/windrose_plus/tools"
  cp -R "${src}/server" "${s}/windrose_plus/server" || return 1
  cp -R "${src}/tools" "${s}/windrose_plus/tools" || return 1
  cp -f "${src}"/config/*.default.ini "${s}/windrose_plus/config/" || return 1
  # The loader last: the game never loads a half-copied install.
  cp -f "${src}/loader/dwmapi.dll" "${win}/dwmapi.dll" || return 1
  flux_wp_version >"${s}/windrose_plus/.flux-version"
}

# $1 = the install dir. Stops the loader from being loaded (the image always asks Wine for the
# volume's dwmapi.dll), only when this image put it there. Settings and mods stay.
flux_wp_disable() {
  local s="$1"
  [ -e "${s}/windrose_plus/.flux-managed" ] || return 0
  # The markers go with it, so a loader the owner puts there afterwards is theirs.
  rm -f "${s}/R5/Binaries/Win64/dwmapi.dll" "${s}/windrose_plus/.flux-managed" "${s}/windrose_plus/.flux-version"
}

# $1 = the install dir, $2 = the game's port. Installs and configures; prints the dashboard port.
# Status 1 = start the game without the mod (the reason is logged).
flux_wp_prepare() {
  local s="$1" port
  if ! port="$(flux_wp_port "${WINDROSE_PLUS_DASHBOARD_PORT:-}" "$2")"; then
    flux_log "ERROR WINDROSE_PLUS_DASHBOARD_PORT='${WINDROSE_PLUS_DASHBOARD_PORT:-}' is not a port apart from the game's (${2}): starting without WindrosePlus" >&2
    return 1
  fi
  # The mod appends to its log every 30 s: a folder of the container, not of the synced volume.
  # Before every launch and before any copy (a standby has the link and no folder behind it).
  flux_logs_off_sync "${s}/windrose_plus_data/logs" "${FLUX_LOG_DIR}/windroseplus" \
    || flux_log "WARN old WindrosePlus logs stay on the synced volume until they can be moved" >&2
  if ! flux_wp_installed "${s}"; then
    flux_log "installing WindrosePlus $(flux_wp_version)" >&2
    if ! flux_wp_copy "${s}"; then
      flux_log "ERROR WindrosePlus could not be installed: starting without it" >&2
      return 1
    fi
  fi
  if ! flux_wp_config "${s}/windrose_plus.json" "${port}" "$(flux_wp_password)"; then
    flux_log "ERROR windrose_plus.json is not valid JSON; fix or delete it. Starting without WindrosePlus" >&2
    return 1
  fi
  printf '%s' "${port}"
}
