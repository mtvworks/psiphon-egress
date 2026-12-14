#!/usr/bin/env bash
# End-to-end smoke test: the real installer, run on a disposable Linux host as root with
# docker, systemctl, curl, ip and ss replaced by stubs. It checks what the installer
# writes and what a reinstall keeps — not a tunnel, which needs a daemon and a network.
#
#   sudo bash tests/smoke.sh
#
# CI runs it on ubuntu-latest; nothing outside a scratch directory and /etc,
# /usr/local/sbin, /opt and /var is touched, and the runner is disposable.
set -euo pipefail
cd "$(dirname "$0")/.."

[ "$(id -u)" = 0 ] || { echo "smoke.sh must run as root (use sudo)" >&2; exit 1; }
[ "$(uname -s)" = Linux ] || { echo "smoke.sh is Linux-only" >&2; exit 1; }

P=vps-psiphon
ENVF=/etc/default/$P
WORK="$(mktemp -d)"
STUB="$WORK/bin"
mkdir -p "$STUB" "$WORK/metrics"
export WORK

# The packet path is checked in preflight; the launcher itself is never started here.
[ -c /dev/net/tun ] || mknod /dev/net/tun c 10 200 2>/dev/null || true

cat > "$STUB/docker" <<'S'
#!/usr/bin/env bash
case "$*" in
  "info"|"info "*) exit 0 ;;
  *"State.StartedAt"*) echo "2026-01-01T00:00:00.000000000Z" ;;
  "logs"*) echo '{"noticeType":"Tunnels","count":1}' ;;
  "top"*) echo "PID"; ;;
esac
exit 0
S
cat > "$STUB/systemctl" <<'S'
#!/usr/bin/env bash
[ "$1" = is-active ] && { echo active; exit 0; }
exit 0
S
cat > "$STUB/curl" <<'S'
#!/usr/bin/env bash
url=""
for a in "$@"; do case "$a" in http://*|https://*) url="$a" ;; esac; done
case "$url" in
  *api.ipify.org*)   echo "203.0.113.9" ;;
  *youtube.com*)     echo '{"GL":"DE"}' ;;
  *gstatic.com*)     echo "204 0.10" ;;
  *dl.google.com*)   echo "206 4194304 0.20 0.60" ;;
  *api.telegram.org*) exit 0 ;;
  "") exit 0 ;;
  *) echo "200" ;;
esac
exit 0
S
cat > "$STUB/ip" <<'S'
#!/usr/bin/env bash
# No addresses, no device: the installer must not need either to write its files.
case "$*" in
  *"addr show"*) : ;;
  "link show"*)  exit 1 ;;
