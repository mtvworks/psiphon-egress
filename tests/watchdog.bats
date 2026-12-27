#!/usr/bin/env bats
# The watchdog's own behaviour, run for real against a scratch root: stub docker, systemctl
# and curl answer from FAKE_* variables, so a check, a rotation and an alert can be judged
# without root, docker or a network.

load helpers

setup() { setup_root; }
teardown() { teardown_root; }

@test "a check that passes leaves the state clean and writes metrics" {
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  grep -q 'vps_psiphon_up 1' "$ROOT/metrics/vps-psiphon.prom"
  grep -q 'vps_psiphon_check_ok 1' "$ROOT/metrics/vps-psiphon.prom"
  grep -q 'vps_psiphon_country_info{gl="DE"} 1' "$ROOT/metrics/vps-psiphon.prom"
  grep -q 'fails=0' "$ROOT/var/lib/vps-psiphon-watchdog.state"
  refute_grep -q 'rotating' "$ROOT/var/log/vps-psiphon-watchdog.log"
}

@test "a refused target rotates at once, without waiting for the threshold" {
  export FAKE_PROBE_CODE=403
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  grep -q 'refused-by-target' "$ROOT/var/log/vps-psiphon-watchdog.log"
  grep -q 'rotating away from exit' "$ROOT/var/log/vps-psiphon-watchdog.log"
  grep -q 'vps_psiphon_target_refused 0' "$ROOT/metrics/vps-psiphon.prom"
  grep -q 'systemctl stop vps-psiphon.service' "$CALLS"
}

@test "a denied country rotates at once" {
  export FAKE_YT='2048000 200'
  # The YouTube page carries the country verdict; the stub writes GL DE, so the deny-list
  # has to name it for this test.
  sed -i.bak "s/^DENY_REGIONS=.*/DENY_REGIONS='RU BY DE'/" "$ROOT/etc/default/vps-psiphon"
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  grep -q 'denied-country' "$ROOT/var/log/vps-psiphon-watchdog.log"
  grep -q 'rotating away from exit' "$ROOT/var/log/vps-psiphon-watchdog.log"
}

@test "a dead tunnel is judged and rotated" {
  export FAKE_204='000 0.00'
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  grep -q 'packet-dead' "$ROOT/var/log/vps-psiphon-watchdog.log"
}

@test "a rotation sends one Telegram alert carrying the reason" {
  export FAKE_PROBE_CODE=403
  sed -i.bak "s/^TG_TOKEN=.*/TG_TOKEN='123:abc'/; s/^TG_CHAT=.*/TG_CHAT='42'/" "$ROOT/etc/default/vps-psiphon"
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ -f "$ROOT/alerts.log" ]
  grep -q 'rotated' "$ROOT/alerts.log"
  grep -q 'refused-by-target' "$ROOT/alerts.log"
}

@test "the alert never carries the token in its arguments" {
  export FAKE_PROBE_CODE=403
  sed -i.bak "s/^TG_TOKEN=.*/TG_TOKEN='123:secret'/; s/^TG_CHAT=.*/TG_CHAT='42'/" "$ROOT/etc/default/vps-psiphon"

  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  refute_grep -q 'secret' "$ROOT/argv.log"
  grep -q 'secret' "$ROOT/stdin.log"
}

@test "the Russian mode sends a Cyrillic alert" {
  export FAKE_PROBE_CODE=403
  sed -i.bak "s/^TG_TOKEN=.*/TG_TOKEN='123:abc'/; s/^TG_CHAT=.*/TG_CHAT='42'/; s/^TG_LANG=.*/TG_LANG=ru/" "$ROOT/etc/default/vps-psiphon"

  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  grep -q 'ротация' "$ROOT/alerts.log"
  grep -q 'отказал в доступе' "$ROOT/alerts.log"
}

