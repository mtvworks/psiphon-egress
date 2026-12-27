#!/usr/bin/env bats
# Run the complete installer with its own rendered helpers, remapping host paths into
# a scratch root. No sudo, systemd, docker daemon or network. Linux CI also runs smoke.sh.
load helpers

setup() {
  setup_root
  mkdir -p "$ROOT/etc/systemd/system" "$ROOT/etc/logrotate.d"
  SCRIPT="$ROOT/psiphon_install.sh"
  ENVF="$ROOT/etc/default/vps-psiphon"
  CLI="$ROOT/usr/local/sbin/vps-psiphon"
  sed -E -e "s#/(etc|opt|usr/local/sbin|var/lib|var/log|run)/#$ROOT/\\1/#g" \
         -e 's#/dev/net/tun#/dev/null#g' "$INSTALLER" > "$SCRIPT"
  cat > "$ROOT/bin/ss" <<'SS'
#!/bin/sh
[ "${FAIL_INSPECT:-}" != ss ] || exit 1
[ "$#" = 1 ] || exit 0
file="$ROOT/etc/default/vps-psiphon"
grep -qx MODE=socks "$file" 2>/dev/null || exit 0
[ "${FAKE_LISTENERS:-}" != empty ] || exit 0
pid=789; [ "${FAKE_LISTENERS:-}" != foreign ] || pid=78
echo "LISTEN 0 128 127.0.0.1:1080 0.0.0.0:* pid=$pid"
if grep -qx PUBLISH_HTTP=1 "$file" && [ "${FAKE_LISTENERS:-}" != http ]; then
  echo "LISTEN 0 128 127.0.0.1:8080 0.0.0.0:* pid=$pid"
fi
SS
  # macOS lacks coreutils timeout. The full launcher runs in Linux smoke.
  if ! command -v timeout >/dev/null; then
    printf '#!/bin/sh\nexit 1\n' > "$ROOT/bin/timeout"
  fi
  printf '#!/bin/sh\necho 0\n' > "$ROOT/bin/id"
  printf '#!/bin/sh\necho 6.8.0\n' > "$ROOT/bin/uname"
  printf '#!/bin/sh\ncase "$*" in *"addr show"*|*"route show table all"*|*"rule show"*|"-o link show") exit 0 ;; *) exit 1 ;; esac\n' > "$ROOT/bin/ip"
  chmod +x "$ROOT/bin"/*
  # setup_root writes a synthetic env for tests of the CLI, not an installed instance.
  mv "$ENVF" "$ROOT/legacy.env"
}

teardown() { teardown_root; }

legacy() {
  sed -E '/^(MODE|INSTANCE|TG_[A-Z_]+|PROBE_URLS|METRICS_DIR|GEMINI_STALE_CHECKS|MIN_THROUGHPUT_KBPS)=/d' "$ROOT/legacy.env" > "$ENVF"
  cat >> "$ENVF" <<'LEGACY'
BULK_TEST_MB=4
TG_TOKEN='123:abc'
TG_CHAT='42'
TG_LANG=ru
TG_THREAD='11'
TG_ALERTS=failures
MEM_LIMIT=256m
PIDS_LIMIT=128
LOG_MAX_SIZE=7m
LOG_MAX_FILE=2
PROBE_URLS=''
METRICS_DIR=''
GEMINI_STALE_CHECKS=23
MIN_THROUGHPUT_KBPS=500
LEGACY
}

@test "legacy env: no write or service restart until the operator selects a path" {
  legacy
  cp "$ENVF" "$ROOT/before"
  run bash "$SCRIPT" --update
  [ "$status" -ne 0 ]
  [[ "$output" == *'--update --instance 1 --packet'* && "$output" == *'--update --instance 1 --socks'* ]]
  [[ "$output" != *raw.githubusercontent.com* ]]
  cmp "$ROOT/before" "$ENVF"
  refute_grep -q 'systemctl restart' "$CALLS"
}

@test "1.5 to packet: update keeps fork settings, drops the proxy, and accepts a repeat update" {
  legacy
  run bash "$SCRIPT" --update --packet
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'"interface": "vps-psiphon"'* && "$output" != *'123:abc'* ]]
  for item in MODE=packet TUN_ADDR=10.9.1.2 TUN_ADDR6=fd00:10:9:1::2 BULK_TEST_MB=2 \
    TG_LANG=ru TG_ALERTS=failures "TG_THREAD='11'" "TG_CHAT='42'" "TG_TOKEN='123:abc'" \
    MEM_LIMIT=256m PIDS_LIMIT=128 LOG_MAX_SIZE=7m LOG_MAX_FILE=2 GEMINI_STALE_CHECKS=23 \
    "PROBE_URLS=''" "METRICS_DIR=''" MIN_THROUGHPUT_KBPS=500; do
    grep -Fxq "$item" "$ENVF" || { echo "missing ${item%%=*}"; return 1; }
  done
  grep -q '^IMAGE=.*@sha256:aaaa$' "$ENVF"
  refute_grep -q '^SOCKS_PORT=' "$ENVF"
  cp "$ENVF" "$ROOT/before"
  run bash "$CLI" update "$SCRIPT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  cmp "$ROOT/before" "$ENVF"
}

@test "legacy SOCKS selection preserves the listener and non-default download size" {
  legacy
  sed -i.bak 's/^BULK_TEST_MB=4/BULK_TEST_MB=6/' "$ENVF"
  run bash "$SCRIPT" --update --socks
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx MODE=socks "$ENVF"
  grep -qx SOCKS_PORT=1080 "$ENVF"
  grep -qx BIND=127.0.0.1 "$ENVF"
  grep -qx BULK_TEST_MB=6 "$ENVF"
  refute_grep -q '^TUN_ADDR=' "$ENVF"
}

@test "first provision with the old loopback/no-http pair selects packet, never a proxy" {
  run bash "$SCRIPT" --no-http --bind-loopback --tg-lang ru --memory 256m --region DE,NL
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx MODE=packet "$ENVF"
  grep -qx BULK_TEST_MB=2 "$ENVF"
  grep -qx "REGION_POOL='DE NL'" "$ENVF"
  refute_grep -q '^BIND=' "$ENVF"
  grep -q '^IMAGE=.*@sha256:' "$ENVF"
}

@test "contradictory 2.5 switches fail before writing an env file" {
  for pair in '--packet --socks' '--packet --no-http' '--packet --tunnel-pool 2' \
              '--turbo --bulk-test-mb 0' '--no-watchdog --min-throughput 800'; do
    run bash "$SCRIPT" $pair
    [ "$status" -ne 0 ]
    [[ "$output" == *'contradict'* ]] || { echo "$pair: $output"; return 1; }
    [ ! -e "$ENVF" ]
  done
}

@test "fresh seek mode skips the default Gemini probe; fresh installs reset options" {
  run bash "$SCRIPT" --seek-gl-ru --turbo
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "PROBE_URLS=''" "$ENVF"
  grep -qx FAIL_THRESHOLD=1 "$ENVF"
  run bash "$SCRIPT" --bulk-test-mb 0
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx BULK_TEST_MB=0 "$ENVF"
  grep -qx FAIL_THRESHOLD=2 "$ENVF"
  grep -qx "PROBE_URLS='https://gemini.google.com/app'" "$ENVF"
}

@test "an invalid stored throughput threshold aborts before changing the old installation" {
  legacy
  sed -i.bak 's/^MIN_THROUGHPUT_KBPS=.*/MIN_THROUGHPUT_KBPS=bad/' "$ENVF"
  cp "$ENVF" "$ROOT/before"
  run bash "$SCRIPT" --update --packet
  [ "$status" -ne 0 ]
  [[ "$output" == *MIN_THROUGHPUT_KBPS* ]]
  cmp "$ROOT/before" "$ENVF"
  [ ! -e "$CLI" ]
}

