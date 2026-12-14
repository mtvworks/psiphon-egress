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
echo "203.0.113.9"
STUB
  chmod +x "$ROOT/bin/ss" "$ROOT/bin/ip" "$ROOT/bin/curl"
  run bash "$ROOT/CLI.sh" verify
  [ "$status" -ne 0 ]
  [[ "$output" == *"WILDCARD BIND"* ]] || fail "a wildcard listener was not called out: $output"
  [[ "$output" == *"OPEN SOCKS5 PROXY"* ]] || fail "no open-proxy warning"
}

@test "verify accepts a loopback listener and a working SOCKS" {
  cat > "$ROOT/bin/ss" <<'STUB'
#!/usr/bin/env bash
echo "LISTEN 0 128 127.0.0.1:1080 0.0.0.0:*"
STUB
  cat > "$ROOT/bin/ip" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
  cat > "$ROOT/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "203.0.113.9"
STUB
  chmod +x "$ROOT/bin/ss" "$ROOT/bin/ip" "$ROOT/bin/curl"
  run bash "$ROOT/CLI.sh" verify
  [ "$status" -eq 0 ]
  [[ "$output" == *"loopback"* ]] || fail "loopback not recognised"
  [[ "$output" == *"socks     : works"* ]] || fail "the SOCKS handshake was not reported"
  [[ "$output" == *"packet    :"* ]] || fail "no packet-path line"
}

@test "routing --country-exit prints single-tunnel JSON" {
  run bash "$ROOT/CLI.sh" routing --country-exit --inbound VLESS-XHTTP-PS-DE
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.outbounds[0].tag == "psiphon-tun"' >/dev/null
  echo "$output" | jq -e '.routing.rules[0].inboundTag[0] == "VLESS-XHTTP-PS-DE"' >/dev/null
  echo "$output" | jq -e '.routing.rules[0].outboundTag == "psiphon-tun"' >/dev/null
}

@test "routing --country-exit --failover prints burstObservatory and sticky balancer JSON" {
  run bash "$ROOT/CLI.sh" routing --country-exit --failover 6 --inbound VLESS-XHTTP-PS-US
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.outbounds | length == 2' >/dev/null
  echo "$output" | jq -e '.outbounds[1].tag == "psiphon-tun-6" and .outbounds[1].sendThrough == "10.9.6.2"' >/dev/null
  echo "$output" | jq -e '.burstObservatory.subjectSelector == ["psiphon-tun", "psiphon-tun-6"]' >/dev/null
  echo "$output" | jq -e '.routing.balancers[0].tag == "BAL_PS_DE" and .routing.balancers[0].fallbackTag == "psiphon-tun-6"' >/dev/null
  echo "$output" | jq -e '.routing.rules[0].balancerTag == "BAL_PS_DE"' >/dev/null
}

@test "routing --country-exit --failover rejects invalid or self instance" {
  run bash "$ROOT/CLI.sh" routing --country-exit --failover 1
  [ "$status" -ne 0 ]
  run bash "$ROOT/CLI.sh" routing --country-exit --failover 0
  [ "$status" -ne 0 ]
}