@test "a check that settles nothing raises the stale alert once" {
  # The Gemini check prints "inconclusive" and exits 2: three in a row is the threshold
  # this env sets.
  cat > "$ROOT/usr/local/sbin/vps-psiphon-gemini-check" <<'G'
#!/usr/bin/env bash
echo "inconclusive (no reply)"
exit 2
G
  chmod +x "$ROOT/usr/local/sbin/vps-psiphon-gemini-check"
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  refute_grep -q 'settled nothing' "$ROOT/var/log/vps-psiphon-watchdog.log"
  run bash "$ROOT/WD.sh"
  run bash "$ROOT/WD.sh"
  grep -q 'settled nothing for 3 checks' "$ROOT/var/log/vps-psiphon-watchdog.log"
  # One alert per run of them, not one per check.
  run bash "$ROOT/WD.sh"
  [ "$(grep -c 'settled nothing for' "$ROOT/var/log/vps-psiphon-watchdog.log")" -eq 1 ]
}

@test "TG_ALERTS=failures uses the HTTP 204, not ipify availability, to judge recovery" {
  export FAKE_PROBE_CODE=403
  sed -i.bak "s/^TG_TOKEN=.*/TG_TOKEN='123:abc'/; s/^TG_CHAT=.*/TG_CHAT='42'/" "$ROOT/etc/default/vps-psiphon"
  printf 'TG_ALERTS=failures\n' >> "$ROOT/etc/default/vps-psiphon"

  # Healthy rotation (new IP returned): logged, no Telegram alert.
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  grep -q 'rotated:' "$ROOT/var/log/vps-psiphon-watchdog.log"
  [ ! -f "$ROOT/alerts.log" ]

  # ipify is unavailable but the new tunnel already answered HTTP 204.
  rm -f "$ROOT/rotated"
  export FAKE_IPIFY_FAIL=1
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ ! -f "$ROOT/alerts.log" ]

  # Jump past the 45 second wait; the new tunnel has not answered in time.
  rm -f "$ROOT/rotated"
  unset FAKE_IPIFY_FAIL
  cat > "$ROOT/bin/date" <<'DATE'
#!/bin/sh
if [ "$1" = +%s ] && [ -f "$ROOT/rotated" ]; then
  if [ -e "$ROOT/clock" ]; then echo 146; else touch "$ROOT/clock"; echo 100; fi
else exec /bin/date "$@"; fi
DATE
  chmod +x "$ROOT/bin/date"
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ -f "$ROOT/alerts.log" ]
  grep -q 'does not answer yet' "$ROOT/alerts.log"
}

@test "after a rotation the watchdog judges the replacement over TUN and publishes its verdict" {
  export FAKE_PROBE_CODE=451
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'systemctl start vps-psiphon.service' "$CALLS")" -eq 1 ]
  grep -q 'vps_psiphon_country_info{gl="US"} 1' "$ROOT/metrics/vps-psiphon.prom"
  grep -q 'vps_psiphon_check_ok 1' "$ROOT/metrics/vps-psiphon.prom"
  grep -q 'fails=0' "$ROOT/var/lib/vps-psiphon-watchdog.state"
  grep -q -- '--interface 10.9.1.2.*gemini.google.com/app' "$ROOT/argv.log"
  refute_grep -q -- '--socks5' "$ROOT/argv.log"
}

@test "SOCKS checks including Gemini use the selected listener, never a packet address" {
  echo MODE=socks >> "$ROOT/etc/default/vps-psiphon"
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  grep -q -- '--socks5-hostname 127.0.0.1:1080.*gemini.google.com/app' "$ROOT/argv.log"
  refute_grep -q -- '--interface ' "$ROOT/argv.log"
}

@test "disabled bulk never triggers a slow rotation and never downloads a test file" {
  printf 'BULK_TEST_MB=0\nMIN_THROUGHPUT_KBPS=9000\nFAIL_THRESHOLD=1\n' >> "$ROOT/etc/default/vps-psiphon"
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  refute_grep -q 'speed.cloudflare.com' "$ROOT/argv.log"
  refute_grep -q 'systemctl stop' "$CALLS"
}

@test "turbo rotates on a single slow 2 MB sample and checks a new tunnel" {
  printf 'BULK_TEST_MB=2\nMIN_THROUGHPUT_KBPS=800\nFAIL_THRESHOLD=1\n' >> "$ROOT/etc/default/vps-psiphon"
  export FAKE_BULK='200 2097152 0.10 4.10'
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  grep -q 'slow-tunnel (512 KB/s' "$ROOT/var/log/vps-psiphon-watchdog.log"
  [ "$(grep -c 'speed.cloudflare.com/__down?bytes=2097152' "$ROOT/argv.log")" -eq 2 ]
  [ "$(grep -c 'systemctl start' "$CALLS")" -eq 1 ]
}

