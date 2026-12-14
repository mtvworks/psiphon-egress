#!/usr/bin/env bats
# What can be checked without root, docker or systemd: the option surface, the refusals,
# and the scripts the installer writes. Behaviour that needs a running tunnel is covered
# on a stand, not here.

load helpers

# ------------------------------------------------------------------- usage --

@test "help offers both impersonate switches" {
  run bash "$INSTALLER" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *--impersonate-gemini* ]]
  [[ "$output" == *--impersonate-youtube* ]]
}

@test "help offers the packet path, the ceilings, alerts and probes" {
  run bash "$INSTALLER" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *--instance* ]]
  [[ "$output" == *--memory* ]]
  [[ "$output" == *--pids-limit* ]]
  [[ "$output" == *--tg-token* ]]
  [[ "$output" == *--tg-lang* ]]
  [[ "$output" == *--tg-alerts* ]]
  [[ "$output" == *--min-throughput* ]]
  [[ "$output" == *--probe-urls* ]]
  [[ "$output" == *--metrics-dir* ]]
  [[ "$output" == *--bind-loopback* ]]
}

# ---------------------------------------------------------------- refusals --

@test "the split --impersonate is refused with a pointer to the new switches" {
  run bash "$INSTALLER" --impersonate
  [ "$status" -ne 0 ]
  [[ "$output" == *"split in 1.5"* ]]
  [[ "$output" == *--impersonate-gemini* ]]
}

@test "an unknown option is refused" {
  run bash "$INSTALLER" --no-such-flag
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown option"* ]]
}

@test "--tg-lang takes en or ru" {
  run bash "$INSTALLER" --tg-lang de
  [ "$status" -ne 0 ]
  [[ "$output" == *"--tg-lang"* ]]
}

@test "--tg-alerts takes all or failures" {
  run bash "$INSTALLER" --tg-alerts quiet
  [ "$status" -ne 0 ]
  [[ "$output" == *"--tg-alerts"* ]]
}

@test "--min-throughput takes a non-negative integer" {
  run bash "$INSTALLER" --min-throughput fast
  [ "$status" -ne 0 ]
  [[ "$output" == *"--min-throughput"* ]]
}

@test "a token without a chat is refused, and the other way round" {
  run bash "$INSTALLER" --tg-token 123:abc
  [ "$status" -ne 0 ]
  [[ "$output" == *"--tg-chat"* ]]
  run bash "$INSTALLER" --tg-chat 42
  [ "$status" -ne 0 ]
  [[ "$output" == *"--tg-token"* ]]
}

@test "a token that is not digits:letters is refused" {
  run bash "$INSTALLER" --tg-token not-a-token --tg-chat 42
  [ "$status" -ne 0 ]
  [[ "$output" == *"--tg-token"* ]]
}

@test "--probe-urls takes plain https URLs" {
  run bash "$INSTALLER" --probe-urls 'ftp://example.com/x'
  [ "$status" -ne 0 ]
  [[ "$output" == *"--probe-urls"* ]]
}

@test "--memory takes a size and --pids-limit a number" {
  run bash "$INSTALLER" --memory lots
  [ "$status" -ne 0 ]
  [[ "$output" == *"--memory"* ]]
  run bash "$INSTALLER" --pids-limit many
  [ "$status" -ne 0 ]
  [[ "$output" == *"--pids-limit"* ]]
}

@test "--metrics-dir takes an absolute path" {
  run bash "$INSTALLER" --metrics-dir relative/dir
  [ "$status" -ne 0 ]
  [[ "$output" == *"--metrics-dir"* ]]
}

@test "--instance takes a number from 1 to 99" {
  run bash "$INSTALLER" --instance 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"--instance"* ]]
  run bash "$INSTALLER" --instance 100
  [ "$status" -ne 0 ]
  [[ "$output" == *"--instance"* ]]
}

@test "--image takes a plain reference" {
  run bash "$INSTALLER" --image 'not a reference!'
  [ "$status" -ne 0 ]
  [[ "$output" == *"--image"* ]]
}

# --------------------------------------------------------------- generated --

@test "every generated script parses as bash" {
  for t in RUN ADV GEM YTC WD CLI; do
    heredoc "$t" > "$BATS_TEST_TMPDIR/$t.sh"
    bash -n "$BATS_TEST_TMPDIR/$t.sh" || fail "$t does not parse"
  done
}

@test "every generated script carries the instance prefix and no placeholder" {
  for t in RUN ADV GEM YTC WD CLI; do
    run heredoc "$t" vps-psiphon-2
    [ "$status" -eq 0 ]
    [[ "$output" != *"@P@"* ]] || fail "$t still carries @P@"
    [[ "$output" == *"vps-psiphon-2"* ]] || fail "$t does not carry the prefix"
  done
}

@test "the watchdog writes metrics under a name Prometheus accepts" {
  run heredoc WD
  # A metric name takes letters, digits and underscores: the instance prefix is
  # sanitised before it is used.
  [[ "$output" == *'MP="$(printf'* ]] || fail "no MP definition"
  [[ "$output" == *"| tr '-' '_'"* ]] || fail "no sanitising"
  [[ "$output" == *'# HELP ${MP}_up 1 if the SOCKS5 liveness'* ]] || fail "no _up metric"
  [[ "$output" == *'${MP}_country_info{gl='* ]] || fail "no country_info metric"
}

@test "the watchdog reads the packet-path address for the Gemini check" {
  run heredoc GEM
  [[ "$output" == *'--interface "${TUN_ADDR'* ]]
}

