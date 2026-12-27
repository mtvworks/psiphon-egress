#!/usr/bin/env bats
# The CLI's own commands, run against a scratch root: update-image against a stub docker,
# verify against a stub ss. These run on any host — they touch no daemon.

load helpers

setup() { setup_root; }
teardown() { teardown_root; }

@test "update-image --check reports the new digest and leaves the pin alone" {
  cat > "$ROOT/bin/docker" <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >> "$CALLS"
case "$*" in
  "pull"*) exit 0 ;;
  *RepoDigests*) echo "swarupsengupta2007/psiphon@sha256:bbbb" ;;
esac
exit 0
STUB
  chmod +x "$ROOT/bin/docker"
  run bash "$ROOT/CLI.sh" update-image --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"current"* ]] || fail "no current line"
  [[ "$output" == *"available : swarupsengupta2007/psiphon:latest@sha256:bbbb"* ]] || fail "no available line: $output"
  grep -q "sha256:aaaa" "$ROOT/etc/default/vps-psiphon" || fail "--check moved the pin"
}

@test "update-image --check says up to date when the digest did not move" {
  cat > "$ROOT/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "pull"*) exit 0 ;;
  *RepoDigests*) echo "swarupsengupta2007/psiphon@sha256:aaaa" ;;
esac
exit 0
STUB
  chmod +x "$ROOT/bin/docker"
  run bash "$ROOT/CLI.sh" update-image --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"up to date"* ]] || fail "no up-to-date line: $output"
}

@test "verify calls a wildcard listener what it is and exits non-zero" {
  echo MODE=socks >> "$ROOT/etc/default/vps-psiphon"
  cat > "$ROOT/bin/ss" <<'STUB'
#!/usr/bin/env bash
echo "LISTEN 0 128 0.0.0.0:1080 0.0.0.0:*"
STUB
  cat > "$ROOT/bin/ip" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
  cat > "$ROOT/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '203.0.113.9\n200'
STUB
  chmod +x "$ROOT/bin/ss" "$ROOT/bin/ip" "$ROOT/bin/curl"
  run bash "$ROOT/CLI.sh" verify
  [ "$status" -ne 0 ]
  [[ "$output" == *"WILDCARD BIND"* ]] || fail "a wildcard listener was not called out: $output"
  [[ "$output" == *"OPEN SOCKS5 PROXY"* ]] || fail "no open-proxy warning"
}

@test "verify accepts a loopback listener and a working SOCKS" {
  echo MODE=socks >> "$ROOT/etc/default/vps-psiphon"
  cat > "$ROOT/bin/ss" <<'STUB'
#!/usr/bin/env bash
echo "LISTEN 0 128 127.0.0.1:1080 0.0.0.0:* pid=789"
STUB
  cat > "$ROOT/bin/ip" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
  cat > "$ROOT/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '203.0.113.9\n200'
STUB
  chmod +x "$ROOT/bin/ss" "$ROOT/bin/ip" "$ROOT/bin/curl"
  run bash "$ROOT/CLI.sh" verify
  [ "$status" -eq 0 ]
  [[ "$output" == *"loopback"* ]] || fail "loopback not recognised"
  [[ "$output" == *"socks     : works"* ]] || fail "the SOCKS handshake was not reported"
  [[ "$output" != *"packet    :"* ]]
}

@test "routing --country-exit prints single-tunnel JSON" {
  run bash "$ROOT/CLI.sh" routing --country-exit --inbound VLESS-XHTTP-PS-DE
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.outbounds[0].tag == "psiphon-exit-1-tun"' >/dev/null
  echo "$output" | jq -e '.routing.rules[0].inboundTag[0] == "VLESS-XHTTP-PS-DE"' >/dev/null
  echo "$output" | jq -e '.routing.rules[0].outboundTag == "psiphon-exit-1-tun"' >/dev/null
}

@test "routing --country-exit --failover prints burstObservatory and sticky balancer JSON" {
  run bash "$ROOT/CLI.sh" routing --country-exit --failover 6 --inbound VLESS-XHTTP-PS-US
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.outbounds | length == 2' >/dev/null
  echo "$output" | jq -e '.outbounds[1].tag == "psiphon-exit-6-tun" and .outbounds[1].sendThrough == "10.9.6.2"' >/dev/null
  echo "$output" | jq -e '.burstObservatory.subjectSelector == ["psiphon-exit-1-tun", "psiphon-exit-6-tun"]' >/dev/null
  echo "$output" | jq -e '.routing.balancers[0].tag == "BAL_PS_DE" and .routing.balancers[0].fallbackTag == "psiphon-exit-6-tun"' >/dev/null
  echo "$output" | jq -e '.routing.rules[0].balancerTag == "BAL_PS_DE"' >/dev/null
}