@test "a repeated service refusal stops at one rotation per timer and stays visible" {
  # The first replacement answers the tunnel probes but refuses the service too.
  # A third IP would pass: choosing it immediately means an outage can spin forever.
  export FAKE_PROBE_CODE=403 FAKE_NEXT_PROBE=403
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^systemctl start ' "$CALLS")" -eq 1 ]
  grep -q 'vps_psiphon_target_refused 1' "$ROOT/metrics/vps-psiphon.prom"
  grep -q 'vps_psiphon_check_ok 0' "$ROOT/metrics/vps-psiphon.prom"
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^systemctl start ' "$CALLS")" -eq 2 ]
  grep -q 'vps_psiphon_check_ok 1' "$ROOT/metrics/vps-psiphon.prom"
}

@test "skipping Gemini with stale state still allows rotation and metric collection" {
  printf 'gem_streak=3\ngem_stale_seen=0\n' > "$ROOT/var/lib/vps-psiphon-watchdog.state"
  export FAKE_PROBE_CODE=403
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q 'systemctl start vps-psiphon.service' "$CALLS"
  grep -q 'vps_psiphon_check_ok 1' "$ROOT/metrics/vps-psiphon.prom"
  refute_grep -q 'settled nothing for 3 checks' "$ROOT/var/log/vps-psiphon-watchdog.log"
}

@test "SOCKS pool publishes the lowest measured speed even with the floor disabled" {
  printf 'MODE=socks\nTUNNEL_POOL_SIZE=2\nBULK_TEST_MB=2\n' >> "$ROOT/etc/default/vps-psiphon"
  export FAKE_POOL=1 FAKE_BULK='200 2097152 0.10 0.60'
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q 'throughput 4096 KB/s' "$ROOT/var/log/vps-psiphon-watchdog.log"
  grep -q 'throughput 1024 KB/s' "$ROOT/var/log/vps-psiphon-watchdog.log"
  grep -qx 'vps_psiphon_throughput_kbps 1024' "$ROOT/metrics/vps-psiphon.prom"
}

@test "Russian pool rotation alert names the slow exit, rate and floor" {
  printf "MODE=socks\nTUNNEL_POOL_SIZE=2\nBULK_TEST_MB=2\nMIN_THROUGHPUT_KBPS=800\nFAIL_THRESHOLD=1\nTG_TOKEN='123:abc'\nTG_CHAT='42'\nTG_LANG=ru\n" >> "$ROOT/etc/default/vps-psiphon"
  export FAKE_POOL=1 FAKE_BULK='200 2097152 0.10 4.10'
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q 'низкая скорость.*512.*800.*192.0.2.1' "$ROOT/alerts.log"
}

slow_samples() {
  printf 'BULK_TEST_MB=2\nMIN_THROUGHPUT_KBPS=800\nFAIL_THRESHOLD=2\n' >> "$ROOT/etc/default/vps-psiphon"
}

@test "slow readings plus repeated 451 stop after one target-driven rotation" {
  slow_samples
  export FAKE_PROBE_CODE=451 FAKE_NEXT_PROBE=451
  export FAKE_BULK='200 2097152 0.10 4.10' FAKE_NEXT_BULK='200 2097152 0.10 4.10'
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^systemctl start ' "$CALLS")" -eq 1 ]
  grep -qx 'vps_psiphon_target_refused 1' "$ROOT/metrics/vps-psiphon.prom"
  grep -qx 'vps_psiphon_throughput_kbps 512' "$ROOT/metrics/vps-psiphon.prom"
}

@test "a repeated 403 does not count towards two consecutive slow checks" {
  slow_samples
  export FAKE_PROBE_CODE=403 FAKE_NEXT_PROBE=403
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  export FAKE_NEXT_PROBE=200 FAKE_NEXT_BULK='200 2097152 0.10 4.10'
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^systemctl start ' "$CALLS")" -eq 1 ]
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^systemctl start ' "$CALLS")" -eq 2 ]
}

