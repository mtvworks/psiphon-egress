#!/usr/bin/env bash
# Sets up a dedicated Psiphon country-exit tunnel (and optional active-passive standby)
# using psiphon_install.sh, verifies distinct exit IPs, and prints an Xray routing snippet.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INSTALLER="$SCRIPT_DIR/psiphon_install.sh"

REGION=""
PRIMARY=""
STANDBY=""
INBOUND=""
MEM_LIMIT="256m"
BULK_TEST_MB="2"
MIN_THROUGHPUT=""
PROBE_URLS="https://gemini.google.com/app"
TG_ALERTS="failures"
TG_TOKEN="${VPSPSI_TG_TOKEN:-}"
TG_CHAT=""
TG_THREAD=""
TG_LANG=""
IMPERSONATE=1
DRY_RUN=0

usage() {
  cat <<U
country_exit.sh [options]
  --region CC          required: 2-letter ISO egress country code (e.g. US, GB, JP, SG)
  --primary N          required: primary instance number (1-99)
  --standby N          optional: standby instance number (1-99, != primary) for 1+1 failover
  --inbound TAG        inboundTag for Xray routing JSON (default: VLESS-XHTTP-PS-<CC>)
  --memory SIZE        container memory ceiling, default 256m
  --bulk-test-mb N     watchdog throughput download size in MB, default 2
  --min-throughput N   watchdog floor in KB/s (default: 500 for distant regions, 800 otherwise)
  --probe-urls 'URL…'  watchdog probe URLs, default 'https://gemini.google.com/app' ('' disables)
  --tg-alerts MODE     all or failures (default: failures)
  --tg-token TOKEN     optional Telegram bot token (or set VPSPSI_TG_TOKEN)
  --tg-chat ID         optional Telegram chat id
  --tg-thread ID       optional Telegram forum topic id
  --tg-lang en|ru      optional Telegram alert language
  --no-impersonate     skip --impersonate-youtube and --impersonate-gemini
  --dry-run            print the install commands and exit without making changes
  -h, --help           show this help
U
}

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --region)         REGION="$(printf '%s' "${2:-}" | tr '[:lower:]' '[:upper:]')"; shift 2 ;;
    --primary)        PRIMARY="${2:-}"; shift 2 ;;
    --standby)        STANDBY="${2:-}"; shift 2 ;;
    --inbound)        INBOUND="${2:-}"; shift 2 ;;
    --memory)         MEM_LIMIT="${2:-}"; shift 2 ;;
    --bulk-test-mb)   BULK_TEST_MB="${2:-}"; shift 2 ;;
    --min-throughput) MIN_THROUGHPUT="${2:-}"; shift 2 ;;
    --probe-urls)     PROBE_URLS="${2:-}"; shift 2 ;;
    --tg-alerts)      TG_ALERTS="${2:-}"; shift 2 ;;
    --tg-token)       TG_TOKEN="${2:-}"; shift 2 ;;
    --tg-chat)        TG_CHAT="${2:-}"; shift 2 ;;
    --tg-thread)      TG_THREAD="${2:-}"; shift 2 ;;
    --tg-lang)        TG_LANG="${2:-}"; shift 2 ;;
    --no-impersonate) IMPERSONATE=0; shift ;;
    --dry-run)        DRY_RUN=1; shift ;;
    -h|--help)        usage; exit 0 ;;
    *)                die "unknown option: $1" ;;
  esac
done

printf '%s\n' "$REGION" | grep -qxE '[A-Z]{2}' || die "--region must be a 2-letter ISO code (e.g. US)"
case "$PRIMARY" in
  [1-9]|[1-9][0-9]) ;;
  *) die "--primary takes an instance number 1-99" ;;
esac
if [ -n "$STANDBY" ]; then
  case "$STANDBY" in
    [1-9]|[1-9][0-9]) ;;
    *) die "--standby takes an instance number 1-99" ;;
  esac
  [ "$STANDBY" != "$PRIMARY" ] || die "--standby ($STANDBY) must differ from --primary ($PRIMARY)"
fi
if [ -n "$INBOUND" ]; then
  printf '%s\n' "$INBOUND" | grep -qxE '[A-Za-z0-9._-]+' || die "--inbound must match [A-Za-z0-9._-]+"
