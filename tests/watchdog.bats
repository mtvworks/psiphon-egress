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
  ! grep -q 'rotating' "$ROOT/var/log/vps-psiphon-watchdog.log"
}

@test "a refused target rotates at once, without waiting for the threshold" {
  export FAKE_PROBE_CODE=403
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  grep -q 'refused-by-target' "$ROOT/var/log/vps-psiphon-watchdog.log"
  grep -q 'rotating away from exit' "$ROOT/var/log/vps-psiphon-watchdog.log"
  grep -q 'vps_psiphon_target_refused 1' "$ROOT/metrics/vps-psiphon.prom"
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
  grep -q 'socks-dead' "$ROOT/var/log/vps-psiphon-watchdog.log"
}

@test "a rotation sends one Telegram alert carrying the reason" {
  export FAKE_PROBE_CODE=403
  sed -i.bak "s/^TG_TOKEN=.*/TG_TOKEN='123:abc'/; s/^TG_CHAT=.*/TG_CHAT='42'/" "$ROOT/etc/default/vps-psiphon"
  # A curl stub that also records the alert's body, so the text can be judged.
  cat > "$ROOT/bin/curl" <<'STUB'
#!/usr/bin/env bash
# The alert's token is in a config on stdin (-K -), never in argv: read it there.
stdin="$(cat)"
url=""; out=""; data=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    -o) out="${args[i+1]}" ;;
    --data-urlencode) data="${args[i+1]} " ;;
    http://*|https://*) url="${args[i]}" ;;
  esac
done
case "$stdin $url" in
  *api.telegram.org*) printf '%s\n' "$data" >> "$ROOT/alerts.log"; exit 0 ;;
  *gstatic.com/generate_204*) echo "204 0.10" ;;
  *youtube.com/watch*) echo "2048 200" ;;
  *youtube.com*) echo '{"GL":"DE"}' > "${out:-/dev/null}"; echo "2048000 200" ;;
  *api.ipify.org*) echo "203.0.113.9" ;;
  *dl.google.com*) echo "206 4194304 0.20 0.60" ;;
  *) echo "403" ;;
esac
exit 0
STUB
  chmod +x "$ROOT/bin/curl"
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ -f "$ROOT/alerts.log" ]
  grep -q 'rotated' "$ROOT/alerts.log"
  grep -q 'refused-by-target' "$ROOT/alerts.log"
}

@test "the alert never carries the token in its arguments" {
  export FAKE_PROBE_CODE=403
  sed -i.bak "s/^TG_TOKEN=.*/TG_TOKEN='123:secret'/; s/^TG_CHAT=.*/TG_CHAT='42'/" "$ROOT/etc/default/vps-psiphon"
  cat > "$ROOT/bin/curl" <<'STUB'
#!/usr/bin/env bash
stdin="$(cat)"
printf '%s\n' "$*" >> "$ROOT/argv.log"
printf '%s\n' "$stdin" >> "$ROOT/stdin.log"
case "$stdin" in
  *api.telegram.org*) exit 0 ;;
esac
case "$*" in
  *gstatic.com/generate_204*) echo "204 0.10" ;;
  *youtube.com/watch*) echo "2048 200" ;;
  *youtube.com*) echo '{"GL":"DE"}' > /dev/null; echo "2048000 200" ;;
  *api.ipify.org*) echo "203.0.113.9" ;;
  *dl.google.com*) echo "206 4194304 0.20 0.60" ;;
  *) echo "403" ;;
esac
exit 0
STUB
  chmod +x "$ROOT/bin/curl"
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  ! grep -q 'secret' "$ROOT/argv.log"
  grep -q 'secret' "$ROOT/stdin.log"
}

@test "the Russian mode sends a Cyrillic alert" {
  export FAKE_PROBE_CODE=403
  sed -i.bak "s/^TG_TOKEN=.*/TG_TOKEN='123:abc'/; s/^TG_CHAT=.*/TG_CHAT='42'/; s/^TG_LANG=.*/TG_LANG=ru/" "$ROOT/etc/default/vps-psiphon"
  cat > "$ROOT/bin/curl" <<'STUB'
#!/usr/bin/env bash
# The token is in the config on stdin; the message text is in --data-urlencode, argv.
stdin="$(cat)"
printf '%s\n' "$stdin" "$*" >> "$ROOT/alerts.log"
case "$stdin" in
  *api.telegram.org*) exit 0 ;;
esac
case "$*" in
  *gstatic.com/generate_204*) echo "204 0.10" ;;
  *youtube.com/watch*) echo "2048 200" ;;
  *youtube.com*) echo '{"GL":"DE"}' > /dev/null; echo "2048000 200" ;;
  *api.ipify.org*) echo "203.0.113.9" ;;
  *dl.google.com*) echo "206 4194304 0.20 0.60" ;;
  *) echo "403" ;;
esac
exit 0
STUB
  chmod +x "$ROOT/bin/curl"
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
  ! grep -q 'settled nothing' "$ROOT/var/log/vps-psiphon-watchdog.log"
  run bash "$ROOT/WD.sh"
  run bash "$ROOT/WD.sh"
  grep -q 'settled nothing for 3 checks' "$ROOT/var/log/vps-psiphon-watchdog.log"
  # One alert per run of them, not one per check.
  run bash "$ROOT/WD.sh"
  [ "$(grep -c 'settled nothing for' "$ROOT/var/log/vps-psiphon-watchdog.log")" -eq 1 ]
}

@test "TG_ALERTS=failures suppresses routine rotation alerts but still alerts when dead or stale" {
  export FAKE_PROBE_CODE=403
  sed -i.bak "s/^TG_TOKEN=.*/TG_TOKEN='123:abc'/; s/^TG_CHAT=.*/TG_CHAT='42'/" "$ROOT/etc/default/vps-psiphon"
  printf 'TG_ALERTS=failures\n' >> "$ROOT/etc/default/vps-psiphon"
  cat > "$ROOT/bin/curl" <<'STUB'
#!/usr/bin/env bash
stdin="$(cat)"
url=""; data=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    --data-urlencode) data="${args[i+1]} " ;;
    http://*|https://*) url="${args[i]}" ;;
  esac
done
case "$stdin $url" in
  *api.telegram.org*) printf '%s\n' "$data" >> "$ROOT/alerts.log"; exit 0 ;;
  *gstatic.com/generate_204*) echo "204 0.10" ;;
  *youtube.com/watch*) echo "2048 200" ;;
  *youtube.com*) echo '{"GL":"DE"}' > /dev/null; echo "2048000 200" ;;
  *api.ipify.org*) [ "${FAKE_IPIFY_FAIL:-0}" = 1 ] && exit 7; echo "${FAKE_IP:-203.0.113.9}" ;;
  *dl.google.com*) echo "206 4194304 0.20 0.60" ;;
  *) echo "403" ;;
esac
exit 0
STUB
  chmod +x "$ROOT/bin/curl"

  # Healthy rotation (new IP returned): logged, no Telegram alert.
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  grep -q 'rotated:' "$ROOT/var/log/vps-psiphon-watchdog.log"
  [ ! -f "$ROOT/alerts.log" ]

  # Failed rotation (new tunnel does not answer -> ipify fails): Telegram alert is sent.
  export FAKE_IPIFY_FAIL=1
  run bash "$ROOT/WD.sh"
  [ "$status" -eq 0 ]
  [ -f "$ROOT/alerts.log" ]
  grep -q 'does not answer yet' "$ROOT/alerts.log"
}