@test "update restores a verified legacy container name, never the caller's NAME" {
  legacy
  sed -i.bak -e 's/^NAME=.*/NAME=legacy-exit/' -e "s|^CONF_DIR=.*|CONF_DIR=$ROOT/opt/vps-psiphon/config|" "$ENVF"
  export FAKE_MOUNT="$ROOT/opt/vps-psiphon/config"
  run env NAME=other-service bash "$SCRIPT" --update --packet
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -Fxq 'NAME=legacy-exit' "$ENVF"
  refute_grep -q 'other-service' "$CALLS"
  # The same launcher must also stop the verified container, by ID rather than by name.
  run bash "$CLI-run" --stop
  [ "$status" -eq 0 ]
  grep -Fxq 'docker stop -t 10 abcdef012345' "$CALLS"
}

@test "update rejects a container backed by another config and never changes env" {
  legacy
  export FAKE_MOUNT="$ROOT/opt/vps-psiphon-2/config"
  cp "$ENVF" "$ROOT/before"
  run bash "$SCRIPT" --update --packet
  [ "$status" -ne 0 ]
  [[ "$output" == *'/config'* ]]
  cmp "$ROOT/before" "$ENVF"
  [ ! -e "$CLI" ]
}

@test "a new install ignores ambient NAME and the launcher refuses a replaced container" {
  run env NAME=other-service bash "$SCRIPT" --packet
  [ "$status" -eq 0 ]
  grep -Fxq 'NAME=vps-psiphon' "$ENVF"
  export FAKE_MOUNT="$ROOT/unrelated"
  for op in --stop --remove ''; do
    run bash "$CLI-run" $op
    [ "$status" -ne 0 ]
    [[ "$output" == *'/config'* ]]
  done
  refute_grep -Eq '^docker (rm|stop) ' "$CALLS"
}

@test "direct --update rejects a wrong stored instance before changing the env" {
  legacy
  echo INSTANCE=9 >> "$ENVF"
  cp "$ENVF" "$ROOT/before"
  run bash "$SCRIPT" --update --packet
  [ "$status" -ne 0 ]
  [[ "$output" == *INSTANCE* ]]
  cmp "$ROOT/before" "$ENVF"
}

@test "CLI 2 never targets instance 1 with missing or inconsistent identity" {
  run bash "$SCRIPT" --instance 2 --packet
  [ "$status" -eq 0 ]
  cp "$ENVF-2" "$ROOT/env2"
  cat > "$ROOT/local.sh" <<'LOCAL'
# psiphon-egress: local-update-v1
printf '%s\n' "$*" > "$ROOT/update-call"
LOCAL
  for identity in missing-file missing-key wrong; do
    case "$identity" in
      missing-file) mv "$ENVF-2" "$ROOT/unavailable" ;;
      missing-key) sed '/^INSTANCE=/d' "$ROOT/env2" > "$ENVF-2" ;;
      wrong) sed 's/^INSTANCE=2/INSTANCE=1/' "$ROOT/env2" > "$ENVF-2" ;;
    esac
    run env INSTANCE=2 bash "$CLI-2" update "$ROOT/local.sh"
    [ "$status" -ne 0 ]
    [ ! -e "$ROOT/update-call" ]
  done
  cp "$ROOT/env2" "$ENVF-2"
  run env INSTANCE=1 bash "$CLI-2" update "$ROOT/local.sh"
  [ "$status" -eq 0 ]
  grep -Fxq -- '--update --instance 2' "$ROOT/update-call"
}

@test "update never moves or disables a stored HTTP listener on conflict" {
  legacy
  sed -i.bak 's/^PUBLISH_HTTP=0/PUBLISH_HTTP=1/' "$ENVF"
  echo HTTP_PORT=8099 >> "$ENVF"
  cp "$ENVF" "$ROOT/before"
  cat > "$ROOT/bin/ss" <<'SS'
#!/bin/sh
case "$*" in *':8099'*) echo 'LISTEN 0 128 127.0.0.1:8099 0.0.0.0:* users:(("other",pid=88,fd=1))' ;; esac
SS
  run bash "$SCRIPT" --update --socks
  [ "$status" -ne 0 ]
  [[ "$output" == *'HTTP port 8099 is taken'* ]]
  cmp "$ROOT/before" "$ENVF"
  [ ! -e "$CLI" ]
}

@test "copied instance env cannot rotate, change region or clear another instance's config" {
  run bash "$SCRIPT" --packet --region DE,NL
  [ "$status" -eq 0 ]
  run bash "$SCRIPT" --packet --instance 2
  [ "$status" -eq 0 ]
  marker="$ROOT/opt/vps-psiphon/config/keep"
  touch "$marker"
  cp "$ENVF" "$ENVF-2"
  cp "$ENVF-2" "$ROOT/before"
  : > "$CALLS"
  for action in rotate 'region JP' 'pool US'; do
    run bash "$CLI-2" $action
    [ "$status" -ne 0 ]
    [ -e "$marker" ]
    cmp "$ROOT/before" "$ENVF-2"
  done
  # Even a correct number cannot authorize another config path.
  sed -i.bak 's/^INSTANCE=1/INSTANCE=2/' "$ENVF-2"
  run bash "$CLI-2" rotate
  [ "$status" -ne 0 ]
  export FAKE_PROBE_CODE=403
  run bash "$CLI-2-watchdog"
  [ "$status" -ne 0 ]
  [ -e "$marker" ]
  refute_grep -q '^systemctl ' "$CALLS"
}