fi
case "$BULK_TEST_MB" in ''|*[!0-9]*) die "--bulk-test-mb takes a non-negative integer" ;; esac
case "$TG_ALERTS" in all|failures) ;; *) die "--tg-alerts must be all or failures" ;; esac

if [ -z "$MIN_THROUGHPUT" ]; then
  case " $REGION " in
    *" JP "*|*" SG "*|*" IN "*|*" ID "*|*" AU "*|*" NZ "*|*" KR "*|*" TW "*|*" HK "*|*" BR "*|*" AR "*|*" CL "*|*" CO "*|*" ZA "*)
      MIN_THROUGHPUT=500 ;;
    *)
      MIN_THROUGHPUT=800 ;;
  esac
else
  case "$MIN_THROUGHPUT" in ''|*[!0-9]*) die "--min-throughput takes a non-negative integer" ;; esac
fi

[ -r "$INSTALLER" ] || die "installer not found at $INSTALLER"

cli_for() {
  if [ "$1" = 1 ]; then echo "vps-psiphon"; else echo "vps-psiphon-$1"; fi
}

build_args() {
  local inst="$1"
  CMD_ARGS=(
    --instance "$inst"
    --region "$REGION"
    --no-http
    --bind-loopback
    --memory "$MEM_LIMIT"
    --bulk-test-mb "$BULK_TEST_MB"
    --min-throughput "$MIN_THROUGHPUT"
    --probe-urls "$PROBE_URLS"
    --tg-alerts "$TG_ALERTS"
  )
  if [ "$IMPERSONATE" = 1 ]; then
    CMD_ARGS+=(--impersonate-youtube --impersonate-gemini)
  else
    CMD_ARGS+=(--no-impersonate-youtube --no-impersonate-gemini)
  fi
  [ -n "$TG_CHAT" ]   && CMD_ARGS+=(--tg-chat "$TG_CHAT")
  [ -n "$TG_THREAD" ] && CMD_ARGS+=(--tg-thread "$TG_THREAD")
  [ -n "$TG_LANG" ]   && CMD_ARGS+=(--tg-lang "$TG_LANG")
  return 0
}

run_install() {
  local inst="$1"
  build_args "$inst"
  if [ "$DRY_RUN" = 1 ]; then
    printf 'bash %q' "$INSTALLER"
    printf ' %q' "${CMD_ARGS[@]}"
    printf '\n'
    return 0
  fi
  if [ -n "$TG_TOKEN" ]; then
    VPSPSI_TG_TOKEN="$TG_TOKEN" bash "$INSTALLER" "${CMD_ARGS[@]}"
  else
    bash "$INSTALLER" "${CMD_ARGS[@]}"
  fi
}

run_install "$PRIMARY"
[ -n "$STANDBY" ] && run_install "$STANDBY"

if [ "$DRY_RUN" = 1 ]; then
  exit 0
fi

if [ -n "$STANDBY" ]; then
  p_ip="$(curl -sS --max-time 15 --interface "10.9.$PRIMARY.2" https://api.ipify.org 2>/dev/null || true)"
  s_ip="$(curl -sS --max-time 15 --interface "10.9.$STANDBY.2" https://api.ipify.org 2>/dev/null || true)"
  s_cli="$(cli_for "$STANDBY")"
  for attempt in 1 2; do
    if [ -n "$p_ip" ] && [ "$p_ip" = "$s_ip" ]; then
      printf '==> primary (%s) and standby (%s) share exit %s — rotating standby (attempt %s)\n' \
        "$PRIMARY" "$STANDBY" "$p_ip" "$attempt"
      "$s_cli" rotate >/dev/null
      s_ip="$(curl -sS --max-time 15 --interface "10.9.$STANDBY.2" https://api.ipify.org 2>/dev/null || true)"
    fi
  done
fi

p_cli="$(cli_for "$PRIMARY")"
r_args=(routing --country-exit)
[ -n "$STANDBY" ] && r_args+=(--failover "$STANDBY")
[ -n "$INBOUND" ] && r_args+=(--inbound "$INBOUND")
"$p_cli" "${r_args[@]}"