@test "routing --country-exit --failover rejects invalid or self instance" {
  run bash "$ROOT/CLI.sh" routing --country-exit --failover 1
  [ "$status" -ne 0 ]
  run bash "$ROOT/CLI.sh" routing --country-exit --failover 0
  [ "$status" -ne 0 ]
}

@test "verify in packet mode needs a live device and uses the tunnel address, not SOCKS" {
  echo MODE=packet >> "$ROOT/etc/default/vps-psiphon"
  printf '#!/bin/sh\nexit 1\n' > "$ROOT/bin/ip"
  chmod +x "$ROOT/bin/ip"
  run bash "$ROOT/CLI.sh" verify
  [ "$status" -ne 0 ]
  [[ "$output" == *MISSING* && "$output" != *SOCKS* ]]
  printf '#!/bin/sh\nexit 0\n' > "$ROOT/bin/ip"
  run bash "$ROOT/CLI.sh" verify
  [ "$status" -eq 0 ]
  grep -q -- '--interface 10.9.1.2' "$ROOT/argv.log"
  refute_grep -q -- '--socks5' "$ROOT/argv.log"
}

@test "SOCKS routing never emits a packet-only failover configuration" {
  echo MODE=socks >> "$ROOT/etc/default/vps-psiphon"
  run bash "$ROOT/CLI.sh" routing --country-exit --failover 2
  [ "$status" -ne 0 ]
  [[ "$output" == *--packet* ]]
}

@test "the update command never fetches a different installer or executes an unrelated file" {
  run bash "$ROOT/CLI.sh" update
  [ "$status" -ne 0 ]
  [[ "$output" == *psiphon_install.sh* ]]
  printf 'touch "%s"\n' "$ROOT/untrusted" > "$ROOT/other.sh"
  run bash "$ROOT/CLI.sh" update "$ROOT/other.sh"
  [ "$status" -ne 0 ]
  [ ! -e "$ROOT/untrusted" ]
  [ ! -s "$ROOT/argv.log" ]
}

@test "routing prints only the selected outbound and resolves the instance tag" {
  run bash "$ROOT/CLI.sh" routing
  [ "$status" -eq 0 ]
  [[ "$output" == *'"tag": "psiphon-tun"'* && "$output" == *ForceIPv4v6* && "$output" != *psiphon-out* ]]
  echo MODE=socks >> "$ROOT/etc/default/vps-psiphon"
  run bash "$ROOT/CLI.sh" routing
  [ "$status" -eq 0 ]
  [[ "$output" == *'"tag": "psiphon-out"'* && "$output" == *'"port": 1080'* && "$output" != *psiphon-tun* ]]
}

@test "manual rotate and region never change the active config when stop fails" {
  export FAIL_ACTION=stop
  touch "$ROOT/opt/vps-psiphon/config/live"
  cp "$ROOT/etc/default/vps-psiphon" "$ROOT/before"
  for action in rotate 'region JP'; do
    run bash "$ROOT/CLI.sh" $action
    [ "$status" -ne 0 ]
    [ -e "$ROOT/opt/vps-psiphon/config/live" ]
    cmp "$ROOT/before" "$ROOT/etc/default/vps-psiphon"
    refute_grep -q '^systemctl start ' "$CALLS"
  done
}

@test "manual rotation reports a start failure instead of showing status" {
  export FAIL_ACTION=start
  run bash "$ROOT/CLI.sh" rotate
  [ "$status" -ne 0 ]
  grep -q '^systemctl start ' "$CALLS"
  refute_grep -q '^systemctl is-active ' "$CALLS"
}

@test "failover rejects an installed SOCKS instance before printing a packet route" {
  printf 'INSTANCE=6\nMODE=socks\n' > "$ROOT/etc/default/vps-psiphon-6"
  run bash "$ROOT/CLI.sh" routing --country-exit --failover 6
  [ "$status" -ne 0 ]; [[ "$output" == *'packet'* && "$output" != *sendThrough* ]]
  printf 'INSTANCE=6\nMODE=packet\nTUN_ADDR=10.9.6.2\n' > "$ROOT/etc/default/vps-psiphon-6"
  run bash "$ROOT/CLI.sh" routing --country-exit --failover 6
  [ "$status" -eq 0 ]; echo "$output" | jq -e '.outbounds[1].sendThrough == "10.9.6.2"' >/dev/null
}