# --------------------------------------------------------------------- CLI --

@test "the CLI prints both outbounds with the tags it was given" {
  heredoc CLI > "$BATS_TEST_TMPDIR/cli.sh"
  run env BIND=172.17.0.1 SOCKS_PORT=1080 bash "$BATS_TEST_TMPDIR/cli.sh" routing
  [ "$status" -eq 0 ]
  [[ "$output" == *'"tag": "psiphon-out"'* ]] || fail "no SOCKS outbound"
  [[ "$output" == *'"tag": "psiphon-tun"'* ]] || fail "no packet-path outbound"
  [[ "$output" == *'"port": 1080'* ]] || fail "the SOCKS port is missing"
}

@test "the CLI usage names every command it implements" {
  heredoc CLI > "$BATS_TEST_TMPDIR/cli.sh"
  run bash "$BATS_TEST_TMPDIR/cli.sh" bogus
  for c in status verify routing rotate region pool update-image gemini notify-test speed logs watchdog uninstall; do
    [[ "$output" == *"$c"* ]] || fail "$c missing from usage"
  done
}

# ------------------------------------------------------------------- image --

@test "img_* split repo, tag and digest, and keep a registry port out of the tag" {
  eval "$(image_helpers)"
  [ "$(img_repo 'swarupsengupta2007/psiphon:latest@sha256:abc')" = 'swarupsengupta2007/psiphon' ]
  [ "$(img_tag 'swarupsengupta2007/psiphon:latest@sha256:abc')" = 'latest' ]
  [ "$(img_digest 'swarupsengupta2007/psiphon:latest@sha256:abc')" = 'sha256:abc' ]
  [ "$(img_canon 'swarupsengupta2007/psiphon:latest@sha256:abc')" = 'swarupsengupta2007/psiphon@sha256:abc' ]
  [ "$(img_tag 'registry:5000/psiphon')" = 'latest' ]
  [ "$(img_repo 'registry:5000/psiphon:v2')" = 'registry:5000/psiphon' ]
  [ "$(img_tag 'registry:5000/psiphon:v2')" = 'v2' ]
  run img_tagged 'swarupsengupta2007/psiphon@sha256:abc'
  [ "$status" -ne 0 ]
}

# ------------------------------------------------------------------ alerts --

@test "the Russian renderer names each reason the watchdog can produce" {
  eval "$(heredoc_fn WD tg_reason_ru)"
  run tg_reason_ru 'socks-dead'
  [[ "$output" == *"SOCKS"* ]]
  run tg_reason_ru 'denied-country (Google sees RU — sanctioned or Google-blocked)'
  [[ "$output" == *"RU"* ]]
  run tg_reason_ru 'gemini-refused (error 1060 — one refusal is decisive)'
  [[ "$output" == *"1060"* ]]
  run tg_reason_ru 'youtube-captcha (a browser opening a YouTube video is sent to /sorry)'
  [[ "$output" == *"YouTube"* ]]
  run tg_reason_ru 'slow-tunnel (100 KB/s < 800 KB/s floor)'
  [[ "$output" == *"100"* ]]
}

@test "the Russian renderer walks a compound reason" {
  eval "$(heredoc_fn WD tg_reason_ru)"
  run tg_reason_ru 'denied-country (Google sees RU — x); also gemini-refused (error 1060 — y)'
  [[ "$output" == *"RU"* ]]
  [[ "$output" == *"1060"* ]]
  [[ "$output" == *"также"* ]]
}

@test "an alert carries the token through stdin, never argv" {
  eval "$(heredoc_fn WD notify)"
  run declare -f notify
  [[ "$output" == *"-K -"* ]]
  [[ "$output" != *'curl -s'*'$TG_TOKEN'* ]]
}

# --------------------------------------------------------------- env file --

@test "the env file carries the ceilings, alerts, probes, metrics and packet path" {
  run env_block
  [[ "$output" == *MEM_LIMIT=* ]]
  [[ "$output" == *PIDS_LIMIT=* ]]
  [[ "$output" == *LOG_MAX_SIZE=* ]]
  [[ "$output" == *TG_TOKEN=* ]]
  [[ "$output" == *TG_LANG=* ]]
  [[ "$output" == *PROBE_URLS=* ]]
  [[ "$output" == *METRICS_DIR=* ]]
  [[ "$output" == *TUN_DEV=* ]]
  [[ "$output" == *TUN_ADDR=* ]]
  [[ "$output" == *GEMINI_STALE_CHECKS=* ]]
}

@test "a backslash-escaped probe list is normalised, not refused" {
  eval "$(installer_fn normalise_probes)"
  PROBE_URLS='https://gemini.google.com/app\ https://notebook.google.com/'
  normalise_probes
  [ "$PROBE_URLS" = 'https://gemini.google.com/app https://notebook.google.com/' ] \
    || fail "got: $PROBE_URLS"
}

@test "an env written before 1.5 is migrated to the Gemini switch" {
  run grep -F "sed -n 's/^IMPERSONATE=//p'" "$INSTALLER"
  [ "$status" -eq 0 ]
}

@test "a reinstall keeps the image, the ceilings and the alerts" {
  for key in IMAGE MEM_LIMIT PIDS_LIMIT LOG_MAX_SIZE LOG_MAX_FILE TG_TOKEN TG_CHAT \
             TG_THREAD TG_LANG PROBE_URLS METRICS_DIR; do
    run grep -F "sed -n 's/^$key=//p'" "$INSTALLER"
    [ "$status" -eq 0 ] || fail "$key is not restored on reinstall"
  done
}
