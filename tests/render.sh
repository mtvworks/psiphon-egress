#!/usr/bin/env bash
# Prints one generated script (RUN, ADV, GEM, YTC, WD, CLI) the way the installer writes
# it: the body of its heredoc with @P@ replaced by the instance prefix — exactly what
# put() does. Used by lint.sh and the bats tests.
set -euo pipefail
installer="$(cd "$(dirname "$0")/.." && pwd)/psiphon_install.sh"
tag="${1:?usage: render.sh RUN|ADV|GEM|YTC|WD|CLI [prefix]}"
p="${2:-vps-psiphon}"
body="$(awk -v t="$tag" '$0 ~ "<<\x27"t"\x27$" {f=1; next} $0==t {f=0} f' "$installer")"
[ -n "$body" ] || { echo "heredoc $tag not found in $installer" >&2; exit 1; }
n=1
if [ "$p" != vps-psiphon ]; then n="${p#vps-psiphon-}"; fi
# shellcheck source=/dev/null
source <(sed -n '/^# BEGIN shared installer guards$/,/^# END shared installer guards$/p' "$installer")
render_script "$p" "$n" <<<"$body"