image_stubs() {
  cat > "$ROOT/bin/docker" <<'STUB'
#!/bin/sh
echo "docker $*" >> "$CALLS"
case "$*" in
  'top '*) printf 'PID\n789\n' ;;
  *RepoDigests*id-old) [ "${NO_DIGEST:-0}" = 1 ] || echo 'swarupsengupta2007/psiphon@sha256:cccc' ;;
  'image inspect '*@sha256:cccc) echo id-old ;;
  *RepoDigests*) echo 'swarupsengupta2007/psiphon@sha256:bbbb' ;;
  'image inspect '*@sha256:aaaa) echo id-old ;;
  'image inspect '*) echo id-new ;;
  'container inspect '*|'inspect '*)
    if grep -q '^IMAGE=.*@sha256:bbbb$' "$ROOT/etc/default/vps-psiphon"; then echo "${LIVE_IMAGE:-id-new}"; else echo id-old; fi ;;
esac
exit 0
STUB
  cat > "$ROOT/bin/ss" <<'SS'
#!/bin/sh
case "${NEW_LISTENER:-}" in
  exposed) echo 'LISTEN 0 64 0.0.0.0:9999 0.0.0.0:* pid=789' ;;
  inspect) exit 1 ;;
esac
exit 0
SS
  chmod +x "$ROOT/bin/ss"
}

@test "image update refuses an unwritten pin before restart" {
  image_stubs
  sed -i.bak '/^IMAGE=/d' "$ROOT/etc/default/vps-psiphon"
  run bash "$ROOT/CLI.sh" update-image other/repo:stable@sha256:bbbb
  [ "$status" -ne 0 ]
  refute_grep -Eq '^systemctl restart|^docker image rm' "$CALLS"
}

@test "restart failure or wrong running image rolls the pin back even if HTTP works" {
  image_stubs
  for issue in FAIL_ACTION=restart LIVE_IMAGE=id-old; do
    : > "$CALLS"
    run env "$issue" bash "$ROOT/CLI.sh" update-image
    [ "$status" -ne 0 ] || { echo "$output"; return 1; }
    grep -q '^IMAGE=.*@sha256:aaaa$' "$ROOT/etc/default/vps-psiphon"
    grep -q '^systemctl restart ' "$CALLS"
    refute_grep -q '^docker image rm' "$CALLS"
  done
}

@test "image update removes the previous pin only after verifying the running image and HTTP" {
  image_stubs
  run bash "$ROOT/CLI.sh" update-image
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^IMAGE=.*@sha256:bbbb$' "$ROOT/etc/default/vps-psiphon"
  grep -q 'generate_204' "$ROOT/argv.log"
  awk '/^docker (container )?inspect .*Image/ {checked=1} /^docker image rm .*@sha256:aaaa$/ && checked {removed=1} END {exit !removed}' "$CALLS"
}

@test "rollback of a floating tag pins the running digest, not a local tag that already moved" {
  image_stubs
  sed -i.bak 's/:latest@sha256:aaaa/:latest/' "$ROOT/etc/default/vps-psiphon"
  run env LIVE_IMAGE=id-wrong bash "$ROOT/CLI.sh" update-image
  [ "$status" -ne 0 ]
  grep -qx 'IMAGE=swarupsengupta2007/psiphon:latest@sha256:cccc' "$ROOT/etc/default/vps-psiphon"
  awk '/RepoDigests.*id-old/ {known=1} /^docker pull / && known {ok=1} END{exit !ok}' "$CALLS"
  [ "$(grep -c '^systemctl restart ' "$CALLS")" = 2 ]
  refute_grep -q '^docker image rm' "$CALLS"
}

@test "a floating image without a recoverable digest is not pulled over the live tag" {
  image_stubs
  sed -i.bak 's/:latest@sha256:aaaa/:latest/' "$ROOT/etc/default/vps-psiphon"
  run env NO_DIGEST=1 bash "$ROOT/CLI.sh" update-image
  [ "$status" -ne 0 ]
  refute_grep -q '^docker pull ' "$CALLS"
  refute_grep -q '^systemctl restart ' "$CALLS"
}