@test "pool minimum includes exits seen only in the download headers" {
  printf 'MODE=socks\nTUNNEL_POOL_SIZE=2\nBULK_TEST_MB=2\n' >> "$ROOT/etc/default/vps-psiphon"
  export FAKE_POOL=1 FAKE_SPLIT=1
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  grep -qx 'vps_psiphon_throughput_kbps 512' "$ROOT/metrics/vps-psiphon.prom"
}

@test "persistent outage rotates once and leaves the failed replacement to the timer" {
  # The third exit would work, bounding the test even on an unfixed watchdog.
  export FAKE_204='000 0.00' FAKE_NEXT_204='000 0.00'
  cat > "$ROOT/bin/date" <<'DATE'
#!/bin/sh
if [ "$1" = +%s ] && [ -f "$ROOT/rotated" ]; then
  if [ -e "$ROOT/clock" ]; then echo 146; else touch "$ROOT/clock"; echo 100; fi
else exec /bin/date "$@"; fi
DATE
  chmod +x "$ROOT/bin/date"
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^systemctl start ' "$CALLS")" -eq 1 ]
  grep -qx 'vps_psiphon_up 0' "$ROOT/metrics/vps-psiphon.prom"
}

@test "failed service stop leaves the running cache and current pool region intact" {
  export FAIL_ACTION=stop FAKE_PROBE_CODE=403
  echo "REGION_POOL='DE JP'" >> "$ROOT/etc/default/vps-psiphon"
  touch "$ROOT/opt/vps-psiphon/config/live"
  run bash "$ROOT/WD.sh"
  [ "$status" -ne 0 ]
  [ -e "$ROOT/opt/vps-psiphon/config/live" ]
  grep -qx EGRESS_REGION=DE "$ROOT/etc/default/vps-psiphon"
  refute_grep -q '^systemctl start ' "$CALLS"
}

@test "failed service start aborts the watchdog without reporting a replacement" {
  printf "TG_TOKEN='123:abc'\nTG_CHAT='42'\nTG_ALERTS=failures\n" >> "$ROOT/etc/default/vps-psiphon"
  export FAIL_ACTION=start FAKE_PROBE_CODE=403
  run bash "$ROOT/WD.sh"
  [ "$status" -ne 0 ]
  grep -q '^systemctl start ' "$CALLS"
  grep -qx 'vps_psiphon_up 0' "$ROOT/metrics/vps-psiphon.prom"
  grep -q 'start failed' "$ROOT/alerts.log"
  refute_grep -q 'rotated:' "$ROOT/var/log/vps-psiphon-watchdog.log"
}

@test "pool HTTP 200 without GL is not a stalled tunnel" {
  printf 'MODE=socks\nTUNNEL_POOL_SIZE=2\n' >> "$ROOT/etc/default/vps-psiphon"
  export FAKE_POOL=1 FAKE_NO_GL=1
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  refute_grep -q '^systemctl stop ' "$CALLS"
  refute_grep -q 'stalled-tunnel' "$ROOT/var/log/vps-psiphon-watchdog.log"
  grep -qx 'vps_psiphon_check_ok 1' "$ROOT/metrics/vps-psiphon.prom"
}

@test "a tiny bulk sample is not judged using the size of a large YouTube page" {
  printf 'BULK_TEST_MB=2\nMIN_THROUGHPUT_KBPS=800\nFAIL_THRESHOLD=1\n' >> "$ROOT/etc/default/vps-psiphon"
  printf '#!/bin/sh\necho 80000\n' > "$ROOT/bin/stat"; chmod +x "$ROOT/bin/stat"
  export FAKE_BULK='200 1024 0.10 4.10'
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  refute_grep -q '^systemctl start ' "$CALLS"
}

@test "disabled watchdog ignores a queued timer invocation" {
  echo WATCHDOG=0 >> "$ROOT/etc/default/vps-psiphon"
  export FAKE_PROBE_CODE=403
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]; [ ! -s "$CALLS" ]; [ ! -s "$ROOT/argv.log" ]
}

