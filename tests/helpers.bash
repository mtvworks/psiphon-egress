# Shared by tests/psiphon.bats. The installer writes its helper scripts as heredocs, so
# the tests pull them out of psiphon_install.sh rather than keeping a second copy that
# could drift from the real one.

REPO="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
INSTALLER="$REPO/psiphon_install.sh"

# A generated script as the installer writes it, @P@ already replaced.
heredoc() { bash "$REPO/tests/render.sh" "$1" "${2:-vps-psiphon}"; }

# A top-level function of the installer, `name() {` through the first `}` at column 0.
installer_fn() { sed -n "/^$1() {/,/^}/p" "$INSTALLER"; }

# A function defined inside a generated script (WD, CLI, GEM), same shape.
heredoc_fn() { heredoc "$1" | sed -n "/^$2() {/,/^}/p"; }

# Read the shared reference parsers before declare -f reformats them.
image_helpers() { sed -n '/^img_repo() /,/^}/p' "$INSTALLER"; }

# ---------------------------------------------------------------- scratch root --
# The generated scripts talk to absolute paths and to docker, systemctl and curl. Under
# a temp root those paths move, and the three binaries become stubs driven by FAKE_*
# variables — so the watchdog can be run for real without root, docker or a network.

# `! grep` alone is exempt from errexit: a later successful assertion could
# mask a match. Also fail on read errors (grep exit 2), not only on matches.
refute_grep() {
  local rc=0
  grep "$@" || rc=$?
  [ "$rc" = 1 ]
}

