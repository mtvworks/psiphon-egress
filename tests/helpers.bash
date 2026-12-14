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

# The image helpers are one-liners in the installer; the comment above them marks the block.
image_helpers() { sed -n '/^# Image references are kept/,/^}/p' "$INSTALLER"; }

# The env file the installer writes, as text: what a reinstall and the watchdog read.
env_block() { sed -n '/^cat > "\$env_tmp" <<EOF$/,/^EOF$/p' "$INSTALLER"; }

# ---------------------------------------------------------------- scratch root --
# The generated scripts talk to absolute paths and to docker, systemctl and curl. Under
# a temp root those paths move, and the three binaries become stubs driven by FAKE_*
# variables — so the watchdog can be run for real without root, docker or a network.

setup_root() {
  ROOT="$(mktemp -d)"
  mkdir -p "$ROOT/etc/default" "$ROOT/var/log" "$ROOT/var/lib" "$ROOT/run" \
           "$ROOT/usr/local/sbin" "$ROOT/bin" "$ROOT/metrics" "$ROOT/config" "$ROOT/opt/vps-psiphon"
  CALLS="$ROOT/calls.log"; : > "$CALLS"
  FAKE_STARTED="$(date -u -v-1H +%Y-%m-%dT%H:%M:%S.000000000Z 2>/dev/null \
                  || date -u -d '1 hour ago' +%Y-%m-%dT%H:%M:%S.000000000Z)"
  export ROOT CALLS FAKE_STARTED
  for t in RUN ADV GEM YTC WD CLI; do
    heredoc "$t" | sed -e "s#/etc/default/#$ROOT/etc/default/#g" \
                       -e "s#/var/log/#$ROOT/var/log/#g" \
                       -e "s#/var/lib/#$ROOT/var/lib/#g" \
                       -e "s#/run/#$ROOT/run/#g" \
                       -e "s#/opt/vps-psiphon/#$ROOT/opt/vps-psiphon/#g" \
                       -e "s#/usr/local/sbin/#$ROOT/usr/local/sbin/#g" \
                       -e "s#/tmp/vps-psiphon.speed#$ROOT/speed#" \
      > "$ROOT/$t.sh"
  done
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
BIND=127.0.0.1
SOCKS_PORT=1080
EGRESS_REGION=DE
CONF_DIR=$ROOT/config
TUN_DEV=vps-psiphon
TUN_ADDR=10.9.1.2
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
# Answers the few URLs the watchdog fetches, from FAKE_* variables.
url=""; out=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    -o) out="${args[i+1]}" ;;
    http://*|https://*) url="${args[i]}" ;;
  esac
done
case "$url" in
  *gstatic.com/generate_204*) echo "${FAKE_204:-204 0.10}" ;;
  *youtube.com/watch*)        echo "${FAKE_WATCH_KBPS:-2048} 200" ;;
  *youtube.com*)              echo '{"GL":"DE"}' > "${out:-/dev/null}"; echo "${FAKE_YT:-2048000 200}" ;;
  *api.ipify.org*)            echo "${FAKE_IP:-203.0.113.9}" ;;
  *dl.google.com*)            echo "206 4194304 0.20 0.60" ;;
  *google.com/sorry*|*google.com/?hl=en*) exit 0 ;;
  *)                          echo "${FAKE_PROBE_CODE:-200}" ;;
esac
exit 0
STUB
  cat > "$ROOT/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >> "${CALLS:-/dev/null}"
case "$1 $2" in
  "inspect -f") echo "${FAKE_STARTED:-}"; exit 0 ;;
  "logs "*|"logs --tail") echo '{"noticeType":"Tunnels"}'; exit 0 ;;
esac
exit 0
STUB
  cat > "$ROOT/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
echo "systemctl $*" >> "${CALLS:-/dev/null}"
[ "$1" = is-active ] && { echo active; exit 0; }
exit 0
STUB
  # The watchdog waits 15 s between the two liveness probes and 45 s after a rotation.
  printf '#!/usr/bin/env bash\nexit 0\n' > "$ROOT/bin/sleep"
  chmod +x "$ROOT/bin/curl" "$ROOT/bin/docker" "$ROOT/bin/systemctl" "$ROOT/bin/sleep"
}
