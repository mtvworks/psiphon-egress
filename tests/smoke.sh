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
umask go-w
cd "$(dirname "$0")/.."

[ "$(id -u)" = 0 ] || { echo "smoke.sh must run as root (use sudo)" >&2; exit 1; }
[ "$(uname -s)" = Linux ] || { echo "smoke.sh is Linux-only" >&2; exit 1; }

P=vps-psiphon
for name in "$P" "$P-2"; do
  for path in "/etc/default/$name" "/opt/$name" "/usr/local/sbin/$name" "/etc/systemd/system/$name.service"; do
    [ ! -e "$path" ] || { echo "refusing to overwrite an existing installation: $path" >&2; exit 1; }
  done
done
ENVF=/etc/default/$P
WORK="$(mktemp -d)"
STUB="$WORK/bin"
mkdir -p "$STUB" "$WORK/metrics"
export WORK

# The installer checks the character device; the launcher uses the ip stub below.
mkdir -p /dev/net
[ -c /dev/net/tun ] || mknod /dev/net/tun c 10 200 2>/dev/null || true

cat > "$STUB/docker" <<'S'
#!/usr/bin/env bash
case "$*" in
  "info"|"info "*) exit 0 ;;
  "container inspect "*) exit 1 ;;
  "run --rm --network none "*"--entrypoint cat "*)
    echo "$*" > "$WORK/template-run"
    if [ "${LARGE_TEMPLATE:-0}" = 1 ]; then head -c 2097152 /dev/zero; exit; fi
    printf '{\n "ListenInterface": "any",\n "ClientVersion": "1"\n}\n' ;;
  "run --rm --name "*) printf '%s\n' "$*" > "$WORK/docker-run" ;;
  *"State.StartedAt"*) echo "2026-01-01T00:00:00.000000000Z" ;;
  "logs"*) echo '{"noticeType":"Tunnels","count":1}' ;;
  "top"*) printf 'PID\n789\n' ;;
esac
exit 0
S
cat > "$STUB/systemctl" <<'S'
#!/usr/bin/env bash
case "$*" in
  'disable '*-watchdog.timer) touch "$WORK/timer-disabled" ;;
  'enable '*-watchdog.timer) rm -f "$WORK/timer-disabled" ;;
  'show '*UnitFileState*watchdog.timer) echo enabled ;;
  'show '*ActiveState*'.service') echo inactive ;;
  'show '*ActiveState*watchdog.timer) if [ -e "$WORK/timer-disabled" ]; then echo inactive; else echo active; fi ;;
  'is-active '*) echo active ;;
esac
exit 0
S
cat > "$STUB/curl" <<'S'
#!/usr/bin/env bash
url=""; out=""; fmt=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift ;;
    -w) fmt="$2"; shift ;;
    http://*|https://*) url="$1" ;;
  esac
  shift
done
case "$url" in
  *api.ipify.org*)   echo "203.0.113.9" ;;
  *youtube.com*)
    printf '{"GL":"DE"}' > "${out:-/dev/stdout}"
    case "$fmt" in
      '%{speed_download} %{http_code}') echo '2048000 200' ;;
      *'%{http_code}'*) printf '\n200' ;;
    esac ;;
  *gstatic.com*)     echo "204 0.10" ;;
  *speed.cloudflare.com*) echo "200 2097152 0.20 0.60" ;;
  *api.telegram.org*) exit 0 ;;
  *github.com*) exit 22 ;;
  "") exit 0 ;;
  *) echo "200" ;;
esac
exit 0
S
cat > "$STUB/ip" <<'S'
#!/usr/bin/env bash
# No addresses, no device: the installer must not need either to write its files.
case "$*" in
  "-4 route show default") echo "default via 192.0.2.1 dev eth0" ;;
  *"addr show"*) : ;;
  "link show"*|*"rule del"*) exit 1 ;;
esac
exit 0
S
cat > "$STUB/ss" <<'S'
#!/usr/bin/env bash
[ "$#" = 1 ] || exit 0
for env in /etc/default/vps-psiphon /etc/default/vps-psiphon-{2,4,5}; do
  [ -r "$env" ] && grep -qx MODE=socks "$env" || continue
  bind="$(sed -n 's/^BIND=//p' "$env")"
  for port in SOCKS_PORT HTTP_PORT; do
    [ "$port" != HTTP_PORT ] || grep -qx PUBLISH_HTTP=1 "$env" || continue
    echo "LISTEN 0 128 $bind:$(sed -n "s/^$port=//p" "$env") 0.0.0.0:* pid=789"
  done