trace_ip() {
  cat > "$ROOT/bin/ip" <<'IP'
#!/bin/sh
printf 'ip %s\n' "$*" >> "$CALLS"
case "$*" in
  '-o -d link show dev vps-psiphon') echo 'tun type tun pi off persist on user 1000 group 1000' ;;
  '-o -4 addr show dev vps-psiphon') echo '1: vps-psiphon inet 10.9.1.2/30' ;;
  *'rule del'*) exit 1 ;;
  'link show vps-psiphon') [ -f "$ROOT/has-tun" ] ;;
  'tuntap del dev vps-psiphon mode tun') [ "${FAIL_DELETE:-}" != device ] || exit 1; rm -f "$ROOT/has-tun" ;;
  '-4 -N rule show'*) if [ "${FAIL_DELETE:-}" = rule ]; then echo '5101: from 10.9.1.2 lookup 5101'; fi ;;
  '-4 -N route show table all exact default') if [ "${FAIL_DELETE:-}" = route ]; then echo 'default dev vps-psiphon table 5101'; fi ;;
  '-o link show') if [ -f "$ROOT/has-tun" ]; then echo '7: vps-psiphon: <UP>'; fi ;;
  *'link show'*) exit 1 ;;
esac
IP
}

@test "legacy SOCKS migration removes just its IPv4 route, not a shared table" {
  legacy
  trace_ip
  touch "$ROOT/has-tun"
  run bash "$SCRIPT" --update --socks
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -Fxq 'ip route del default dev vps-psiphon table 5101' "$CALLS"
  refute_grep -Eq '^ip .*route flush|^ip -6 .*del ' "$CALLS"
  [ ! -e "$ROOT/has-tun" ]
}

@test "SOCKS uninstall ignores inherited packet path and makes no network changes" {
  trace_ip
  run bash "$SCRIPT" --socks --bind-loopback --no-http
  [ "$status" -eq 0 ]
  : > "$CALLS"
  run env TUN_TABLE=5102 TUN_DEV=vps-psiphon-2 TUN_ADDR=10.9.2.2 TUN_ADDR6=fd00:10:9:2::2 bash "$CLI" uninstall
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute_grep -q '^ip ' "$CALLS"
}

@test "packet uninstall only removes its own device routes in both families" {
  trace_ip
  run bash "$SCRIPT" --packet
  [ "$status" -eq 0 ]
  touch "$ROOT/has-tun"
  : > "$CALLS"
  run bash "$CLI" uninstall
  [ "$status" -eq 0 ]
  grep -Fxq 'ip route del default dev vps-psiphon table 5101' "$CALLS"
  grep -Fxq 'ip -6 route del default dev vps-psiphon table 5101' "$CALLS"
  refute_grep -q 'route flush' "$CALLS"
}

@test "installer and CLI refuse invalid fields before writing a sourced env" {
  for item in '--region bad' '--device-region AAA' '--deny-regions A,US' '--socks-port 65536' '--http-port 0' '--socks-port 0080'; do
    run bash "$SCRIPT" --socks --bind-loopback $item
    [ "$status" -ne 0 ] || { echo "accepted $item"; return 1; }
    [ ! -e "$ENVF" ]
  done
  run bash "$SCRIPT" --packet --region DE
  [ "$status" -eq 0 ]
  cp "$ENVF" "$ROOT/before"
  for opt in region pool; do
    run bash "$CLI" "$opt" 'BAD'
    [ "$status" -ne 0 ]
    cmp "$ENVF" "$ROOT/before"
  done
}

@test "stored pool sizes, flags, countries and ports are validated before an update" {
  legacy
  cp "$ENVF" "$ROOT/before"
  for setting in TUNNEL_POOL_SIZE=33 SEEK_GL_RU=maybe IMPERSONATE_GEMINI=x WATCHDOG=2 EGRESS_REGION=bogus SOCKS_PORT=70000; do
    sed "/^${setting%%=*}=/d" "$ROOT/before" > "$ENVF"
    echo "$setting" >> "$ENVF"
    run bash "$SCRIPT" --update --socks
    [ "$status" -ne 0 ] || { echo "accepted $setting"; return 1; }
    [ ! -e "$CLI" ]
  done
}

@test "duplicate settings are rejected before update, never silently reverted" {
  legacy
  echo EGRESS_REGION=NL >> "$ENVF"
  cp "$ENVF" "$ROOT/before"
  run bash "$SCRIPT" --update --packet
  [ "$status" -ne 0 ]
  [[ "$output" == *duplicate* && "$output" == *EGRESS_REGION* ]]
  cmp "$ENVF" "$ROOT/before"
  [ ! -e "$CLI" ]
}

@test "mutations and watchdog respect the same lock before reading or writing" {
  run bash "$SCRIPT" --packet
  [ "$status" -eq 0 ]
  printf '#!/bin/sh\nexit 75\n' > "$ROOT/bin/flock"
  cp "$ENVF" "$ROOT/before"
  : > "$CALLS"
  run bash "$SCRIPT" --update
  [ "$status" -ne 0 ]
  for cmd in 'pool DE,NL' 'region SG' rotate uninstall update-image; do
    run bash "$CLI" $cmd
    [ "$status" -ne 0 ]
  done
  run bash "$CLI-watchdog"
  [ "$status" -eq 0 ]
  cmp "$ENVF" "$ROOT/before"
  [ ! -s "$CALLS" ]
}

@test "unexpected listener disables the unit and watchdog instead of letting it restart" {
  export FAKE_PID=371
  printf '#!/bin/sh\necho "LISTEN 0 128 0.0.0.0:1080 0.0.0.0:* pid=371"\n' > "$ROOT/bin/ss"
  run bash "$SCRIPT" --packet
  [ "$status" -ne 0 ]
  [[ "$output" == *'open proxy'* ]]
  grep -q 'systemctl disable --now .*vps-psiphon-watchdog.timer' "$CALLS"
  grep -q 'systemctl disable --now .*vps-psiphon.service' "$CALLS"
  grep -q 'systemctl stop .*vps-psiphon-watchdog.service' "$CALLS"
}