@test "a large pool limits page bytes, sampling attempts and time under the instance lock" {
  printf 'MODE=socks\nTUNNEL_POOL_SIZE=32\nBULK_TEST_MB=0\n' >> "$ROOT/etc/default/vps-psiphon"
  export FAKE_POOL=1 FAKE_SPLIT=1
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q -- '--max-filesize 4194304 .*www.youtube.com/' "$ROOT/argv.log"
  [ "$(grep -c 'www.youtube.com/' "$ROOT/argv.log")" -le 32 ]
  # Simulate the deadline being consumed before the first sample, without waiting.
  sed -i.bak 's/SECONDS + 60/SECONDS + 0/g' "$ROOT/WD.sh"
  : > "$ROOT/argv.log"
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'www.youtube.com/' "$ROOT/argv.log" || :)" -le 1 ]
  refute_grep -q '^systemctl stop' "$CALLS"
}

@test "no-GL fallback reuses the bounded sample without a 33rd page" {
  printf 'MODE=socks\nTUNNEL_POOL_SIZE=32\nBULK_TEST_MB=2\n' >> "$ROOT/etc/default/vps-psiphon"
  run env FAKE_POOL=1 FAKE_NO_GL=1 bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'www.youtube.com/' "$ROOT/argv.log")" -le 32 ]
  refute_grep -q '^systemctl stop' "$CALLS"
  : > "$ROOT/argv.log"
  sed -i.bak 's/SECONDS + 60/SECONDS + 0/g' "$ROOT/WD.sh"
  run env FAKE_POOL=1 FAKE_NO_GL=1 bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  refute_grep -Eq 'www.youtube.com/|speed.cloudflare.com' "$ROOT/argv.log"
}

@test "a 1 KiB partial 200 in a pool is not a slow sample even in turbo mode" {
  printf 'MODE=socks\nTUNNEL_POOL_SIZE=2\nBULK_TEST_MB=2\nMIN_THROUGHPUT_KBPS=800\nFAIL_THRESHOLD=1\n' >> "$ROOT/etc/default/vps-psiphon"
  run env FAKE_POOL=1 FAKE_BULK='200 1024 0.1 1.1' bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^systemctl stop' "$CALLS" || :)" -eq 0 ]
  grep -qx 'vps_psiphon_throughput_kbps 1024' "$ROOT/metrics/vps-psiphon.prom"
}

@test "an early refusal short-circuits the target list and long lists have a shared budget" {
  printf "PROBE_URLS='https://first.example.org/ https://next.example.org/'\n" >> "$ROOT/etc/default/vps-psiphon"
  run env FAKE_PROBE_CODE=403 FAKE_NEXT_PROBE=403 bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'next.example.org' "$ROOT/argv.log" || :)" -eq 0 ]
  grep -q '^systemctl start ' "$CALLS"
  : > "$ROOT/argv.log"
  sed -i.bak 's/SECONDS + 40/SECONDS + 0/g' "$ROOT/WD.sh"
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  refute_grep -Eq '(first|next).example.org' "$ROOT/argv.log"
}

@test "a denied GL without remoteHost is decisive even if other pool answers are good" {
  printf 'MODE=socks\nTUNNEL_POOL_SIZE=2\n' >> "$ROOT/etc/default/vps-psiphon"
  run env FAKE_POOL=1 ANONYMOUS_DENIED=1 bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  grep -q '^systemctl start' "$CALLS"
  grep -q 'denied-country (Google sees RU' "$ROOT/var/log/vps-psiphon-watchdog.log"
}

@test "failed metrics publication is logged and fails the check without blocking recovery" {
  cat > "$ROOT/bin/mv" <<'STUB'
#!/bin/sh
case "$*" in *'.prom.'*) exit 1 ;; esac
exec /bin/mv "$@"
STUB
  chmod +x "$ROOT/bin/mv"
  echo 'vps_psiphon_up 1' > "$ROOT/metrics/vps-psiphon.prom"
  run env FAKE_PROBE_CODE=403 bash "$ROOT/WD.sh"
  [ "$status" -ne 0 ]
  grep -q '^systemctl start' "$CALLS"
  grep -qi 'metrics.*failed' "$ROOT/var/log/vps-psiphon-watchdog.log"
  [ ! -e "$ROOT/metrics/vps-psiphon.prom" ]
  [ -z "$(find "$ROOT/metrics" -name '*.prom.*' -print)" ]
}