done
exit 0
S
cat > "$STUB/journalctl" <<'S'
#!/usr/bin/env bash
exit 0
S
printf '#!/bin/sh\nexit 0\n' > "$STUB/sleep"
chmod +x "$STUB"/*
export PATH="$STUB:$PATH"

cleanup() {
  bash /usr/local/sbin/$P-2 uninstall >/dev/null 2>&1 || true
  bash /usr/local/sbin/$P uninstall >/dev/null 2>&1 || true
  rm -rf "$WORK" /opt/$P /etc/logrotate.d/$P
  rm -f /etc/default/$P /usr/local/sbin/$P /usr/local/sbin/$P-{run,watchdog,advance-region,gemini-check,youtube-check} \
        /etc/systemd/system/$P.service /etc/systemd/system/$P-watchdog.{service,timer} \
        /var/lib/$P-watchdog.{state,seen} /var/log/$P-watchdog.log
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
ok()   { echo "ok: $*"; }

echo "== a first install"
bash psiphon_install.sh --packet --device-region DE --region DE \
  --tg-token 123:abc --tg-chat 42 --tg-lang ru --tg-alerts failures --min-throughput 500 --memory 256m --pids-limit 128 \
  --probe-urls 'https://gemini.google.com/app' --metrics-dir "$WORK/metrics" \
  > "$WORK/install.log" 2>&1 || {
    cat "$WORK/install.log"
    stat -c '%a %U:%G %n' /opt "/opt/$P" 2>/dev/null || true
    fail "the installer exited non-zero"
  }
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
grep -qx 'MODE=packet' "$ENVF" || fail "packet mode missing"
grep -qx 'BULK_TEST_MB=2' "$ENVF" || fail "wrong default download size"
! grep -q '^SOCKS_PORT=' "$ENVF" || fail "packet instance kept a proxy"
ok "only the packet outbound is offered"

# Exercise the generated launcher too. Only the external commands are fake:
# edits to psiphon.config, mode choice and the final argument vector are real.
echo intact > "$WORK/sentinel"
ln -s "$WORK/sentinel" /opt/$P/config/psiphon.config.new
bash /usr/local/sbin/$P-run > "$WORK/run.log" 2>&1 || { cat "$WORK/run.log"; fail "packet launcher"; }
grep -qx intact "$WORK/sentinel" || fail "launcher followed a user-writable symlink"
cfg=/opt/$P/config/psiphon.config
grep -q '"SSHPacketTunnelChannelWindowSize": 128,' "$cfg" || fail "packet window"
grep -q '"DisableLocalSocksProxy": true,' "$cfg" || fail "packet mode left a listener"
grep -q -- '-tunDevice vps-psiphon -tunBindInterface eth0' "$WORK/docker-run" || fail "packet arguments"
grep -q -- '--memory 256m --pids-limit 128' "$WORK/docker-run" || fail "packet limits"
grep -q -- '--log-opt max-size=10m --log-opt max-file=3' "$WORK/docker-run" || fail "log limits"
ok "packet launcher uses the TUN, 4 MiB window, no listener and container limits"
grep -q -- '--memory 256m --pids-limit 128' "$WORK/template-run" || fail "unbounded template container"
cp "$cfg" "$WORK/known-good"
if LARGE_TEMPLATE=1 bash /usr/local/sbin/$P-run > "$WORK/oversized" 2>&1; then fail "large template accepted"; fi
cmp "$WORK/known-good" "$cfg" || fail "oversize template replaced the good config"
chown 1000:1000 "$ENVF"
if bash /usr/local/sbin/$P status > "$WORK/unowned" 2>&1; then fail "accepted untrusted env owner"; fi
grep -q 'unsafe settings' "$WORK/unowned" || fail "did not reject env before loading"
chown 0:0 "$ENVF"
ok "bounded template fetch and verified root settings"

# The installer and nested commands must keep other users off the lock.
[ "$(stat -c %a "/run/$P.lock")" = 600 ] || fail "instance lock is accessible to other users"
chmod 0644 "/run/$P.lock"
/usr/local/sbin/$P pool DE,NL >/dev/null
[ "$(stat -c %a "/run/$P.lock")" = 600 ] || fail "CLI did not repair the existing lock mode"
# The timer must skip an installer-owned instance, not queue a stale decision.
# CLI rotate in turn passes the very same lock to the region helper.
(
  exec 8>"/run/$P.lock"; flock -n 8 || fail "instance lock leaked"
  timeout 5 /usr/local/sbin/$P-watchdog || fail "watchdog waited for a busy instance"
  [ ! -e /var/lib/$P-watchdog.state ] || fail "watchdog ran under an installer lock"
  if timeout 1 /usr/local/sbin/$P pool NL; then fail "CLI wrote under an installer lock"; else rc=$?; fi
  [ "$rc" = 124 ] || fail "CLI did not wait for the lock"
) || fail "lock isolation"
/usr/local/sbin/$P pool DE,NL >/dev/null
for country in NL DE; do
  timeout 10 /usr/local/sbin/$P rotate > "$WORK/rotate.log" 2>&1 || { cat "$WORK/rotate.log"; fail "rotate locked itself out"; }
  grep -qx "EGRESS_REGION=$country" "$ENVF" || fail "rotation did not advance"
done
/usr/local/sbin/$P pool '' >/dev/null
ok "real flock excludes writers and permits nested region changes"

# The client owns the BoltDB tree. A missing, oversized or non-regular
# database can only cost us the optional protocol log, never a health check.
store=/opt/$P/config/ca.psiphon.PsiphonTunnel.tunnel-core/datastore
db="$store/psiphon.boltdb"
mkdir -p "$store"
record='{"LastUsedTimestamp":"2026-02-01T10:00:00.123Z","TunnelProtocol":"TEST-PROTOCOL"}'
check_log() {
  echo 0 > "/var/lib/$P-watchdog.seen"
  : > "/var/log/$P-watchdog.log"
  timeout 8 /usr/local/sbin/$P-watchdog > "$WORK/wd.log" 2>&1 || { tail -5 "$WORK/wd.log"; fail "watchdog blocked reading $1"; }
  if grep -q 'tunnel up: TEST-PROTOCOL' "/var/log/$P-watchdog.log"; then
    [ "$1" = regular ] || fail "watchdog read $1"
  elif [ "$1" = regular ]; then fail "missing normal protocol log"; fi
  grep -qx 'vps_psiphon_throughput_kbps 5120' "$WORK/metrics/$P.prom" || fail "unexpected throughput with $1"
  grep -qx 'vps_psiphon_check_ok 1' "$WORK/metrics/$P.prom" || fail "no metrics with $1"
}
printf '%s\n' "$record" > "$db"; chown 1000:1000 "$db"; chmod 600 "$db"
check_log regular
mv "$db" "$store/sample"; ln -s sample "$db"; check_log symlink; rm "$db"
ln "$store/sample" "$db"; check_log hardlink; rm "$db"
mv "$store/sample" "$db"
mv "$store" "$store.real"; ln -s datastore.real "$store"; check_log linked-parent
rm "$store"; mv "$store.real" "$store"
chown 0:0 "$db"; check_log root-only; rm "$db"
mkfifo "$db"; check_log FIFO; rm "$db"
truncate -s 9M "$db"; printf '%s\n' "$record" >> "$db"; chown 1000:1000 "$db"
check_log oversized; rm "$db"
ok "bounded protocol logging ignores symlinks, hardlinks, root-only files and pipes"

echo "== an env written before 1.5, with impersonation on and no build"
sed -i '/^IMPERSONATE_GEMINI=/d; /^MODE=/d; /^VERSION=/d; s/^BULK_TEST_MB=.*/BULK_TEST_MB=8/' "$ENVF"
printf "IMPERSONATE=1\n" >> "$ENVF"
cp "$ENVF" "$WORK/legacy"
if bash psiphon_install.sh --update > "$WORK/choice.log" 2>&1; then fail "missing path accepted"; fi
cmp "$ENVF" "$WORK/legacy" || fail "migration without a path wrote settings"
if bash psiphon_install.sh --update --packet > "$WORK/nobuild.log" 2>&1; then
  fail "an install with impersonation on and no curl-impersonate build was accepted"