@test "direct --update checks the stored config path even when NAME is canonical" {
  legacy
  sed -i.bak 's|^CONF_DIR=.*|CONF_DIR=/another/config|' "$ENVF"
  cp "$ENVF" "$ROOT/before"
  run bash "$SCRIPT" --update --packet
  [ "$status" -ne 0 ]
  [[ "$output" == *CONF_DIR* ]]
  cmp "$ROOT/before" "$ENVF"
}

@test "fresh SOCKS install leaves an existing same-name tun alone" {
  trace_ip
  touch "$ROOT/has-tun"
  run bash "$SCRIPT" --socks --bind-loopback
  [ "$status" -eq 0 ]
  [ -e "$ROOT/has-tun" ]
  refute_grep -Eq '^ip .*(del |flush )' "$CALLS"
}

@test "a 1.5 manual Gemini checker survives migration and repeat update with its timer disabled" {
  legacy
  export TIMER_CONFIG=disabled
  echo IMPERSONATE_GEMINI=1 >> "$ENVF"
  dir="$ROOT/opt/vps-psiphon/curl-impersonate"
  mkdir -p "$dir"
  for f in curl-impersonate curl_chrome120; do printf '#!/bin/sh\nexit 0\n' > "$dir/$f"; chmod +x "$dir/$f"; done
  run bash "$SCRIPT" --update --packet
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx WATCHDOG=0 "$ENVF"
  grep -qx IMPERSONATE_GEMINI=1 "$ENVF"
  run bash "$CLI" update "$SCRIPT"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute_grep -q '^systemctl enable --now .*watchdog.timer' "$CALLS"
  grep -qx WATCHDOG=0 "$ENVF"
  grep -qx IMPERSONATE_GEMINI=1 "$ENVF"
  run bash "$SCRIPT" --packet --no-watchdog --impersonate-gemini
  [ "$status" -ne 0 ]
  [[ "$output" == *contradict* ]]
}

@test "retiring a metrics directory removes only this instance's file after a successful change" {
  a="$ROOT/metrics"; b="$ROOT/new-dir"; mkdir -p "$b"
  run bash "$SCRIPT" --packet --metrics-dir "$a"
  [ "$status" -eq 0 ]
  touch "$a/vps-psiphon.prom" "$a/vps-psiphon-2.prom"
  run bash "$SCRIPT" --packet --metrics-dir "$ROOT/unknown"
  [ "$status" -ne 0 ]; [ -e "$a/vps-psiphon.prom" ]
  run bash "$SCRIPT" --packet --metrics-dir "$b"
  [ "$status" -eq 0 ]
  [ ! -e "$a/vps-psiphon.prom" ]; [ -e "$a/vps-psiphon-2.prom" ]
  touch "$b/vps-psiphon.prom"
  run bash "$SCRIPT" --packet --metrics-dir ''
  [ "$status" -eq 0 ]
  [ ! -e "$b/vps-psiphon.prom" ]
  [ -e "$a/vps-psiphon-2.prom" ]
}

@test "legacy timer drains before the installer snapshots a concurrent region change" {
  legacy
  export DRAIN_REGION=JP
  run bash "$SCRIPT" --update --packet
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx EGRESS_REGION=JP "$ENVF"
  grep -q '^systemctl stop vps-psiphon-watchdog.timer' "$CALLS"
  refute_grep -q '^systemctl stop vps-psiphon-watchdog.service' "$CALLS"
}

@test "preflight failure restores a previously running legacy timer without writing env" {
  legacy
  echo 'TUNNEL_POOL_SIZE=99' >> "$ENVF"; cp "$ENVF" "$ROOT/before"
  run bash "$SCRIPT" --update --socks
  [ "$status" -ne 0 ]; cmp "$ENVF" "$ROOT/before"
  grep -q '^systemctl start vps-psiphon-watchdog.timer' "$CALLS"
}

@test "failed packet cleanup preserves the legacy env until a successful SOCKS retry" {
  legacy; trace_ip; touch "$ROOT/has-tun"; cp "$ENVF" "$ROOT/before"
  for failure in FAIL_STOP_CLIENT=1 FAIL_DELETE=rule FAIL_DELETE=route FAIL_DELETE=device; do
    run env "$failure" bash "$SCRIPT" --update --socks
    [ "$status" -ne 0 ] || { echo "ignored $failure"; return 1; }
    [ -f "$ROOT/has-tun" ]; cmp "$ROOT/before" "$ENVF"
  done
  run bash "$SCRIPT" --update --socks
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$ROOT/has-tun" ]
  grep -qx MODE=socks "$ENVF"
}

@test "retiring the old metrics file survives a failed restart and a later update" {
  mkdir -p "$ROOT/new"
  run bash "$SCRIPT" --packet --metrics-dir "$ROOT/metrics"
  [ "$status" -eq 0 ]; touch "$ROOT/metrics/vps-psiphon.prom"
  run env FAIL_ACTION=restart bash "$SCRIPT" --packet --metrics-dir "$ROOT/new"
  [ "$status" -ne 0 ]; [ -e "$ROOT/metrics/vps-psiphon.prom" ]
  run bash "$SCRIPT" --update
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$ROOT/metrics/vps-psiphon.prom" ]
}

@test "cannot report a safe install without ss and a verified PID list" {
  for issue in top empty ss; do
    : > "$CALLS"
    run env FAIL_INSPECT="$issue" bash "$SCRIPT" --packet
    [ "$status" -ne 0 ] || { echo "ignored $issue"; return 1; }
    grep -q 'systemctl disable --now .*vps-psiphon.service' "$CALLS"
  done
}

@test "no-watchdog fails when the timer cannot be disabled or remains active" {
  run env FAIL_ACTION=disable bash "$SCRIPT" --packet --no-watchdog
  [ "$status" -ne 0 ]
  run env TIMER_STUCK=1 bash "$SCRIPT" --packet --no-watchdog
  [ "$status" -ne 0 ]
}

@test "fallback impersonation requires an executable Chrome profile" {
  legacy; echo IMPERSONATE_GEMINI=1 >> "$ENVF"
  dir="$ROOT/opt/vps-psiphon/curl-impersonate"; mkdir -p "$dir"
  printf '#!/bin/sh\nexit 0\n' > "$dir/curl-impersonate"; chmod +x "$dir/curl-impersonate"
  run bash "$SCRIPT" --update --packet
  [ "$status" -ne 0 ]; [[ "$output" == *curl-impersonate* ]]; [ ! -e "$CLI" ]
}