@test "verify rejects a missing, wrongly bound or unrelated HTTP listener when HTTP is enabled" {
  printf 'MODE=socks\nPUBLISH_HTTP=1\nHTTP_PORT=8080\n' >> "$ROOT/etc/default/vps-psiphon"
  cat > "$ROOT/bin/ss" <<'STUB'
#!/bin/sh
echo 'LISTEN 0 128 127.0.0.1:1080 0.0.0.0:* pid=789'
[ -z "$HTTP_LINE" ] || echo "LISTEN 0 128 $HTTP_LINE"
STUB
  chmod +x "$ROOT/bin/ss"
  for listener in '' '127.0.0.2:8080 0.0.0.0:* pid=789' '127.0.0.1:8080 0.0.0.0:* pid=78'; do
    run env HTTP_LINE="$listener" bash "$ROOT/CLI.sh" verify
    [ "$status" -ne 0 ]
    [[ "$output" == *'MISSING'* ]]
  done
  run env HTTP_LINE='127.0.0.1:8080 0.0.0.0:* pid=789' bash "$ROOT/CLI.sh" verify
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "speed sums four transfers from this invocation without a shared output file" {
  cat > "$ROOT/bin/date" <<'STUB'
#!/bin/sh
if [ -e "$ROOT/began" ]; then echo 102; else touch "$ROOT/began"; echo 100; fi
STUB
  cat > "$ROOT/bin/curl" <<'STUB'
#!/bin/sh
case "$*" in *size_download*) echo 50000000 ;; *) echo 1000000 ;; esac
STUB
  chmod +x "$ROOT/bin/date"
  run env LC_ALL=C bash "$ROOT/CLI.sh" speed
  [ "$status" -eq 0 ]
  [[ "$output" == *'8.0 Mbit/s'* && "$output" == *'800.0 Mbit/s aggregate'* ]]
}

@test "image update rejects unexpected or missing listeners despite a healthy HTTP response" {
  image_stubs
  for issue in exposed missing inspect; do
    : > "$CALLS"
    if [ "$issue" = missing ]; then echo MODE=socks >> "$ROOT/etc/default/vps-psiphon"; fi
    run env NEW_LISTENER="$issue" bash "$ROOT/CLI.sh" update-image
    [ "$status" -ne 0 ] || { echo "accepted $issue"; return 1; }
    grep -q '^IMAGE=.*@sha256:aaaa$' "$ROOT/etc/default/vps-psiphon"
    [ "$(grep -c '^systemctl restart ' "$CALLS")" = 2 ]
    refute_grep -q '^docker image rm' "$CALLS"
  done
}

@test "status skips and labels every probe past the shared target deadline" {
  printf "PROBE_URLS='https://one.example.org/ https://two.example.org/'\n" >> "$ROOT/etc/default/vps-psiphon"
  sed -i.bak 's/SECONDS + 40/SECONDS + 0/g' "$ROOT/CLI.sh"
  run bash "$ROOT/CLI.sh" status
  [ "$status" -eq 0 ]
  [[ "$output" == *'one.example.org/ -> skipped'* && "$output" == *'two.example.org/ -> skipped'* ]]
  refute_grep -Eq '(one|two).example.org' "$ROOT/argv.log"
}

@test "image update explicitly selects SOCKS even when NO_PROXY covers all destinations" {
  image_stubs
  echo MODE=socks >> "$ROOT/etc/default/vps-psiphon"
  printf '#!/bin/sh\necho "LISTEN 0 128 127.0.0.1:1080 0.0.0.0:* pid=789"\n' > "$ROOT/bin/ss"
  run env NO_PROXY='*' no_proxy='*' bash "$ROOT/CLI.sh" update-image
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q -- '--noproxy  --socks5-hostname 127.0.0.1:1080.*generate_204' "$ROOT/argv.log"
}

@test "image check cannot pull over a floating tag used on the next restart" {
  image_stubs
  sed -i.bak 's/:latest@sha256:aaaa/:latest/' "$ROOT/etc/default/vps-psiphon"
  cp "$ROOT/etc/default/vps-psiphon" "$ROOT/before"
  run bash "$ROOT/CLI.sh" update-image --check
  [ "$status" -ne 0 ]; [[ "$output" == *'digest'* ]]
  refute_grep -q '^docker pull ' "$CALLS"
  cmp "$ROOT/before" "$ROOT/etc/default/vps-psiphon"
}