fi
grep -qi 'curl-impersonate' "$WORK/nobuild.log" || fail "no word about the missing build"
ok "impersonation without its build is refused, not silently degraded"

echo "== a reinstall, over the same env once the build is there"
mkdir -m 0755 /opt/$P/curl-impersonate
printf '#!/bin/sh\nexit 0\n' > /opt/$P/curl-impersonate/curl-impersonate
printf '#!/bin/sh\nexit 0\n' > /opt/$P/curl-impersonate/curl_chrome120
printf 'v2.3.2\n' > /opt/$P/curl-impersonate/VERSION
chmod 0755 /opt/$P/curl-impersonate/curl-impersonate /opt/$P/curl-impersonate/curl_chrome120
chmod 0644 /opt/$P/curl-impersonate/VERSION
bash psiphon_install.sh --update --packet > "$WORK/reinstall.log" 2>&1 \
  || { cat "$WORK/reinstall.log"; fail "the reinstall exited non-zero"; }
grep -q '^IMPERSONATE_GEMINI=1' "$ENVF" || fail "IMPERSONATE=1 was not migrated"
! grep -q '^IMPERSONATE=' "$ENVF" || fail "the old key survived the reinstall"
grep -qx 'BULK_TEST_MB=2' "$ENVF" || fail "the old 8 MB size was not migrated"
ok "IMPERSONATE=1 migrates to IMPERSONATE_GEMINI=1"