@test "fresh installs ignore ambient bind, ports, region, container image and ceilings" {
  run env BIND=192.0.2.11 SOCKS_PORT=9999 HTTP_PORT=7777 EGRESS_REGION=JP DEVICE_REGION=BR \
    IMAGE=other/build:v3 MEM_LIMIT=7m PIDS_LIMIT=2 LOG_MAX_SIZE=4m LOG_MAX_FILE=9 \
    bash "$SCRIPT" --socks
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  for key in BIND=127.0.0.1 SOCKS_PORT=1080 HTTP_PORT=8080 EGRESS_REGION= MEM_LIMIT=512m PIDS_LIMIT=256 LOG_MAX_SIZE=10m LOG_MAX_FILE=3; do
    grep -Fxq "$key" "$ENVF" || { echo "missing $key"; return 1; }
  done
  grep -q '^IMAGE=swarupsengupta2007/psiphon:latest@sha256:' "$ENVF"
  refute_grep -Fxq DEVICE_REGION=BR "$ENVF"
}

@test "a linked instance parent cannot redirect the installer or generated scripts into a peer" {
  run bash "$SCRIPT" --packet
  [ "$status" -eq 0 ]
  base="$ROOT/opt/vps-psiphon"
  mv "$base" "$base-2"; ln -s "$base-2" "$base"
  mkdir -p "$base-2/curl-impersonate"
  touch "$base-2/curl-impersonate/keep" "$base-2/config/keep"
  : > "$CALLS"
  run bash "$SCRIPT" --update
  [ "$status" -ne 0 ]; [ -e "$base-2/curl-impersonate/keep" ]
  run bash "$CLI" rotate
  [ "$status" -ne 0 ]; [ -e "$base-2/config/keep" ]
  run env FAKE_PROBE_CODE=403 bash "$CLI-watchdog"
  [ "$status" -ne 0 ]; [ -e "$base-2/config/keep" ]
  run bash "$CLI-run" --remove
  [ "$status" -ne 0 ]
  refute_grep -q '^systemctl stop' "$CALLS"
}

@test "launcher rejects a foreign link, conflicting routes or wrong instance values before changes" {
  run bash "$SCRIPT" --packet
  [ "$status" -eq 0 ]
  cat > "$ROOT/bin/ip" <<'IP'
#!/bin/sh
printf 'ip %s\n' "$*" >> "$CALLS"
case "$*" in
  'link show vps-psiphon') [ "$CONFLICT" = link ] ;;
  *'link show dev vps-psiphon') echo '12: vps-psiphon: <UP> link/ether' ;;
  *'route show table all')
    case "$*:$CONFLICT" in *-4*:v4|*-6*:v6) echo 'default dev eth1 table 5101' ;; esac ;;
  *'addr show'*|*'rule show'*) : ;;
  *) exit 1 ;;
esac
IP
  cp "$ENVF" "$ROOT/valid"
  for issue in link v4 v6 TUN_TABLE TUN_DEV TUN_ADDR TUN_ADDR6; do
    : > "$CALLS"
    sed "s/^$issue=.*/$issue=other/" "$ROOT/valid" > "$ENVF"
    run env CONFLICT="$issue" bash "$CLI-run"
    [ "$status" -ne 0 ]
    refute_grep -Eq '^ip .*(add |replace |link set |rule del )|^docker rm ' "$CALLS" || { echo "mutation for $issue"; return 1; }
    [[ "$output" == *'packet path'* ]] || { echo "$issue: $output"; return 1; }
  done
}

@test "fallback denies an executable symlink or writable Chrome wrapper" {
  legacy; echo IMPERSONATE_GEMINI=1 >> "$ENVF"
  dir="$ROOT/opt/vps-psiphon/curl-impersonate"; mkdir -p "$dir"
  printf '#!/bin/sh\nexit 0\n' > "$dir/curl-impersonate"; chmod 755 "$dir/curl-impersonate"
  ln -s "$dir/curl-impersonate" "$dir/curl_chrome120"
  run bash "$SCRIPT" --update --packet
  [ "$status" -ne 0 ]; [ ! -e "$CLI" ]
  rm "$dir/curl_chrome120"; cp "$dir/curl-impersonate" "$dir/curl_chrome120"; chmod 775 "$dir/curl_chrome120"
  run bash "$SCRIPT" --update --packet
  [ "$status" -ne 0 ]; [ ! -e "$CLI" ]
}

@test "legacy stop must validate the unit prefix as well as a custom NAME" {
  legacy
  sed -i.bak 's/^NAME=.*/NAME=legacy-exit/' "$ENVF"
  cp "$ENVF" "$ROOT/before"
  run env FAKE_MOUNT="$ROOT/opt/vps-psiphon/config" PREFIX_MOUNT="$ROOT/another/config" bash "$SCRIPT" --update --socks
  [ "$status" -ne 0 ]
  [[ "$output" == *'/config'* ]]
  refute_grep -Fxq 'systemctl stop vps-psiphon.service' "$CALLS"
  cmp "$ROOT/before" "$ENVF"
}

@test "uninstall preserves the active configuration when Docker cannot establish absence" {
  run bash "$SCRIPT" --packet
  [ "$status" -eq 0 ]
  touch "$ROOT/opt/vps-psiphon/config/keep"
  for issue in offline inspect; do
    run env FAIL_DOCKER="$issue" bash "$CLI-run" --remove
    [ "$status" -ne 0 ]
    run env FAIL_DOCKER="$issue" bash "$CLI" uninstall
    [ "$status" -ne 0 ]
    [ -s "$ENVF" ]; [ -x "$CLI-run" ]; [ -e "$ROOT/opt/vps-psiphon/config/keep" ]
  done
}

@test "another table at our rule priority is rejected for either exact selector" {
  run bash "$SCRIPT" --packet
  [ "$status" -eq 0 ]
  cat > "$ROOT/bin/ip" <<'IP'
#!/bin/sh
echo "ip $*" >> "$CALLS"
case "$*" in
  *'rule show') echo "5101: $FAKE_SELECTOR lookup 42" ;;
  *'link show'*) exit 1 ;;
esac
exit 0
IP
  for selector in 'from 10.9.1.2' 'from all oif vps-psiphon' 'from fd00:10:9:1::2'; do
    : > "$CALLS"
    run env FAKE_SELECTOR="$selector" bash "$CLI-run"
    [ "$status" -ne 0 ]; [[ "$output" == *'packet path conflict'* ]]
    refute_grep -Eq '^ip .*(add |replace |link set )|^docker rm ' "$CALLS"
  done
}