@test "country selectors match only their own outbound across instances 1, 2 and 20" {
  # Like Xray's outbound manager, select by prefix, not by exact equality.
  for n in 1 2 20; do
    prefix=vps-psiphon; [ "$n" = 1 ] || prefix="vps-psiphon-$n"
    if [ "$n" != 1 ]; then
      sed "s/vps-psiphon/$prefix/g; s/^INSTANCE=1/INSTANCE=$n/; s/^TUN_TAG=.*/TUN_TAG=psiphon-tun-$n/; s/10\.9\.1\.2/10.9.$n.2/g" \
        "$ROOT/etc/default/vps-psiphon" > "$ROOT/etc/default/$prefix"
    fi
    heredoc CLI "$prefix" | sed "s#/etc/default/#$ROOT/etc/default/#g; s#/opt/#$ROOT/opt/#g" > "$ROOT/route-$n"
    bash "$ROOT/route-$n" routing --country-exit --failover 6 > "$ROOT/profile-$n.json"
  done
  jq -se '
    ([.[].outbounds[].tag] + ["psiphon-tun", "psiphon-tun-2", "psiphon-tun-20"] | unique) as $tags |
    all(.[]; .outbounds[0].tag as $main | .outbounds[1].tag as $backup |
      .routing.balancers[0] as $b | $b.selector[0] as $prefix |
      $b.fallbackTag == $backup and $b.selector == [$main] and
      ([$tags[] | select(startswith($prefix))] == [$main]) and
      (.burstObservatory.subjectSelector as $s | ([$s[] as $p | $tags[] | select(startswith($p))] == [$main, $backup])))' \
    "$ROOT"/profile-*.json >/dev/null
}

@test "verify rejects HTTP errors, partial transfers and invalid addresses in both modes" {
  printf '#!/bin/sh\nexit 0\n' > "$ROOT/bin/ip"
  printf '#!/bin/sh\necho "LISTEN 0 128 127.0.0.1:1080 0.0.0.0:* pid=789"\n' > "$ROOT/bin/ss"
  chmod +x "$ROOT/bin/ip" "$ROOT/bin/ss"
  for mode in socks packet; do
    echo "MODE=$mode" >> "$ROOT/etc/default/vps-psiphon"
    for issue in IPIFY_CODE=503 IPIFY_CODE=302 IPIFY_RC=18 FAKE_IP=error FAKE_IP=203.0.113.999 FAKE_IP=1.2.3; do
      run env "$issue" bash "$ROOT/CLI.sh" verify
      [ "$status" -ne 0 ] || { echo "$mode accepted $issue"; return 1; }
      [[ "$output" != *'works, exit'* ]]
    done
    run bash "$ROOT/CLI.sh" verify
    [ "$status" -eq 0 ]; [[ "$output" == *'works, exit 203.0.113.9'* ]]
  done
}

# Simulate ENOSPC only after the new pin was installed. Restoring a prepared
# env must not need a second temporary file or a second sed write.
fail_after_switch() {
  image_stubs
  export REAL_MKTEMP="$(command -v mktemp)" REAL_MV="$(command -v mv)" FAKE_204='503 0.1'
  cat > "$ROOT/bin/mktemp" <<'STUB'
#!/bin/sh
if grep -q '^IMAGE=.*@sha256:bbbb$' "$ROOT/etc/default/vps-psiphon"; then exit 1; fi
exec "$REAL_MKTEMP" "$@"
STUB
  cat > "$ROOT/bin/mv" <<'STUB'
#!/bin/sh
if [ "${DENY_RESTORE:-}" = 1 ] && grep -q '^IMAGE=.*@sha256:bbbb$' "$ROOT/etc/default/vps-psiphon"; then exit 1; fi
exec "$REAL_MV" "$@"
STUB
  chmod +x "$ROOT/bin/mktemp" "$ROOT/bin/mv"
  cp "$ROOT/etc/default/vps-psiphon" "$ROOT/before"
}

@test "image rollback needs no free space for a second pin after failed HTTP checks" {
  fail_after_switch
  run bash "$ROOT/CLI.sh" update-image
  [ "$status" -ne 0 ]; grep -q generate_204 "$ROOT/argv.log"
  cmp "$ROOT/before" "$ROOT/etc/default/vps-psiphon"
  [ "$(grep -c '^systemctl restart ' "$CALLS")" = 2 ]
  refute_grep -q '^docker image rm' "$CALLS"
}

@test "image rollback rename failure stops the unverified client and leaves a recovery copy" {
  fail_after_switch
  run env DENY_RESTORE=1 bash "$ROOT/CLI.sh" update-image
  [ "$status" -ne 0 ]; [[ "$output" == *'rollback incomplete'* ]]
  grep -Fxq 'systemctl disable --now vps-psiphon-watchdog.timer' "$CALLS"
  grep -Fxq 'systemctl disable --now vps-psiphon.service' "$CALLS"
  cmp "$ROOT/before" "$ROOT/etc/default/vps-psiphon.rollback"
  [ "$(grep -c '^systemctl restart ' "$CALLS")" = 1 ]
  refute_grep -q '^docker image rm' "$CALLS"
}