esac
exit 0
S
cat > "$STUB/ss" <<'S'
#!/usr/bin/env bash
exit 0
S
cat > "$STUB/journalctl" <<'S'
#!/usr/bin/env bash
exit 0
S
chmod +x "$STUB"/*
export PATH="$STUB:$PATH"

cleanup() {
  bash /usr/local/sbin/$P uninstall >/dev/null 2>&1 || true
  rm -rf "$WORK" /opt/$P /etc/logrotate.d/$P
  rm -f /etc/default/$P /usr/local/sbin/$P /usr/local/sbin/$P-*         /etc/systemd/system/$P.service /etc/systemd/system/$P-watchdog.service         /etc/systemd/system/$P-watchdog.timer /var/lib/$P-watchdog.state         /var/lib/$P-watchdog.seen /var/log/$P-watchdog.log
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
ok()   { echo "ok: $*"; }

echo "== a first install"
bash psiphon_install.sh --no-http --bind-loopback --device-region DE --region DE \
  --tg-token 123:abc --tg-chat 42 --tg-lang ru --tg-alerts failures --min-throughput 500 --memory 256m --pids-limit 128 \
  --probe-urls 'https://gemini.google.com/app' --metrics-dir "$WORK/metrics" \
  > "$WORK/install.log" 2>&1 || { cat "$WORK/install.log"; fail "the installer exited non-zero"; }
ok "installer exited 0"

[ -r "$ENVF" ] || fail "no env file"
for k in IMAGE MEM_LIMIT=256m PIDS_LIMIT=128 LOG_MAX_SIZE TG_TOKEN TG_CHAT \
         TG_LANG=ru TG_ALERTS=failures MIN_THROUGHPUT_KBPS=500 PROBE_URLS METRICS_DIR TUN_DEV TUN_ADDR TUN_TABLE GEMINI_STALE_CHECKS \
         TUN_TAG OUT_TAG; do
  grep -q "^$k" "$ENVF" || fail "env file has no $k"
done
ok "env file carries the ceilings, alerts, probes, metrics and packet path"

grep -qE '^IMAGE=.*@sha256:[0-9a-f]{64}$' "$ENVF" || fail "the image is not pinned by digest"
ok "the image is pinned by digest"

! grep -q '^IMPERSONATE=' "$ENVF" || fail "the old IMPERSONATE key is still written"
ok "no single IMPERSONATE key"

[ "$(stat -c %a "$ENVF")" = 600 ] || fail "env file is not 0600"
ok "env file is 0600"

for s in "$P-run" "$P-watchdog" "$P-gemini-check" "$P-youtube-check" "$P-advance-region" "$P"; do
  [ -x "/usr/local/sbin/$s" ] || fail "/usr/local/sbin/$s missing"
  bash -n "/usr/local/sbin/$s" || fail "/usr/local/sbin/$s does not parse"
done
ok "every generated script exists and parses"

for u in "$P.service" "$P-watchdog.service" "$P-watchdog.timer"; do
  [ -r "/etc/systemd/system/$u" ] || fail "unit $u missing"
done
[ -r "/etc/logrotate.d/$P" ] || fail "logrotate config missing"
ok "units and logrotate are written"

grep -q 'vps-psiphon' "$WORK/install.log" || fail "the installer printed no outbound"
grep -q '"tag": "psiphon-tun"' "$WORK/install.log" || fail "no packet-path outbound printed"
ok "both outbounds are printed"

echo "== an env written before 1.5, with impersonation on and no build"
sed -i '/^IMPERSONATE_GEMINI=/d' "$ENVF"
printf "IMPERSONATE=1\n" >> "$ENVF"
if bash psiphon_install.sh --no-http --bind-loopback > "$WORK/nobuild.log" 2>&1; then
  fail "an install with impersonation on and no curl-impersonate build was accepted"
fi
grep -qi 'curl-impersonate' "$WORK/nobuild.log" || fail "no word about the missing build"
ok "impersonation without its build is refused, not silently degraded"

echo "== a reinstall, over the same env once the build is there"
mkdir -p /opt/$P/curl-impersonate
printf '#!/bin/sh\nexit 0\n' > /opt/$P/curl-impersonate/curl-impersonate
printf '#!/bin/sh\nexit 0\n' > /opt/$P/curl-impersonate/curl_chrome120
printf 'v2.3.2\n' > /opt/$P/curl-impersonate/VERSION
chmod +x /opt/$P/curl-impersonate/curl-impersonate /opt/$P/curl-impersonate/curl_chrome120
bash psiphon_install.sh --no-http --bind-loopback > "$WORK/reinstall.log" 2>&1 \
  || { cat "$WORK/reinstall.log"; fail "the reinstall exited non-zero"; }
grep -q '^IMPERSONATE_GEMINI=1' "$ENVF" || fail "IMPERSONATE=1 was not migrated"
! grep -q '^IMPERSONATE=' "$ENVF" || fail "the old key survived the reinstall"
ok "IMPERSONATE=1 migrates to IMPERSONATE_GEMINI=1"

# An older installer left the probe list unquoted with backslash-escaped spaces; such a
# file must be repaired on reinstall, not refused.
# Single quotes: sed must receive \\  so that it writes a literal backslash before the
# space, which is what the old installer produced.
sed -i 's|^PROBE_URLS=.*|PROBE_URLS=https://gemini.google.com/app\\ https://notebook.google.com/|' "$ENVF"
grep -q 'app\\ https' "$ENVF" || fail "the test did not write an escaped list"
bash psiphon_install.sh --no-http --bind-loopback > "$WORK/escaped.log" 2>&1 \
  || { cat "$WORK/escaped.log"; fail "a backslash-escaped probe list stopped the reinstall"; }
grep -q "^PROBE_URLS='https://gemini.google.com/app https://notebook.google.com/'$" "$ENVF" \
  || fail "the escaped probe list was not normalised: $(grep '^PROBE_URLS=' "$ENVF")"
ok "a backslash-escaped probe list is repaired, not refused"

grep -q '^EGRESS_REGION=DE$' "$ENVF" || fail "the pinned region was not kept: $(grep '^EGRESS_REGION=' "$ENVF")"
ok "a pinned region survives a reinstall with no --region"

grep -q '^MEM_LIMIT=256m' "$ENVF" || fail "the memory ceiling was not kept"
grep -q '^TG_LANG=ru' "$ENVF" || fail "the alert language was not kept"
grep -q '^TG_ALERTS=failures' "$ENVF" || fail "TG_ALERTS was not kept"
grep -q '^MIN_THROUGHPUT_KBPS=500' "$ENVF" || fail "MIN_THROUGHPUT_KBPS was not kept"
grep -q '^PROBE_URLS=.https://gemini' "$ENVF" || fail "the probe list was not kept"
ok "ceilings, alerts and probes survive a reinstall"

echo "== reuse_impersonate hardlink for a second instance"
bash psiphon_install.sh --instance 2 --no-http --bind-loopback --device-region DE --region US \
  --impersonate-gemini --no-watchdog > "$WORK/inst2.log" 2>&1 \
  || { cat "$WORK/inst2.log"; fail "instance 2 install failed"; }
[ "$(stat -c %i /opt/$P/curl-impersonate/curl-impersonate)" = "$(stat -c %i /opt/$P-2/curl-impersonate/curl-impersonate)" ] \
  || fail "instance 2 did not hardlink curl-impersonate"
bash /usr/local/sbin/$P-2 uninstall >/dev/null 2>&1 || fail "instance 2 uninstall failed"
ok "second instance reuses curl-impersonate via hardlink"

echo "== uninstall"
bash /usr/local/sbin/$P uninstall > "$WORK/uninstall.log" 2>&1 \
  || { cat "$WORK/uninstall.log"; fail "uninstall exited non-zero"; }
for p in "$ENVF" "/usr/local/sbin/$P" "/usr/local/sbin/$P-run" \
         "/etc/systemd/system/$P.service" "/opt/$P"; do
  [ ! -e "$p" ] || fail "uninstall left $p"
done
ok "uninstall removes what it wrote"

trap - EXIT
cleanup
echo
echo "smoke: clean"