@test "SOCKS install requires every configured listener on a container-owned PID" {
  for issue in empty http foreign; do
    run env FAKE_LISTENERS="$issue" bash "$SCRIPT" --socks --bind-loopback
    [ "$status" -ne 0 ] || { echo "accepted $issue"; return 1; }
    [[ "$output" == *'missing'* ]]
    grep -q '^systemctl disable --now vps-psiphon.service' "$CALLS"
  done
  run bash "$SCRIPT" --socks --bind-loopback
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "uninstall removes only its pending and current metrics files before deleting env" {
  a="$ROOT/metrics"; b="$ROOT/current"; mkdir -p "$b"
  run bash "$SCRIPT" --packet --metrics-dir "$a"
  [ "$status" -eq 0 ]
  touch "$a/vps-psiphon.prom" "$a/vps-psiphon-2.prom" "$b/vps-psiphon.prom"
  run env FAIL_ACTION=restart bash "$SCRIPT" --packet --metrics-dir "$b"
  [ "$status" -ne 0 ]
  grep -q '^# retire-metrics: ' "$ENVF"
  run bash "$CLI" uninstall
  [ "$status" -eq 0 ]
  [ ! -e "$a/vps-psiphon.prom" ]; [ ! -e "$b/vps-psiphon.prom" ]; [ -e "$a/vps-psiphon-2.prom" ]
}

@test "the rendered CLI never touches the host's shared speed path" {
  run bash "$SCRIPT" --packet
  [ "$status" -eq 0 ]
  refute_grep -Fq '/tmp/vps-psiphon.speed' "$CLI"
}

@test "uninstall refuses to delete config until units and container are confirmed stopped" {
  run bash "$SCRIPT" --packet
  [ "$status" -eq 0 ]
  touch "$ROOT/opt/vps-psiphon/config/live"
  cp "$ENVF" "$ROOT/before"
  for issue in FAIL_ACTION=disable FAIL_ACTION=stop CLIENT_STATE=active TIMER_STUCK=1 FAIL_ACTION=show; do
    : > "$CALLS"
    run env "$issue" bash "$CLI" uninstall
    [ "$status" -ne 0 ] || { echo "continued after $issue"; return 1; }
    cmp "$ENVF" "$ROOT/before"
    [ -x "$CLI-run" ]; [ -e "$ROOT/opt/vps-psiphon/config/live" ]
    refute_grep -Eq '^docker (image rm|rm -f)' "$CALLS"
  done
  run env FAKE_MOUNT="$ROOT/opt/vps-psiphon/config" bash "$CLI" uninstall
  [ "$status" -ne 0 ]
  cmp "$ENVF" "$ROOT/before"
  [ -e "$ROOT/opt/vps-psiphon/config/live" ]
}

@test "a missing env never authorizes removing the caller's image or the default tag" {
  run bash "$SCRIPT" --packet
  [ "$status" -eq 0 ]
  mv "$ENVF" "$ROOT/saved"
  : > "$CALLS"
  run env IMAGE=unrelated/job:latest bash "$CLI" uninstall
  refute_grep -Eq '^docker image (rm|inspect)' "$CALLS"
}

@test "an incomplete env never supplies an image for removal" {
  run bash "$SCRIPT" --packet
  [ "$status" -eq 0 ]
  sed -i.bak '/^IMAGE=/d' "$ENVF"
  : > "$CALLS"
  run env IMAGE=unrelated/job:stable bash "$CLI" uninstall
  refute_grep -Eq '^docker image (rm|inspect)' "$CALLS"
}

@test "packet start rejects a catch-all lookup at any priority before changing either family" {
  cat > "$ROOT/bin/ip" <<'IP'
#!/bin/sh
echo "ip $*" >> "$CALLS"
case "$*" in
  "$RULE_FAMILY -N rule show") echo "$RULE_PRIORITY: from all lookup 5101" ;;
  *'link show'*) exit 1 ;;
esac
exit 0
IP
  for family in -4 -6; do
    for n in 5101 150; do
      run env RULE_FAMILY="$family" RULE_PRIORITY="$n" bash "$SCRIPT" --packet
      [ "$status" -ne 0 ]; [[ "$output" == *'packet path conflict'* ]]
      [ ! -e "$ENVF" ]
      refute_grep -Eq '^(systemctl restart|docker pull|ip .*add )' "$CALLS"
    done
  done
}

@test "a failed port query preserves the old TUN and env during SOCKS migration" {
  legacy; trace_ip; touch "$ROOT/has-tun"; cp "$ENVF" "$ROOT/before"
  run env FAIL_INSPECT=ss bash "$SCRIPT" --update --socks
  [ "$status" -ne 0 ]; cmp "$ROOT/before" "$ENVF"
  [ -e "$ROOT/has-tun" ]; [ ! -e "$CLI" ]
  refute_grep -Fxq 'systemctl stop vps-psiphon.service' "$CALLS"
}

@test "legacy timer state must be known, not guessed from a command failure" {
  legacy; cp "$ENVF" "$ROOT/before"
  for state in error masked unknown; do
    run env TIMER_CONFIG="$state" bash "$SCRIPT" --update --packet
    [ "$status" -ne 0 ]; cmp "$ROOT/before" "$ENVF"; [ ! -e "$CLI" ]
    grep -q '^systemctl start vps-psiphon-watchdog.timer' "$CALLS"
  done
  run env TIMER_CONFIG=enabled bash "$SCRIPT" --update --packet
  [ "$status" -eq 0 ]; grep -qx WATCHDOG=1 "$ENVF"
}

@test "packet teardown failure keeps env and CLI usable for a retry" {
  trace_ip
  run bash "$SCRIPT" --packet
  [ "$status" -eq 0 ]
  touch "$ROOT/has-tun"; cp "$ENVF" "$ROOT/before"
  for failure in device rule route; do
    run env FAIL_DELETE="$failure" bash "$CLI" uninstall
    [ "$status" -ne 0 ] || { echo "ignored $failure failure"; return 1; }
    cmp "$ROOT/before" "$ENVF"
    [ -x "$CLI" ]; [ -e "$ROOT/etc/systemd/system/vps-psiphon.service" ]
  done
  run bash "$CLI" uninstall
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$CLI" ]; [ ! -e "$ENVF" ]; [ ! -e "$ROOT/has-tun" ]
}