@test "a vanished collector directory is a visible error, not a skipped check" {
  rmdir "$ROOT/metrics"
  run bash "$ROOT/WD.sh"
  [ "$status" -ne 0 ]
  grep -qi 'metrics.*failed' "$ROOT/var/log/vps-psiphon-watchdog.log"
  grep -qx 'fails=0' "$ROOT/var/lib/vps-psiphon-watchdog.state"
}

@test "an unsafe collector parent or symlink cannot redirect metrics or delete the last sample" {
  mkdir -p "$ROOT/group/collector" "$ROOT/peer"
  echo old > "$ROOT/group/collector/vps-psiphon.prom"
  echo old > "$ROOT/peer/vps-psiphon.prom"
  chmod 0775 "$ROOT/group"; ln -s "$ROOT/peer" "$ROOT/link"
  for collector in "$ROOT/group/collector" "$ROOT/link"; do
    echo "METRICS_DIR='$collector'" >> "$ROOT/etc/default/vps-psiphon"
    run bash "$ROOT/WD.sh"
    [ "$status" -ne 0 ]
    grep -qx old "$collector/vps-psiphon.prom"
    grep -qi 'metrics.*failed' "$ROOT/var/log/vps-psiphon-watchdog.log"
  done
}

@test "SOCKS and packet probes override caller proxy settings even in browser helpers" {
  export NO_PROXY='*' no_proxy='*' ALL_PROXY='http://127.0.0.1:7777' https_proxy='http://127.0.0.1:7777'
  for mode in packet socks; do
    echo MODE="$mode" >> "$ROOT/etc/default/vps-psiphon"
    : > "$ROOT/argv.log"
    run bash "$ROOT/WD.sh"
    [ "$status" -eq 0 ]
    if [ "$mode" = packet ]; then
      grep -q -- '--proxy  .*--interface 10.9.1.2.*generate_204' "$ROOT/argv.log"
      grep -q -- '--proxy  .*--interface 10.9.1.2.*gemini.google.com' "$ROOT/argv.log"
    else
      grep -q -- '--noproxy  --socks5-hostname 127.0.0.1:1080.*generate_204' "$ROOT/argv.log"
      grep -q -- '--noproxy  --socks5-hostname 127.0.0.1:1080.*gemini.google.com' "$ROOT/argv.log"
    fi
  done
}

@test "CLI and automatic Telegram alerts ignore system proxies" {
  export HTTPS_PROXY=http://127.0.0.1:1 ALL_PROXY=http://127.0.0.1:2
  printf "TG_TOKEN='123:abc'\nTG_CHAT='42'\n" >> "$ROOT/etc/default/vps-psiphon"
  run bash "$ROOT/CLI.sh" notify-test
  [ "$status" -eq 0 ]
  run env FAKE_PROBE_CODE=403 bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c -- '--proxy  .* -K -' "$ROOT/argv.log" || :)" -eq 2 ]
  refute_grep -q '123:abc' "$ROOT/argv.log"
}

@test "target probes cap a streamed body independently of curl max-filesize" {
  # Simulate curl before 8.4 with a chunked body: the transfer aborts on a
  # closed pipe, but the known response status must still reach the caller.
  mv "$ROOT/bin/curl" "$ROOT/bin/base-curl"
  cat > "$ROOT/bin/curl" <<'CURL'
#!/usr/bin/env bash
case "$*" in
  *--max-filesize\ 65536*)
    while [ "$1" != -o ]; do shift; done
    if head -c 2097152 /dev/zero > "$2"; then echo unlimited >> "$ROOT/body"; else echo bounded >> "$ROOT/body"; fi
    printf 451; exit 23 ;;
  *) exec "$ROOT/bin/base-curl" "$@" ;;
esac
CURL
  chmod +x "$ROOT/bin/curl"
  run bash "$ROOT/CLI.sh" status
  [[ "$output" == *' -> 451'* ]]
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]; grep -q '^systemctl start ' "$CALLS"
  refute_grep -q unlimited "$ROOT/body"
  [ "$(grep -c bounded "$ROOT/body")" -ge 2 ]
}