# An older installer left the probe list unquoted with backslash-escaped spaces; such a
# file must be repaired on reinstall, not refused.
# Single quotes: sed must receive \\  so that it writes a literal backslash before the
# space, which is what the old installer produced.
sed -i 's|^PROBE_URLS=.*|PROBE_URLS=https://gemini.google.com/app\\ https://notebook.google.com/|' "$ENVF"
grep -q 'app\\ https' "$ENVF" || fail "the test did not write an escaped list"
bash /usr/local/sbin/$P update "$PWD/psiphon_install.sh" > "$WORK/escaped.log" 2>&1 \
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

# Root must not borrow a peer's user-controlled wrapper, even if its parent is root-owned.
wrapper=/opt/$P/curl-impersonate/curl_chrome120
chown 1000:1000 "$wrapper"
if bash psiphon_install.sh --instance 2 --socks --bind-loopback --impersonate-gemini > "$WORK/untrusted.log" 2>&1; then
  fail "reused an untrusted Chrome wrapper"
fi
[ ! -e /etc/default/$P-2 ] || fail "wrote the peer env despite an invalid wrapper"
chown 0:0 "$wrapper"
ok "untrusted wrapper was not reused"

echo "== reuse_impersonate hardlink for a second instance"
bash psiphon_install.sh --instance 2 --socks --no-http --bind-loopback --device-region DE --region US \
  --impersonate-gemini --tunnel-pool 2 > "$WORK/inst2.log" 2>&1 \
  || { cat "$WORK/inst2.log"; fail "instance 2 install failed"; }
[ "$(stat -c %i /opt/$P/curl-impersonate/curl-impersonate)" = "$(stat -c %i /opt/$P-2/curl-impersonate/curl-impersonate)" ] \
  || fail "instance 2 did not hardlink curl-impersonate"
grep -qx MODE=socks "$ENVF-2" || fail "SOCKS mode missing"
grep -qx TUNNEL_POOL_SIZE=2 "$ENVF-2" || fail "tunnel pool missing"
! grep -q '^TUN_ADDR=' "$ENVF-2" || fail "SOCKS has a TUN address"
bash /usr/local/sbin/$P-2-run > "$WORK/run2.log" 2>&1 || { cat "$WORK/run2.log"; fail "SOCKS launcher"; }
cfg=/opt/$P-2/config/psiphon.config
grep -q '"SSHChannelWindowSize": 128,' "$cfg" || fail "SOCKS window"
grep -q '"TunnelPoolSize": 2,' "$cfg" || fail "SOCKS launch lost pool"
grep -q '"DisableLocalSocksProxy": false,' "$cfg" || fail "SOCKS mode has no listener"
grep -q '"DisableLocalHTTPProxy": true,' "$cfg" || fail "unexpected HTTP listener"
! grep -q -- '-tunDevice' "$WORK/docker-run" || fail "SOCKS used TUN"
grep -q -- '--memory 512m --pids-limit 256' "$WORK/docker-run" || fail "SOCKS limits"
ok "SOCKS launcher uses the pool, 4 MiB window and no TUN"
bash /usr/local/sbin/$P-2 routing | grep -q '"tag": "psiphon-out-2"' || fail "wrong instance outbound"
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