@test "installer refuses an unsafe metrics directory or ancestor before touching the instance" {
  mkdir -p "$ROOT/public/metrics" "$ROOT/private/metrics"
  chmod 0777 "$ROOT/public"
  ln -s "$ROOT/private" "$ROOT/other"
  for dir in "$ROOT/public" "$ROOT/public/metrics" "$ROOT/other/metrics"; do
    run bash "$SCRIPT" --packet --metrics-dir "$dir"
    [ "$status" -ne 0 ]
    [[ "$output" == *'metrics-dir'* ]]; [ ! -e "$ENVF" ]
  done
}

@test "every lock opener repairs 0644 and refuses a symlink without touching its target" {
  lock="$ROOT/run/vps-psiphon.lock"
  umask 022
  run bash "$SCRIPT" --packet
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -n "$(find "$lock" -perm 0600)" ]
  for op in install cli watch advance; do
    chmod 644 "$lock"
    case "$op" in
      install) run bash "$SCRIPT" --update ;;
      cli) run bash "$CLI" update-image --check fixture/test@sha256:bbbb ;;
      watch) run bash "$CLI-watchdog" ;;
      advance) run bash "$CLI-advance-region" ;;
    esac
    [ "$status" -eq 0 ] || { echo "$op: $output"; return 1; }
    [ -n "$(find "$lock" -perm 0600)" ] || { echo "lock not repaired by $op"; return 1; }
  done
  rm "$lock"; echo keep > "$ROOT/keep"; ln -s "$ROOT/keep" "$lock"
  run bash "$CLI" update-image --check fixture/test@sha256:bbbb
  [ "$status" -ne 0 ]; grep -qx keep "$ROOT/keep"
}

@test "no cache reset or region change when an unmanaged client outlives systemctl stop" {
  run bash "$SCRIPT" --packet --region DE,JP
  [ "$status" -eq 0 ]
  export FAKE_MOUNT="$ROOT/opt/vps-psiphon/config" CONTAINER_STATUS=running FAKE_PROBE_CODE=403
  touch "$FAKE_MOUNT/live"; cp "$ENVF" "$ROOT/before"
  : > "$CALLS"
  for op in rotate region watchdog installer; do
    case "$op" in
      rotate) run bash "$CLI" rotate ;;
      region) run bash "$CLI" region NL ;;
      watchdog) run bash "$CLI-watchdog" ;;
      installer) run bash "$SCRIPT" --packet --region NL ;;
    esac
    [ "$status" -ne 0 ] || { echo "$op: $output"; return 1; }
    [ -e "$FAKE_MOUNT/live" ]; cmp "$ENVF" "$ROOT/before"
    refute_grep -q '^systemctl start vps-psiphon.service' "$CALLS"
  done
}

@test "packet guard rejects a more specific route through a different interface" {
  cat > "$ROOT/bin/ip" <<'IP'
#!/bin/sh
case "$*" in
  '-4 -N route show table all') [ "$FAMILY" != 4 ] || echo '192.0.2.0/24 dev uplink table 5101' ;;
  '-6 -N route show table all') [ "$FAMILY" != 6 ] || echo '2001:db8::/32 dev uplink table 5101' ;;
  *'link show'*) exit 1 ;;
esac
exit 0
IP
  for family in 4 6; do
    run env FAMILY="$family" bash "$SCRIPT" --packet
    [ "$status" -ne 0 ]; [[ "$output" == *'packet path conflict'* ]]
    [ ! -e "$ENVF" ]
  done
}

@test "timer setup errors after restart stop the unverified client and timer" {
  for issue in enable-timer disable-timer; do
    : > "$CALLS"
    args=(--packet)
    if [ "$issue" = disable-timer ]; then args+=(--no-watchdog); fi
    run env TIMER_ERROR="$issue" bash "$SCRIPT" "${args[@]}"
    [ "$status" -ne 0 ]
    grep -Fxq 'systemctl restart vps-psiphon.service' "$CALLS"
    grep -Fxq 'systemctl disable --now vps-psiphon.service' "$CALLS"
    grep -Fxq 'systemctl disable --now vps-psiphon-watchdog.timer' "$CALLS"
    grep -Fxq 'systemctl stop vps-psiphon-watchdog.service' "$CALLS"
    if [ "$issue" = disable-timer ]; then grep -Fxq 'systemctl stop vps-psiphon-watchdog.timer' "$CALLS"; fi
  done
}

@test "partial or inconsistent packet identity never discards legacy or 2.x settings" {
  legacy; cp "$ENVF" "$ROOT/legacy"
  for flag in TUN_DEV TUN_TABLE TUN_ADDR TUN_TAG; do
    sed "/^$flag=/d" "$ROOT/legacy" > "$ENVF"
    cp "$ENVF" "$ROOT/before"
    run bash "$SCRIPT" --update --socks
    [ "$status" -ne 0 ]; [[ "$output" == *TUN* ]]; cmp "$ROOT/before" "$ENVF"
    [ ! -e "$CLI" ]
  done
  cp "$ROOT/legacy" "$ENVF"
  run bash "$SCRIPT" --update --packet
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  sed -i.bak 's/^TUN_ADDR6=.*/TUN_ADDR6=fd00:10:9:9::2/' "$ENVF"
  cp "$ENVF" "$ROOT/before"
  run bash "$SCRIPT" --socks --bind-loopback
  [ "$status" -ne 0 ]; [[ "$output" == *TUN* ]]; cmp "$ROOT/before" "$ENVF"
}

@test "all generated scripts reject writable or linked env before sourcing anything" {
  run bash "$SCRIPT" --packet
  [ "$status" -eq 0 ]
  printf '\ntouch "%s"\n' "$ROOT/loaded" >> "$ENVF"
  chmod 0660 "$ENVF"
  for fixture in writable link; do
    if [ "$fixture" = link ]; then
      chmod 0600 "$ENVF"; mv "$ENVF" "$ROOT/linked"; ln -s "$ROOT/linked" "$ENVF"
    fi
    for suffix in '' -run -watchdog -advance-region -gemini-check -youtube-check; do
      run bash "$CLI$suffix"
      [ ! -e "$ROOT/loaded" ] || { echo "sourced $fixture env in $suffix"; return 1; }
      [ "$status" -ne 0 ]; [[ "$output" == *'unsafe settings'* ]]
    done
    run bash "$SCRIPT" --update
    [ "$status" -ne 0 ]; [[ "$output" == *'unsafe settings'* ]]
  done
}