@test "HTTP 200 without GL still measures the SOCKS pool within the remaining budget" {
  printf 'MODE=socks\nTUNNEL_POOL_SIZE=2\nBULK_TEST_MB=2\n' >> "$ROOT/etc/default/vps-psiphon"
  run env FAKE_POOL=1 FAKE_NO_GL=1 FAKE_BULK='200 2097152 0.10 0.60' bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c 'speed.cloudflare.com' "$ROOT/argv.log" || :)" -eq 2 ]
  grep -qx 'vps_psiphon_throughput_kbps 1024' "$ROOT/metrics/vps-psiphon.prom"
  refute_grep -q '^vps_psiphon_country_info' "$ROOT/metrics/vps-psiphon.prom"
  refute_grep -q '^systemctl stop' "$CALLS"
}

@test "two refused checks on the same client retain failures when stop fails" {
  for n in 1 2; do
    run env FAIL_ACTION=stop FAKE_PROBE_CODE=403 bash "$ROOT/WD.sh"
    [ "$status" -ne 0 ]
    grep -qx "vps_psiphon_failures $n" "$ROOT/metrics/vps-psiphon.prom"
  done
  grep -qx 'fails=2' "$ROOT/var/lib/vps-psiphon-watchdog.state"
  grep -qx 'slow_streak=0' "$ROOT/var/lib/vps-psiphon-watchdog.state"
  refute_grep -q '^systemctl start ' "$CALLS"
}

@test "bulk HTTP 503 never judges a large slow YouTube page as a speed sample" {
  printf 'BULK_TEST_MB=2\nMIN_THROUGHPUT_KBPS=800\nFAIL_THRESHOLD=1\n' >> "$ROOT/etc/default/vps-psiphon"
  # The country response is valid and large enough for the old page fallback.
  run env FAKE_YT_BYTES=60000 FAKE_YT='1024 200' FAKE_BULK='503 0 0.1 0.2' bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  refute_grep -q '^systemctl stop ' "$CALLS"
  grep -q '503' "$ROOT/var/log/vps-psiphon-watchdog.log"
  grep -qx 'vps_psiphon_check_ok 1' "$ROOT/metrics/vps-psiphon.prom"
  grep -qx 'vps_psiphon_country_info{gl="DE"} 1' "$ROOT/metrics/vps-psiphon.prom"
  refute_grep -q '^vps_psiphon_throughput_kbps ' "$ROOT/metrics/vps-psiphon.prom"
  grep -qx 'slow_streak=0' "$ROOT/var/lib/vps-psiphon-watchdog.state"
}

@test "quiet alerts report a failed stop once without inventing a confirmed outage" {
  printf "TG_TOKEN='123:abc'\nTG_CHAT='42'\nTG_ALERTS=failures\n" >> "$ROOT/etc/default/vps-psiphon"
  run env FAIL_ACTION=stop FAKE_PROBE_CODE=403 bash "$ROOT/WD.sh"
  [ "$status" -ne 0 ]; grep -q 'rotation failed: .*stop' "$ROOT/alerts.log"
  [ "$(grep -c '^text=' "$ROOT/alerts.log")" = 1 ]
  grep -qx 'vps_psiphon_up 1' "$ROOT/metrics/vps-psiphon.prom"
  grep -qx 'vps_psiphon_check_ok 0' "$ROOT/metrics/vps-psiphon.prom"
  grep -qx 'fails=1' "$ROOT/var/lib/vps-psiphon-watchdog.state"
}

@test "quiet alerts report region advance failure even after restarting the previous config" {
  printf "TG_TOKEN='123:abc'\nTG_CHAT='42'\nTG_ALERTS=failures\nTG_LANG=ru\n" >> "$ROOT/etc/default/vps-psiphon"
  printf '#!/bin/sh\nexit 1\n' > "$ROOT/usr/local/sbin/vps-psiphon-advance-region"
  run env FAKE_PROBE_CODE=451 bash "$ROOT/WD.sh"
  [ "$status" -ne 0 ]; grep -q '^systemctl start ' "$CALLS"
  grep -q 'ошибка ротации: .*стран' "$ROOT/alerts.log"
  [ "$(grep -c '^text=' "$ROOT/alerts.log")" = 1 ]
  grep -qx 'fails=1' "$ROOT/var/lib/vps-psiphon-watchdog.state"
}
