#!/bin/bash
# Run INSIDE the container: CPU used by the game process and wineserver over $1 seconds (default
# 60), in cores, from /proc/<pid>/stat deltas.
d="${1:-60}"
tick="$(getconf CLK_TCK)"
g="$(pgrep -f '^[^ ]*WindroseServer-Win64-Shipping.exe( |$)' | head -1)"
w="$(pgrep -x wineserver | head -1)"
t() { awk '{print $14+$15}' "/proc/$1/stat"; }
g0="$(t "${g}")"
w0="$(t "${w}")"
sleep "${d}"
g1="$(t "${g}")"
w1="$(t "${w}")"
awk -v g0="${g0}" -v g1="${g1}" -v w0="${w0}" -v w1="${w1}" -v k="${tick}" -v d="${d}" \
  'BEGIN {printf "game %.3f cores, wineserver %.3f cores, total %.3f cores over %s s\n", (g1-g0)/k/d, (w1-w0)/k/d, (g1-g0+w1-w0)/k/d, d}'