setup_root() {
  # Match the non-group-writable instance directory on Linux and macOS.
  umask 022
  ROOT="$(mktemp -d)"
  ROOT="$(cd "$ROOT" && pwd -P)"  # /var is a symlink on macOS
  mkdir -p "$ROOT/etc/default" "$ROOT/var/log" "$ROOT/var/lib" "$ROOT/run" \
           "$ROOT/usr/local/sbin" "$ROOT/bin" "$ROOT/metrics" "$ROOT/opt/vps-psiphon/config"
  CALLS="$ROOT/calls.log"; : > "$CALLS"
  FAKE_STARTED="$(date -u -v-1H +%Y-%m-%dT%H:%M:%S.000000000Z 2>/dev/null \
                  || date -u -d '1 hour ago' +%Y-%m-%dT%H:%M:%S.000000000Z)"
  export ROOT CALLS FAKE_STARTED
  for t in RUN ADV GEM YTC WD CLI; do
    heredoc "$t" | sed -e "s#/etc/default/#$ROOT/etc/default/#g" \
                       -e "s#/var/log/#$ROOT/var/log/#g" \
                       -e "s#/var/lib/#$ROOT/var/lib/#g" \
                       -e "s#/run/#$ROOT/run/#g" \
                       -e "s#/opt/vps-psiphon#$ROOT/opt/vps-psiphon#g" \
                       -e "s#/usr/local/sbin/#$ROOT/usr/local/sbin/#g" \
      > "$ROOT/$t.sh"
  done
  chmod +x "$ROOT/WD.sh"
  cp "$ROOT/GEM.sh" "$ROOT/usr/local/sbin/vps-psiphon-gemini-check"
  cp "$ROOT/YTC.sh" "$ROOT/usr/local/sbin/vps-psiphon-youtube-check"
  cp "$ROOT/ADV.sh" "$ROOT/usr/local/sbin/vps-psiphon-advance-region"
  chmod +x "$ROOT"/usr/local/sbin/*
  write_env
  write_stubs
  PATH="$ROOT/bin:$PATH"
}

teardown_root() { [ -n "${ROOT:-}" ] && rm -rf "$ROOT"; }

write_env() {
  cat > "$ROOT/etc/default/vps-psiphon" <<EOF
IMAGE=swarupsengupta2007/psiphon:latest@sha256:${IMAGE_DIGEST:-aaaa}
NAME=vps-psiphon
INSTANCE=1
MODE=packet
PUBLISH_HTTP=0
BIND=127.0.0.1
SOCKS_PORT=1080
EGRESS_REGION=DE
CONF_DIR=$ROOT/opt/vps-psiphon/config
TUN_DEV=vps-psiphon
TUN_ADDR=10.9.1.2
TUN_ADDR6=fd00:10:9:1::2
TUN_TABLE=5101
TUN_TAG=psiphon-tun
OUT_TAG=psiphon-out
FAIL_THRESHOLD=2
GEMINI_STALE_CHECKS=3
DENY_REGIONS='RU BY'
MIN_THROUGHPUT_KBPS=0
REGION_POOL=''
TG_TOKEN=''
TG_CHAT=''
TG_LANG=en
PROBE_URLS='https://gemini.google.com/app'
METRICS_DIR=$ROOT/metrics
EOF
}

write_stubs() {
  cat > "$ROOT/bin/curl" <<'STUB'
#!/usr/bin/env bash
# The first exit can fail. The replacement is healthy unless a test says otherwise.
printf '%s\n' "$*" >> "$ROOT/argv.log"
url=""; out=""; fmt=""; stdin=""; headers=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;;
    -D) headers="$2"; shift ;;
    -w) fmt="$2"; shift ;;
    -K) stdin="$(cat)"; printf '%s\n' "$stdin" >> "$ROOT/stdin.log"; shift ;;
    --data-urlencode) case "$2" in text=*) printf '%s\n' "$2" >> "$ROOT/alerts.log" ;; esac; shift ;;
    http://*|https://*) url="$1" ;;
  esac
  shift
done
case "$stdin" in *api.telegram.org*) exit 0 ;; esac
country=DE
if [ -f "$ROOT/rotated" ]; then
  country=US; FAKE_204='204 0.10'; FAKE_PROBE_CODE=200
  if [ "$(grep -c '^systemctl start ' "$CALLS")" = 1 ]; then FAKE_PROBE_CODE="${FAKE_NEXT_PROBE:-200}"; FAKE_204="${FAKE_NEXT_204:-204 0.10}"; fi
  FAKE_BULK='200 2097152 0.10 0.30'
  if [ "$(grep -c '^systemctl start ' "$CALLS")" = 1 ]; then FAKE_BULK="${FAKE_NEXT_BULK:-$FAKE_BULK}"; fi
fi
case "$url" in
  *gstatic.com/generate_204*)
    code="${FAKE_204:-204 0.10}"
    if [ "$fmt" = '%{http_code}' ]; then echo "${code%% *}"; else echo "$code"; fi ;;
  *youtube.com*)
    if [ "${FAKE_NO_GL:-0}" = 1 ]; then
      if [ -n "$out" ]; then echo '{}' > "$out"; echo '2048000 200'; else printf '{}\n200'; fi
      exit 0
    fi
    if [ "${FAKE_POOL:-0}" = 1 ] && [ -z "$out" ]; then
      if [ "${ANONYMOUS_DENIED:-0}" = 1 ] && [ ! -e "$ROOT/first-page" ]; then
        touch "$ROOT/first-page"; printf '{"GL":"RU"}\n200'; exit 0
      fi
      if [ "${FAKE_SPLIT:-0}" = 1 ]; then echo '{"GL":"DE","remoteHost":"192.0.2.1"}'; exit 0; fi
      n=$(grep -c 'www.youtube.com/' "$ROOT/argv.log")
      printf '{"GL":"DE","remoteHost":"192.0.2.%s"}' "$((2 - n % 2))"
      exit 0
    fi
    printf '{"GL":"%s"}%*s' "$country" "${FAKE_YT_BYTES:-0}" '' > "${out:-/dev/null}"
    echo "${FAKE_YT:-2048000 200}" ;;
  *api.ipify.org*)
    [ "${FAKE_IPIFY_FAIL:-0}" != 1 ] || exit 7
    printf '%s' "${FAKE_IP:-203.0.113.9}"
    if [[ "$fmt" == *'%{http_code}'* ]]; then printf '\n%s' "${IPIFY_CODE:-200}"; fi
    exit "${IPIFY_RC:-0}" ;;
  *speed.cloudflare.com*)
    if [ "${FAKE_POOL:-0}" = 1 ] && [ -n "$headers" ]; then
      n=$(grep -c 'speed.cloudflare.com' "$ROOT/argv.log")
      if [ "${FAKE_SPLIT:-0}" = 1 ]; then
        printf 'cf-meta-ip: 192.0.2.%s\r\n' "$((1 + n % 2))" > "$headers"
        if [ "$n" = 1 ]; then echo '200 2097152 0.10 4.10'; else echo '200 2097152 0.10 0.60'; fi
        exit 0
      fi
      printf 'cf-meta-ip: 192.0.2.%s\r\n' "$((2 - n % 2))" > "$headers"
      if [ "$((n % 2))" = 0 ]; then echo '200 2097152 0.10 2.10'; exit 0; fi
    fi
    echo "${FAKE_BULK:-200 2097152 0.10 0.30}" ;;
  *github.com*) exit 22 ;;
  *) echo "${FAKE_PROBE_CODE:-200}" ;;
esac
STUB
  cat > "$ROOT/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >> "${CALLS:-/dev/null}"
[ ! -f "$ROOT/rotated" ] || FAKE_STARTED=2026-01-02T00:00:00.000000000Z
[ "${FAIL_DOCKER:-}" != offline ] || exit 1
case "$1 $2" in
  "top "*)
    case "${FAIL_INSPECT:-}" in top) exit 1 ;; empty) echo PID ;; *) printf 'PID\n%s\n' "${FAKE_PID:-789}" ;; esac ;;
  "container ls")
    if [ "${FAIL_DOCKER:-}" = inspect ]; then echo 'abcdef012345 vps-psiphon'; fi; exit 0 ;;
  "container inspect")
    if [[ "$*" == *State.Status* ]]; then echo "${CONTAINER_STATUS:-exited}"; exit 0; fi
    if [ "${!#}" = vps-psiphon ] && [ -n "${PREFIX_MOUNT:-}" ]; then FAKE_MOUNT="$PREFIX_MOUNT"; fi
    [ -n "${FAKE_MOUNT:-}" ] || exit 1
    echo "abcdef012345 $FAKE_MOUNT"; exit 0 ;;
  "inspect -f") echo "${FAKE_STARTED:-}"; exit 0 ;;
  "logs "*|"logs --tail") echo '{"noticeType":"Tunnels"}'; exit 0 ;;
esac
exit 0
STUB
  cat > "$ROOT/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
echo "systemctl $*" >> "${CALLS:-/dev/null}"
[ "$1" != "${FAIL_ACTION:-}" ] || exit 1
case "${TIMER_ERROR:-}:$*" in
  'enable-timer:enable --now '*-watchdog.timer|'disable-timer:disable --now '*-watchdog.timer) exit 1 ;;
esac
case "$*" in
  'stop vps-psiphon.service') [ "${FAIL_STOP_CLIENT:-0}" != 1 ] || exit 1 ;;
  'stop '*-watchdog.timer) touch "$ROOT/timer-stopped" ;;
  'disable '*-watchdog.timer) touch "$ROOT/timer-disabled" ;;
  'show '*ActiveState*watchdog.service)
    if [ -e "$ROOT/timer-stopped" ] && [ -n "${DRAIN_REGION:-}" ] && [ ! -e "$ROOT/drained" ]; then
      sed -i.bak "s/^EGRESS_REGION=.*/EGRESS_REGION=$DRAIN_REGION/" "$ROOT/etc/default/vps-psiphon"
      touch "$ROOT/drained"; echo activating
    else echo inactive; fi; exit 0 ;;
  'show '*ActiveState*watchdog.timer)
    if [ "${TIMER_STUCK:-0}" = 1 ]; then echo active; elif [ -e "$ROOT/timer-disabled" ] || [ -e "$ROOT/timer-stopped" ]; then echo inactive; else echo active; fi; exit 0 ;;
  'show '*ActiveState*'.service') echo "${CLIENT_STATE:-inactive}"; exit 0 ;;
  'show '*UnitFileState*watchdog.timer)
    if [ -e "$ROOT/timer-disabled" ]; then echo disabled; exit 0; fi
    [ "${TIMER_CONFIG:-}" != error ] || exit 1
    echo "${TIMER_CONFIG:-enabled}"; exit 0 ;;
  'start '*watchdog.timer) rm -f "$ROOT/timer-stopped" ;;
  'start '*) touch "$ROOT/rotated" ;;
esac
[ "$1" = is-active ] && { echo active; exit 0; }
exit 0
STUB
  printf '#!/bin/sh\nexit 0\n' > "$ROOT/bin/flock"; chmod +x "$ROOT/bin/flock"
  # These tests run without privileges; the Linux root smoke exercises real chown.
  printf '#!/bin/sh\nexit 0\n' > "$ROOT/bin/chown"; chmod +x "$ROOT/bin/chown"
  # The watchdog sleeps between probes and after a rotation.
  printf '#!/usr/bin/env bash\nexit 0\n' > "$ROOT/bin/sleep"
  chmod +x "$ROOT/bin/curl" "$ROOT/bin/docker" "$ROOT/bin/systemctl" "$ROOT/bin/sleep"
}