@test "an old impersonation build survives stop and listener failures until the new install verifies" {
  legacy
  echo IMPERSONATE_GEMINI=1 >> "$ENVF"
  dir="$ROOT/opt/vps-psiphon/curl-impersonate"
  mkdir -p "$dir"
  for bin in curl-impersonate curl_chrome120; do
    printf '#!/bin/sh\nexit 0\n' > "$dir/$bin"; chmod 755 "$dir/$bin"
  done
  cp "$ENVF" "$ROOT/before"
  run env FAIL_STOP_CLIENT=1 bash "$SCRIPT" --packet --region JP
  [ "$status" -ne 0 ]; cmp "$ENVF" "$ROOT/before"
  [ -x "$dir/curl-impersonate" ] && [ -x "$dir/curl_chrome120" ] || return 1
  run env FAIL_INSPECT=ss bash "$SCRIPT" --packet --region JP
  [ "$status" -ne 0 ]; [[ "$output" == *'listener check failed'* ]]
  [ -x "$dir/curl-impersonate" ] && [ -x "$dir/curl_chrome120" ] || return 1
  run bash "$SCRIPT" --packet --region JP
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$dir" ]
}

@test "SOCKS update never invents missing settings or publishes a disabled HTTP proxy" {
  run bash "$SCRIPT" --socks --bind-loopback --no-http
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  cp "$ENVF" "$ROOT/good"
  for key in BIND SOCKS_PORT PUBLISH_HTTP HTTP_PORT TUNNEL_POOL_SIZE IMAGE; do
    sed "/^$key=/d" "$ROOT/good" > "$ENVF"
    cp "$ENVF" "$ROOT/before"; : > "$CALLS"
    run bash "$SCRIPT" --update
    [ "$status" -ne 0 ] || { echo "accepted a missing $key"; return 1; }
    [[ "$output" == *"$key"* ]]; cmp "$ROOT/before" "$ENVF"
    refute_grep -Eq '^(systemctl (stop|restart|disable)|docker pull)' "$CALLS"
  done
}

@test "installer update pins the running build before any pull of a floating image" {
  legacy
  sed -i.bak 's|^IMAGE=.*|IMAGE=registry:5000/example/client:stable|' "$ENVF"
  cp "$ENVF" "$ROOT/before"
  cat > "$ROOT/bin/docker" <<'STUB'
#!/bin/sh
printf 'docker %s\n' "$*" >> "$CALLS"
case "$*" in
  'container inspect '*Mounts*) echo "abcdef012345 $ROOT/opt/vps-psiphon/config" ;;
  'container inspect '*State.Running*) [ "${BAD_PIN:-}" = stopped ] || echo id-running ;;
  'image inspect '*RepoDigests*id-running) [ "${BAD_PIN:-}" = missing ] || echo 'registry:5000/example/client@sha256:cafe' ;;
  'image inspect '*@sha256:cafe) if [ "${BAD_PIN:-}" = mismatch ]; then echo id-other; else echo id-running; fi ;;
  'top '*) printf 'PID\n789\n' ;;
esac
exit 0
STUB
  for issue in stopped missing mismatch; do
    : > "$CALLS"
    run env BAD_PIN="$issue" bash "$SCRIPT" --update --packet
    [ "$status" -ne 0 ] || { echo "updated despite $issue"; return 1; }
    cmp "$ROOT/before" "$ENVF"
    refute_grep -Eq '^docker pull|^systemctl restart' "$CALLS"
  done
  run bash "$SCRIPT" --update --packet
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -Fxq 'IMAGE=registry:5000/example/client:stable@sha256:cafe' "$ENVF"
  grep -Fxq 'docker pull -q registry:5000/example/client@sha256:cafe' "$CALLS"
  refute_grep -q '^docker pull .*:stable$' "$CALLS"
}

@test "uninstall without a trusted mode preserves packet resources and the CLI for retry" {
  trace_ip
  run bash "$SCRIPT" --packet
  [ "$status" -eq 0 ]
  touch "$ROOT/has-tun" "$ROOT/opt/vps-psiphon/config/keep"; mv "$ENVF" "$ROOT/saved"
  : > "$CALLS"
  for mode in missing empty unknown; do
    if [ "$mode" = empty ]; then sed '/^MODE=/d' "$ROOT/saved" > "$ENVF"; fi
    if [ "$mode" = unknown ]; then sed 's/^MODE=.*/MODE=bad/' "$ROOT/saved" > "$ENVF"; fi
    run bash "$CLI" uninstall
    [ "$status" -ne 0 ]; [ -e "$ROOT/has-tun" ]; [ -x "$CLI" ]; [ -x "$CLI-run" ]
    [ -e "$ROOT/opt/vps-psiphon/config/keep" ]; [ -e "$ROOT/etc/systemd/system/vps-psiphon.service" ]
    refute_grep -Eq '^(systemctl (stop|disable)|ip .*del |docker image rm)' "$CALLS"
  done
  cp "$ROOT/saved" "$ENVF"
  run bash "$CLI" uninstall
  [ "$status" -eq 0 ]; [ ! -e "$ROOT/has-tun" ]; [ ! -e "$CLI" ]
}

@test "collector trailing slash never retires the active prom file in either direction" {
  dir="$ROOT/metrics"
  run bash "$SCRIPT" --packet --metrics-dir "$dir"
  [ "$status" -eq 0 ]
  echo sample > "$dir/vps-psiphon.prom"
  for next in "$dir/" "$dir"; do
    run bash "$SCRIPT" --packet --metrics-dir "$next"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    grep -Fxq sample "$dir/vps-psiphon.prom"
  done
  # Older installs can already have an equivalent path in the pending list.
  echo "# retire-metrics: $dir/" >> "$ENVF"
  run bash "$SCRIPT" --update
  [ "$status" -eq 0 ]; grep -Fxq sample "$dir/vps-psiphon.prom"
}

@test "a permissive umask cannot create a writable instance parent or bypass an existing one" {
  parent="$ROOT/opt/vps-psiphon"
  rmdir "$parent/config" "$parent"
  umask 0002
  run bash "$SCRIPT" --packet
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -z "$(find "$parent" -maxdepth 0 \( -perm -0020 -o -perm -0002 \) -print)" ]
  run bash "$CLI" status
  [ "$status" -eq 0 ]
  chmod g+w "$parent"
  : > "$CALLS"
  run bash "$SCRIPT" --update
  [ "$status" -ne 0 ]; [[ "$output" == *'unsafe instance directory'* ]]
  refute_grep -q '^systemctl restart' "$CALLS"
}
