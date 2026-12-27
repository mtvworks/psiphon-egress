#!/usr/bin/env bash
# psiphon-egress — based on Chara-Freedom/vps-psiphon v2.5 (f39bee8).
# Install a reviewed local copy: bash psiphon_install.sh --packet
# Migrate a 1.x instance: bash psiphon_install.sh --update --instance N --packet
# (or --socks). A run without --update installs afresh, not over stored settings.
# psiphon-egress: local-update-v1
#
# The tunnel runs as a container on the host's network, and an instance gives xray one
# path into it. By default that is the packet path: a tun device xray sends into by
# binding a connection to the device's address. With --socks it is a SOCKS5 on a
# host-private address instead. Psiphon's servers close a SOCKS connection after 30 s
# without a byte, and a model working on a hard task can stay silent longer; the packet
# path has no such cut. The SOCKS5 in turn can run over several tunnels at once and needs
# neither a tun device nor xray on the host's network. systemd owns the lifecycle, and a watchdog rotates the tunnel
# when the exit stops being usable.
#
# Installs, for the first instance (--instance N adds -N to every name below: each
# instance is a separate tunnel with its own files, units and CLI):
#   /etc/default/vps-psiphon                    parameters
#   /usr/local/sbin/vps-psiphon-run             container launcher (systemd ExecStart);
#                                               without --socks brings up the tun device
#                                               vps-psiphon, 10.9.N.2 and fd00:10:9:N::2,
#                                               and its rules
#   /usr/local/sbin/vps-psiphon-watchdog        liveness + burned-exit detector
#   /usr/local/sbin/vps-psiphon-gemini-check    asks Gemini itself whether it serves the exit
#   /usr/local/sbin/vps-psiphon-youtube-check   with --impersonate-youtube: asks YouTube
#                                               whether a browser is sent to its captcha
#   /usr/local/sbin/vps-psiphon-advance-region  walks REGION_POOL on each rotation
#   /usr/local/sbin/vps-psiphon                 management CLI
#   /etc/systemd/system/vps-psiphon.service, vps-psiphon-watchdog.{service,timer}
#   /opt/vps-psiphon/config                     psiphon's own config and server list
#   /opt/vps-psiphon/curl-impersonate           with --impersonate-youtube or
#                                               --impersonate-gemini: a browser build of curl
#   /var/log/vps-psiphon-watchdog.log           watchdog journal
#   /var/lib/vps-psiphon-watchdog.state         watchdog counters
#   /var/lib/vps-psiphon-watchdog.seen          the last tunnel the watchdog logged
#
# `vps-psiphon uninstall` removes all of those, the tun device and its rules, the
# container, the image and itself.
set -euo pipefail
# Do not create group-writable units or helpers under a permissive caller.
umask go-w

VERSION=2.5
# Digest-pinned by default. Upstream ships :latest, which re-resolves on every pull: the
# code running on the node can change without a single local edit, and nothing announces
# it. A digest is reproducible — `--image ref:tag` still accepts a moving tag, with a
# warning.
IMAGE_DEFAULT_DIGEST="sha256:26bb31230f2c99defcb4f1e3d912037aeba0971333a17eb55b37f3e5bf7f69c0"
IMAGE_DEFAULT="swarupsengupta2007/psiphon:latest@$IMAGE_DEFAULT_DIGEST"
IMAGE="$IMAGE_DEFAULT"

# Container ceilings. A tunnel that leaks must not take the node down with it: on a 1 GB
# VPS the OOM killer picks the largest process, and that is xray, not psiphon. Steady
# state measured across three nodes is 8-22 MiB, so 512m is ~25x headroom and still a
# ceiling. json-file logging is unbounded by default and psiphon is chatty on every dial.
MEM_LIMIT="512m"
PIDS_LIMIT="256"
LOG_MAX_SIZE="10m"
LOG_MAX_FILE="3"

# An explicit empty probe/metrics setting disables it; a missing one gets a default.
TG_TOKEN="${VPSPSI_TG_TOKEN:-}"; TG_CHAT=""; TG_THREAD=""
TG_LANG=en; TG_ALERTS=all; GEMINI_STALE_CHECKS=18
PROBE_URLS=""; PROBE_URLS_SET=0
METRICS_DIR=""; METRICS_DIR_SET=0
METRICS_DIR_DEFAULT=/var/lib/node_exporter/textfile_collector
INSTANCE=1
# The one path of this instance, packet or socks. Empty until it is settled below: from
# a flag, from the last install, or packet for a new one.
MODE=""
# Chosen after preflight: the default address exists only once docker is running.
BIND=""

EGRESS_REGION=""
REGION_POOL=""
DEVICE_REGION=""
WATCHDOG=1
PUBLISH_HTTP=1
# Where Google withholds service, plus CN, which blocks Google itself. Checked first
# and in every mode; a false positive costs one rotation.
DENY_REGIONS_DEFAULT="RU BY IR SY CU KP CN VE"
DENY_REGIONS=""; DENY_REGIONS_SET=0; DENY_STORED=0
BULK_TEST_MB=""; BULK_TEST_SET=0
TUNNEL_POOL=""
IMPERSONATE_YOUTUBE=0
IMPERSONATE_GEMINI=0; IMPERSONATE_GEMINI_SET=0
SEEK_GL_RU=0; SEEK_GL_RU_SET=0
# Slow checks in a row that rotate a tunnel; --turbo makes it 1.
FAIL_THRESHOLD=2
WATCHDOG_SET=0
MIN_THROUGHPUT=""
UPDATE=0

# Ports asked for explicitly are honoured or refused, never silently moved.
SOCKS_PORT=""; SOCKS_PORT_SET=0
HTTP_PORT=""; HTTP_PORT_SET=0
PUBLISH_HTTP_SET=0

usage() {
  cat <<U
psiphon_install.sh $VERSION [options]
A run installs afresh, with these flags and the defaults; it keeps nothing from an
earlier install. To keep settings: bash psiphon_install.sh --update [--instance N].
  --packet             xray reaches the tunnel by the packet path: a tun device it
                       binds its connections to. The default. A connection may stay
                       silent as long as a model thinks. Always one tunnel. Needs
                       xray on the host's network and Linux 5.7+.
  --socks              xray reaches the tunnel through a SOCKS5 instead. Can run over
                       several tunnels (--tunnel-pool) and needs neither of those
                       two. Psiphon's servers close a connection silent for 30 s,
                       which breaks off a long answer of a model.
  --region CC[,CC…]    egress country (ISO 3166-1 alpha-2). Empty = auto, the
                       fastest server in any country. Several, comma-separated,
                       form a POOL: every rotation advances to the next country,
                       widening the server choice while keeping the exit inside a
                       set you chose — unlike auto, which may land on another
                       continent. Available at the time of writing: AT AU BE BR
                       CA CH CZ DE DK ES FR GB ID IE IN IT JP NL NO PL RS SE SG US
  --device-region CC   region the client reports. Cosmetic — the server decides
                       by GeoIP. Default: autodetected from this host.
  --instance N         which tunnel on this host, 1-99, default 1. Each instance is
                       a separate tunnel with its own exit, watchdog and CLI; N > 1
                       adds -N to every name (vps-psiphon-2, its units and files),
                       and its ports default to 1080+N-1 and 8080+N-1. Each has its
                       own exit: one for Gemini, another for YouTube.
  --socks-port N       with --socks: SOCKS5 port for xray, default 1080. Refused if
                       taken — xray's outbound names this port, so it is never moved.
  --http-port N        with --socks: HTTP proxy port, default 8080. Nothing here
                       consumes it, so a taken default moves to the next free port; a
                       port you name explicitly is refused instead.
  --no-http            with --socks: do not run the HTTP proxy
  --deny-regions 'CC…' countries the exit must never be in, space or comma
                       separated. Default: RU BY IR SY CU KP CN VE. Checked in
                       every mode but --seek-gl-ru, before anything else. Empty
                       disables it.
  --bulk-test-mb N     size of the watchdog's throughput download, MB, default 2:
                       about 18 GB a month through the tunnel. 0 turns the check
                       for a slow tunnel off, at no extra traffic — for a host with
                       metered or scarce traffic. Every other check stays.
  --tunnel-pool N      with --socks: tunnels this instance keeps open at once, 1-32,
                       default 1 (Psiphon's TunnelPoolSize), all in one country. New
                       connections spread over them, which divides a heavy load; one
                       user may then leave from several addresses at once. The watchdog
                       judges every tunnel; a rotation restarts them all.
  --impersonate-youtube
                       install curl-impersonate and let the watchdog open the page
                       of a current YouTube video with a browser's TLS handshake.
                       Google can send a browser on an exit to its captcha on
                       www.google.com/sorry; a redirect there rotates at once.
  --impersonate-gemini install curl-impersonate and let the Gemini check send its
                       page request and its message with a browser's TLS
                       handshake. Google can flag an exit for browsers alone and
                       send them to a captcha; a redirect of the page to it then
                       rotates at once. For a node whose Gemini leaves through
                       this tunnel while www.google.com does not — there that
                       captcha cannot be solved.
  --seek-gl-ru         look for an exit Google places in Russia ("GL":"RU") and
                       keep it: any other verdict rotates at once. For a tunnel
                       that carries YouTube alone — Gemini refuses such exits, so
                       it is not asked. Best with --impersonate-youtube, so that
                       an exit whose YouTube sends browsers to the captcha is
                       rotated too.
  --turbo              rotate a slow tunnel at its first slow check instead of the
                       second in a row, five minutes later. Every other failure
                       rotates at the first anyway. The price: about half of the
                       slow tunnels would have recovered by the second check.
  --bind ADDR          with --socks: host address the SOCKS5 and HTTP proxies
                       listen on. Default: the docker0 gateway (usually
                       172.17.0.1), which both the host and containers on the
                       default bridge reach. It must be
                       the first IPv4 address of its interface: Psiphon listens on
                       an interface's first address. Any address is accepted, a
                       public one included; its access control is then yours.
  --bind-loopback      with --socks: listen on 127.0.0.1 instead: narrower —
                       containers on the default bridge cannot reach it. Neither default is
                       reachable from outside.
  --image REF          container image; pinned by digest unless overridden
  --memory SIZE        container memory ceiling, default 512m
  --pids-limit N       container process ceiling, default 256
  --min-throughput N   minimum KB/s, default 800 (0 disables)
  --tg-token TOKEN     Telegram token; prefer VPSPSI_TG_TOKEN to keep it out of argv
  --tg-chat ID         chat ID or @channel
  --tg-thread ID       forum topic inside the chat
  --tg-lang en|ru      alert language (default en)
  --tg-alerts MODE     all (default) or failures (failed rotations and stale checks)
  --probe-urls 'URL…'  space-separated HTTPS targets: 403 or 451 rotates at once.
                       Default Gemini except with --seek-gl-ru; '' disables
  --metrics-dir DIR    node_exporter textfile collector; '' disables
  --no-watchdog        run without the watchdog: its timer is stopped and disabled,
                       on a reinstall too. The settings only the watchdog acts on
                       are refused with it: --impersonate-youtube,
                       --impersonate-gemini, --deny-regions, --bulk-test-mb,
                       --seek-gl-ru, --turbo
  --update             reinstall this instance with every setting its last install
                       stored: the flags given then, the pool's current country and
                       the values edited in /etc/default/vps-psiphon. Takes no
                       other flag but --instance —
                       and, over an install older than 2.0, --packet or --socks:
                       those had both paths, and which one to keep is your choice
U
}

SEEN_FLAGS=""
while [ $# -gt 0 ]; do
  SEEN_FLAGS="$SEEN_FLAGS $1 "
  case "$1" in
    --region)
      REGION_POOL="$(printf '%s' "${2:-}" | tr ',' ' ' | tr -s ' ' | sed 's/^ //; s/ $//')"
      EGRESS_REGION="${REGION_POOL%% *}"
      [ "$REGION_POOL" = "$EGRESS_REGION" ] && REGION_POOL=""
      shift 2 ;;
    --packet)        MODE=packet; shift ;;
    --socks)         MODE=socks;  shift ;;
    --device-region) DEVICE_REGION="${2:-}"; shift 2 ;;
    --instance)      INSTANCE="${2:-}"; shift 2 ;;
    --socks-port)    SOCKS_PORT="${2:?}"; SOCKS_PORT_SET=1; shift 2 ;;
    --http-port)     HTTP_PORT="${2:?}";  HTTP_PORT_SET=1;  shift 2 ;;
    --no-http)       PUBLISH_HTTP=0; PUBLISH_HTTP_SET=1; shift ;;
    --deny-regions)
      DENY_REGIONS="$(printf '%s' "${2:-}" | tr ',' ' ' | tr -s ' ' | sed 's/^ //; s/ $//')"
      DENY_REGIONS_SET=1; shift 2 ;;
    --bulk-test-mb)
      case "${2:-}" in ''|*[!0-9]*) echo "--bulk-test-mb takes a whole number of MB" >&2; exit 1 ;; esac
      BULK_TEST_MB="$2"; BULK_TEST_SET=1; shift 2 ;;
    --tunnel-pool)
      case "${2:-}" in [1-9]|[12][0-9]|3[0-2]) ;; *) echo "--tunnel-pool takes a number from 1 to 32" >&2; exit 1 ;; esac
      TUNNEL_POOL="$2"; shift 2 ;;
    --impersonate-youtube)    IMPERSONATE_YOUTUBE=1; shift ;;
    --impersonate-gemini)     IMPERSONATE_GEMINI=1;  IMPERSONATE_GEMINI_SET=1;  shift ;;
    --seek-gl-ru)             SEEK_GL_RU=1;          SEEK_GL_RU_SET=1;          shift ;;
    --turbo)         FAIL_THRESHOLD=1;       shift   ;;
    --http|--no-impersonate-youtube|--no-impersonate-gemini|--no-seek-gl-ru)
      echo "$1 is gone in 1.6: a run installs afresh and keeps nothing, so leave out what" >&2
      echo "you do not want. To keep the settings of the last install: bash psiphon_install.sh --update" >&2
      exit 1 ;;
    --impersonate|--no-impersonate)
      echo "$1 was split in 1.5: --impersonate-gemini does what --impersonate did," >&2
      echo "--impersonate-youtube watches YouTube's captcha; omit a switch to turn it off" >&2
      exit 1 ;;
    --bind)          BIND="${2:?}";          shift 2 ;;
    --bind-loopback) BIND=127.0.0.1;         shift   ;;
    --image)         IMAGE="${2:?}";         shift 2 ;;
    --min-throughput)
      case "${2:-}" in ''|*[!0-9]*) echo "--min-throughput takes a whole number of KB/s (0 disables)" >&2; exit 1 ;; esac
      MIN_THROUGHPUT="$2"; shift 2 ;;
    --tg-token)      TG_TOKEN="${2:-}"; shift 2 ;;
    --tg-chat)       TG_CHAT="${2:-}"; shift 2 ;;
    --tg-thread)     TG_THREAD="${2:-}"; shift 2 ;;
    --tg-lang)       TG_LANG="${2:-}"; shift 2 ;;
    --tg-alerts)     TG_ALERTS="${2:-}"; shift 2 ;;
    --probe-urls)    PROBE_URLS="${2:-}"; PROBE_URLS_SET=1; shift 2 ;;
    --metrics-dir)   METRICS_DIR="${2:-}"; METRICS_DIR_SET=1; shift 2 ;;
    --memory)        MEM_LIMIT="${2:?}"; shift 2 ;;
    --pids-limit)    PIDS_LIMIT="${2:?}"; shift 2 ;;
    --no-watchdog)   WATCHDOG=0; WATCHDOG_SET=1; shift ;;
    --update)        UPDATE=1;               shift   ;;
    -h|--help)       usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

say() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# BEGIN shared installer guards
# Only the installer runs as root in production. Test fixtures use their real
# effective UID. Never follow a peer's symlink or trust a writable parent.
trusted_parent() {
  local dir="$1" writable
  [ ! -L "$dir" ] || return 1
  [ -e "$dir" ] || return 0
  [[ -d "$dir" && -O "$dir" ]] || return 1
  writable="$(find "$dir" -maxdepth 0 \( -perm -0020 -o -perm -0002 \) -print)" || return 1
  [ -z "$writable" ]
}

# No untrusted process may swap a path component between mktemp, writing
# and publication. Check from the root outwards, not just the leaf. A sticky
# parent such as /tmp is safe only above a separately checked owned child.
trusted_metrics_dir() {
  local dir="${1%/}" part path="" bad
  local -a parts
  [[ "$dir" =~ ^/[A-Za-z0-9._/-]+$ && "$dir" != *//* ]] || return 1
  IFS=/ read -r -a parts <<< "${dir#/}"
  for part in "${parts[@]}"; do
    path+="/$part"
    [[ "$part" != . && "$part" != .. && ! -L "$path" && -d "$path" ]] || return 1
    bad="$(find "$path" -maxdepth 0 \( \( ! -user 0 ! -user "$EUID" \) -o \
      \( ! -perm -1000 \( -perm -0020 -o -perm -0002 \) \) \) -print)" || return 1
    [ -z "$bad" ] || return 1
  done
  trusted_parent "$path"
}

# /run is root-owned. Do not expose a readable lock even momentarily, and
# repair old modes in place without replacing an inode another writer holds.
# A nested advance or a watchdog recheck inherits the same open description.
open_instance_lock() {
  local file="$1" mask
  [[ ! -L "$file" && ( ! -e "$file" || ( -f "$file" && -O "$file" ) ) ]] || return 1
  if [[ ! /dev/fd/9 -ef "$file" ]]; then
    mask="$(umask)"; umask 077
    exec 9>>"$file" || return 1
    umask "$mask"
  fi
  chmod 600 "$file"
}

# Validate the complete tree rather than only the directory or the newest
# wrapper; an older wrapper or a sibling library can also be executed.
trusted_build() {
  local dir="$1" bad wrapper
  trusted_parent "${dir%/*}" && trusted_parent "$dir" || return 1
  [[ -d "$dir" && -f "$dir/curl-impersonate" && -x "$dir/curl-impersonate" ]] || return 1
  bad="$(find "$dir" \( ! -user "$EUID" -o -perm -0020 -o -perm -0002 -o ! \( -type f -o -type d \) \) -print)" || return 1
  [ -z "$bad" ] || return 1
  for wrapper in "$dir"/curl_chrome*; do
    if [[ "${wrapper##*/}" =~ ^curl_chrome[0-9]+$ && -f "$wrapper" && -x "$wrapper" ]]; then return 0; fi
  done
  return 1
}

# repo:tag@sha256:… keeps both the digest that runs and the tag that updates follow.
img_repo()   { local r="${1%@*}"; case "${r##*/}" in *:*) r="${r%:*}" ;; esac; printf '%s' "$r"; }
img_tag()    { local r="${1%@*}"; case "${r##*/}" in *:*) printf '%s' "${r##*:}" ;; *) printf latest ;; esac; }
img_tagged() { local r="${1%@*}"; case "${r##*/}" in *:*) return 0 ;; esac; return 1; }
img_digest() { case "$1" in *@*) printf '%s' "${1#*@}" ;; esac; }
img_canon()  {
  local d; d="$(img_digest "$1")"
  if [ -n "$d" ]; then printf '%s@%s' "$(img_repo "$1")" "$d"; else printf '%s' "$1"; fi
}

live_image_id() {
  docker container inspect -f '{{if .State.Running}}{{.Image}}{{end}}' "${1:-$NAME}" 2>/dev/null
}

# A tag may have moved on this host even before the pull. Only a digest
# for this repository and the actual running image is a usable rollback.
repo_digest() {
  docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$1" 2>/dev/null |
    awk -F@ -v repo="$2" '$1==repo && $2 ~ /^sha256:[a-f0-9]+$/ && !seen++ {print $2}'
}

# Installer updates and image rollbacks must resolve the same build, even
# when the local tag already moved. Never infer it from the tag's current ID.
live_pin() {
  local repo live digest
  repo="$(img_repo "$1")"
  live="$(live_image_id "$2")" || return 1
  [ -n "$live" ] || return 1
  digest="$(repo_digest "$live" "$repo")" || return 1
  [ -n "$digest" ] || return 1
  [ "$(docker image inspect -f '{{.Id}}' "$repo@$digest" 2>/dev/null)" = "$live" ] || return 1
  printf '%s:%s@%s' "$repo" "$(img_tag "$1")" "$digest"
}

# Print an ID only after checking its mount. A failed inspect can mean more
# than "not found": require a successful listing confirming absence.
owned_container() {
  local name="$1" dir="$2" current id containers
  if current="$(docker container inspect -f '{{.Id}} {{range .Mounts}}{{if eq .Destination "/config"}}{{.Source}}{{end}}{{end}}' "$name" 2>/dev/null)"; then
    id="${current%% *}"
    if [[ ! "$id" =~ ^[a-f0-9]{12,64}$ || "${current#* }" != "$dir" ]]; then
      echo "refusing to touch $name: /config is not $dir" >&2; return 1
    fi
    printf '%s\n' "$id"
  else
    containers="$(docker container ls --all --no-trunc --format '{{.ID}} {{.Names}}')" || {
      echo "cannot verify $name: Docker unavailable" >&2; return 1
    }
    if awk -v n="$name" '$2==n || index($1,n)==1 {seen=1} END{exit !seen}' <<<"$containers"; then
      echo "cannot verify /config of existing container $name" >&2; return 1
    fi
  fi
}

# Stopping an inactive unit succeeds even when the client is running
# separately. Do not advance a pool, clear its cache or remove its TUN until
# Docker confirms that the identified instance is absent or stopped.
stop_client() {
  local prefix="$1" dir="$2" name id state
  shift 2
  systemctl stop "$prefix.service" || return 1
  for name in "$@"; do
    id="$(owned_container "$name" "$dir")" || return 1
    [ -n "$id" ] || continue
    state="$(docker container inspect -f '{{.State.Status}}' "$id")" || return 1
    case "$state" in
      exited|created) ;;
      *) echo "cannot confirm that $name stopped; keeping its configuration" >&2; return 1 ;;
    esac
  done
}

# Read the addresses owned by the client's host PIDs, not a neighbouring
# service on the same port. A socket may list more than one PID.
owned_listeners() {
  local pids
  pids="$(docker top "$1" -eo pid | awk 'NR > 1 && $1 ~ /^[0-9]+$/ {print $1}')" || return 1
  [ -n "$pids" ] || return 1
  awk -v pids="$pids" '
    BEGIN {split(pids, ids); for (i in ids) owner[ids[i]]=1}
    {line=$0; while (match(line, /pid=[0-9]+/)) {
      if (substr(line, RSTART + 4, RLENGTH - 4) in owner) {print $4; break}
      line=substr(line, RSTART+RLENGTH)
    }}' <<<"$2"
}

verify_listeners() {
  local listeners owned addr allowed=" "
  if ! listeners="$(ss -tlnpH)" || ! owned="$(owned_listeners "$NAME" "$listeners")"; then
    echo "could not verify client listeners" >&2; return 1
  fi
  if [ "$MODE" = socks ]; then
    allowed=" $BIND:$SOCKS_PORT "
    [ "$PUBLISH_HTTP" != 1 ] || allowed+="$BIND:$HTTP_PORT "
  fi
  while IFS= read -r addr; do
    [ -n "$addr" ] || continue
    case "$allowed" in
      *" $addr "*) ;;
      *) echo "unexpected listener $addr on $NAME; possible open proxy" >&2; return 1 ;;
    esac
  done <<<"$owned"
  for addr in $allowed; do
    if ! grep -Fxq "$addr" <<<"$owned"; then
      echo "missing required listener $addr on $NAME" >&2; return 1
    fi
  done
}

# Called both on successful reconfiguration and before deleting the env.
# Only this instance's file may be retired; keep the list on any failure.
retire_metrics() {
  local env="$1" prefix="$2" dir pending
  pending="$(sed -n 's|^# retire-metrics: ||p' "$env")" || return 1
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    [[ "$dir" =~ ^/[A-Za-z0-9._/-]+$ && "/$dir/" != */../* ]] || return 1
    [ -e "$dir" ] || continue
    trusted_metrics_dir "$dir" || return 1
    rm -f -- "$dir/$prefix.prom" || return 1
  done <<<"$pending"
}

# A default in this table also affects rules at *other* priorities. Only
# the exact source and oif rules this instance installs may reference it.
# For cleanup enumerate those two rules without touching unrelated ones.
packet_rules() {
  local rules
  rules="$(ip "$1" -N rule show)" || return 1
  awk -v table="$TUN_TABLE" -v dev="$TUN_DEV" -v addr="$2" -v action="${3:-check}" '
    {src=""; oif=""; lookup=""; priority=($1==table ":")
     for(i=1; i<NF; i++) {
       if ($i=="from") src=$(i+1)
       if ($i=="oif") oif=$(i+1)
       if ($i=="lookup" || $i=="table") lookup=$(i+1)
     }
     if (priority && lookup==table && $2=="from") {
       if (NF==5 && src==addr && $4=="lookup") {print "from"; next}
       if (NF==7 && src=="all" && $4=="oif" && oif==dev && $6=="lookup") {print "oif"; next}
     }
     if (action=="check" && (lookup==table || (priority && (src==addr || oif==dev)))) exit 1
    }' <<<"$rules"
}

# Keep the env, units and launcher available until a retry is no longer
# needed. A missing default is fine, an unreadable or still present one is not.
remove_packet_path() {
  local generation="$1" family addr have selector routes links
  local -a families=(-4)
  [ "$generation" != packet ] || families+=(-6)
  for family in "${families[@]}"; do
    addr="$TUN_ADDR"; [ "$family" = -4 ] || addr="$TUN_ADDR6"
    have="$(packet_rules "$family" "$addr" cleanup)" || return 1
    for selector in $have; do
      case "$selector" in
        from) ip "$family" rule del from "$addr" lookup "$TUN_TABLE" pref "$TUN_TABLE" || return 1 ;;
        oif)  [ "$generation" != packet ] || ip "$family" rule del oif "$TUN_DEV" lookup "$TUN_TABLE" pref "$TUN_TABLE" || return 1 ;;
      esac
    done
    have="$(packet_rules "$family" "$addr" cleanup)" || return 1
    if [ "$generation" = packet ]; then [ -z "$have" ] || return 1
    elif grep -Fxq from <<<"$have"; then return 1; fi
    if [ "$family" = -4 ]; then
      ip route del default dev "$TUN_DEV" table "$TUN_TABLE" 2>/dev/null || true
    else
      ip -6 route del default dev "$TUN_DEV" table "$TUN_TABLE" 2>/dev/null || true
    fi
    routes="$(ip "$family" -N route show table all exact default)" || return 1
    awk -v t="$TUN_TABLE" -v d="$TUN_DEV" '
      {dev=""; table=""; for(i=1;i<NF;i++){if($i=="dev") dev=$(i+1); if($i=="table") table=$(i+1)}
       if (table==t && dev==d) exit 1}' <<<"$routes" || return 1
  done
  if ip link show "$TUN_DEV" >/dev/null 2>&1; then
    ip tuntap del dev "$TUN_DEV" mode tun || return 1
  fi
  links="$(ip -o link show)" || return 1
  awk -v d="$TUN_DEV:" '$2==d {exit 1}' <<<"$links"
}

# Existing devices must have the persistent, unprivileged TUN and address
# created for this instance. Never infer ownership from a name alone.
packet_guard() {
  local prefix="$1" number="$2" previous="$3" purpose="$4" detail addresses family addr routes
  [[ "${TUN_DEV:-}" = "$prefix" && "${TUN_TABLE:-}" = "$((5100 + number))" &&
     "${TUN_ADDR:-}" = "10.9.$number.2" && "${TUN_ADDR6:-}" = "fd00:10:9:$number::2" ]] || return 1
  if ip link show "$prefix" >/dev/null 2>&1; then
    [ "$previous" = 1 ] || return 1
    detail="$(ip -o -d link show dev "$prefix")" || return 1
    [[ "$detail" == *'tun type tun '* && "$detail" == *' persist on '* ]] || return 1
    local owner group
    owner="$(awk '{for (i=1; i<NF; i++) if ($i=="user") print $(i+1)}' <<<"$detail")"
    group="$(awk '{for (i=1; i<NF; i++) if ($i=="group") g=$(i+1)} END {print g}' <<<"$detail")"
    [[ "$owner" = 1000 || ( -n "$owner" && "$owner" = "$(getent passwd 1000 | cut -d: -f1)" ) ]] || return 1
    [[ "$group" = 1000 || ( -n "$group" && "$group" = "$(getent group 1000 | cut -d: -f1)" ) ]] || return 1
    addresses="$(ip -o -4 addr show dev "$prefix" | awk '{print $4}')" || return 1
    [ "$addresses" = "$TUN_ADDR/30" ] || return 1
    addresses="$(ip -o -6 addr show dev "$prefix" scope global | awk '{print $4}')" || return 1
    [[ -z "$addresses" || "$addresses" = "$TUN_ADDR6/64" ]] || return 1
  fi
  # Teardown targets only this device's own routes. A foreign default in a
  # shared table must neither prevent that cleanup nor be replaced on start.
  [ "$purpose" = start ] || return 0
  for family in -4 -6; do
    addr="$TUN_ADDR"; [ "$family" = -4 ] || addr="$TUN_ADDR6"
    packet_rules "$family" "$addr" >/dev/null || return 1
    # A more specific route wins over our default. This table is dedicated
    # to this instance: reject every entry except its own direct default.
    routes="$(ip "$family" -N route show table all)" || return 1
    awk -v t="$TUN_TABLE" -v d="$prefix" -v a="$addr" '
      { table=""; dev=""; src=""; foreign=0
        for (i=1; i<=NF; i++) {
          if ($i=="table") table=$(i+1)
          if ($i=="dev") dev=$(i+1)
          if ($i=="src") src=$(i+1)
          if ($i=="via" || $i=="nexthop") foreign=1
        }
        if (table==t && ($1!="default" || foreign || dev!=d || (src!="" && src!=a))) exit 1
      }' <<<"$routes" || return 1
  done
}

# Files about to be sourced are code. The invoking UID (root under systemd)
# must own a regular file, not a link, with no group/other write bits.
trusted_settings() {
  local writable
  if [[ -f "$1" && ! -L "$1" && -O "$1" && -r "$1" ]] &&
     writable="$(find "$1" -maxdepth 0 \( -perm -0020 -o -perm -0002 \) -print)" && [ -z "$writable" ]; then
    return 0
  fi
  echo "unsafe settings: $1" >&2; return 1
}

# Before curl 8.4 --max-filesize cannot stop an unknown length stream.
# Give even those clients a bounded body sink, separate from the HTTP status.
target_status() {
  curl -s -o >(head -c 65536 >/dev/null) --max-time "$1" --max-filesize 65536 "${S[@]}" \
    -H 'Accept-Language: en-US' -w '%{http_code}' "$2" 2>/dev/null || :
}

# Inline only the checks each standalone script needs. The lint and Bats
# renderer calls this same function so the test and installed bodies agree.
render_script() {
  local line
  while IFS= read -r line; do
    case "$line" in
      '# include settings')
        declare -f trusted_settings
        # Keep the source directive, which declare -f would strip.
        cat <<'LOAD_SETTINGS'
load_settings() {
  trusted_settings "$1" || return 1
  # shellcheck source=/dev/null
  . "$1"
}
LOAD_SETTINGS
        ;;
      '# include targets') declare -f target_status ;;
      '# include image refs') declare -f img_repo img_tag img_tagged img_digest img_canon live_image_id repo_digest live_pin ;;
      '# include packet guards') declare -f trusted_parent owned_container packet_rules packet_guard ;;
      '# include CLI checks') declare -f owned_listeners verify_listeners retire_metrics remove_packet_path stop_client ;;
      '# include watchdog checks') declare -f owned_container stop_client ;;
      '# include metrics guard') declare -f trusted_metrics_dir ;;
      '# include instance lock') declare -f open_instance_lock ;;
      '# include build guards') declare -f trusted_parent trusted_build ;;
      *) printf '%s\n' "$line" ;;
    esac
  done | sed "s/@P@/$1/g; s/@N@/$2/g"
}
# END shared installer guards

# ---------------------------------------------------------------- instance --
# Every name derives from the prefix, so two instances share nothing but the image.
# Numbers only: a word could collide with a suffix of the first instance's own files —
# an instance "watchdog" would own vps-psiphon-watchdog.service.
case "$INSTANCE" in
  [1-9]|[1-9][0-9]) ;;
  *) die "--instance takes a number from 1 to 99" ;;
esac
if [ "$INSTANCE" = 1 ]; then P=vps-psiphon; else P="vps-psiphon-$INSTANCE"; fi
# Do not let an unrelated NAME in the caller's environment select a container.
NAME="$P"
CONF_DIR="/opt/$P/config"
trusted_parent "/opt/$P" && [ ! -L "$CONF_DIR" ] || die "unsafe instance directory /opt/$P"
ENVF="/etc/default/$P"
[[ ! -e "$ENVF.rollback" && ! -L "$ENVF.rollback" ]] || die "unfinished image update: inspect $ENVF.rollback before installing"
# A second instance must not reach for the first one's ports; a port given with a flag
# or kept from a previous install of this instance still wins.
SOCKS_PORT="${SOCKS_PORT:-$((1079 + INSTANCE))}"
HTTP_PORT="${HTTP_PORT:-$((8079 + INSTANCE))}"
if [ "$INSTANCE" = 1 ]; then OUT_TAG=psiphon-out; else OUT_TAG="psiphon-out-$INSTANCE"; fi
# The packet path (not with --socks): a tun device named after the instance, an IPv4 and an
# IPv6 address on it, and rules that send into it whatever xray binds to the device, and
# whatever leaves from those addresses. The route's source is the device's address, so
# bound traffic leaves from it. Nothing else is routed into the device: Psiphon's server
# takes the client's address from the first packet of a session and sends every reply
# there, so one packet with another source address arriving first (the client's own dials,
# once a default route pointed into the device in a test) killed the path for the whole
# session. The two families do not disturb each other (measured 2026-12-19: either first).
TUN_DEV="$P"
TUN_ADDR="10.9.$INSTANCE.2"
TUN_ADDR6="fd00:10:9:$INSTANCE::2"
TUN_TABLE=$((5100 + INSTANCE))
if [ "$INSTANCE" = 1 ]; then TUN_TAG=psiphon-tun; else TUN_TAG="psiphon-tun-$INSTANCE"; fi

# Serialize the full read-modify-write transaction, not just the final rename.
# Non-root runs only validate flags before failing preflight below.
if [ "$(id -u)" = 0 ]; then
  open_instance_lock "/run/$P.lock" || die "cannot open the $P lock"
  flock -w 600 9 || die "cannot acquire the $P lock"
fi
stored() { sed -n "s/^$1=//p" "$ENVF" | tr -d "'"; }

# --------------------------------------------------------------------- path --
# One path per instance. Through 1.3 an instance had a SOCKS5, from 1.4 to 1.9 a packet
# path beside it, and which of them xray uses is written nowhere this installer can
# read. Taking one away unasked would cut xray off without a word, so over such an
# install the owner names the path, and until then nothing is changed.
OLD_INSTALL=0; OLD_MODE=""
OLD_PACKET=0; OLD_METRICS_DIR=""
if [ -e "$ENVF" ] || [ -L "$ENVF" ]; then
  trusted_settings "$ENVF" || exit 1
  OLD_INSTALL=1; OLD_MODE="$(stored MODE)"
fi
choose_path() {
  local run port open
  run="bash psiphon_install.sh --update --instance $INSTANCE"
  port="$(stored SOCKS_PORT)"
  open="$(ss -tnH state established "( sport = :${port:-1080} )" 2>/dev/null | wc -l | tr -d ' ' || true)"
  cat >&2 <<T

vps-psiphon $VERSION needs one choice from you. Nothing was changed: $P runs as before.

Through 1.3 an instance gave xray a SOCKS5, from 1.4 on a packet path beside it. From 2.0
on it has one of the two, and only you know which one your xray uses.

  The packet path — what a new install gets. For Gemini, AI Studio, Antigravity.
      Psiphon's servers close a SOCKS5 connection on which nothing has moved for 30
      seconds, and no setting on this side changes that. A model can stay silent longer
      while it works on a hard task; the connection is then cut, and the answer with it.
      Measured with an idle connection to Antigravity's API host: closed after 28-30 s
      through the SOCKS5 of seven tunnels, still open at the end of every test, 120-200 s,
      on the packet path. This project is first of all a way to Google's AI, so the packet
      path is the default.

  The SOCKS5 — what there was from the first version on. It can divide a heavy load between
      several tunnels (--tunnel-pool), and works with an xray that is not on the host's
      network and on a kernel older than 5.7.

To keep the SOCKS5, with nothing to change in xray:

$run --socks

To move to the packet path:

$run --packet

It prints a new outbound. Put it in place of the one with "protocol": "socks": until you
do, xray carries nothing through this tunnel. If your outbound already has
"sendThrough": "$TUN_ADDR", you are on the packet path and it keeps working, over IPv4
alone; the outbound printed, with "interface": "$TUN_DEV", carries IPv6 as well.

Both keep every other setting. Connections open through the SOCKS5 right now: ${open:-?}
T
  exit 1
}
if [ "$OLD_INSTALL" = 1 ] && [ -z "$OLD_MODE" ] && [ -z "$MODE" ]; then choose_path; fi

# Legacy watchdogs do not hold our lock. Stop scheduling, let any oneshot
# finish (including its rotation), then read the settings it actually left.
# Arm cleanup before enabling the client, not only after timer setup.
# An interrupted or failed preflight must not leave an unchecked proxy alive.
resume_timer=0; unverified=0; env_tmp=""
finish_install() {
  if [ "$unverified" = 1 ]; then
    for unit in "$P-watchdog.timer" "$P.service"; do
      systemctl disable --now "$unit" >/dev/null 2>&1 || systemctl stop "$unit" ||
        echo "ERROR: could not stop unverified $unit" >&2
    done
    systemctl stop "$P-watchdog.service" >/dev/null 2>&1 || echo "ERROR: could not stop $P-watchdog.service" >&2
  fi
  [ -z "$env_tmp" ] || rm -f -- "$env_tmp"
  if [ "$resume_timer" = 1 ]; then systemctl start "$P-watchdog.timer" || echo "could not restore $P-watchdog.timer" >&2; fi
}
trap finish_install EXIT
if [ "$OLD_INSTALL" = 1 ]; then
  if [ -z "$OLD_MODE" ]; then
    # The 1.x unit stops the prefix even when its launcher used a custom
    # NAME. Check both identities before the old timer or unit can run it.
    legacy_name="$(stored NAME)"; legacy_name="${legacy_name:-$P}"
    [[ "$legacy_name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "invalid old container name"
    owned_container "$P" "$CONF_DIR" >/dev/null || exit 1
    if [ "$legacy_name" != "$P" ]; then owned_container "$legacy_name" "$CONF_DIR" >/dev/null || exit 1; fi
    timer_state="$(systemctl show -p ActiveState --value "$P-watchdog.timer")" || die "cannot read the legacy timer state"
    case "$timer_state" in
      active|activating|reloading) resume_timer=1; systemctl stop "$P-watchdog.timer" || die "could not pause the legacy timer" ;;
      inactive|failed) ;;
      *) die "unknown legacy timer state" ;;
    esac
    deadline=$((SECONDS + 600))
    while :; do
      state="$(systemctl show -p ActiveState --value "$P-watchdog.service")" || die "cannot read the legacy watchdog state"
      case "$state" in
        inactive|failed) break ;;
        active|activating|reloading|deactivating) ;;
        *) die "unknown legacy watchdog state" ;;
      esac
      [ "$SECONDS" -lt "$deadline" ] || die "legacy watchdog has not finished; try again later"
      sleep 1
    done
  fi
  trusted_settings "$ENVF" || exit 1
  duplicate="$(awk -F= '/^[A-Za-z_][A-Za-z0-9_]*=/ && seen[$1]++ {print $1; exit}' "$ENVF")"
  [ -z "$duplicate" ] || die "duplicate $duplicate in $ENVF; keep one definition per key"
  OLD_MODE="$(stored MODE)"
  old_name="$(stored NAME)"; old_name="${old_name:-$P}"
  [[ "$old_name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "invalid previous container name"
  OLD_METRICS_DIR="$(stored METRICS_DIR)"
  [[ -z "$OLD_METRICS_DIR" || "$OLD_METRICS_DIR" =~ ^/[A-Za-z0-9._/-]*$ ]] || die "invalid old METRICS_DIR"
  case "$OLD_MODE" in
    packet|'')
      # 1.5 had no MODE or TUN_ADDR6, but always recorded its IPv4 path.
      old_v6="$(stored TUN_ADDR6)"
      if [ -z "$OLD_MODE" ] && [ -z "$old_v6" ]; then old_v6="$TUN_ADDR6"; fi
      [[ "$(stored TUN_DEV)" = "$P" && "$(stored TUN_ADDR)" = "$TUN_ADDR" &&
         "$(stored TUN_TABLE)" = "$TUN_TABLE" && "$(stored TUN_TAG)" = "$TUN_TAG" &&
         "$old_v6" = "$TUN_ADDR6" ]] || die "missing or inconsistent TUN identity in $ENVF"
      OLD_PACKET=1 ;;
    socks)
      if grep -qE '^TUN_(DEV|ADDR|ADDR6|TABLE)=' "$ENVF"; then die "unexpected TUN fields in $ENVF"; fi ;;
    *) die "invalid MODE in $ENVF" ;;
  esac
fi

# ------------------------------------------------------------------- update --
# --update reinstalls with every setting the last install of this instance stored: the
# flags given then, the pool's current country, and the values edited in the env file
# by hand. Anything else on the command line would be a second source of settings, so
# nothing but --instance goes with it — and the path, where the last install stored none.
if [ "$UPDATE" = 1 ]; then
  ALLOWED='--update|--instance|[0-9]+'
  [ -n "$OLD_MODE" ] || ALLOWED="$ALLOWED|--packet|--socks"
  OTHER="$(printf '%s\n' $SEEN_FLAGS | grep -vxE -- "$ALLOWED" | tr '\n' ' ' || true)"
  [ -z "$OTHER" ] || die "--update keeps the stored settings and takes no other flag but --instance (given: $OTHER).
       To change a setting, install afresh with the full set of flags."
  [ -r "$ENVF" ] || die "--update: $ENVF is missing — instance $INSTANCE is not installed, so there is nothing to keep."
  saved_instance="$(stored INSTANCE)"
  # 1.x did not write INSTANCE or MODE. A 2.x file must identify this instance.
  if [ -n "$OLD_MODE$saved_instance" ] && [ "$saved_instance" != "$INSTANCE" ]; then
    die "INSTANCE in $ENVF does not match --instance $INSTANCE"
  fi
  NAME="$old_name"
  if [ "$(stored CONF_DIR)" != "$CONF_DIR" ]; then die "CONF_DIR in $ENVF does not belong to $P"; fi
  if [ "$NAME" != "$P" ]; then
    [[ ! "$NAME" =~ ^vps-psiphon(-[0-9]+)?$ ]] ||
      die "NAME in $ENVF does not belong to $P ($CONF_DIR)"
  fi
  [ -n "$OLD_MODE" ] && MODE="$OLD_MODE"
  IMAGE="$(stored IMAGE)"
  [ -n "$IMAGE" ] || die "--update: missing IMAGE in $ENVF"
  # Unset fields from older releases keep their defaults. Empty strings are
  # meaningful, notably for alerts, the probe list and the metrics collector.
  for key in MEM_LIMIT PIDS_LIMIT LOG_MAX_SIZE LOG_MAX_FILE TG_TOKEN TG_CHAT TG_THREAD \
             TG_LANG TG_ALERTS GEMINI_STALE_CHECKS PROBE_URLS METRICS_DIR; do
    if grep -q "^$key=" "$ENVF"; then
      printf -v "$key" '%s' "$(stored "$key")"
      case "$key" in PROBE_URLS) PROBE_URLS_SET=1 ;; METRICS_DIR) METRICS_DIR_SET=1 ;; esac
    fi
  done
  if [ "$MODE" = socks ]; then
    # 2.x records even a disabled HTTP listener. Never recreate a missing
    # bind or enable HTTP from the defaults of a fresh installation.
    for key in BIND SOCKS_PORT HTTP_PORT PUBLISH_HTTP; do
      V="$(stored "$key")"
      if [ -n "$V" ]; then printf -v "$key" '%s' "$V"
      elif [ "$OLD_MODE" = socks ]; then die "--update: missing $key in $ENVF"; fi
    done
    TUNNEL_POOL="$(stored TUNNEL_POOL_SIZE)"
    if [ "$OLD_MODE" = socks ] && [ -z "$TUNNEL_POOL" ]; then die "--update: missing TUNNEL_POOL_SIZE in $ENVF"; fi
  fi
  EGRESS_REGION="$(stored EGRESS_REGION)"
  REGION_POOL="$(stored REGION_POOL)"
  V="$(stored DEVICE_REGION)"; [ -n "$V" ] && DEVICE_REGION="$V"
  # Set-or-not, not by value: a deliberately emptied deny-list stays empty.
  if grep -q '^DENY_REGIONS=' "$ENVF"; then DENY_REGIONS="$(stored DENY_REGIONS)"; DENY_STORED=1; fi
  BULK_TEST_MB="$(stored BULK_TEST_MB)"
  # Match 2.5 even when an old default was set explicitly.
  case "$BULK_TEST_MB" in
    4|8) say "--update: BULK_TEST_MB=$BULK_TEST_MB becomes 2"; BULK_TEST_MB=2 ;;
  esac
  MIN_THROUGHPUT="$(stored MIN_THROUGHPUT_KBPS)"
  V="$(stored IMPERSONATE_YOUTUBE)"; [ -n "$V" ] && IMPERSONATE_YOUTUBE="$V"
  V="$(stored IMPERSONATE_GEMINI)"
  # Before 1.5 one switch, IMPERSONATE, did what IMPERSONATE_GEMINI does now.
  [ -n "$V" ] || V="$(stored IMPERSONATE)"
  [ -n "$V" ] && IMPERSONATE_GEMINI="$V"
  V="$(stored SEEK_GL_RU)";    [ -n "$V" ] && SEEK_GL_RU="$V"
  V="$(stored FAIL_THRESHOLD)"; [ -n "$V" ] && FAIL_THRESHOLD="$V"
  # Before 1.6 the watchdog's switch was not stored; the timer's own state tells it.
  V="$(stored WATCHDOG)"
  if [ -z "$V" ]; then
    timer_config="$(systemctl show -p UnitFileState --value "$P-watchdog.timer")" || die "cannot read legacy watchdog UnitFileState"
    case "$timer_config" in
      enabled|enabled-runtime) V=1 ;;
      disabled) V=0 ;;
      *) die "unknown legacy watchdog UnitFileState: $timer_config" ;;
    esac
  fi
  WATCHDOG="$V"
fi
MODE="${MODE:-packet}"
case "$MODE" in packet|socks) ;; *) die "MODE=$MODE in $ENVF: it is packet or socks" ;; esac

# Validate the actual values that will be written, including restored ones. The
# generated scripts source the env as root; don't allow extra lines or shell syntax.
for key in EGRESS_REGION DEVICE_REGION; do
  [[ -z "${!key}" || "${!key}" =~ ^[A-Z]{2}$ ]] || die "invalid $key: expected an uppercase country code"
done
for key in REGION_POOL DENY_REGIONS; do
  [[ -z "${!key}" || "${!key}" =~ ^[A-Z]{2}(\ [A-Z]{2})*$ ]] || die "invalid $key: expected a list of country codes"
done
for key in SOCKS_PORT HTTP_PORT; do
  [[ "${!key}" =~ ^[1-9][0-9]{0,4}$ && "${!key}" -le 65535 ]] || die "invalid $key: expected a port from 1 to 65535"
done
for key in PUBLISH_HTTP WATCHDOG SEEK_GL_RU IMPERSONATE_GEMINI IMPERSONATE_YOUTUBE; do
  [[ "${!key}" =~ ^[01]$ ]] || die "invalid $key: expected 0 or 1"
done
[[ -z "$TUNNEL_POOL" || "$TUNNEL_POOL" =~ ^([1-9]|[12][0-9]|3[0-2])$ ]] || die "invalid TUNNEL_POOL_SIZE: expected 1 to 32"
[[ "$IMAGE" =~ ^[A-Za-z0-9._/:@-]+$ ]] || die "--image: invalid image reference"
[[ "$NAME" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "NAME: invalid container name"
[[ "$MEM_LIMIT" =~ ^[0-9]+[bkmgBKMG]?$ ]] || die "--memory: expected a size like 512m"
[[ "$PIDS_LIMIT" =~ ^[0-9]+$ ]] || die "--pids-limit: expected a number"
[[ "$LOG_MAX_SIZE" =~ ^[0-9]+[kmgKMG]?$ && "$LOG_MAX_FILE" =~ ^[0-9]+$ ]] || die "invalid log limits"
[[ -z "$MIN_THROUGHPUT" || "$MIN_THROUGHPUT" =~ ^[0-9]+$ ]] || die "invalid MIN_THROUGHPUT_KBPS in $ENVF"
[[ -z "$BULK_TEST_MB" || "$BULK_TEST_MB" =~ ^(0|[1-9][0-9]*)$ ]] || die "invalid BULK_TEST_MB: expected whole MB"
[[ "$FAIL_THRESHOLD" =~ ^[1-9][0-9]*$ ]] || die "invalid FAIL_THRESHOLD in $ENVF"
[[ "$GEMINI_STALE_CHECKS" =~ ^[1-9][0-9]{0,3}$ ]] || die "invalid GEMINI_STALE_CHECKS"
[[ -z "$TG_TOKEN" || "$TG_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] || die "--tg-token: invalid bot token"
[[ -z "$TG_CHAT" || "$TG_CHAT" =~ ^(-?[0-9]+|@[A-Za-z0-9_]+)$ ]] || die "--tg-chat: invalid chat id or @channelname"
[[ -z "$TG_THREAD" || "$TG_THREAD" =~ ^[0-9]+$ ]] || die "--tg-thread: expected a numeric topic id"
case "$TG_LANG" in en|ru) ;; *) die "--tg-lang: expected en or ru" ;; esac
case "$TG_ALERTS" in all|failures) ;; *) die "--tg-alerts: expected all or failures" ;; esac
if [ -n "$TG_TOKEN" ] && [ -z "$TG_CHAT" ]; then die "--tg-token: give --tg-chat too"; fi
if [ -n "$TG_CHAT" ] && [ -z "$TG_TOKEN" ]; then die "--tg-chat: give --tg-token too"; fi
if [ "$PROBE_URLS_SET" = 0 ] && [ "$SEEK_GL_RU" != 1 ]; then PROBE_URLS='https://gemini.google.com/app'; fi
if [ "$METRICS_DIR_SET" = 0 ] && [ -d "$METRICS_DIR_DEFAULT" ]; then METRICS_DIR="$METRICS_DIR_DEFAULT"; fi
[[ -z "$METRICS_DIR" || "$METRICS_DIR" =~ ^/[A-Za-z0-9._/-]*$ ]] || die "--metrics-dir: expected an absolute path"
[ -z "$METRICS_DIR" ] || trusted_metrics_dir "$METRICS_DIR" || die "--metrics-dir: expected an existing trusted directory, no symlinks or writable parents"
# Normalised to single spaces, then each URL held to plain https:// characters: the list
# is written single-quoted into a file root sources, and the watchdog hands every entry to
# curl. Backslashes are dropped rather than refused: an older installer wrote the list
# unquoted as "a\ b\ c", and that form is still in the env files of nodes installed then.
# A URL never contains one, so dropping them repairs such a file instead of stopping an
# install over it.
normalise_probes() {
  PROBE_URLS="$(printf '%s' "$PROBE_URLS" | tr -d '\\' \
                | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
}
check_probes() {
  local -a urls; local u
  read -r -a urls <<< "$PROBE_URLS"
  for u in "${urls[@]}"; do
    printf '%s\n' "$u" | grep -qxE 'https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~/?=&%+-]*)?' \
      || die "--probe-urls: '$u' is not a plain https:// URL (letters, digits and ._~/?=&%+- only)"
  done
}
normalise_probes
check_probes

# Fill only the validated prefix and instance number in quoted heredocs.
put() { render_script "$P" "$INSTANCE" > "$1"; }

# ---------------------------------------------------------------- preflight --
[ "$(id -u)" = 0 ] || die "run as root"
command -v docker >/dev/null || die "docker is not installed"
docker info >/dev/null 2>&1 || die "docker daemon is not running"
# Catch a name collision before writing anything. A stopped --rm container
# may not exist yet; the launcher checks again before stopping or replacing it.
owned_id="$(owned_container "$NAME" "$CONF_DIR")" || exit 1
if [[ "$IMAGE" != *@* ]]; then
  if [ "$UPDATE" = 1 ]; then
    [ -n "$owned_id" ] && IMAGE="$(live_pin "$IMAGE" "$owned_id")" ||
      die "--update: cannot verify the running image digest; not pulling a floating tag"
  else
    say "!! image $IMAGE is not pinned by digest: a pull can change it"
  fi
elif [[ "$(img_digest "$IMAGE")" != sha256:* ]]; then
  die "invalid image digest"
fi
if [ "$OLD_INSTALL" = 1 ] && [ -z "$OLD_MODE" ] && [ "$P" != "$NAME" ]; then
  owned_container "$P" "$CONF_DIR" >/dev/null || exit 1
fi
command -v curl >/dev/null || die "curl is not installed"
command -v timeout >/dev/null || die "timeout (coreutils) is required for bounded template extraction"
command -v ip >/dev/null || die "ip (iproute2) is not installed"
command -v ss >/dev/null || die "ss (iproute2) is required to verify listeners"
if [ "$MODE" = packet ]; then
  packet_guard "$P" "$INSTANCE" "$OLD_PACKET" start || die "packet path conflict on $TUN_DEV or table $TUN_TABLE"
elif [ "$OLD_PACKET" = 1 ]; then
  packet_guard "$P" "$INSTANCE" 1 remove || die "packet path does not belong to $P"
fi
if [ "$MODE" = packet ]; then
  [ -c /dev/net/tun ] || modprobe tun 2>/dev/null || true
  [ -c /dev/net/tun ] || die "/dev/net/tun is missing: the packet path needs a tun device.
       A host that cannot have one can still run the SOCKS5: --socks"
  # The client runs unprivileged and binds its own dials to the public interface; an
  # unprivileged SO_BINDTODEVICE needs Linux 5.7.
  KV="$(uname -r)"; KMAJ="${KV%%.*}"; KMIN="${KV#*.}"; KMIN="${KMIN%%[!0-9]*}"
  if [ "${KMAJ:-0}" -lt 5 ] || { [ "${KMAJ:-0}" = 5 ] && [ "${KMIN:-0}" -lt 7 ]; }; then
    die "kernel $KV: the packet path needs Linux 5.7 or newer — the client, running unprivileged, binds its dials to the public interface.
       On this kernel the SOCKS5 still works: --socks"
  fi
  # The packet path's addresses must be free on this host, or the rules route someone
  # else's traffic into the tunnel.
  TUN_CLASH="$(ip -o -4 addr show 2>/dev/null \
               | awk -v a="10.9.$INSTANCE." -v d="$TUN_DEV" 'index($4, a) == 1 && $2 != d {print $2; exit}')"
  [ -z "$TUN_CLASH" ] || die "10.9.$INSTANCE.0/24 is already in use on $TUN_CLASH; the packet path of instance $INSTANCE needs $TUN_ADDR"
  TUN_CLASH="$(ip -o -6 addr show 2>/dev/null \
               | awk -v a="fd00:10:9:$INSTANCE::" -v d="$TUN_DEV" 'index($4, a) == 1 && $2 != d {print $2; exit}')"
  [ -z "$TUN_CLASH" ] || die "fd00:10:9:$INSTANCE::/64 is already in use on $TUN_CLASH; the packet path of instance $INSTANCE needs $TUN_ADDR6"
fi

# ------------------------------------------------------------- bind address --
# With --socks only; on the packet path the client listens on nothing.
# The container runs on the host's network, so the client itself listens on the host:
# on the docker0 gateway by default, which the host and containers on the default bridge
# both reach, or on 127.0.0.1. Nothing is published through docker. Both lookups end in
# `|| true`: under `set -e` a failed one would kill the install before the fallback.
docker_gateway() {
  local g=""
  g="$(ip -4 -o addr show docker0 2>/dev/null \
       | awk '{print $4}' | cut -d/ -f1 | head -1 || true)"
  [ -n "$g" ] || g="$(docker network inspect bridge \
                      -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}' 2>/dev/null || true)"
  printf '%s' "$g"
}
if [ "$MODE" = socks ] && [ -z "$BIND" ]; then
  BIND="$(docker_gateway)"
  [ -n "$BIND" ] || BIND=127.0.0.1   # no docker0: loopback still works
fi
# Psiphon takes an interface, not an address, and listens on its first IPv4 address; no
# interface means 127.0.0.1. The launcher repeats this on every start.
if [ "$MODE" = socks ]; then
  [[ "$BIND" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ && "$BIND" != 0.0.0.0 ]] || die "invalid --bind address"
  for octet in ${BIND//./ }; do [ "$octet" -le 255 ] || die "invalid --bind address"; done
fi
if [ "$MODE" = socks ] && [ "$BIND" != 127.0.0.1 ]; then
  BIND_IF="$(ip -o -4 addr show 2>/dev/null | awk -v a="$BIND" '{split($4, x, "/"); if (x[1] == a) {print $2; exit}}' || true)"
  [ -n "$BIND_IF" ] || die "no interface on this host has the address $BIND"
  BIND_FIRST="$(ip -o -4 addr show dev "$BIND_IF" 2>/dev/null | awk '{split($4, x, "/"); print x[1]; exit}' || true)"
  [ "$BIND_FIRST" = "$BIND" ] || die "$BIND is not the first IPv4 address of $BIND_IF ($BIND_FIRST is), and Psiphon listens on an interface's first address — choose --bind $BIND_FIRST or another interface"
fi

# --------------------------------------------------------- port arbitration --
# The client binds its ports only when the container starts, so an unchecked collision
# does not fail the install — the service loops on a bind error while the run ends with
# exit 0. Both ports are cleared up front.
#
# Collision is the kernel's rule, not string equality: a listener on 0.0.0.0 blocks
# every bind of that port, one on a specific address blocks only that address.
#
# Success returns a holder or an empty result. A failed query is never a free port.
port_conflict() {
  local port="$1" bind="$2" line field addr label ct pid sockets
  sockets="$(ss -tlnpH "sport = :$port")" || return 1
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    addr=""
    for field in $line; do
      case "$field" in *:"$port") addr="${field%:"$port"}"; break ;; esac
    done
    [ -n "$addr" ] || continue
    case "$addr" in
      '0.0.0.0'|'*'|'[::]'|'::') : ;;   # wildcard: blocks any bind of this port
      "$bind")                   : ;;   # same address
      *) continue ;;                    # some other specific address: no clash
    esac
    label="$(printf '%s\n' "$line" \
             | sed -n 's/.*users:((\"\([^\"]*\)\",pid=\([0-9]\{1,\}\).*/\1 (pid \2)/p')"
    [ -n "$label" ] || label="an unidentified listener"
    # Since 1.4 the client listens itself, on the host's network: a process of our own
    # container is ours.
    pid="$(printf '%s\n' "$line" | grep -oE 'pid=[0-9]+' | head -1 | cut -d= -f2)"
    if [ -n "$pid" ] && docker top "$NAME" -eo pid 2>/dev/null | tail -n +2 | tr -d ' ' | grep -qx "$pid"; then
      label="container '$NAME'"
    fi
    # Before 1.4 docker-proxy held every published port, so ask docker which container it is.
    case "$label" in
      docker-proxy*)
        ct="$(docker ps --format '{{.Names}} {{.Ports}}' 2>/dev/null \
              | awk -v pat=":$port->" 'index($0, pat) { print $1; exit }')"
        [ -n "$ct" ] && label="container '$ct'"
        ;;
    esac
    printf '%s\n' "$label"
    return 0
  done <<< "$sockets"
  return 0
}

# First port at or above $1 that is free for a bind on $2.
free_port() {
  local port="$1" bind="$2" tries=0 holder
  while [ "$tries" -lt 100 ] && [ "$port" -le 65535 ]; do
    # The SOCKS port is taken by this install even before the client listens on it.
    if [ "$port" != "$SOCKS_PORT" ]; then
      holder="$(port_conflict "$port" "$bind")" || return 1
      if [ -z "$holder" ]; then printf '%s\n' "$port"; return 0; fi
    fi
    port=$((port + 1)); tries=$((tries + 1))
  done
  return 0
}

# ------------------------------------------------------------ contradictions --
# Settings that plainly contradict each other are refused before anything is written —
# never settled silently by whichever came last. Every conflict is listed at once, each
# with where its value came from: this run's flags, the default, or — with --update —
# the last install.
from() { if [ "$UPDATE" = 1 ]; then echo "stored"; elif [ "$1" = 1 ]; then echo "given now"; else echo "the default"; fi; }
CONFLICTS=""
conflict() { CONFLICTS="$CONFLICTS
   - $*"; }
for pair in "--packet --socks" "--bind --bind-loopback"; do
  read -r a b <<<"$pair"
  case "$SEEN_FLAGS" in *" $a "*) case "$SEEN_FLAGS" in *" $b "*)
    conflict "$a and $b in one run: give only the one you mean." ;; esac ;; esac
done
# The packet path has no proxy to set up and runs over one tunnel: Psiphon's client refuses
# a config with a tun device and a pool of more than one.
if [ "$MODE" = packet ]; then
  SOCKS_ONLY=""
  for f in --socks-port --http-port --no-http --bind --bind-loopback --tunnel-pool; do
    case "$SEEN_FLAGS" in *" $f "*) SOCKS_ONLY="$SOCKS_ONLY $f" ;; esac
  done
  case "$SEEN_FLAGS" in *" --packet "*) MFROM="given now" ;; *) MFROM="the default" ;; esac
  # Legacy node provisioning explicitly disabled HTTP and bound SOCKS to
  # loopback, but configured xray for TUN. Only this exact pair on a new host
  # with no explicit path is compatible. Never infer a migration path.
  if [ "$OLD_INSTALL" = 0 ] && [ "$MFROM" = 'the default' ] && [ "$SOCKS_ONLY" = ' --no-http --bind-loopback' ]; then
    say "legacy --no-http --bind-loopback: installing packet only (no listeners); use --packet next time"
    SOCKS_ONLY=""
  fi
  [ -n "$SOCKS_ONLY" ] && conflict "the packet path ($MFROM) with$SOCKS_ONLY: these set up the SOCKS5, and this
     instance would have none. Add --socks to run the SOCKS5, or leave them out."
fi
# A port for a proxy that is off would be ignored without a word.
[ "$MODE" = socks ] && [ "$HTTP_PORT_SET" = 1 ] && [ "$PUBLISH_HTTP" = 0 ] && conflict "--http-port $HTTP_PORT while the HTTP proxy is off (--no-http, $(from "$PUBLISH_HTTP_SET")):
     the port would be ignored. Leave out one of the two."
# The client listens on both ports itself, and cannot take one port twice; the check for
# taken ports below sees only other listeners.
if [ "$MODE" = socks ] && [ "$PUBLISH_HTTP" = 1 ] && [ "$SOCKS_PORT" = "$HTTP_PORT" ]; then
  if [ "$UPDATE" = 1 ]; then PFROM="stored"; elif [ "$SOCKS_PORT_SET" = 1 ] || [ "$HTTP_PORT_SET" = 1 ]; then PFROM="given now"; else PFROM="the default"; fi
  conflict "SOCKS and HTTP on one port, $SOCKS_PORT ($PFROM): the client cannot listen on both.
     Choose another with --http-port or --socks-port, or drop HTTP with --no-http."
fi
# Settings that only the watchdog acts on contradict --no-watchdog: stored, and nothing
# acts on them. `status` reads some of them too, but that is not what they are for. The
# search of --seek-gl-ru is one of them.
if [ "$WATCHDOG" = 0 ]; then
  WD_ONLY=""
  # A 1.x install could keep these helpers for manual checks with the
  # timer disabled. Preserve that choice, including on subsequent updates.
  if [ "$UPDATE" = 0 ]; then
    [ "$IMPERSONATE_YOUTUBE" = 1 ] && WD_ONLY="$WD_ONLY --impersonate-youtube"
    [ "$IMPERSONATE_GEMINI" = 1 ] && WD_ONLY="$WD_ONLY --impersonate-gemini"
  fi
  [ "$DENY_REGIONS_SET" = 1 ] && WD_ONLY="$WD_ONLY --deny-regions"
  for f in --min-throughput --probe-urls --metrics-dir --tg-alerts; do
    case "$SEEN_FLAGS" in *" $f "*) WD_ONLY="$WD_ONLY $f" ;; esac
  done
  [ "$BULK_TEST_SET" = 1 ] && WD_ONLY="$WD_ONLY --bulk-test-mb"
  [ "$SEEK_GL_RU" = 1 ] && WD_ONLY="$WD_ONLY --seek-gl-ru"
  [ "$FAIL_THRESHOLD" = 1 ] && WD_ONLY="$WD_ONLY --turbo"
  [ -n "$WD_ONLY" ] && conflict "--no-watchdog ($(from "$WATCHDOG_SET")) with$WD_ONLY ($(from 1)): these are the
     watchdog's settings, and without it nothing acts on them. Leave out one side."
fi
# Turbo is about a slow tunnel only, and without the download no tunnel is judged slow.
if [ -n "$BULK_TEST_MB" ] && [ "$BULK_TEST_MB" -eq 0 ] && [ "$FAIL_THRESHOLD" = 1 ]; then
  conflict "--turbo with --bulk-test-mb 0 ($(from 1)): turbo rotates a slow tunnel sooner, and at 0 no tunnel
     is judged slow. Leave out one of the two."
fi
# --seek-gl-ru keeps nothing but an exit Google places in Russia. Gemini refuses every
# such exit, so impersonating it is pointless; and a deny-list naming RU denies the very
# verdict searched for.
if [ "$SEEK_GL_RU" = 1 ]; then
  SEEK_FROM="$(from "$SEEK_GL_RU_SET")"
  [ "$IMPERSONATE_GEMINI" = 1 ] && conflict "--seek-gl-ru ($SEEK_FROM) with --impersonate-gemini ($(from "$IMPERSONATE_GEMINI_SET")): Gemini
     refuses every exit Google places in Russia, so this tunnel does not ask Gemini at all.
     Leave out one of the two."
  if [ "$DENY_REGIONS_SET" = 1 ]; then
    case " $DENY_REGIONS " in
      *" RU "*) conflict "--seek-gl-ru ($SEEK_FROM) with --deny-regions '$DENY_REGIONS', which denies RU — the very
     verdict searched for. Leave RU out of it, or leave --deny-regions out: while searching
     it is not consulted." ;;
    esac
  fi
fi
if [ -n "$CONFLICTS" ]; then
  [ "$UPDATE" = 1 ] && CONFLICTS="$CONFLICTS
   They are stored in $ENVF — by an older install or by hand: install afresh with
   the flags you mean."
  die "these settings contradict each other:$CONFLICTS
   Nothing was changed."
fi

# On a reinstall our own container holds the port — that is not a conflict.
SOCKS_HOLDER=""
if [ "$MODE" = socks ]; then
  SOCKS_HOLDER="$(port_conflict "$SOCKS_PORT" "$BIND")" || die "could not inspect SOCKS port $SOCKS_PORT"
fi
if [ -n "$SOCKS_HOLDER" ]; then
  if [ "$SOCKS_HOLDER" = "container '$NAME'" ]; then
    say "port $SOCKS_PORT held by the existing '$NAME' container — reinstalling over it"
  else
    ALT="$(free_port $((SOCKS_PORT + 1)) "$BIND")" || die "could not inspect alternative ports"
    die "SOCKS port $SOCKS_PORT is taken by ${SOCKS_HOLDER}.
       This port is the one xray's outbound dials, so it is never moved for you:
       a tunnel on a port nothing routes to looks healthy and carries no traffic.
       Re-run with --socks-port ${ALT:-<a free port>} and set the same port in the
       outbound, or free $SOCKS_PORT first."
  fi
fi

if [ "$MODE" = socks ] && [ "$PUBLISH_HTTP" = 1 ]; then
  HTTP_HOLDER="$(port_conflict "$HTTP_PORT" "$BIND")" || die "could not inspect HTTP port $HTTP_PORT"
  if [ -n "$HTTP_HOLDER" ] && [ "$HTTP_HOLDER" != "container '$NAME'" ]; then
    # HTTP_PORT_SET tracks explicit flags only; a stored disabled HTTP
    # port is valid, but an enabled one must not move on update.
    if [ "$UPDATE" = 1 ] || [ "$HTTP_PORT_SET" = 1 ]; then
      die "HTTP port $HTTP_PORT is taken by ${HTTP_HOLDER}.
       Choose another with --http-port N, or drop it entirely with --no-http."
    fi
    ALT="$(free_port $((HTTP_PORT + 1)) "$BIND")" || die "could not inspect alternative ports"
    if [ -n "$ALT" ]; then
      say "HTTP proxy port $HTTP_PORT is taken by ${HTTP_HOLDER} — running it on $ALT instead"
      HTTP_PORT="$ALT"
    else
      say "HTTP proxy port $HTTP_PORT is taken by ${HTTP_HOLDER} and no free port found — running SOCKS only"
      PUBLISH_HTTP=0
    fi
  fi
fi

# The packet path needs xray on host networking: it binds its connections to the tun
# device, which exists only in the host's namespace. With --socks, 127.0.0.1 in
# the outbound means "this container" unless xray runs on host networking.
XRAY_UNREACHED=0
XRAY_CT="$(docker ps --format '{{.Names}}' | grep -iE 'remnanode|xray' | head -1 || true)"
if [ -n "$XRAY_CT" ]; then
  NETMODE="$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$XRAY_CT" 2>/dev/null || echo '?')"
  if [ "$NETMODE" != "host" ]; then
    if [ "$MODE" = packet ]; then
      XRAY_UNREACHED=1
      echo
      echo "  !! container '$XRAY_CT' runs with NetworkMode=$NETMODE, not host."
      echo "     The packet path ($TUN_DEV) will NOT work from it: that device exists"
      echo "     only on the host. Put that container on the host's network, or install"
      echo "     with --socks: the SOCKS5 is reachable from it."
      echo
    elif [ "$BIND" = "127.0.0.1" ]; then
      echo
      echo "  !! container '$XRAY_CT' runs with NetworkMode=$NETMODE, not host."
      echo "     127.0.0.1:$SOCKS_PORT will NOT be reachable from xray."
      echo "     Drop --bind-loopback: the default gateway address is reachable"
      echo "     from both, and needs no change to that container."
      echo
    fi
  fi
fi

if [ -z "$DEVICE_REGION" ]; then
  # Several probes, because ifconfig.co challenges datacenter IPs. -4: unflagged, curl
  # prefers AAAA and reports an address the traffic does not leave from.
  for probe in https://ipinfo.io/country \
               https://api.country.is \
               https://ifconfig.co/country-iso ; do
    DEVICE_REGION="$(curl -4 -fsS --max-time 8 "$probe" 2>/dev/null \
                     | grep -oE '\b[A-Z]{2}\b' | head -1 || true)"
    [ -n "$DEVICE_REGION" ] && break
  done
  [[ "$DEVICE_REGION" =~ ^[A-Z]{2}$ ]] || DEVICE_REGION="US"
fi

if [ "$MODE" = packet ]; then
  PATH_DESC="packet=$TUN_DEV $TUN_ADDR $TUN_ADDR6"
else
  if [ "$PUBLISH_HTTP" = 1 ]; then HTTP_DESC="$BIND:$HTTP_PORT"; else HTTP_DESC="off"; fi
  PATH_DESC="socks=$BIND:$SOCKS_PORT  http=$HTTP_DESC"
fi
say "vps-psiphon $VERSION  image=$IMAGE  egress=${EGRESS_REGION:-auto}  device=$DEVICE_REGION  $PATH_DESC"
[ "$UPDATE" = 1 ] && say "--update: restoring settings for the selected path from $ENVF"
[ "$SEEK_GL_RU" = 1 ] && say "seeking an exit Google places in Russia (--seek-gl-ru): any other verdict rotates, Gemini is not asked"

say "pulling image"
pull_ref="$(img_canon "$IMAGE")"
docker pull -q "$pull_ref" >/dev/null
docker image inspect -f '{{index .RepoDigests 0}}' "$pull_ref" 2>/dev/null \
  | sed 's/^/    deployed digest: /' || true

# Default ACLs on /opt can override umask. Set the mode on creation, not
# afterwards: never chmod an existing, possibly untrusted instance directory.
[ -d "/opt/$P" ] || mkdir -m 0755 "/opt/$P"
trusted_parent "/opt/$P" || die "unsafe instance directory /opt/$P"

# --------------------------------------------------------- curl-impersonate --
# With --impersonate-gemini the Gemini check sends its page request and its message with a
# browser's TLS handshake; with --impersonate-youtube the YouTube check opens its pages so.
# The build is the latest release of lexiforest/curl-impersonate, checked against the
# sha256 digest GitHub publishes for the asset. Both are read from github.com, not from
# the API: the API's anonymous limit is 60 requests an hour per address, and an exit
# shares its address with everything its users run, so others can spend it. Fetched
# before replacing the previous configuration or service.
CI_DIR="/opt/$P/curl-impersonate"
CI_REPO=lexiforest/curl-impersonate
# A known-good release, taken when the latest cannot be read, fetched, verified or run.
# Its digests are written here, so neither a change to GitHub's release page nor a newer
# release that is renamed or broken stops the install. Google's flag answers any
# browser's handshake, so an older Chrome serves as well as the newest.
CI_PIN=v2.3.2
ci_pin_sum() {
  case "$1" in
    aarch64-linux-gnu)   echo 35a351db883f5ce82945bd8280c727b08e27aa48594d4eb9e091d8c80e936d52 ;;
    aarch64-linux-musl)  echo 1519bcee11f9c93a7ed95026bd951d53e8c7cd093f3ac53651b143e5a1e2098f ;;
    arm-linux-gnueabihf) echo a5bc29ea22c15286d8cecfed601cd222f569cd734a8d17232aece7bea0e6fe42 ;;
    i386-linux-gnu)      echo c15fd50d8f1e3811c9a048942505ec476aad0aa432d5f2aebcd63ccb1ebcac16 ;;
    riscv64-linux-gnu)   echo 23089329bdd51fb29d5d2ae730fbe5933b117b4f6e9734569a931b2b1813106f ;;
    x86_64-linux-gnu)    echo bc9bd2522fe1850dd54c0fff189c8dd606df3f222ab2a905f2dd255123c3f495 ;;
    x86_64-linux-musl)   echo ce79849f3be2e15d06364f89aeebb901b6be7b48947e2af8dae0616bbc87731f ;;
  esac
}

# Downloads release $1's asset $2, checks it against sha256 $3 and puts it in place;
# on failure prints why and returns 1, leaving the installed build untouched.
ci_fetch() {
  local tag="$1" asset="$2" sum="$3" tmp
  tmp="$(mktemp -d)" || { echo "no temp dir"; return 1; }
  if ! curl -fsSL --max-time 300 -o "$tmp/$asset" \
       "https://github.com/$CI_REPO/releases/download/$tag/$asset"; then
    rm -rf "$tmp"; echo "could not download $asset"; return 1
  fi
  if [ "$(sha256sum "$tmp/$asset" | cut -d' ' -f1)" != "$sum" ]; then
    rm -rf "$tmp"; echo "$asset does not match its sha256"; return 1
  fi
  # Never inherit archive owners or write bits. Inspect before executing
  # even the version probe and before creating links into another instance.
  if ! mkdir "$tmp/x" || ! (umask 022; tar --no-same-owner --no-same-permissions -xzf "$tmp/$asset" -C "$tmp/x") ||
     ! trusted_build "$tmp/x" || ! "$tmp/x/curl-impersonate" --version >/dev/null 2>&1; then
    rm -rf "$tmp"; echo "$asset holds no working curl-impersonate with a Chrome profile"; return 1
  fi
  if ! printf '%s\n' "$tag" > "$tmp/x/VERSION" ||
     ! rm -rf "${CI_DIR:?}.new" || ! mv -T "$tmp/x" "$CI_DIR.new" ||
     ! rm -rf "${CI_DIR:?}" || ! mv -T "$CI_DIR.new" "$CI_DIR"; then
    rm -rf "$tmp"; echo "could not install the verified build"; return 1
  fi
  rm -rf "$tmp"
  echo "$tag ($asset, sha256 ${sum:0:12}…)"
}

impersonate_install() {
  local arch libc tag="" sum="" why pin out
  case "$(uname -m)" in
    x86_64|amd64)  arch=x86_64 ;;
    aarch64|arm64) arch=aarch64 ;;
    armv7l)        arch=arm ;;
    i?86)          arch=i386 ;;
    riscv64)       arch=riscv64 ;;
    *) echo "no build is published for $(uname -m)"; return 1 ;;
  esac
  # Not a pipe into grep -q: musl's ldd exits 1, and under pipefail that hides the match.
  case "$(ldd --version 2>&1 || true)" in
    *musl*) libc=linux-musl ;;
    *)      libc=linux-gnu ;;
  esac
  [ "$arch" = arm ] && libc=linux-gnueabihf

  # The latest release redirects to its tag; the tag's asset list names each asset's
  # digest in the label of its copy button. Page markup, not an API contract: if GitHub
  # changes it, the digest is not found and the pinned release is taken.
  tag="$(curl -fsSI --max-time 20 "https://github.com/$CI_REPO/releases/latest" 2>/dev/null \
         | tr -d '\r' | sed -n 's#^[Ll]ocation: .*/releases/tag/##p' | head -1 || true)"
  if [[ "$tag" =~ ^v[0-9]+(\.[0-9]+)+$ ]]; then
    sum="$(curl -fsS --max-time 20 "https://github.com/$CI_REPO/releases/expanded_assets/$tag" \
           2>/dev/null | grep -oE "sha256:[0-9a-f]{64}\" aria-label=\"Copy to clipboard digest for curl-impersonate-$tag.$arch-$libc.tar.gz\"" \
           | head -1 | cut -c8-71 || true)"
  fi
  if [ -n "$tag" ] && [ -n "$sum" ]; then
    why="$(ci_fetch "$tag" "curl-impersonate-$tag.$arch-$libc.tar.gz" "$sum")" && { echo "$why"; return 0; }
  else
    why="could not read the latest release${tag:+ ($tag)} or its digest for $arch-$libc"
  fi

  pin="$(ci_pin_sum "$arch-$libc")"
  [ -n "$pin" ] || { echo "$why; no pinned build for $arch-$libc either"; return 1; }
  if out="$(ci_fetch "$CI_PIN" "curl-impersonate-$CI_PIN.$arch-$libc.tar.gz" "$pin")"; then
    echo "$out — the pinned release, as the latest failed: $why"; return 0
  fi
  echo "$why; the pinned $CI_PIN failed too: $out"; return 1
}
reuse_impersonate() {
  local peer
  [ ! -e "$CI_DIR" ] || return 1
  for peer in /opt/vps-psiphon*/curl-impersonate; do
    [ "$peer" != "$CI_DIR" ] && trusted_build "$peer" || continue
    if cp -al "$peer" "$CI_DIR" 2>/dev/null && trusted_build "$CI_DIR"; then
      echo "reused $(cat "$CI_DIR/VERSION" 2>/dev/null || echo build) via hardlink from $peer"
      return 0
    fi
    rm -rf "${CI_DIR:?}"
  done
  return 1
}
if [ "$IMPERSONATE_YOUTUBE" = 1 ] || [ "$IMPERSONATE_GEMINI" = 1 ]; then
  if CI_MSG="$(reuse_impersonate)"; then
    say "curl-impersonate $CI_MSG"
  else
    say "fetching curl-impersonate"
    if CI_MSG="$(impersonate_install)"; then
      say "curl-impersonate $CI_MSG"
    elif trusted_build "$CI_DIR"; then
      say "!! curl-impersonate: $CI_MSG — keeping the installed $(cat "$CI_DIR/VERSION" 2>/dev/null || echo build)"
    else
      die "curl-impersonate: $CI_MSG.
       --impersonate-youtube and --impersonate-gemini need it, so nothing was
       installed. Re-run later, or run without them."
    fi
  fi
fi

# ------------------------------------------------------------------ install --
[ -d "$CONF_DIR" ] || mkdir -m 0755 "$CONF_DIR"
# A changed region also drops the client's cached servers, as `vps-psiphon region` does.
OLD_REGION="__none__"
[ -r "$ENVF" ] && OLD_REGION="$(sed -n 's/^EGRESS_REGION=//p' "$ENVF")"
if [ "$OLD_REGION" != "__none__" ] && [ "$OLD_REGION" != "$EGRESS_REGION" ]; then
  stop_client "$P" "$CONF_DIR" "$old_name" || die "cannot stop $P; leaving the active config untouched"
  say "egress region ${OLD_REGION:-auto} -> ${EGRESS_REGION:-auto}: clearing cached config"
  rm -rf "${CONF_DIR:?}"/*
fi
chown 1000:1000 "$CONF_DIR"

# What was not given — or, with --update, not stored — takes its default.
[ "$DENY_REGIONS_SET" = 1 ] || [ "${DENY_STORED:-0}" = 1 ] || DENY_REGIONS="$DENY_REGIONS_DEFAULT"
[ -n "$BULK_TEST_MB" ] || BULK_TEST_MB=2
[ -n "$TUNNEL_POOL" ] || TUNNEL_POOL=1
[ -n "$MIN_THROUGHPUT" ] || MIN_THROUGHPUT=800

# A country both requested and denied rotates forever. Not while searching: there the
# deny-list is not consulted.
[ "$SEEK_GL_RU" = 1 ] || for r in ${EGRESS_REGION:-} ${REGION_POOL:-}; do
  case " $DENY_REGIONS " in
    *" $r "*) say "!! '$r' is both requested and denied — every exit there will be rejected" ;;
  esac
done

# A moved address leaves the panel's outbound dialing one nobody listens on — a tunnel
# that reads healthy and carries nothing. Warned here and again beside the outbound.
#
# A path that goes away does the same. An install before 2.0 had both, and the owner has
# named the one to keep; a later one without --socks goes back to the default.
PATH_GONE=""
if [ "$OLD_INSTALL" = 1 ] && [ "$OLD_MODE" != "$MODE" ]; then
  if [ "$MODE" = packet ]; then PATH_GONE="the SOCKS5"; PATH_OLD="$(stored BIND):$(stored SOCKS_PORT)"
  elif [ -n "$(stored TUN_ADDR)" ]; then PATH_GONE="the packet path"; PATH_OLD="$(stored TUN_ADDR)"; fi
fi
if [ -n "$PATH_GONE" ]; then
  echo
  printf '\033[1;33m  !! %s of this instance (%s) goes away\033[0m\n' "$PATH_GONE" "$PATH_OLD"
  echo "     An xray outbound that uses it will carry nothing until you replace it with"
  echo "     the one printed at the end of this run."
  echo
fi
OLD_BIND=""
[ "$MODE" = socks ] && [ -r "$ENVF" ] && OLD_BIND="$(sed -n 's/^BIND=//p' "$ENVF")"
BIND_CHANGED=0
if [ -n "$OLD_BIND" ] && [ "$OLD_BIND" != "$BIND" ]; then
  BIND_CHANGED=1
  echo
  printf '\033[1;33m  !! listening address changes: %s -> %s\033[0m\n' "$OLD_BIND" "$BIND"
  echo "     xray still dials $OLD_BIND, and will carry nothing until you change it."
  echo "     Update the outbound printed at the end of this run."
  echo "     To stay where you are instead: re-run with --bind $OLD_BIND"
  echo
fi
OLD_SOCKS=""
[ "$MODE" = socks ] && [ -r "$ENVF" ] && OLD_SOCKS="$(sed -n 's/^SOCKS_PORT=//p' "$ENVF")"
SOCKS_CHANGED=0
if [ -n "$OLD_SOCKS" ] && [ "$OLD_SOCKS" != "$SOCKS_PORT" ]; then
  SOCKS_CHANGED=1
  echo
  printf '\033[1;33m  !! SOCKS port changes: %s -> %s\033[0m\n' "$OLD_SOCKS" "$SOCKS_PORT"
  echo "     xray still dials port $OLD_SOCKS, and will carry nothing until you change it."
  echo "     Update the outbound printed at the end of this run."
  echo "     To stay where you are instead: re-run with --socks-port $OLD_SOCKS"
  echo
fi

# The settings of the one path this instance has: nothing is written that nothing reads.
if [ "$MODE" = packet ]; then
  PATH_ENV="# The packet path: whatever xray binds to the tun device TUN_DEV, and whatever leaves from
# TUN_ADDR or TUN_ADDR6, goes into that device, by rules that point at the routing table
# TUN_TABLE. Derived from the instance number.
MODE=packet
TUN_DEV=$TUN_DEV
TUN_ADDR=$TUN_ADDR
TUN_ADDR6=$TUN_ADDR6
TUN_TABLE=$TUN_TABLE"
else
  PATH_ENV="# The SOCKS5, and an HTTP proxy beside it unless PUBLISH_HTTP is 0.
MODE=socks
BIND=$BIND
SOCKS_PORT=$SOCKS_PORT
HTTP_PORT=$HTTP_PORT
PUBLISH_HTTP=$PUBLISH_HTTP
# Tunnels the client keeps open at once (Psiphon's TunnelPoolSize), 1-32, all in one
# country. New connections spread over them, which divides a heavy load. The watchdog
# judges the country and the rate of every tunnel by its exit address; a rotation restarts
# them all. The price: one user leaves from several addresses at once.
TUNNEL_POOL_SIZE=$TUNNEL_POOL"
fi

# Unquoted heredoc, for the values — so nothing below may contain a backtick or a
# dollar sign that is not meant to expand.
env_tmp="$(mktemp "$ENVF.tmp.XXXXXX")"
cat > "$env_tmp" <<EOF
# $P — written by psiphon_install.sh $VERSION
#
# A fresh install writes this file anew from its flags; \`$P update\` keeps it, edits
# by hand included (except for the former 4 and 8 MB download defaults).
# NOTE: this file is sourced by the shell, so any value containing spaces MUST be
# quoted. Unquoted, everything after the first space is run as a command.
VERSION=$VERSION
INSTANCE=$INSTANCE
IMAGE=$IMAGE
# Container ceilings, so a reboot applies what this run settled on.
MEM_LIMIT=$MEM_LIMIT
PIDS_LIMIT=$PIDS_LIMIT
LOG_MAX_SIZE=$LOG_MAX_SIZE
LOG_MAX_FILE=$LOG_MAX_FILE
NAME=$NAME
$PATH_ENV
TUN_TAG=$TUN_TAG
OUT_TAG=$OUT_TAG
# Optional Telegram alerts; empty = off, and both halves are required. The token is the
# bot's, so this file is chmod 0600 below. The watchdog sends alerts directly, never
# through the tunnel: an alert about a dead tunnel must not depend on it.
TG_TOKEN='$TG_TOKEN'
TG_CHAT='$TG_CHAT'
TG_THREAD='$TG_THREAD'
TG_LANG=$TG_LANG
TG_ALERTS=$TG_ALERTS
# Services the exit is for, fetched through the tunnel on every check. A 403 or 451 from
# any of them rotates at once: Google refuses single Psiphon exits per service while the
# other checks read green. '' turns it off. Space separated; quoted because it is sourced.
PROBE_URLS='$PROBE_URLS'
# Prometheus metrics, written after every check for node_exporter's textfile collector.
# Empty = off. A scrape reads a renamed file, never half of one.
METRICS_DIR='$METRICS_DIR'
GEMINI_STALE_CHECKS=$GEMINI_STALE_CHECKS
EGRESS_REGION=$EGRESS_REGION
DEVICE_REGION=$DEVICE_REGION
CONF_DIR=$CONF_DIR
# FAIL_THRESHOLD slow checks in a row rotate a slow tunnel; a dead or stalled tunnel,
# a country failure and a Gemini refusal rotate at once. In a row, not within a window:
# at the floor a degraded tunnel fails every check, while a passing check between two
# slow ones is mostly load swinging in the evening — and a good exit, once rotated away,
# is hard to win back. 1 is the turbo mode, set by --turbo: the first slow check rotates,
# the first check of a new tunnel included. There is no cooldown: the count starts at
# zero after a rotation. A cooldown could only delay a rotation, never prevent one, and
# the exit it held was a known-bad one.
FAIL_THRESHOLD=$FAIL_THRESHOLD
# Countries to rotate through, space separated; empty keeps rotations inside
# EGRESS_REGION. A retry then draws on another country's servers.
REGION_POOL='$REGION_POOL'
# Countries the exit must never be in, per Google's verdict. Checked first, in every
# mode but SEEK_GL_RU=1, where nothing but RU passes. Empty disables it.
DENY_REGIONS='$DENY_REGIONS'
# Minimum throughput, KB/s; 0 disables. It judges the download below, counted from its
# first byte on; at BULK_TEST_MB=0 there is no download, and no rate is judged. One floor
# for every node: on the YouTube page, judged before the download existed, 800 came from
# replaying three nodes' logged history through the window rule — none would have rotated
# at 800, the slowest twice at 1000 — while a real collapse trips it on the second check
# at 600 and at 1000 alike. Lower it only for a node whose own history shows it cannot
# reach it. 800 KB/s is 6.6 Mbit/s, a steady 1080p. Raise it only for YouTube in 1440p,
# to 2000, 16 Mbit/s, for example: more tunnels are rotated then. Through far exits,
# like JP and SG from Europe, a much higher floor wants a larger BULK_TEST_MB, see the README.
MIN_THROUGHPUT_KBPS=$MIN_THROUGHPUT
# Size, MB, of the watchdog's throughput download — Cloudflare's speed test, which sends
# exactly that many bytes and names the exit in a header. The rate counts from the first
# byte: a busy tunnel queues, and every first byte waits, seconds at times, while a
# download that is already flowing still runs fast. The wait is logged, not judged. The
# size has to outlast the start: through a far exit a new tunnel gains speed for a second
# or two, and a small download sees little else. Of 21 new tunnels to JP and SG, all
# sound, 1 MB read 17 below the floor of 800, and 2 MB none; at a floor of 2000, 2 MB read
# all of them below it, 4 MB 3, and 8 MB none. Tunnels slow under a load 2 MB caught as
# often as 4 did. About 18 GB a month at 2 MB every 5 minutes; 0 turns the check for a
# slow tunnel off, at no extra traffic — for a host whose traffic is metered or scarce.
# The page is no substitute: in 146591 checks that measured both, it read below the floor
# 17023 times, and in 78% of those the download of the same check was above it.
BULK_TEST_MB=$BULK_TEST_MB
# 1: the watchdog opens the page of a current YouTube video with curl-impersonate,
# installed in /opt/$P/curl-impersonate, so it carries a browser's TLS handshake, and
# rotates at once if Google sends it to its captcha on www.google.com/sorry. 0: YouTube's
# captcha is not watched. Set by --impersonate-youtube.
IMPERSONATE_YOUTUBE=$IMPERSONATE_YOUTUBE
# 1: the Gemini check sends its page request and its message with curl-impersonate, so
# both carry a browser's TLS handshake. Google can flag an exit for browsers alone:
# Gemini then sends them to a captcha on www.google.com, and where that host does not
# leave through this tunnel the captcha cannot be solved. A redirect of the page to it
# rotates at once; of the anonymous message alone, it is only logged. 0: plain curl,
# which that flag lets through. Set by --impersonate-gemini. curl-impersonate is
# installed while either of the two is on.
IMPERSONATE_GEMINI=$IMPERSONATE_GEMINI
# 1: the watchdog looks for an exit Google places in Russia ("GL":"RU" in YouTube's page
# source) and keeps it; any other verdict rotates at once, and neither DENY_REGIONS nor
# the mismatch with the server's country is asked. Gemini refuses every such exit, so it
# is not asked either: a tunnel in this mode is for YouTube alone. Best with
# IMPERSONATE_YOUTUBE=1. Set by --seek-gl-ru.
SEEK_GL_RU=$SEEK_GL_RU
# 0: no watchdog (--no-watchdog). Kept here so that \`$P update\` keeps it.
WATCHDOG=$WATCHDOG
EOF
# Retire only old collector files. Keep pending paths as comments in the
# same atomic write so a failed restart/verification can be retried safely.
if [ "$OLD_INSTALL" = 1 ]; then
  {
    sed -n 's|^# retire-metrics: ||p' "$ENVF"
    [ -z "$OLD_METRICS_DIR" ] || echo "$OLD_METRICS_DIR"
  } | sort -u | while IFS= read -r dir; do
    [[ "$dir" =~ ^/[A-Za-z0-9._/-]+$ && "/$dir/" != */../* ]] || die "invalid pending metrics directory"
    # An existing collector may be spelled with or without a trailing slash.
    if [[ "$WATCHDOG" = 0 || ! "$dir" -ef "$METRICS_DIR" ]]; then echo "# retire-metrics: $dir"; fi
  done >> "$env_tmp"
fi
chmod 600 "$env_tmp"
# If stopping or removing the old packet path fails, a retry still sees
# the original ownership data. A failure later cannot strand that device.
if [ "$MODE" = socks ] && [ "$OLD_PACKET" = 1 ]; then
  stop_client "$P" "$CONF_DIR" "$old_name" || die "could not stop $P before removing its packet path"
  remove_packet_path "$OLD_MODE" || die "could not remove packet path; old settings retained"
fi
mv -f "$env_tmp" "$ENVF"
env_tmp=""; resume_timer=0

# Before 1.4 a docker-proxy could outlive the container and hold a published port, and a
# pre-start sweeper cleared it. Nothing is published now; the sweeper goes.
rm -f "/usr/local/sbin/$P-prestart"

# ---- launcher ---------------------------------------------------------------
put "/usr/local/sbin/$P-run" <<'RUN'
#!/usr/bin/env bash
# Foreground container launcher; systemd owns the lifecycle.
set -euo pipefail
# include packet guards
trusted_parent /opt/@P@ || { echo "@P@-run: unsafe instance directory" >&2; exit 1; }
# include settings
unset INSTANCE NAME CONF_DIR TUN_DEV TUN_TABLE TUN_ADDR TUN_ADDR6
load_settings /etc/default/@P@ || exit 1
# Systemd stop, restart and uninstall share one ownership check. Use the ID
# inspected, never a name that another container could acquire in the meantime.
[[ "${INSTANCE:-}" = @N@ && "${CONF_DIR:-}" = /opt/@P@/config && ! -L "$CONF_DIR" && "${NAME:-}" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || {
  echo "@P@-run: invalid container identity or /config directory" >&2; exit 1
}
case "${1:-}" in ''|--stop|--remove) ;; *) echo 'unknown launcher command' >&2; exit 1 ;; esac
if [ -z "${1:-}" ] && [ "$MODE" = packet ]; then
  packet_guard @P@ @N@ 1 start || { echo "@P@-run: packet path conflict" >&2; exit 1; }
fi
id="$(owned_container "$NAME" "$CONF_DIR")" || exit 1
if [ -n "$id" ]; then
  if [ "${1:-}" = --stop ]; then exec docker stop -t 10 "$id"; fi
  docker rm -f "$id" >/dev/null
fi
[ -z "${1:-}" ] || exit 0

LISTEN=""
if [ "$MODE" = packet ]; then
  # The packet path. The device is persistent and owned by the client's user, so the client
  # opens it unprivileged and it outlives a restart: a rotation changes the tunnel behind
  # it, not the device xray binds its connections to. xray binds them to the device itself
  # (sockopt.interface), so they can leave through nothing else: without the device they
  # fail (No such device), and an IPv6 connection without a route here fails too (Network
  # is unreachable) — never through the host's own route. A mark or a source address
  # would fall through to the main table and leave from the host's address whenever the
  # rule is missing: after a reboot until this runs, after an uninstall (measured
  # 2026-12-19). Only traffic bound to the device or leaving from its addresses is routed
  # into it — never a default route, see TUN_DEV in the installer. The rule by source
  # address serves an outbound from 2.1 that binds to TUN_ADDR, and the replies pass the
  # reverse-path check by it. Idempotent: after a reboot it is built again, on every other
  # start it is already there.
  ip link show "$TUN_DEV" >/dev/null 2>&1 || ip tuntap add dev "$TUN_DEV" mode tun user 1000 group 1000
  ip addr replace "$TUN_ADDR/30" dev "$TUN_DEV"
  ip link set "$TUN_DEV" up
  install_rules() {
    local have
    have="$(packet_rules "$1" "$2")" || { echo "@P@-run: packet rule conflict" >&2; return 1; }
    grep -Fxq from <<<"$have" || ip "$1" rule add from "$2" lookup "$TUN_TABLE" pref "$TUN_TABLE"
    grep -Fxq oif <<<"$have" || ip "$1" rule add oif "$TUN_DEV" lookup "$TUN_TABLE" pref "$TUN_TABLE"
  }
  install_rules -4 "$TUN_ADDR"
  # Never replace a default. A v1.5 route without an explicit preferred
  # source already uses this device's sole IPv4 address.
  ensure_default() {
    local current
    current="$(ip "$1" -N route show table all exact default)"
    if ! awk -v t="$TUN_TABLE" -v d="$TUN_DEV" '
      {dev=""; table=""; for(i=1;i<NF;i++){if($i=="dev") dev=$(i+1); if($i=="table") table=$(i+1)}
       if (table==t && dev==d) found=1} END{exit !found}' <<<"$current"; then
      ip "$1" route add default dev "$TUN_DEV" src "$2" table "$TUN_TABLE"
    fi
  }
  ensure_default -4 "$TUN_ADDR"
  # IPv6 rides the same tunnel: whether it gets out is up to the Psiphon server, as on the
  # SOCKS5. nodad, so the address is usable at once rather than tentative for a second. On a
  # host with IPv6 turned off on the device the path carries IPv4 only, and an IPv6
  # connection bound to the device fails rather than leaving any other way.
  if [ -n "${TUN_ADDR6:-}" ] && [ "$(cat "/proc/sys/net/ipv6/conf/$TUN_DEV/disable_ipv6" 2>/dev/null)" = 0 ]; then
    ip -6 addr replace "$TUN_ADDR6/64" dev "$TUN_DEV" nodad
    install_rules -6 "$TUN_ADDR6"
    ensure_default -6 "$TUN_ADDR6"
  elif [ -n "${TUN_ADDR6:-}" ]; then
    echo "@P@-run: IPv6 is off on $TUN_DEV, so the packet path carries IPv4 only" >&2
  fi
  # The client's own dials leave through the public interface, bound to it.
  WAN="$(ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')"
  [ -n "$WAN" ] || { echo "@P@-run: no default IPv4 route, so no public interface to bind the client's dials to" >&2; exit 1; }
# Psiphon listens on an interface's first IPv4 address; no interface means 127.0.0.1.
elif [ "$BIND" != 127.0.0.1 ]; then
  LISTEN="$(ip -o -4 addr show 2>/dev/null | awk -v a="$BIND" '{split($4, x, "/"); if (x[1] == a) {print $2; exit}}')"
  first="$(ip -o -4 addr show dev "${LISTEN:-none}" 2>/dev/null | awk '{split($4, x, "/"); print x[1]; exit}')"
  if [ -z "$LISTEN" ] || [ "$first" != "$BIND" ]; then
    echo "@P@-run: $BIND is not the first IPv4 address of any interface; refusing to start" >&2
    exit 1
  fi
fi

# Psiphon's window per SOCKS5 connection, in 32 KB blocks. Its default, 4 (128 KB), caps one
# connection at about a window per round trip — ~20 Mbit/s over a 30 ms tunnel, however
# idle the tunnel is. Until 2.3 it was 32 (1 MB): behind eight downloads that never pause,
# a small request began to wait from 2 MB on. YouTube does pause: a player takes a piece
# at full speed and rests, and a few of the open connections move at once. Under such a
# load, up to 230 Mbit/s in one tunnel, 128 (4 MB, the most Psiphon accepts) kept a small
# request where it was and made one connection 2-3x faster, most of all through a far exit.
# The price is memory: a connection whose reader stalls holds up to a window here.
WINDOW=128
# The same window for the packet path — but there it is one for all its traffic together,
# since everything goes through a single SSH channel. Psiphon's default, 16 (512 KB), held
# a whole instance to 2.7-3.2 MB/s over a 120 ms tunnel, with one download or with four;
# 128 (4 MB, the most Psiphon accepts) carried 16-17 through the same exit, and a small
# request beside the four downloads waited no longer: 0.4-0.55 s against 0.6-0.65.
PACKET_WINDOW=128
# Never edit or follow a path supplied by the container's writable cache.
# Take the template from the pinned image as the client UID, prepare it in
# the root-owned parent, validate it, then replace the directory entry once.
template_dir="$(mktemp -d /opt/@P@/.template.XXXXXX)"
cfg="$template_dir/psiphon.config"
cleanup_template() {
  local cid
  if [ -s "$template_dir/id" ]; then
    cid="$(cat "$template_dir/id")"
    # timeout may have stopped only the docker client. Target just the
    # helper ID created for this invocation, never an instance by name.
    if [[ "$cid" =~ ^[0-9a-f]{64}$ ]]; then
      timeout -k 2 5 docker rm -f "$cid" >/dev/null 2>&1 || true
    fi
  fi
  rm -rf -- "$template_dir"
}
trap cleanup_template EXIT
# Read a sentinel byte beyond 1 MiB to distinguish EOF from a truncated template.
if ! timeout -k 3 30 docker run --rm --network none --user 1000:1000 \
       --memory "${MEM_LIMIT:-512m}" --pids-limit "${PIDS_LIMIT:-256}" --log-driver none \
       --cidfile "$template_dir/id" --entrypoint cat "$IMAGE" /etc/psiphon/psiphon.config \
       2>/dev/null | head -c 1048577 > "$cfg" || [ ! -s "$cfg" ] || [ "$(wc -c < "$cfg")" -gt 1048576 ]; then
  echo "@P@-run: missing, oversized or failed config template from $IMAGE" >&2; exit 1
fi
rm -f -- "$template_dir/id"
# A numeric top-level key: replaced where present, inserted after the opening brace if not.
setkey() {
  if grep -q "\"$1\"" "$cfg"; then
    sed -i -E "s/\"$1\"[[:space:]]*:[[:space:]]*[0-9]+/\"$1\": $2/" "$cfg"
  else
    sed -i "0,/{/s/{/{\n \"$1\": $2,/" "$cfg"
  fi
}
# A top-level key this launcher owns, kept on one line: its earlier line is dropped and
# the current value inserted after the opening brace.
setline() {
  sed -i "/^ *\"$1\": .*,\$/d" "$cfg"
  sed -i "0,/{/s/{/{\n \"$1\": $2,/" "$cfg"
}
# The proxies, on every start: a reinstall that moves a port or changes the path applies
# it without clearing the server list. On the packet path the client runs neither.
if [ "$MODE" = packet ]; then
  setline DisableLocalSocksProxy true
  setline DisableLocalHTTPProxy true
  setkey SSHPacketTunnelChannelWindowSize "$PACKET_WINDOW"
else
  setkey LocalSocksProxyPort "$SOCKS_PORT"
  setkey LocalHttpProxyPort "$HTTP_PORT"
  setkey SSHChannelWindowSize "$WINDOW"
  setline DisableLocalSocksProxy false
  setline DisableLocalHTTPProxy "$([ "${PUBLISH_HTTP:-1}" = 1 ] && echo false || echo true)"
fi
# Where the proxies listen. The image's template says "any", and on the host's network
# that is an open proxy on every address the host has.
setline ListenInterface "\"$LISTEN\""
# How many tunnels the client keeps at once; written every start, so a changed
# TUNNEL_POOL_SIZE applies from the next restart without clearing the server list. The
# packet path runs over exactly one: with a tun device the client refuses any other.
if [ "$MODE" = packet ]; then setkey TunnelPoolSize 1; else setkey TunnelPoolSize "${TUNNEL_POOL_SIZE:-1}"; fi
# The regions, from the env file on every start. The image's template carries "SG"
# and "IN", and the image replaces them only with a value that is not empty, so an
# empty EGRESS_REGION — auto — exited through Singapore. Psiphon reads an empty value
# as any country.
setline EgressRegion "\"${EGRESS_REGION:-}\""
setline DeviceRegion "\"${DEVICE_REGION:-}\""
# Psiphon's servers send every client tactics: settings for the client's network,
# applied on top of this file. They put in-proxy first: the first ten dials of every
# tunnel go through a volunteer's device over WebRTC, which is built for users whose
# networks block Psiphon's servers. An exit carries a whole host's traffic, and through
# a volunteer's link such a tunnel almost always died within minutes or crawled at a
# few hundred KB/s — a lottery on the volunteer's link, with few winning tickets — while
# a direct one carried megabytes a second for hours; each rotation drew in-proxy again. Tactics override this file, so the switch that holds is to turn them
# off. The protocol limit then stands: what Psiphon itself offered, minus in-proxy —
# and minus QUIC-OSSH. Under a load of video a QUIC tunnel failed its first check on
# speed three times as often as an SSH or OSSH one (60% against 19% of tunnels on five
# busy lanes over a month; on the busiest, 54 of 59), and the host's UDP buffer was not
# the cause. What is left goes over TCP.
setline DisableTactics true
setline LimitTunnelProtocols '["SSH", "OSSH", "TLS-OSSH", "SHADOWSOCKS-OSSH", "UNFRONTED-MEEK-OSSH", "UNFRONTED-MEEK-HTTPS-OSSH", "UNFRONTED-MEEK-SESSION-TICKET-OSSH", "FRONTED-MEEK-OSSH", "FRONTED-MEEK-HTTP-OSSH"]'
# Diagnostic notices are left at Psiphon's default, off. They are the only notices that
# name a tunnel's protocol, but on a busy exit they ran to some 25 MB a day, nearly all
# of it one line per failed user connection; the watchdog reads the protocol from the
# client's own store instead.

# Load-bearing: one ListenInterface, ours. A second one left behind, or "any", would
# open the proxies to the internet, so the client does not start unless the file says
# exactly what this launcher wrote.
if [ "$(grep -c '"ListenInterface"' "$cfg")" != 1 ] || ! grep -q "^ *\"ListenInterface\": \"$LISTEN\",\$" "$cfg"; then
  echo "@P@-run: psiphon.config does not carry ListenInterface \"$LISTEN\" alone; refusing to start" >&2
  exit 1
fi
chown 1000:1000 "$cfg"
mv -fT "$cfg" "$CONF_DIR/psiphon.config"
rmdir "$template_dir"
trap - EXIT

# On the host's network, unprivileged. The health check watches the path xray uses: the
# SOCKS port, or the tun device, whose carrier is up while the client holds it open. The
# image's own watches the HTTP port, which may be off.
if [ "$MODE" = packet ]; then
  HOST=(--device /dev/net/tun --health-cmd "grep -qx 1 /sys/class/net/$TUN_DEV/carrier")
  CLIENT=(-tunDevice "$TUN_DEV" -tunBindInterface "$WAN")
else
  HOST=(--health-cmd "netstat -ltn | grep -q ':${SOCKS_PORT} '")
  CLIENT=()
fi
exec docker run --rm --name "$NAME" \
  --network host --user 1000:1000 "${HOST[@]}" \
  --memory "${MEM_LIMIT:-512m}" --pids-limit "${PIDS_LIMIT:-256}" \
  --log-opt "max-size=${LOG_MAX_SIZE:-10m}" --log-opt "max-file=${LOG_MAX_FILE:-3}" \
  -v "${CONF_DIR}:/config" \
  --entrypoint psiphon "$IMAGE" \
  -config /config/psiphon.config ${CLIENT[@]+"${CLIENT[@]}"}
RUN
chmod 755 "/usr/local/sbin/$P-run"

# ---- region pool ------------------------------------------------------------
put "/usr/local/sbin/$P-advance-region" <<'ADV'
#!/usr/bin/env bash
# Advance EGRESS_REGION to the next country in REGION_POOL. Prints "old -> new" when
# it changes anything, silent when there is no pool.
#
# Only the env file is edited: the launcher writes the region from it into
# psiphon.config on every start.
set -uo pipefail
ENVF=/etc/default/@P@
# CLI and watchdog pass the locked open file description; a standalone call
# must acquire it before reading the current region too.
# include instance lock
open_instance_lock /run/@P@.lock || exit 1
flock -w 600 9 || exit 1
# include settings
load_settings "$ENVF" || exit 1
[ -n "${REGION_POOL:-}" ] || exit 0
[[ "$REGION_POOL" =~ ^[A-Z]{2}(\ [A-Z]{2})*$ ]] || exit 1

cur="${EGRESS_REGION:-}"; first=""; nxt=""; take=0
for r in $REGION_POOL; do
  [ -z "$first" ] && first="$r"
  if [ "$take" = 1 ]; then nxt="$r"; break; fi
  [ "$r" = "$cur" ] && take=1
done
# Outside the pool falls to the first entry, which also makes the last one wrap around.
[ -n "$nxt" ] || nxt="$first"
[ "$nxt" = "$cur" ] && exit 0

sed -i "s/^EGRESS_REGION=.*/EGRESS_REGION=$nxt/" "$ENVF" || exit 1
printf '%s -> %s\n' "${cur:-auto}" "$nxt"
ADV
chmod 0755 "/usr/local/sbin/$P-advance-region"

# ---- gemini check -----------------------------------------------------------
put "/usr/local/sbin/$P-gemini-check" <<'GEM'
#!/usr/bin/env bash
# Asks Gemini itself whether it serves this exit, and prints one line:
#   exit 0  ok            Gemini replied; the line names the place it puts us in
#   exit 1  REFUSED       error 1060: Gemini declines this address
#   exit 2  inconclusive  anything else — never grounds for a rotation
#   exit 3  CAPTCHA       with IMPERSONATE_GEMINI=1 only: Google sends a browser opening
#                         Gemini's page on this exit to its captcha on www.google.com/sorry
#   exit 4  DENIED        the message went to the captcha, so Gemini's verdict is out of
#                         sight, and Google Search places this exit in DENY_REGIONS
#   exit 5  ERROR         IMPERSONATE_GEMINI=1, but curl-impersonate is missing — a broken
#                         install, not a verdict; nothing is asked
# Logged out: the page is fetched for its session fields and cookies, then one message
# is sent and its answer awaited (two minutes at most), both by the path xray uses. Gemini
# can take a minute or more to answer: the packet path bears that silence, while through
# the SOCKS5 the connection has to be kept busy, see below.
#
# With IMPERSONATE_GEMINI=1 the page and the message both go by curl-impersonate as the
# newest Chrome it knows. Google can flag an exit for browsers alone: on one such exit, measured
# within a few minutes, every browser handshake (Chrome, Firefox, Safari) was redirected
# to the captcha, with or without a browser's headers, while plain curl got the page,
# with or without them — the handshake decides. A redirect of the page is a CAPTCHA; a
# redirect of the message only is logged, see below.
#
#   --direct  probe from this host's own address instead of through the tunnel, to
#             tell a burned exit apart from a refusal that follows the whole host.
set -uo pipefail
# include build guards
trusted_parent /opt/@P@ || { echo "@P@: unsafe instance directory" >&2; exit 1; }
# include settings
load_settings /etc/default/@P@ || exit 1
# The path xray uses. The packet path: bound to its address, which the routing rule sends
# into the tunnel; -4, as it carries IPv4 only.
hold=0
if [ "${1:-}" = --direct ]; then P=(--proxy '' -4)
elif [ "$MODE" = socks ]; then P=(--noproxy '' --socks5-hostname "$BIND:$SOCKS_PORT"); hold=1
else P=(--proxy '' -4 --interface "$TUN_ADDR"); fi
UA='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36'
d="$(mktemp -d)" || { echo "inconclusive (no temp dir)"; exit 2; }
trap 'rm -rf "$d"' EXIT
C=(-s "${P[@]}" -A "$UA" -H 'Accept-Language: en-US,en;q=0.9' -b "$d/jar" -c "$d/jar")

# The browser build sends its own coherent headers, so it gets no -A or -H of ours.
G=(curl "${C[@]}"); imp=0
# The same once more for a second request of one curl run: --next forgets every option.
N=("${C[@]}")
# The installer puts the build in place before it writes the flag, and stops if it
# cannot. Without it a check would only look like one, so it is an error, not a fallback.
if [ "${IMPERSONATE_GEMINI:-0}" = 1 ]; then
  ci=/opt/@P@/curl-impersonate
  trusted_build "$ci" || { echo "unsafe or missing curl-impersonate build" >&2; exit 5; }
  n="$(ls "$ci" 2>/dev/null | sed -n 's/^curl_chrome\([0-9][0-9]*\)$/\1/p' | sort -n | tail -1)"
  if [ -z "$n" ] || [ ! -x "$ci/curl-impersonate" ]; then
    echo "ERROR — impersonate-gemini is on, but no curl-impersonate build is in $ci: re-run the installer"; exit 5
  fi
  G=("$ci/curl_chrome$n" -s "${P[@]}" -b "$d/jar" -c "$d/jar"); imp=1
  N=(--compressed --impersonate "chrome$n" -s "${P[@]}" -b "$d/jar" -c "$d/jar")
fi

code="$("${G[@]}" --max-time 30 -o "$d/app" -D "$d/head" -w '%{http_code}' https://gemini.google.com/app 2>/dev/null || true)"
if [ "$imp" = 1 ] && [ "$code" = 302 ] &&
   grep -qiE '^location: *https://[^/]*google\.[a-z.]+/sorry/' "$d/head" 2>/dev/null; then
  echo "CAPTCHA — Google sends a browser on this exit to /sorry, Gemini not asked"; exit 3
fi
bl="$(grep -oE '"cfb2h":"[^"]+"' "$d/app" 2>/dev/null | head -1 | cut -d'"' -f4)"
sid="$(grep -oE '"FdrFJe":"[^"]+"' "$d/app" 2>/dev/null | head -1 | cut -d'"' -f4)"
if [ -z "$bl" ] || [ -z "$sid" ]; then
  echo "inconclusive (page answered ${code:-nothing}, without the session fields)"; exit 2
fi

U='https://gemini.google.com/_/BardChatUi/data/assistant.lamda.BardFrontendService/StreamGenerate'
H=(-H 'Content-Type: application/x-www-form-urlencoded;charset=utf-8'
   -H 'Origin: https://gemini.google.com' -H 'Referer: https://gemini.google.com/' -H 'X-Same-Domain: 1')

# The message went to the captcha, so Gemini's own verdict — a reply or 1060 — is out of
# sight. That is a blind spot: behind it can sit an exit Google places in a denied
# country, where Gemini tells a user signed in "this country isn't supported" while
# this check reads inconclusive. Google Search names the country it places the exit in,
# in the lang attribute of its page ("en-IR"), so it is asked here, and only here.
# Reported by zeroo011 (PR #6): on two exits whose message went to /sorry, Search read
# en-IR and en-RU, and Gemini refused a signed-in user there; on exits where Search read
# the expected country, Gemini served. A bare "en", as on US exits, names no country and
# judges nothing.
sorry_verdict() {
  local sc
  sc="$("${G[@]}" --max-time 25 'https://www.google.com/?hl=en' 2>/dev/null \
        | grep -oE '<html[^>]* lang="[a-z]{2,3}-[A-Z]{2}"' | head -1 | grep -oE '[A-Z]{2}"$' | tr -d '"')"
  case " ${DENY_REGIONS:-} " in
    *" ${sc:-none} "*) echo "DENIED — $1, and Google Search places this exit in $sc"; exit 4 ;;
  esac
  echo "inconclusive ($1; Google Search: ${sc:-no country})"; exit 2
}

M=("${H[@]}" -o "$d/out" -D "$d/mhead" --data-urlencode 'f.req=[null,"[[\"hi\"],null,null]"]'
   "$U?bl=${bl}&f.sid=${sid}&hl=en&_reqid=$(( RANDOM * 10 + 100000 ))&rt=c")
if [ "$hold" = 0 ]; then
  mcode="$("${G[@]}" --max-time 120 -w '%{http_code}' "${M[@]}" 2>/dev/null || true)"
else
  # Through the SOCKS5 Psiphon's servers close a connection on which no byte has moved for
  # 30 s, and Gemini can take a minute or more to answer. So a second request rides the
  # same HTTP/2 connection and keeps it busy: its body trickles one byte every 2 s until
  # the message's transfer is over (its -w line goes to stderr, unbuffered, into $d/w).
  # Google answers that request 400 once its body ends, and the answer is discarded.
  i=0
  while ! grep -q message-done "$d/w" 2>/dev/null && [ "$i" -lt 60 ]; do sleep 2; printf x; i=$((i + 1)); done |
    "${G[@]}" --parallel --max-time 130 -w '%{stderr}message-done %{http_code}\n' "${M[@]}" \
      --next "${N[@]}" "${H[@]}" -X POST -T - --max-time 130 -o /dev/null "$U?rt=c" \
      >/dev/null 2>"$d/w"
  mcode="$(sed -n 's/.*message-done \([0-9]*\).*/\1/p' "$d/w" | head -1)"
fi
# A browser's message sent to the captcha does not rotate by itself; only the Search
# country in sorry_verdict above can decide it. --impersonate-gemini exists
# for the captcha on the page: there Gemini sends a browser to /sorry before anything
# else, and in a split route, where www.google.com leaves from another address, that
# captcha cannot be solved — it locked users out of Gemini. The
# message is another matter. This check sends it anonymously, without an account, and
# on an exit where the anonymous message went to /sorry for hours on end, Gemini kept
# serving its users. So the message goes by the same browser handshake as
# the page, which is only consistent, but its /sorry decides nothing until it is shown to
# reach users. Pointed out by zeroo011 (PR #6): the message used to go by plain curl.
if [ "$imp" = 1 ] && [ "$mcode" = 302 ] &&
   grep -qiE '^location: *https://[^/]*google\.[a-z.]+/sorry/' "$d/mhead" 2>/dev/null; then
  sorry_verdict "the page passed; a browser's anonymous message was sent to /sorry"
fi

# 1060 decides first: a long answer can open with a frame that is not a reply. Served
# means a reply that names the place; 1096 trails every logged-out reply and says
# nothing. The code opens the error's array: once a bare [1060], now [1060,null,"…"].
errs="$(grep -oE 'BardErrorInfo",\[[0-9]+' "$d/out" 2>/dev/null | grep -oE '[0-9]+' | sort -u | tr '\n' ' ')"
case " $errs " in
  *" 1060 "*) echo "REFUSED — Gemini declines this exit (error 1060, no reply)"; exit 1 ;;
esac
where="$(grep -oE '\\"[^"\\]+\\",\\"SWML_DESCRIPTION' "$d/out" 2>/dev/null | head -1 | cut -d'"' -f2 | tr -d '\\')"
[ -n "$where" ] && { echo "ok — Gemini replies, and places this exit in $where"; exit 0; }
# A reply is a response candidate ("rc_…") carrying text. Upstream asks for a place as
# well, but Gemini does not name one everywhere: measured from a US datacenter on
# 2026-11-05, it answered "Hello! How can I help you today?" with no place, run after
# run — a served exit that a place rule calls inconclusive for good. A frame that is not
# a reply (the conversation's ids, its title) still settles nothing. The reply's head
# goes into the line, so an answer that is itself an error reads as one.
said="$(grep -oE 'rc_[0-9a-f]+\\",\\[\\"[^"\\]{1,60}' "$d/out" 2>/dev/null | tail -1 | sed 's/.*\[\\"//')"
# A reply that reads like a refusal in words is not counted as served: Gemini's refusal
# is error 1060, and a worded one is a form this check does not know, so it settles
# nothing — and leaves the stale-check alert armed — rather than passing as ok.
case "$(printf '%s' "$said" | tr '[:upper:]' '[:lower:]')" in
  *"not available"*|*"available in your"*|*unavailable*|*"your region"*|*"your country"*)
    echo "inconclusive (a reply that reads like a refusal: \"$said…\")"; exit 2 ;;
esac
[ -n "$said" ] && { echo "ok — Gemini replies (\"$said…\"), naming no place"; exit 0; }
if grep -q '"wrb.fr",null,"\[' "$d/out" 2>/dev/null; then
  echo "inconclusive (an answer without a reply${errs:+, error ${errs% }})"; exit 2
fi
# A message Google sends to its captcha gets a 302 page in place of an answer. Without
# IMPERSONATE_GEMINI it went by plain curl, and a captcha for curl's handshake says nothing about
# what a browser gets on this exit: told apart from silence in the journal, and decided
# only by the Search country in sorry_verdict above.
if grep -qiE 'https://[^/"]*google\.[a-z.]+/sorry/' "$d/out" 2>/dev/null; then
  sorry_verdict "StreamGenerate sent to /sorry"
fi
echo "inconclusive (no reply${errs:+, error ${errs% }})"; exit 2
GEM
chmod 755 "/usr/local/sbin/$P-gemini-check"

# ---- youtube check ----------------------------------------------------------
put "/usr/local/sbin/$P-youtube-check" <<'YTC'
#!/usr/bin/env bash
# Asks YouTube whether a browser on this exit is sent to Google's captcha, and prints one
# line:
#   exit 0  ok            a browser gets the page of a current video
#   exit 2  inconclusive  anything else — never grounds for a rotation
#   exit 3  CAPTCHA       a browser opening a current video on this exit is sent to the
#                         captcha on www.google.com/sorry
#   exit 5  ERROR         curl-impersonate is missing — a broken install, not a verdict;
#                         nothing is asked
# The watchdog runs it with IMPERSONATE_YOUTUBE=1 only. Both requests go by curl-impersonate
# as the newest Chrome it knows, by the path xray uses, like the watchdog's YouTube page.
#
# The video is the newest one on YouTube's own channel that is not a Short, read from the
# channel's feed at every run (about 17 KB). On one exit, asked five times over seven
# minutes, the page of a current video went to the captcha every time — for plain curl
# too — while the page of the oldest video on YouTube, asked four times in between, kept
# loading: a fixed old video would miss it. A Short is skipped because its page judges
# nothing: asked as /watch?v=, it answered 303 to /shorts/ on 13 of 30 requests (30 WARP
# accounts), and /shorts/ sent a visitor without cookies on to the consent page on each of
# those 13. The feed links a Short as /shorts/<id> and any other video as /watch?v=<id>.
# Only the response head of the video's page decides. A page that says "Sign in to confirm
# you're not a bot" is not the captcha and judges nothing: for a visitor without an
# account it showed on nearly every exit measured.
set -uo pipefail
# include build guards
trusted_parent /opt/@P@ || { echo "@P@: unsafe instance directory" >&2; exit 1; }
# include settings
load_settings /etc/default/@P@ || exit 1
# By the path xray uses, so the verdict is about what users get.
if [ "$MODE" = socks ]; then S=(--noproxy '' --socks5-hostname "$BIND:$SOCKS_PORT"); else S=(--proxy '' -4 --interface "$TUN_ADDR"); fi
ci=/opt/@P@/curl-impersonate
trusted_build "$ci" || { echo "unsafe or missing curl-impersonate build" >&2; exit 5; }
n="$(ls "$ci" 2>/dev/null | sed -n 's/^curl_chrome\([0-9][0-9]*\)$/\1/p' | sort -n | tail -1)"
if [ -z "$n" ] || [ ! -x "$ci/curl-impersonate" ]; then
  echo "ERROR — no curl-impersonate build is in $ci: re-run the installer"; exit 5
fi
G=("$ci/curl_chrome$n" -s "${S[@]}")
d="$(mktemp -d)" || { echo "inconclusive (no temp dir)"; exit 2; }
trap 'rm -rf "$d"' EXIT
SORRY='^location: *https://[^/]*(google\.[a-z.]+|youtube\.com)/sorry/'

"${G[@]}" --max-time 20 -D "$d/fhead" -o "$d/feed" \
  'https://www.youtube.com/feeds/videos.xml?channel_id=UCBR8-60-B28hp2BmDPdntcQ' 2>/dev/null
if grep -qiE "$SORRY" "$d/fhead" 2>/dev/null; then
  echo "CAPTCHA — Google sends a browser on this exit to /sorry (YouTube's feed)"; exit 3
fi
id="$(grep -oE '/watch\?v=[A-Za-z0-9_-]{11}"' "$d/feed" 2>/dev/null | head -1 | cut -c10-20)"
if [ -z "$id" ]; then
  fc="$(sed -n '1s/^HTTP[^ ]* \([0-9]*\).*/\1/p' "$d/fhead" 2>/dev/null)"
  echo "inconclusive (the feed answered ${fc:-nothing}, without a video that is not a Short)"; exit 2
fi

"${G[@]}" --max-time 20 -D "$d/whead" -o /dev/null "https://www.youtube.com/watch?v=$id" 2>/dev/null
if grep -qiE "$SORRY" "$d/whead" 2>/dev/null; then
  echo "CAPTCHA — Google sends a browser opening a current video on this exit to /sorry"; exit 3
fi
vc="$(sed -n '1s/^HTTP[^ ]* \([0-9]*\).*/\1/p' "$d/whead" 2>/dev/null)"
[ "$vc" = 200 ] && { echo "ok — a browser gets the page of a current video"; exit 0; }
echo "inconclusive (the video page answered ${vc:-nothing})"; exit 2
YTC
chmod 755 "/usr/local/sbin/$P-youtube-check"

# ---- watchdog ---------------------------------------------------------------
# The watchdog appends a few lines every five minutes, forever. copytruncate because it
# opens the file per line and holds nothing to signal.
if [ -d /etc/logrotate.d ]; then
  put "/etc/logrotate.d/$P" <<'LR'
/var/log/@P@-watchdog.log {
    weekly
    rotate 4
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
LR
fi

put "/usr/local/sbin/$P-watchdog" <<'WD'
#!/usr/bin/env bash
# Rotation triggers. Each rotates at the first failure except a slow tunnel (5), which
# waits for FAIL_THRESHOLD failures in a row — two, or one with --turbo:
#   1. tunnel dead       — nothing answers through it: packet-dead or socks-dead, by the
#      path the instance has.
#   2. denied country    — Google places the exit in DENY_REGIONS. Checked first. Not
#      asked with SEEK_GL_RU=1, nor is 3: there only trigger 10 judges the verdict.
#   3. country mismatch  — Google's verdict ("GL":"XX" in YouTube's page source) is not
#      the country Psiphon reports for the server. Such an address is one Google has
#      reclassified, and it breaks Google's AI services: of 59 exits measured in one
#      night, all 12 mismatched ones broke Gemini or AI Studio, while genuine US exits,
#      where both sides say US, all worked. The fault is the disagreement, not any
#      country — so there is no allow-list of verdicts.
#   4. stalled tunnel    — a small request is answered, yet YouTube's page does not
#      come at all. Judged by the absence of a response, so a captcha is not a stall.
#   5. slow tunnel       — the exit carries almost nothing. Psiphon picks its server
#      per tunnel, so a bad pick stays until something forces a reconnect. Judged
#      from the first check, which after a rotation comes as soon as the new tunnel
#      answers: on a test box, 123 fresh tunnels downloaded as fast in their first
#      second as 30 s later (median ratio 1.0), 15 of them 4 minutes later too (0.94).
#      Measured on a download of BULK_TEST_MB after its first byte, so a queue in a
#      busy tunnel is logged but not read as slowness. At 0 it is not judged at all: the
#      only rate left is the YouTube page's, and when that reads slow, it is wrong in 78%
#      of cases.
#   6. Gemini refuses    — asked at every check, like everything above, except with
#      SEEK_GL_RU=1, where every exit kept is one Gemini refuses; Gemini keeps a
#      geo-check of its own, and its answer about an exit can change while the tunnel
#      lasts. Error 1060 rotates at once, without waiting for a second failure.
#   7. Gemini captcha    — with IMPERSONATE_GEMINI=1 only: the Gemini check's page,
#      fetched with a browser's handshake, is redirected to www.google.com/sorry. Where
#      that host leaves from another address, the captcha cannot be solved, so it rotates
#      at once. No request is added: it is the page the Gemini check fetches anyway. Its
#      message goes with the same handshake, but a redirect of the message alone is only
#      logged.
#   8. denied behind the captcha — the Gemini check's message is sent to /sorry, which
#      hides Gemini's own verdict, and Google Search places the exit in DENY_REGIONS.
#      Search is asked only then. Rotates at once.
#   9. YouTube captcha   — with IMPERSONATE_YOUTUBE=1 only: the page of a current YouTube
#      video, opened with a browser's handshake, is redirected to www.google.com/sorry.
#      Rotates at once. Asked before Gemini: an exit it rotates is not asked further.
#  10. not RU            — with SEEK_GL_RU=1 only: Google's verdict about the exit is
#      readable and is not RU. Rotates at once. An unreadable verdict judges nothing.
# One rotation per timer invocation. Judge the replacement immediately but
# leave a persistent failure visible until the next timer, even in turbo mode.
# With a pool (TUNNEL_POOL_SIZE > 1) the country and the rate are judged for every tunnel,
# known by its exit: see pool_check. SOCKS is dead only when every tunnel is, the captcha
# and Gemini checks ride whichever tunnel takes their connection, and a rotation restarts
# the whole pool.
set -uo pipefail
# include build guards
trusted_parent /opt/@P@ || { echo "@P@: unsafe instance directory" >&2; exit 1; }
# include watchdog checks
# include metrics guard
# A running install or manual rotation owns this interval. On immediate
# recheck keep the same open file description across exec.
# include instance lock
open_instance_lock /run/@P@.lock || exit 1
flock -n -E 75 9 || { rc=$?; [ "$rc" = 75 ] && exit 0; exit "$rc"; }
# include settings
# include targets
unset INSTANCE CONF_DIR
load_settings /etc/default/@P@ || exit 1
if [ "${INSTANCE:-}" != @N@ ] || [ "${CONF_DIR:-}" != /opt/@P@/config ] || [ -L "$CONF_DIR" ]; then
  echo "@P@-watchdog: mismatched INSTANCE or CONF_DIR" >&2; exit 1
fi
[ "${WATCHDOG:-1}" = 1 ] || exit 0
LOG=/var/log/@P@-watchdog.log
STATE=/var/lib/@P@-watchdog.state
# By the path xray uses, so the verdict is about what users get.
if [ "$MODE" = socks ]; then S=(--noproxy '' --socks5-hostname "$BIND:$SOCKS_PORT"); else S=(--proxy '' -4 --interface "$TUN_ADDR"); fi
touch "$LOG" 2>/dev/null
log() { printf '%s %s\n' "$(date -Is)" "$*" >> "$LOG"; }

# Telegram, sent directly rather than through the tunnel: an alert about a dead tunnel
# must not depend on it. The token is part of the URL, so it reaches curl through a
# config on stdin — never argv, where any local user could read it in ps.
notify() {
  [ -n "${TG_TOKEN:-}" ] && [ -n "${TG_CHAT:-}" ] || return 0
  local text="$1"
  [ "${TG_LANG:-en}" != ru ] || text="$2"
  printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TG_TOKEN" \
    | curl --proxy '' -s -o /dev/null --max-time 10 -K - \
        --data-urlencode "chat_id=${TG_CHAT}" \
        ${TG_THREAD:+--data-urlencode "message_thread_id=${TG_THREAD}"} \
        --data-urlencode "text=@P@ @ $(hostname): $text" >/dev/null 2>&1 || true
}

# The watchdog keeps its technical reasons in the log, in English, so the journal stays
# greppable whichever language the alerts are in. Russian alerts render the reason here.
tg_reason_ru() {
  local reason="${1%%; also *}"
  local country="${reason#*Google sees }"
  local slow='^slow-tunnel \(([0-9]+) KB/s < ([0-9]+) KB/s floor( at exit ([a-fA-F0-9:.]+))?\)$'
  if [[ "$reason" =~ $slow ]]; then
    printf 'низкая скорость: %s КБ/с при минимуме %s КБ/с' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    if [ -n "${BASH_REMATCH[4]:-}" ]; then printf ', выход %s' "${BASH_REMATCH[4]}"; fi
  else
    case "$reason" in
      packet-dead)       printf 'пакетный туннель не отвечает' ;;
      not-gl-ru*)        printf 'регион по данным Google: %s' "${country%%;*}" ;;
      socks-dead)        printf 'SOCKS-прокси не ответил' ;;
      stalled-tunnel*)   printf 'туннель отвечает, но HTTP-ответа нет за 25 с' ;;
      denied-country*)   printf 'Google определил регион %s: он запрещён в настройках' "${country%% *}" ;;
      country-mismatch*) printf 'регион по данным Google: %s' "${country%%,*}" ;;
      refused-by-target*) printf 'сайт отказал в доступе через этот IP (%s)' "${reason#refused-by-target (}" ;;
      gemini-refused*)   printf 'Gemini отказал в доступе (код 1060)' ;;
      gemini-captcha*)   printf 'Google отправил браузер на капчу (/sorry), проверка Gemini' ;;
      gemini-denied*)    printf 'за капчей Google Search помещает выход в запрещённую страну' ;;
      youtube-captcha*)  printf 'YouTube отправил браузер на капчу (/sorry)' ;;
      *)                 printf 'см. журнал: vps-psiphon watchdog' ;;
    esac
  fi
  if [[ "$1" == *'; also '* ]]; then
    printf '; также: '
    tg_reason_ru "${1#*; also }"
  fi
}

# A switched-on impersonation without its build is a broken install. The installer never
# leaves one, so nothing here works around it: the watchdog stops, judges and rotates
# nothing, and its unit fails until the installer is run again.
if [ "${IMPERSONATE_YOUTUBE:-0}" = 1 ] || [ "${IMPERSONATE_GEMINI:-0}" = 1 ]; then
  ci=/opt/@P@/curl-impersonate
  if ! trusted_build "$ci"; then
    log "ERROR: impersonation is on, but no curl-impersonate build is in $ci — the watchdog does nothing until the installer is run again"
    echo "ERROR: no curl-impersonate build in $ci — re-run the installer" >&2
    exit 1
  fi
fi

# Every tunnel the client brings up, with its protocol: after a rotation, after the
# client's own reconnect inside a running container, after any restart. The client
# stores the parameters of each tunnel that connected, one record per server, with the
# time it connected and its protocol; the record outlives the container. Each tunnel is
# logged once. The first run after an install starts from the container's own start.
SEEN=/var/lib/@P@-watchdog.seen
# Protocol logging is advisory. Walk the client's writable cache without root
# privileges, never through links. O_PATH pins the inode before checking it;
# FIFO/device nodes are never opened for I/O. No helper means no log, not a
# failed health check. Keep CPU, bytes and timestamp conversions bounded.
tunnel_records() {
  command -v python3 >/dev/null || return 0
  timeout 5 python3 -I -S - "$CONF_DIR" 2>/dev/null <<'PYDB'
import os, re, stat, sys

if os.geteuid() == 0:
    os.setgroups([])
    os.setgid(1000)
    os.setuid(1000)
flags = os.O_PATH | os.O_NOFOLLOW
directory = os.open(sys.argv[1], flags | os.O_DIRECTORY)
for name in ("ca.psiphon.PsiphonTunnel.tunnel-core", "datastore"):
    directory = os.open(name, flags | os.O_DIRECTORY, dir_fd=directory)
fd = os.open("psiphon.boltdb", flags, dir_fd=directory)
info = os.fstat(fd)
if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
    sys.exit(0)
with open("/proc/self/fd/%d" % fd, "rb") as db:
    data = db.read(8 * 1024 * 1024)
pattern = rb'"LastUsedTimestamp":"([0-9T:.Z+-]{1,40})"[^{}]{0,600}"TunnelProtocol":"([A-Z0-9-]{1,64})"'
for ts, proto in sorted(set(re.findall(pattern, data)))[-128:]:
    print(ts.decode("ascii"), proto.decode("ascii"))
PYDB
}
log_tunnels() {
  local last="" max ts proto ns seen_tmp
  [ -r "$SEEN" ] && last="$(cat "$SEEN" 2>/dev/null)"
  if ! [[ "$last" =~ ^[0-9]+$ ]]; then
    last="$(date -d "$(docker inspect -f '{{.State.StartedAt}}' "${NAME:-@P@}" 2>/dev/null)" +%s%N 2>/dev/null)"
    [[ "$last" =~ ^[0-9]+$ ]] || return 0
    last=$(( last - 60000000000 ))
  fi
  max="$last"
  # Times carry nanoseconds of varying length, so they are compared as numbers.
  while read -r ns proto ts; do
    [ "$ns" -gt "$last" ] || continue
    log "tunnel up: $proto (connected at $ts)"
    [ "$ns" -gt "$max" ] && max="$ns"
  done < <(tunnel_records \
             | while read -r ts proto; do
                 printf '%s %s %s\n' "$(date -d "$ts" +%s%N 2>/dev/null || echo 0)" "$proto" "$ts"
               done | sort -n)
  seen_tmp="$(mktemp "${SEEN}.tmp.XXXXXX")" || return 1
  printf '%s\n' "$max" > "$seen_tmp" && mv -f "$seen_tmp" "$SEEN" || rm -f "$seen_tmp"
}

save_state() {
  local st_tmp
  st_tmp="$(mktemp "${STATE}.tmp.XXXXXX")" || return 1
  if ! printf 'fails=%s\nslow_streak=%s\ntunnel=%s\ngem_streak=%s\ngem_stale_seen=%s\n' \
      "$fails" "$slow_streak" "$started" "$gem_streak" "$gem_stale_seen" > "$st_tmp" || ! mv -f "$st_tmp" "$STATE"; then
    rm -f "$st_tmp"; return 1
  fi
}

fails=0; slow_streak=0; tunnel=""
gem_streak=0; gem_stale_seen=0
# shellcheck source=/dev/null
if [ -e "$STATE" ] || [ -L "$STATE" ]; then load_settings "$STATE" || exit 1; fi
# The state file is sourced: hold each value to the form this script writes, or start over.
[[ "${fails:-0}" =~ ^[0-9]{1,6}$ ]] || fails=0
[[ "${slow_streak:-0}" =~ ^[0-9]{1,6}$ ]] || slow_streak=0
[[ "${gem_streak:-0}" =~ ^[0-9]{1,6}$ ]] || gem_streak=0
case "${gem_stale_seen:-0}" in 0|1) ;; *) gem_stale_seen=0 ;; esac
# A check that settles nothing for many checks is itself a fault: upstream's check once
# stopped working for days when Gemini changed the frame of its refusal, every refusal
# read as "inconclusive", and nothing rotated. One alert per run of them.
[[ "${GEMINI_STALE_CHECKS:-}" =~ ^[0-9]{1,4}$ ]] && [ "$((10#${GEMINI_STALE_CHECKS}))" -ge 1 ] \
  && GEMINI_STALE_CHECKS=$((10#${GEMINI_STALE_CHECKS})) || GEMINI_STALE_CHECKS=18
log_tunnels

# The tunnel this check is about. A restart during the check — the installer, `rotate`,
# `region` — leaves readings that belong to neither tunnel, and a decisive failure among
# them would rotate the fresh one for nothing, so such a check is not judged.
started="$(docker inspect -f '{{.State.StartedAt}}' "${NAME:-@P@}" 2>/dev/null)"
# Failures belong to the tunnel they were counted on. Whatever restarted it — this
# watchdog's own rotation, the installer, `rotate`, `region`, systemctl — the fresh tunnel
# starts from zero instead of inheriting a slow reading that was never its own.
if [ "$tunnel" != "$started" ]; then fails=0; slow_streak=0; fi

alive=0; t204=""
# Retry once, so a check racing a (re)start does not log a failure that never was. Not for
# a new tunnel of this watchdog's own rotation that has not answered already: "once".
tries=2; [ "${1:-}" = once ] && tries=1
for attempt in $(seq "$tries"); do
  r204="$(curl -s -o /dev/null --max-time 20 "${S[@]}" -w '%{http_code} %{time_total}' \
          https://www.gstatic.com/generate_204 2>/dev/null || true)"
  [ "${r204%% *}" = "204" ] && { alive=1; t204="${r204##* }"; break; }
  [ "$attempt" -lt "$tries" ] && sleep 15
done

# A pool (TUNNEL_POOL_SIZE > 1, the SOCKS5 only): every tunnel is judged on its own. New
# connections are dealt out across the tunnels, so repeated requests reach each of them,
# and two answers name the exit they came through: YouTube's page carries the address it
# saw ("remoteHost") beside its verdict ("GL"), and Cloudflare's test download names it in
# a header (cf-meta-ip). A Psiphon server's address is often not its exit's, so a tunnel is
# known by its exit only. One bad tunnel fails the check; the rotation renews them all.
# Never issue a second, unbudgeted set of single-tunnel probes when an
# upstream stops reporting GL or exit addresses. Use the same samples.
declare -A PGL=() PKB=()
pool_check() {
  local want page g h code size first total ip k n hf bad="" slow="" responded=0
  # One budget for both passes. A large pool must not monopolize the
  # instance lock while an operator is trying to change its settings.
  local end=$((SECONDS + 60)) remaining attempts=0 limit=$((4 * TUNNEL_POOL_SIZE)) anonymous=""
  [ "$limit" -le 32 ] || limit=32
  declare -gA PGL=() PKB=()
  want="$(docker logs "${NAME:-@P@}" 2>&1 | grep -oE '"count":[0-9]+\},"noticeType":"Tunnels"' \
          | tail -1 | grep -oE '[0-9]+' | head -1)"
  [[ "$want" =~ ^[0-9]+$ ]] && [ "$want" -ge 1 ] || want="$TUNNEL_POOL_SIZE"
  sr="$(docker logs "${NAME:-@P@}" 2>&1 | grep -oE '"serverRegion":"[A-Z]{2}"' | tail -1 | cut -d'"' -f4)"
  for _ in $(seq "$limit"); do
    remaining=$((end - SECONDS)); [ "$remaining" -gt 0 ] || break
    [ "$remaining" -le 25 ] || remaining=25
    attempts=$((attempts + 1))
    page="$(LC_ALL=C curl -s --max-time "$remaining" --max-filesize 4194304 "${S[@]}" -H 'Accept-Language: en-US' \
            -w '\n%{http_code}' https://www.youtube.com/ 2>/dev/null | head -c 4194304 | tr -d '\0')"
    # Older curl can deliver more bytes for a chunked body, in which case
    # head cuts the status trailer. A body is still an HTTP response.
    [ "${#page}" -lt 4194304 ] || responded=1
    [[ "${page##*$'\n'}" =~ ^[1-5][0-9]{2}$ ]] && responded=1
    g="$(grep -aoE '"GL":"[A-Z]{2}"' <<<"$page" | head -1 | cut -d'"' -f4)"
    h="$(grep -aoE '"remoteHost":"[^"]+"' <<<"$page" | head -1 | cut -d'"' -f4)"
    if [ -n "$g" ]; then
      # Judge the sample before another answer can overwrite its country.
      # An absent remoteHost must not hide a denied GL behind a later IP.
      k="${h:-unknown}"
      if [ "${SEEK_GL_RU:-0}" = 1 ]; then
        [ "$g" = RU ] || bad="not-gl-ru (Google sees $g at exit $k; this tunnel looks for RU)"
      else
        case " ${DENY_REGIONS:-} " in
          *" $g "*) bad="denied-country (Google sees $g at exit $k — sanctioned or Google-blocked)" ;;
        esac
        if [ -z "$bad" ] && [ -n "$sr" ] && [ "$g" != "$sr" ]; then
          bad="country-mismatch (Google sees $g at exit $k, the server is in $sr)"
        fi
      fi
      if [ -n "$bad" ]; then PGL[$k]="$g"; break; fi
      if [ -n "$h" ]; then PGL[$h]="$g"; else anonymous="$g"; fi
    fi
    [ "${#PGL[@]}" -ge "$want" ] && break
  done
  if [ "${#PGL[@]}" = 0 ]; then
    if [ -n "$anonymous" ]; then
      PGL[unknown]="$anonymous"
    elif [ "$attempts" = 0 ] || [ "$responded" = 1 ]; then
      log "pool: country unavailable within the sampling budget"
      # A missing GL says nothing about throughput. Keep the same deadline.
      [ "$SECONDS" -lt "$end" ] || return 0
    else
      reason="stalled-tunnel (no YouTube page in $attempts tries while generate_204 answered)"
      return 0
    fi
  fi
  [ "${#PGL[@]}" -lt "$want" ] && log "pool: ${#PGL[@]} of $want tunnels reached in $attempts tries; the rest wait for the next check"
  # The rate of each exit: BULK_TEST_MB from Cloudflare, counted from the first byte on,
  # as the single tunnel's download is. One that comes through an exit measured already is
  # read to its end like the rest. Cut at its headers, as in 2.1-2.3, it cost anything from
  # 0.4 to 3.7 MB at this window, no limit to count on; BULK_TEST_MB is the setting for that.
  if [ -z "$bad" ] && [ "${BULK_TEST_MB:-0}" -gt 0 ]; then
    hf="$(mktemp)" || { log 'pool: cannot store headers'; return 0; }
    for _ in $(seq "$limit"); do
      remaining=$((end - SECONDS)); [ "$remaining" -gt 0 ] || break
      [ "$remaining" -le 25 ] || remaining=25
      read -r code size first total <<<"$(curl -s -o /dev/null -D "$hf" --max-time "$remaining" --max-filesize "$((BULK_TEST_MB * 1048576))" "${S[@]}" \
        -w '%{http_code} %{size_download} %{time_starttransfer} %{time_total}' \
        "https://speed.cloudflare.com/__down?bytes=$(( BULK_TEST_MB * 1048576 ))" 2>/dev/null)"
      ip="$(tr -d '\r' < "$hf" | sed -n 's/^[Cc][Ff]-[Mm][Ee][Tt][Aa]-[Ii][Pp]: *//p' | head -1)"
      [ -n "$ip" ] || ip=unknown
      if [ "${code:-000}" = 200 ] && [ "${size:-0}" -ge 50000 ] && [ -z "${PKB[$ip]:-}" ]; then
        PKB[$ip]="$(awk -v s="${size:-0}" -v f="${first:-0}" -v t="${total:-0}" \
                    'BEGIN { d = t - f; print ((d > 0 && s > 0) ? int(s / d / 1024) : 0) }')"
      fi
      if [ "${#PGL[@]}" = 0 ]; then
        # No YouTube exit list to match: count distinct measured exits.
        # If the download service names none, one usable sample is enough.
        if [ "${#PKB[@]}" -ge "$want" ] || [ -n "${PKB[unknown]:-}" ]; then break; fi
      else
        n=0; for k in "${!PGL[@]}"; do [ -n "${PKB[$k]:-}" ] && n=$((n + 1)); done
        [ "$n" -ge "${#PGL[@]}" ] && break
      fi
    done
    rm -f "$hf"
    [ "${#PKB[@]}" -gt 0 ] || log "pool: no usable speed sample within the budget"
  fi
  # YouTube and the download may have used different exits. Every measured
  # rate counts towards the minimum, even without a country sample for it.
  for k in "${!PKB[@]}"; do
    if [ -z "$kbps" ] || [ "${PKB[$k]}" -lt "$kbps" ]; then
      kbps="${PKB[$k]}"; pooltag=", pool minimum"
      if [ "$kbps" -lt "${MIN_THROUGHPUT_KBPS:-0}" ]; then
        slow="slow-tunnel ($kbps KB/s < $MIN_THROUGHPUT_KBPS KB/s floor at exit $k)"
      fi
    fi
    if [ -z "${PGL[$k]:-}" ]; then
      log "throughput ${PKB[$k]} KB/s (country unknown, exit $k; download only)"
    fi
  done
  for k in "${!PGL[@]}"; do
    g="${PGL[$k]}"
    if [ -n "${PKB[$k]:-}" ]; then
      log "throughput ${PKB[$k]} KB/s (country $g, server ${sr:-?}, exit $k; ${#PGL[@]} of $want tunnels seen)"
    elif [ -n "$bad" ]; then
      log "country $g, server ${sr:-?}, exit $k; ${#PGL[@]} of $want tunnels seen (no download: the pool rotates for its country)"
    elif [ "${BULK_TEST_MB:-0}" -gt 0 ]; then
      log "country $g, server ${sr:-?}, exit $k; ${#PGL[@]} of $want tunnels seen; its download did not come"
    else
      log "country $g, server ${sr:-?}, exit $k; ${#PGL[@]} of $want tunnels seen (no download: BULK_TEST_MB=0)"
    fi
  done
  reason="${bad:-$slow}"
  gl="$(printf '%s\n' "${PGL[@]}" | sort -u | paste -sd/)"
  return 0
}

reason=""; gl=""; sr=""; kbps=""; bulk=""; pooltag=""
if [ "$alive" = 0 ]; then
  reason="$MODE-dead"
elif [ "${MODE:-}" = socks ] && [ "${TUNNEL_POOL_SIZE:-1}" -gt 1 ]; then
  pool_check
else
  # Use YouTube for the country verdict, never for a throughput decision.
  ytf="$(mktemp)"
  probe="$(LC_ALL=C curl -s --max-time 25 --max-filesize 4194304 "${S[@]}" -H 'Accept-Language: en-US' \
           -o "$ytf" -w '%{speed_download} %{http_code}' https://www.youtube.com/ 2>/dev/null)"
  probe="${probe:-0 000}"
  spd="${probe%% *}"; ytcode="${probe##* }"
  gl="$(grep -oE '"GL":"[A-Z]{2}"' "$ytf" 2>/dev/null | head -1 | cut -d'"' -f4)"
  rm -f "$ytf"
  page_kbps=$(( ${spd%%.*} / 1024 ))
  # The server's own country, as Psiphon announced it for the current tunnel.
  sr="$(docker logs "${NAME:-@P@}" 2>&1 | grep -oE '"serverRegion":"[A-Z]{2}"' | tail -1 | cut -d'"' -f4)"
  if [ -n "$gl" ] && [ "${SEEK_GL_RU:-0}" = 1 ]; then
    # The one verdict wanted; the server's own country is never RU, so no mismatch rule.
    [ "$gl" = RU ] || reason="not-gl-ru (Google sees $gl; this tunnel looks for RU)"
  elif [ -n "$gl" ]; then
    case " ${DENY_REGIONS:-} " in
      *" $gl "*) reason="denied-country (Google sees $gl — sanctioned or Google-blocked)" ;;
    esac
    # Either side unread is not a mismatch: judging on a missing value rotates for nothing.
    if [ -z "$reason" ] && [ -n "$sr" ] && [ "$gl" != "$sr" ]; then
      reason="country-mismatch (Google sees $gl, the server is in $sr)"
    fi
  fi
  if [ -z "$reason" ] && [ "$ytcode" = "000" ]; then
    reason="stalled-tunnel (no HTTP response in 25s while generate_204 answered)"
  fi
  # Page speed includes time spent waiting for the first byte. As in
  # pool_check, an unavailable or too small bulk sample is not a slow exit.
  if [ -z "$reason" ] && [ "${BULK_TEST_MB:-0}" -gt 0 ]; then
    read -r bcode bgot bfirst btotal <<<"$(curl -s -o /dev/null --max-time 25 "${S[@]}" \
      -w '%{http_code} %{size_download} %{time_starttransfer} %{time_total}' \
      "https://speed.cloudflare.com/__down?bytes=$(( BULK_TEST_MB * 1048576 ))" 2>/dev/null)"
    if [ "${bcode:-000}" = 200 ] && [ "${bgot:-0}" -ge 50000 ]; then
      kbps="$(awk -v s="$bgot" -v f="${bfirst:-0}" -v t="${btotal:-0}" \
               'BEGIN { if (t > f) print int(s / (t - f) / 1024) }')"
    fi
    if [ -n "$kbps" ]; then
      bulk="download $(( bgot / 1024 )) KB after the first byte (${bfirst}s), page $page_kbps KB/s"
      if [ "$kbps" -lt "${MIN_THROUGHPUT_KBPS:-0}" ]; then
        reason="slow-tunnel (${kbps} KB/s < $MIN_THROUGHPUT_KBPS KB/s floor)"
      fi
    else
      log "no usable speed sample (HTTP ${bcode:-000}, ${bgot:-0} bytes); speed check skipped"
    fi
  fi
fi

# Only a slow reading can be a passing dip, so only it waits for a second one in a row
# (unless FAIL_THRESHOLD is 1, the turbo mode).
# A dead or stalled tunnel and a country failure rotate at once: in four nodes' logs the next
# check found Google's verdict unchanged 173 times out of 173 and a dead or stalled
# tunnel still failing 98 times out of 113 — carrying nothing meanwhile — while a slow
# one had recovered 387 times out of 755.
decisive=0; slow_sample=0
case "$reason" in
  slow-tunnel*) slow_sample=1 ;;
  packet-dead*|socks-dead*|stalled-tunnel*|denied-country*|country-mismatch*|not-gl-ru*) decisive=1 ;;
esac

# The services the exit is for (PROBE_URLS): a tunnel can be alive, fast and in an
# accepted country and still be useless — Google refuses single Psiphon exits per
# service. Only a refusal is judged: a 403 or 451 is the target turning this address
# away, which a new exit fixes; a timeout, a 5xx or a redirect says nothing about the
# exit, and a dead tunnel is caught above. --max-filesize ends a healthy fetch after
# 64 KB — curl exits 63 with the status already known — so a check does not pull a whole
# app shell through the tunnel. Read into an array, not word-split, so a '?' in a URL is
# never taken for a glob.
refused=""
if [ "$alive" = 1 ]; then
  read -r -a probe_urls <<< "${PROBE_URLS:-}"
  target_end=$((SECONDS + 40))
  for u in "${probe_urls[@]}"; do
    left=$((target_end - SECONDS)); [ "$left" -gt 0 ] || break
    [ "$left" -le 20 ] || left=20
    pc="$(target_status "$left" "$u")"
    case "$pc" in
      403|451) h="${u#*://}"; refused="${h%%/*} $pc"; break ;;
    esac
  done
  if [ -n "$refused" ]; then
    decisive=1
    reason="${reason:+$reason; also }refused-by-target ($refused through this exit)"
  fi
fi

# YouTube's captcha, with IMPERSONATE_YOUTUBE=1, is asked at every check, before Gemini.
# A tunnel already failing decisively is rotated anyway, so it is not asked.
if [ "${IMPERSONATE_YOUTUBE:-0}" = 1 ] && [ "$alive" = 1 ] && [ "$decisive" = 0 ]; then
  yt="$(/usr/local/sbin/@P@-youtube-check)"; yrc=$?
  log "youtube: $yt"
  if [ "$yrc" = 3 ]; then
    decisive=1
    reason="youtube-captcha (a browser opening a YouTube video on this exit is sent to /sorry — decisive)${reason:+; also $reason}"
  fi
fi

# Gemini is asked at every check: its answer about an exit can change while the tunnel
# lasts. A tunnel already failing decisively is rotated anyway, so it is not asked; nor
# is one that SEEK_GL_RU keeps, since Gemini refuses every exit Google places in Russia.
grc=""
if [ "$alive" = 1 ] && [ "$decisive" = 0 ] && [ "${SEEK_GL_RU:-0}" != 1 ]; then
  gem="$(/usr/local/sbin/@P@-gemini-check)"; grc=$?
  log "gemini: $gem"
  # 2 is "settled nothing": the answer was neither a reply nor a refusal. A long run of
  # those means refusals are not being detected at all, not that the exit is fine.
  if [ "$grc" = 2 ]; then
    gem_streak=$(( gem_streak + 1 ))
  else
    gem_streak=0; gem_stale_seen=0
  fi
  if [ "$grc" = 1 ]; then
    decisive=1
    reason="gemini-refused (error 1060 — one refusal is decisive)${reason:+; also $reason}"
  elif [ "$grc" = 3 ]; then
    decisive=1
    reason="gemini-captcha (a browser opening Gemini on this exit is sent to /sorry — decisive)${reason:+; also $reason}"
  elif [ "$grc" = 4 ]; then
    decisive=1
    reason="gemini-denied (its message is sent to /sorry and Google Search places the exit in a denied country — decisive)${reason:+; also $reason}"
  fi
fi

if [ "$started" != "$(docker inspect -f '{{.State.StartedAt}}' "${NAME:-@P@}" 2>/dev/null)" ]; then
  save_state || exit 1
  log "check not judged: the tunnel restarted during it${reason:+ (it read: $reason)}"
  [ "${3:-}" != 1 ] || exit 1
  exit 0
fi

if [ "$grc" = 2 ] && [ "$gem_streak" -ge "$GEMINI_STALE_CHECKS" ] && [ "$gem_stale_seen" = 0 ]; then
  gem_stale_seen=1
  log "gemini: settled nothing for $gem_streak checks in a row (last: $gem) — refusals are not being detected"
  notify "the Gemini check has settled nothing for $gem_streak checks in a row (last: $gem). Refusals are not being detected: Google may have changed its answer, or Gemini fails for this host. Compare: @P@ gemini --direct" \
         "Проверка Gemini $gem_streak раз подряд ничего не решила (последний ответ: $gem). Отказы могут не распознаваться: возможно, Google изменил ответ либо Gemini недоступен для этой ноды. Для сравнения: @P@ gemini --direct"
fi

# The failures metric includes service refusals. Only consecutive speed
# samples below the floor count towards the slow-tunnel threshold.
if [ "$slow_sample" = 1 ]; then slow_streak=$((slow_streak + 1)); else slow_streak=0; fi
if [ -z "$reason" ]; then
  [ "$fails" -gt 0 ] && log "recovered (exit $(curl -s --max-time 15 "${S[@]}" https://api.ipify.org 2>/dev/null), country ${gl:-?})"
  fails=0
else
  fails=$(( fails + 1 ))
fi
[ -n "$reason" ] && log "check failed ($reason), $fails in a row"
[ -n "$kbps" ] && log "throughput ${kbps} KB/s (country ${gl:-?}, server ${sr:-?}${pooltag})${bulk:+; $bulk}${t204:+; generate_204 in ${t204}s}"

# node_exporter textfile collector. Written to a temporary file in the same directory
# and renamed, so a scrape never reads half a file.
metrics_text() {
  local MP="$1"
  echo "# HELP ${MP}_up 1 if the tunnel liveness probe succeeded on the last check."
  echo "# TYPE ${MP}_up gauge"
  echo "${MP}_up $alive"
  echo "# HELP ${MP}_check_ok 1 if the last check found nothing to rotate for."
  echo "# TYPE ${MP}_check_ok gauge"
  echo "${MP}_check_ok $([ -z "$reason" ] && echo 1 || echo 0)"
  if [ -n "$kbps" ]; then
    echo "# HELP ${MP}_throughput_kbps Rate measured by the watchdog, KB/s (minimum measured exit for a pool)."
    echo "# TYPE ${MP}_throughput_kbps gauge"
    echo "${MP}_throughput_kbps $kbps"
  fi
  echo "# HELP ${MP}_failures Failed checks in a row; a decisive one rotates at once."
  echo "# TYPE ${MP}_failures gauge"
  echo "${MP}_failures $fails"
  echo "# HELP ${MP}_target_refused 1 if a PROBE_URLS target refused this exit (403/451)."
  echo "# TYPE ${MP}_target_refused gauge"
  echo "${MP}_target_refused $([ -n "$refused" ] && echo 1 || echo 0)"
  if [ -n "${grc:-}" ]; then
    echo "# HELP ${MP}_gemini_result Last Gemini check: 0 ok, 1 refused (1060), 2 inconclusive, 3 captcha, 4 denied."
    echo "# TYPE ${MP}_gemini_result gauge"
    echo "${MP}_gemini_result $grc"
  fi
  if [ -n "$gl" ]; then
    echo "# HELP ${MP}_country_info Google's country verdict about this exit."
    echo "# TYPE ${MP}_country_info gauge"
    echo "${MP}_country_info{gl=\"$gl\"} 1"
  fi
  echo "# HELP ${MP}_last_check_timestamp_seconds Time of the last watchdog check."
  echo "# TYPE ${MP}_last_check_timestamp_seconds gauge"
  echo "${MP}_last_check_timestamp_seconds $(date +%s)"
}

publish_metrics() {
  [ -n "${METRICS_DIR:-}" ] || return 0
  if ! trusted_metrics_dir "$METRICS_DIR"; then
    log "metrics publication failed: missing or unsafe collector directory"
    return 1
  fi
  local mf="" text target="$METRICS_DIR/@P@.prom" prefix=@P@
  if text="$(metrics_text "${prefix//-/_}")" &&
     mf="$(mktemp "$METRICS_DIR/.@P@.prom.XXXXXX" 2>/dev/null)" &&
     printf '%s\n' "$text" > "$mf" && chmod 644 "$mf" &&
     [ ! -d "$target" ] && mv -f "$mf" "$target"; then
    return 0
  fi
  log "metrics publication failed: $target"
  [ -z "$mf" ] || rm -f -- "$mf"
  # A previous success must not appear fresh during a failed check.
  [ ! -f "$target" ] || rm -f -- "$target"
  return 1
}
metrics_rc=0
[ "${3:-}" != 1 ] || metrics_rc=1
publish_metrics || metrics_rc=1

rotation_failed() {
  log "$1"
  # A failed stop or a return to the previous configuration does not
  # establish an outage. Keep the last measured verdict in those cases.
  if [ "$3" = stopped ]; then
    alive=0; kbps=""; gl=""; reason="$1"
    publish_metrics
  fi
  notify "rotation failed: $1" "ошибка ротации: $2"
  save_state || log "could not persist the failed check"
  exit 1
}

# Never recurse indefinitely on an outage or a service-wide refusal.
if [ "${2:-}" = recheck ]; then
  [ -z "$reason" ] || log "replacement still failing; retrying on the next timer"
  save_state || exit 1
  exit "$metrics_rc"
fi

if [ "$slow_streak" -ge "${FAIL_THRESHOLD:-2}" ] || [ "$decisive" = 1 ]; then
  # The exits being left: in a pool every exit the check reached, one request reaches one.
  # A dead tunnel names none, and asking it would only add to the time without one.
  if [ "${#PGL[@]}" -gt 0 ]; then old="$(printf '%s\n' "${!PGL[@]}" | sort | paste -sd' ')"
  elif [ "$alive" = 0 ]; then old="?"
  else old="$(curl -s --max-time 15 "${S[@]}" https://api.ipify.org 2>/dev/null || echo '?')"; fi
  if [ "${#PGL[@]}" -gt 0 ]; then log "rotating away from exits $old"; else log "rotating away from exit $old"; fi
  if ! stop_client @P@ "$CONF_DIR" "$NAME"; then
    rotation_failed "stop failed; client state unknown" "не удалось подтвердить остановку клиента" unknown
  fi
  moved="$(/usr/local/sbin/@P@-advance-region)" || {
    log "could not change country; restarting with previous config"
    systemctl start @P@.service || rotation_failed "start failed after region change failed" "не удалось сменить страну и запустить туннель" stopped
    rotation_failed "could not change country; restarted the previous configuration" "не удалось сменить страну, запущена прежняя конфигурация" unknown
  }
  [ -n "$moved" ] && log "region $moved"
  # The client keeps the servers it knows in its config directory, and a plain restart
  # kept bringing it back to the same server in the country: rotations through a pool of
  # four countries kept landing on the same four exits — in one journal, 13 rotations
  # into one country over two days all came back to one server — and a pool with no good
  # exit among them never left it. Emptied, the directory is seeded again by the
  # launcher, and the client draws a server afresh.
  rm -rf "${CONF_DIR:?}"/* && mkdir -p "$CONF_DIR" && chown 1000:1000 "$CONF_DIR" || {
    rotation_failed "could not reset the cache" "не удалось сбросить кеш" stopped
  }
  systemctl start @P@.service || rotation_failed "start failed" "не удалось запустить туннель" stopped
  # The new exit is judged as soon as its tunnel answers — in its first seconds it reads
  # as it will later (trigger 5) — so a failure that rotates costs seconds, not five minutes.
  # It used to wait 45 s for the tunnel; that is the most it waits now.
  answered=0; deadline=$(( $(date +%s) + 45 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    [ "$(curl -s -o /dev/null --max-time 3 "${S[@]}" -w '%{http_code}' \
          https://www.gstatic.com/generate_204 2>/dev/null)" = 204 ] && { answered=1; break; }
    sleep 1
  done
  # The client stores a tunnel's record — the one log_tunnels reads its protocol from —
  # about a second after the tunnel answers; checked sooner, a tunnel rejected within
  # seconds would leave no "tunnel up" line at all. Five seconds change no verdict: on the
  # test box the first second read like 30 s later.
  sleep 5
  if [ "$answered" = 0 ]; then new="?"
  elif [ "${MODE:-}" = socks ] && [ "${TUNNEL_POOL_SIZE:-1}" -gt 1 ]; then
    # The exit list is informational, not another full pool test.
    new="$(until_time=$((SECONDS + 15))
           for _ in $(seq "$TUNNEL_POOL_SIZE"); do
             left=$((until_time - SECONDS)); [ "$left" -gt 0 ] || break
             curl -s --max-time "$left" --max-filesize 128 "${S[@]}" https://api.ipify.org 2>/dev/null; echo
           done | grep . | sort -u | paste -sd' ')"; new="${new:-?}"
  else new="$(curl -s --max-time 20 "${S[@]}" https://api.ipify.org 2>/dev/null || echo '?')"; fi
  log "rotated: $old -> $new"
  log_tunnels
  # One alert per rotation, carrying the reason that caused it: an alert that only says
  # "rotated" is not worth sending, and the log already has the detail. A rotation that
  # did not bring the tunnel back is the case worth waking up for.
  # HTTP 204 tests the tunnel. A missing IP only says that ipify did not answer.
  if [ "$answered" = 0 ]; then
    notify "rotated away from $old (${reason:-?}) — and the new tunnel does not answer yet" \
           "ротация с $old ($(tg_reason_ru "${reason:-?}")) — новый туннель пока не отвечает"
  elif [ "${TG_ALERTS:-all}" != "failures" ]; then
    notify "rotated $old -> $new${moved:+, region $moved} (${reason:-?})" \
           "ротация $old -> $new${moved:+, регион $moved} ($(tg_reason_ru "${reason:-?}"))"
  fi
  # Recorded against the old tunnel, so the check of the new one starts from zero.
  save_state || exit 1
  # A tunnel that never answered 204 gets one immediate check, without the pause.
  retry=normal; [ "$answered" = 0 ] && retry=once
  exec "$0" "$retry" recheck "$metrics_rc"
fi

# Recorded against the tunnel this check judged.
save_state || exit 1
exit "$metrics_rc"
WD
chmod 755 "/usr/local/sbin/$P-watchdog"
touch "/var/log/$P-watchdog.log"

# ---- management CLI ---------------------------------------------------------
put "/usr/local/sbin/$P" <<'CLI'
#!/usr/bin/env bash
set -uo pipefail
# include packet guards
# include CLI checks
# include metrics guard
# include instance lock
trusted_parent /opt/@P@ || { echo "@P@: unsafe instance directory" >&2; exit 1; }
# Serialize changes before sourcing the env. `update FILE` execs the
# installer, which takes its own lock and re-reads both identity and settings.
case "${1:-status}" in
  rotate|region|pool|update-image|uninstall)
    open_instance_lock /run/@P@.lock || exit 1
    flock -w 600 9 || { echo "cannot acquire the @P@ lock" >&2; exit 1; }
    if [[ -e /etc/default/@P@.rollback || -L /etc/default/@P@.rollback ]]; then
      echo '@P@: unfinished image update; inspect /etc/default/@P@.rollback first' >&2; exit 1
    fi ;;
esac
# Validate before a region edit, restart or removal. Never accept identity
# from the caller or a copy of another instance's env.
unset INSTANCE NAME IMAGE CONF_DIR MODE TUN_DEV TUN_ADDR TUN_ADDR6 TUN_TABLE METRICS_DIR
# include settings
# include targets
if [ -e /etc/default/@P@ ] || [ -L /etc/default/@P@ ]; then
  load_settings /etc/default/@P@ || exit 1
  if [ "${INSTANCE:-}" != @N@ ] || [ "${CONF_DIR:-}" != /opt/@P@/config ] || [ -L "$CONF_DIR" ]; then
    echo "@P@: mismatched INSTANCE or CONF_DIR in /etc/default/@P@" >&2; exit 1
  fi
else
  case "${1:-status}" in
    rotate|region|pool|update|update-image) echo "missing /etc/default/@P@" >&2; exit 1 ;;
  esac
fi
# Only an image explicitly present in this instance's verified env may
# be retired. Never infer a tag from an incomplete uninstall or the caller.
IMAGE="${IMAGE:-}"
if [ -n "$IMAGE" ] && [[ ! "$IMAGE" =~ ^[A-Za-z0-9][A-Za-z0-9._/:@-]*$ ]]; then
  echo '@P@: invalid image reference' >&2; exit 1
fi
NAME="${NAME:-@P@}"
CONF_DIR="${CONF_DIR:-/opt/@P@/config}"
MODE="${MODE:-}"
# Derive all selectors from the immutable CLI identity, not from its caller.
TUN_DEV=@P@
TUN_ADDR=10.9.@N@.2
TUN_ADDR6=fd00:10:9:@N@::2
TUN_TABLE=$((5100 + @N@))
TUN_TAG="${TUN_TAG:-psiphon-tun}"
OUT_TAG="${OUT_TAG:-psiphon-out}"
# The path xray uses.
if [ "$MODE" = socks ]; then S=(--noproxy '' --socks5-hostname "${BIND:-}:${SOCKS_PORT:-}"); else S=(--proxy '' -4 --interface "$TUN_ADDR"); fi

# Same sender as the watchdog's, and the same rule: the token goes through curl's config
# on stdin, never argv. Direct, not through the tunnel.
notify() {
  [ -n "${TG_TOKEN:-}" ] && [ -n "${TG_CHAT:-}" ] || return 0
  local text="$1"
  [ "${TG_LANG:-en}" != ru ] || text="$2"
  printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$TG_TOKEN" \
    | curl --proxy '' -s -o /dev/null --max-time 10 -K - \
        --data-urlencode "chat_id=${TG_CHAT}" \
        ${TG_THREAD:+--data-urlencode "message_thread_id=${TG_THREAD}"} \
        --data-urlencode "text=@P@ @ $(hostname): $text" >/dev/null 2>&1 || true
}

# include image refs

# Removes a pinned image: its digest, and its tag while that tag still names this very
# image. A pull by tag leaves the tag on the build, so removing the digest alone would
# only untag it and keep it on disk; a tag that has since moved to another build belongs
# to that build and is left alone. Docker refuses either while something still uses the
# image, which is fine.
rm_image() {
  local c t cid
  c="$(img_canon "$1")"; t="$(img_repo "$1"):$(img_tag "$1")"
  cid="$(docker image inspect -f '{{.Id}}' "$c" 2>/dev/null)" || return 1
  [ -n "$cid" ] || return 1
  if [ "$(docker image inspect -f '{{.Id}}' "$t" 2>/dev/null)" = "$cid" ]; then
    docker image rm "$t" >/dev/null 2>&1
  fi
  docker image rm "$c" >/dev/null 2>&1
}

# Replace a pin atomically; a successful sed with no matching line is not
# a successful update. Refuse to restart unless the replacement was written.
write_pin() {
  local file=/etc/default/@P@ tmp
  tmp="$(mktemp "$file.tmp.XXXXXX")" || return 1
  if ! sed "s|^IMAGE=.*|IMAGE=$1|" "$file" > "$tmp" ||
     [ "$(sed -n 's/^IMAGE=//p' "$tmp")" != "$1" ] || ! mv -f "$tmp" "$file"; then
    rm -f "$tmp"; echo "update-image: could not write image pin" >&2; return 1
  fi
}

# The backup is a hard link to the previous, already pinned env. Restoring
# it is one rename, even when a new temporary file no longer fits on disk.
rollback_image() {
  echo "update-image: new image did not pass verification — rolling back to $old" >&2
  if mv -f /etc/default/@P@.rollback /etc/default/@P@; then
    systemctl restart @P@.service && return 0
    echo 'update-image: old pin restored but rollback restart failed' >&2
  else
    echo 'update-image: rollback incomplete; restore /etc/default/@P@.rollback before restarting' >&2
  fi
  local unit
  for unit in @P@-watchdog.timer @P@.service; do
    systemctl disable --now "$unit" || systemctl stop "$unit" || echo "update-image: cannot stop $unit" >&2
  done
}

running_image() {
  local actual
  actual="$(live_image_id)" || return 1
  [ -n "$actual" ] && [ "$actual" = "$1" ]
}

# api.ipify.org returns plain IPv4. A nonempty error page, redirect or
# truncated response is not evidence that the tunnel works.
verified_exit_ip() {
  local response addr n
  local -a octets
  response="$(curl -q -fsS --max-time 20 --max-filesize 64 "${S[@]}" \
    -w '\n%{http_code}' https://api.ipify.org 2>/dev/null)" || return 1
  [[ "$response" == *$'\n200' ]] || return 1
  addr="${response%$'\n200'}"; addr="${addr%$'\n'}"
  [[ "$addr" =~ ^((0|[1-9][0-9]{0,2})\.){3}(0|[1-9][0-9]{0,2})$ ]] || return 1
  IFS=. read -r -a octets <<< "$addr"
  for n in "${octets[@]}"; do [ "$n" -le 255 ] || return 1; done
  printf '%s' "$addr"
}

# The next rotation leaves a region that is not in the pool for the pool's first country.
note_outside_pool() {
  [ -n "${REGION_POOL:-}" ] || return 0
  case " $REGION_POOL " in
    *" ${EGRESS_REGION:-} "*) : ;;
    *) echo "note      : current region ${EGRESS_REGION:-auto} is outside the pool;"
       echo "            the next rotation moves to ${REGION_POOL%% *}" ;;
  esac
}

# Starts the client on an empty config directory. The client keeps the servers it knows
# there, and a plain restart kept bringing it back to the same server in the country;
# emptied, the directory is seeded again by the launcher from /etc/default/@P@ — the
# new region too.
fresh_start() {
  local moved
  stop_client @P@ "$CONF_DIR" "$NAME" || exit 1
  if [ "$#" = 0 ]; then
    moved="$(/usr/local/sbin/@P@-advance-region)" || { systemctl start @P@.service; exit 1; }
    [ -z "$moved" ] || echo "region    : $moved"
  else
    sed -i "s/^EGRESS_REGION=.*/EGRESS_REGION=$1/" /etc/default/@P@ || { systemctl start @P@.service; exit 1; }
    EGRESS_REGION="$1"
    note_outside_pool
  fi
  rm -rf "${CONF_DIR:?}"/* && mkdir -p "$CONF_DIR" && chown 1000:1000 "$CONF_DIR" || exit 1
  systemctl start @P@.service || exit 1
}

status() {
  echo "container : $(docker ps --filter "name=^${NAME}$" --format '{{.Status}}' || echo 'DOWN')"
  echo "service   : $(systemctl is-active @P@.service) / $(systemctl is-enabled @P@.service 2>/dev/null)"
  echo "watchdog  : $(systemctl is-active @P@-watchdog.timer) / $(systemctl is-enabled @P@-watchdog.timer 2>/dev/null)"
  [ "${FAIL_THRESHOLD:-2}" = 1 ] && echo "turbo     : on   (--turbo: a slow tunnel is rotated at its first slow check)"
  if [ "$MODE" = socks ]; then
    echo "path      : SOCKS5, ${BIND}:${SOCKS_PORT}"
  else
    # The IPv6 address only if the device has it: on a host with IPv6 off it has not.
    a6=""
    [ -n "$TUN_ADDR6" ] && case "$(ip -6 addr show dev "$TUN_DEV" 2>/dev/null)" in
      *"inet6 $TUN_ADDR6/"*) a6=" and $TUN_ADDR6" ;;
    esac
    echo "path      : packet, ${TUN_ADDR}${a6} on ${TUN_DEV}"
  fi
  echo "region    : ${EGRESS_REGION:-auto}   (requested)"
  [ -n "${REGION_POOL:-}" ] && echo "pool      : ${REGION_POOL}   (each rotation advances one step)"
  if [ "${SEEK_GL_RU:-0}" = 1 ]; then
    echo "seek      : RU   (--seek-gl-ru: only an exit Google places in Russia is kept)"
  elif [ -n "${DENY_REGIONS:-}" ]; then
    echo "deny      : ${DENY_REGIONS}   (rejected in every mode but --seek-gl-ru, checked first)"
  fi
  if [ "$MODE" = socks ]; then
    if [ "${PUBLISH_HTTP:-1}" = 1 ]; then
      echo "http      : ${BIND}:${HTTP_PORT}   (unused by xray; handy for curl -x)"
    else
      echo "http      : off"
    fi
  fi
  local sr gl tn
  sr="$(docker logs "$NAME" 2>&1 | grep -oE '"serverRegion":"[A-Z]{2}"' | tail -1 | cut -d'"' -f4)"
  echo "server    : ${sr:-?}   (the country Psiphon reports for this exit)"
  tn="$(docker logs "$NAME" 2>&1 | grep -oE '"count":[0-9]+\},"noticeType":"Tunnels"' \
        | tail -1 | grep -oE '[0-9]+' | head -1)"
  if [ "$MODE" = socks ]; then
    echo "tunnels   : ${tn:-0} up, pool of ${TUNNEL_POOL_SIZE:-1}   (the client's last count)"
  else
    echo "tunnels   : ${tn:-0} up   (the client's last count; the packet path runs over one)"
  fi
  echo -n "limits    : "; docker logs "$NAME" 2>&1 | grep -o '"downstreamBytesPerSecond":[0-9]*' | tail -1 || echo 'n/a'
  echo -n "exit IP   : "; curl -s --max-time 20 "${S[@]}" https://api.ipify.org 2>/dev/null || echo 'UNREACHABLE'; echo
  gl="$(curl -s --max-time 25 "${S[@]}" -H 'Accept-Language: en-US' https://www.youtube.com/ 2>/dev/null \
        | grep -oE '"GL":"[A-Z]{2}"' | head -1 | cut -d'"' -f4)"
  # The same judgement the watchdog makes, so the two never disagree.
  gl_verdict=""
  if [ "${SEEK_GL_RU:-0}" = 1 ]; then
    if [ "$gl" = RU ]; then gl_verdict="the verdict this tunnel looks for"
    elif [ -n "$gl" ]; then gl_verdict="not RU — the watchdog will rotate"; fi
  else
    case " ${DENY_REGIONS:-} " in *" ${gl:-none} "*) gl_verdict="DENIED — the watchdog will rotate" ;; esac
  fi
  if [ "${SEEK_GL_RU:-0}" != 1 ] && [ -z "$gl_verdict" ] && [ -n "$gl" ] && [ -n "$sr" ] && [ "$gl" != "$sr" ]; then
    gl_verdict="does NOT match the server's $sr — the watchdog will rotate"
  fi
  # Not folded into a default expansion: an apostrophe inside it opens a quote.
  [ -n "$gl_verdict" ] || gl_verdict="Google's own verdict about this exit"
  echo "country   : ${gl:-?}   ($gl_verdict)"
  local w=""
  [ "${IMPERSONATE_YOUTUBE:-0}" = 1 ] && w="YouTube"
  [ "${IMPERSONATE_GEMINI:-0}" = 1 ] && w="${w:+$w and }Gemini"
  if [ -n "$w" ]; then
    echo "captcha   : watched on $w — pages go as a browser's (curl-impersonate $(cat /opt/@P@/curl-impersonate/VERSION 2>/dev/null || echo 'MISSING'))"
  fi
  # Their exit status is a verdict, not a failure of status: the installer runs status
  # under set -e, and an inconclusive check (2) ended it before the outbounds.
  if [ "${IMPERSONATE_YOUTUBE:-0}" = 1 ]; then
    echo -n "youtube   : "; /usr/local/sbin/@P@-youtube-check || true
  fi
  # The same URLs the watchdog fetches through this exit, so status never disagrees with
  # what the watchdog will judge: a 403 or 451 is a refusal and rotates at once.
  local -a tu; local u tc left target_end=$((SECONDS + 40))
  read -r -a tu <<< "${PROBE_URLS:-}"
  for u in "${tu[@]}"; do
    left=$((target_end - SECONDS))
    if [ "$left" -le 0 ]; then
      echo "target    : ${u#*://} -> skipped (probe deadline)"
      continue
    fi
    [ "$left" -le 20 ] || left=20
    tc="$(target_status "$left" "$u")"
    case "${tc:-000}" in
      403|451) echo "target    : ${u#*://} -> $tc   (refused — the watchdog rotates)" ;;
      *)       echo "target    : ${u#*://} -> ${tc:-000}" ;;
    esac
  done
  if [ "${SEEK_GL_RU:-0}" = 1 ]; then
    echo "gemini    : not asked (--seek-gl-ru: Gemini refuses every exit Google places in Russia)"
  else
    echo -n "gemini    : "; /usr/local/sbin/@P@-gemini-check || true
  fi
}

case "${1:-status}" in
  status) status ;;
  rotate)
    echo "rotating (fresh tunnel, new exit)…"
    fresh_start; sleep 45
    # advance-region rewrote the env file; re-read it so status shows the new region.
    load_settings /etc/default/@P@ || exit 1
    status ;;
  pool)
    # An empty string is valid — it clears the pool — so test for a MISSING argument.
    [ $# -ge 2 ] || { echo "usage: @P@ pool '<CC CC …>'   (empty string clears it)"; exit 1; }
    np="$(printf '%s' "$2" | tr ',' ' ' | tr -s ' ' | sed 's/^ //; s/ $//')"
    [[ -z "$np" || "$np" =~ ^[A-Z]{2}(\ [A-Z]{2})*$ ]] || { echo 'pool: expected a list of country codes' >&2; exit 1; }
    sed -i "s/^REGION_POOL=.*/REGION_POOL='$np'/" /etc/default/@P@ || exit 1
    if [ -n "$np" ]; then
      echo "pool      : $np"
      REGION_POOL="$np"; note_outside_pool
    else
      echo "pool cleared — rotations stay in ${EGRESS_REGION:-auto}"
    fi ;;
  region)
    [ -n "${2:-}" ] || { echo "usage: @P@ region <CC|auto>"; exit 1; }
    r="$2"; [ "$r" = auto ] && r=""
    [[ -z "$r" || "$r" =~ ^[A-Z]{2}$ ]] || { echo 'region: expected CC or auto' >&2; exit 1; }
    fresh_start "$r"; sleep 45; status ;;
  speed)
    U="https://speed.cloudflare.com/__down?bytes=50000000"
    echo -n "single 50MB : "
    curl -s -o /dev/null --max-time 300 "${S[@]}" -w '%{speed_download}\n' "$U" | awk '{printf "%.1f Mbit/s\n", $1*8/1e6}'
    echo -n "4x parallel : "
    t0=$(date +%s.%N)
    sizes="$(for _ in 1 2 3 4; do
      curl -s -o /dev/null --max-time 300 "${S[@]}" -w '%{size_download}\n' "$U" &
    done; wait)"
    t1=$(date +%s.%N)
    awk -v a="$t0" -v b="$t1" '{s+=$1} END{printf "%.1f Mbit/s aggregate\n", s*8/(b-a)/1e6}' <<< "$sizes" ;;
  logs)     docker logs --tail "${2:-50}" "$NAME" ;;
  watchdog) tail -n "${2:-30}" /var/log/@P@-watchdog.log ;;
  update)
    # Never replace the fork with the upstream main branch. This marker only
    # catches mix-ups; the operator must verify the local file before use.
    if [ "$#" != 2 ] || [ ! -f "$2" ] || ! grep -Fxq -- '# psiphon-egress: local-update-v1' "$2"; then
      echo "usage: @P@ update /path/to/psiphon_install.sh (verified local psiphon-egress installer)" >&2
      exit 1
    fi
    exec bash -- "$2" --update --instance @N@ ;;
  notify-test)
    # Sent the same way the watchdog sends, so a token, chat id or topic that is wrong
    # shows up here instead of at the first rotation. The Telegram API's answer is not
    # surfaced: a wrong token answers 404 where a right one answers 200, and both look
    # like silence from this side — check the chat.
    if [ -z "${TG_TOKEN:-}" ] || [ -z "${TG_CHAT:-}" ]; then
      echo "no Telegram configured: run the installer with --tg-token and --tg-chat"
      exit 1
    fi
    notify "test alert from @P@ on $(hostname)" "тестовое сообщение от @P@ с $(hostname)"
    echo "sent to chat ${TG_CHAT}${TG_THREAD:+ / topic $TG_THREAD} in ${TG_LANG:-en}; check the chat" ;;
  verify)
    rc=0
    if [ "$MODE" = packet ]; then
      if ! ip link show "$TUN_DEV" >/dev/null 2>&1; then
        echo "packet    : $TUN_DEV MISSING"; exit 1
      fi
      if ! ip="$(verified_exit_ip)"; then echo "packet    : $TUN_DEV NOT WORKING"; exit 1; fi
      echo "packet    : $TUN_DEV $TUN_ADDR works, exit $ip"; exit 0
    fi
    # Every listener on the port is judged, not the first one ss happens to print: a
    # second one on a wildcard is exactly the case this command exists to catch. The
    # HTTP proxy is checked too — unauthenticated, it is as open a proxy as the SOCKS.
    if ! listeners="$(ss -tlnpH)" || ! owned="$(owned_listeners "$NAME" "$listeners")"; then
      echo 'listener  : cannot verify client PIDs or sockets'; exit 1
    fi
    check_port() {
      local port="$1" what="$2" l a
      while IFS= read -r l; do
        [ -n "$l" ] || continue
        echo "listener  : $l   ($what)"
        a="${l%:*}"; a="${a#[}"; a="${a%]}"; a="${a%%%*}"
        case "$a" in
          0.0.0.0|'*'|::|'')
            echo "  !! WILDCARD BIND — this is an OPEN ${what} PROXY, reachable from the"
            echo "     internet by anyone who scans port ${port}. Re-run the installer"
            echo "     with --bind-loopback, or fix BIND in /etc/default/@P@."
            rc=1 ;;
          127.*|::1)
            echo "            ok — loopback, reachable only from this host" ;;
          10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|169.254.*|f[cd]*|fe[89ab]*)
            echo "            ok — private address, not routable from the internet;"
            echo "            anything on that network (containers on the bridge) reaches it" ;;
          *)
            echo "  !! PUBLIC ADDRESS $a — reachable from the internet unless a firewall"
            echo "     stops it. If that is intended, the access control is yours; otherwise"
            echo "     re-run the installer with --bind-loopback."
            rc=1 ;;
        esac
      done <<EOF
$(awk -v p=":${port}\$" '$4 ~ p {print $4}' <<<"$listeners")
EOF
      if ! grep -Fxq "$BIND:$port" <<<"$owned"; then
        echo "listener  : MISSING — $NAME is not listening on $BIND:$port ($what)"; rc=1
      fi
    }
    echo "configured: ${BIND}:${SOCKS_PORT}"
    check_port "$SOCKS_PORT" SOCKS5
    [ "$PUBLISH_HTTP" = 1 ] && check_port "$HTTP_PORT" HTTP
    if ip="$(verified_exit_ip)"; then echo "socks     : works, exit $ip"; else echo "socks     : NOT WORKING"; rc=1; fi
    echo
    echo "Now confirm it from ANOTHER machine — this one cannot answer the question:"
    echo
    echo "    curl --max-time 20 --socks5-hostname <this-host>:${SOCKS_PORT} https://api.ipify.org"
    echo
    echo "It must fail. Do not judge this with 'nc -z' or any TCP-connect probe:"
    echo "some providers tarpit every port and complete the TCP handshake for ports"
    echo "nothing listens on, so nc reports 'open' for a port that is closed — and"
    echo "would report the same for a port that is genuinely exposed. Only a real"
    echo "SOCKS handshake tells the two apart."
    exit $rc ;;
  routing)
    country_exit=0; failover=""; inbound_tag=""
    set -- "${@:2}"
    while [ $# -gt 0 ]; do
      case "$1" in
        --country-exit) country_exit=1; shift ;;
        --failover)
          failover="${2:-}"
          case "$failover" in
            [1-9]|[1-9][0-9]) ;;
            *) echo "routing: --failover takes an instance number 1-99" >&2; exit 1 ;;
          esac
          shift 2 ;;
        --inbound)
          inbound_tag="${2:-}"
          printf '%s\n' "$inbound_tag" | grep -qxE '[A-Za-z0-9._-]+' \
            || { echo "routing: --inbound must be a valid tag ([A-Za-z0-9._-]+)" >&2; exit 1; }
          shift 2 ;;
        *) echo "routing: unknown option $1" >&2; exit 1 ;;
      esac
    done
    if [ "$country_exit" = 1 ]; then
      [ "$MODE" = packet ] || { echo "routing: --country-exit requires --packet" >&2; exit 1; }
      # Xray selectors match prefixes. Separate country exits from regular
      # outbounds and terminate the number so 2 never selects 20 through 29.
      primary_tag=psiphon-exit-@N@-tun
      cc="${EGRESS_REGION:-EXIT}"
      [ -n "$inbound_tag" ] || inbound_tag="VLESS-XHTTP-PS-${cc}"
      if [ -n "$failover" ]; then
        [ "$failover" != @N@ ] || { echo "routing: --failover $failover cannot match this instance (@N@)" >&2; exit 1; }
        sb_tag="psiphon-exit-$failover-tun"
        sb_addr="10.9.$failover.2"
        standby=/etc/default/vps-psiphon
        if [ "$failover" != 1 ]; then standby="$standby-$failover"; fi
        # A missing peer can be planned offline. An installed one must actually
        # provide the address; don't source another instance's secrets.
        if [ -e "$standby" ]; then
          if [ "$(sed -n 's/^MODE=//p' "$standby")" != packet ] ||
             [ "$(sed -n 's/^INSTANCE=//p' "$standby")" != "$failover" ] ||
             [ "$(sed -n 's/^TUN_ADDR=//p' "$standby")" != "$sb_addr" ]; then
            echo "routing: --failover $failover requires a matching packet instance" >&2; exit 1
          fi
        fi
        bal_tag="BAL_PS_${cc}"
        cat <<JSON
{
  "outbounds": [
    {
      "tag": "$primary_tag",
      "protocol": "freedom",
      "sendThrough": "$TUN_ADDR",
      "streamSettings": { "sockopt": { "domainStrategy": "ForceIPv4" } }
    },
    {
      "tag": "$sb_tag",
      "protocol": "freedom",
      "sendThrough": "$sb_addr",
      "streamSettings": { "sockopt": { "domainStrategy": "ForceIPv4" } }
    }
  ],
  "burstObservatory": {
    "subjectSelector": ["$primary_tag", "$sb_tag"],
    "pingConfig": {
      "destination": "https://www.gstatic.com/generate_204",
      "interval": "15s",
      "sampling": 3,
      "timeout": "5s",
      "httpMethod": "GET"
    }
  },
  "routing": {
    "balancers": [
      {
        "tag": "$bal_tag",
        "selector": ["$primary_tag"],
        "fallbackTag": "$sb_tag",
        "strategy": {
          "type": "leastLoad",
          "settings": { "expected": 1, "maxRTT": "3s", "tolerance": 0.3 }
        }
      }
    ],
    "rules": [
      {
        "type": "field",
        "inboundTag": ["$inbound_tag"],
        "balancerTag": "$bal_tag"
      }
    ]
  }
}
JSON
      else
        cat <<JSON
{
  "outbounds": [
    {
      "tag": "$primary_tag",
      "protocol": "freedom",
      "sendThrough": "$TUN_ADDR",
      "streamSettings": { "sockopt": { "domainStrategy": "ForceIPv4" } }
    }
  ],
  "routing": {
    "rules": [
      {
        "type": "field",
        "inboundTag": ["$inbound_tag"],
        "outboundTag": "$primary_tag"
      }
    ]
  }
}
JSON
      fi
      exit 0
    fi
    if [ -n "$inbound_tag$failover" ]; then
      echo 'routing: --inbound and --failover require --country-exit' >&2; exit 1
    fi
    if [ "$MODE" = packet ]; then
      cat <<R
Paste into the panel profile. OUTBOUND — packet (xray on the host network):

    { "tag": "$TUN_TAG", "protocol": "freedom",
      "streamSettings": { "sockopt": { "interface": "$TUN_DEV", "domainStrategy": "ForceIPv4v6" } } }

Route both TCP and UDP to this outbound. To scope the rule to one service:

    { "type": "field", "domain": ["geosite:google-gemini"], "outboundTag": "$TUN_TAG" }
R
    else
      cat <<R
Paste into the panel profile. OUTBOUND — SOCKS5 (TCP only):

    { "tag": "$OUT_TAG", "protocol": "socks",
      "settings": { "address": "$BIND", "port": $SOCKS_PORT } }

Use a UDP rule before TCP. For example, scoped to one service:

    { "type": "field", "network": "udp", "domain": ["geosite:google-gemini"], "outboundTag": "BLOCK" },
    { "type": "field", "network": "tcp", "domain": ["geosite:google-gemini"], "outboundTag": "$OUT_TAG" }
R
    fi
    ;;
  gemini)
    # --direct asks from the host's own address instead of the exit: it tells a burned
    # exit apart from a refusal that follows the whole host. The check takes the flag
    # itself; its exit status is a verdict, not a failure, so it is passed through.
    /usr/local/sbin/@P@-gemini-check "${2:-}" ; exit $? ;;
  update-image)
    [ -n "$IMAGE" ] || { echo 'update-image: missing IMAGE in /etc/default/@P@' >&2; exit 1; }
    # The image is pinned by digest, which is what keeps it from changing under you —
    # and also what keeps it from ever picking up a fix. This moves the pin on, in the
    # open: it pulls the followed tag, shows old and new digest, and only then switches.
    check=0; ref=""
    for a in "${@:2}"; do
      case "$a" in --check) check=1 ;; -*) echo "update-image: unknown option $a" >&2; exit 1 ;; *) ref="$a" ;; esac
    done
    # No reference: the tag recorded in IMAGE. A reference that names a tag makes that
    # tag the one followed from now on; one without (a bare repo or a digest) keeps the
    # current tag when it is the same repository, :latest otherwise.
    [ -n "$ref" ] || ref="$(img_repo "$IMAGE"):$(img_tag "$IMAGE")"
    [[ "$ref" =~ ^[A-Za-z0-9._/:@-]+$ ]] || { echo "update-image: '$ref' is not an image reference" >&2; exit 1; }
    repo="$(img_repo "$ref")"
    if img_tagged "$ref"; then tag="$(img_tag "$ref")"
    elif [ "$repo" = "$(img_repo "$IMAGE")" ]; then tag="$(img_tag "$IMAGE")"
    else tag=latest; fi
    old="$IMAGE"
    cur="$(img_digest "$old")"
    if [ -z "$cur" ]; then
      if [ "$check" = 1 ]; then
        echo "update-image --check: pin the current image by digest first; not moving a live tag" >&2
        exit 1
      fi
      old="$(live_pin "$old" "$NAME")" || {
        echo "update-image: no verified rollback digest for the live container; not moving its tag" >&2
        exit 1
      }
      cur="$(img_digest "$old")"
      # An interrupted pull or pin write must not move this instance to an
      # untested tag on the next restart. --check never changes the env.
      write_pin "$old" || exit 1
    fi
    if [ -n "$(img_digest "$ref")" ]; then pull="$(img_canon "$ref")"; else pull="$repo:$tag"; fi
    echo "pulling   : $pull"
    docker pull -q "$pull" >/dev/null || { echo "update-image: pull failed" >&2; exit 1; }
    d="$(img_digest "$ref")"
    if [ -z "$d" ]; then
      d="$(repo_digest "$pull" "$repo")"
    fi
    [ -n "$d" ] || { echo "update-image: $ref has no registry digest" >&2; exit 1; }
    [[ "$d" =~ ^sha256:[a-f0-9]+$ ]] || { echo 'invalid image digest' >&2; exit 1; }
    new="$repo:$tag@$d"
    echo "current   : $IMAGE"
    if [ "$d" = "$cur" ]; then
      # Same build; only the followed tag may have changed, which needs no restart.
      if [ "$check" = 0 ] && [ "$new" != "$IMAGE" ]; then
        write_pin "$new" || exit 1
        [ "$(img_repo "$IMAGE"):$(img_tag "$IMAGE")" = "$repo:$tag" ] \
          || echo "following : $repo:$tag from now on"
      fi
      echo "up to date: $new"; exit 0
    fi
    echo "available : $new"
    [ "$check" = 1 ] && exit 0
    expected_id="$(docker image inspect -f '{{.Id}}' "$(img_canon "$new")")" || exit 1
    [ -n "$expected_id" ] || { echo "update-image: missing image ID" >&2; exit 1; }
    ln /etc/default/@P@ /etc/default/@P@.rollback || { echo 'update-image: cannot prepare rollback' >&2; exit 1; }
    if ! write_pin "$new"; then rm -f /etc/default/@P@.rollback; exit 1; fi
    trap rollback_image EXIT
    trap 'exit 1' HUP INT TERM
    echo "switching — the tunnel restarts, live connections drop"
    ok=0
    if systemctl restart @P@.service; then
      sleep 45
      for _ in 1 2 3; do
        if running_image "$expected_id" &&
           [ "$(curl -s -o /dev/null --max-time 20 "${S[@]}" -w '%{http_code}' \
               https://www.gstatic.com/generate_204 2>/dev/null)" = 204 ] && running_image "$expected_id"; then
          # A healthy outbound must not hide an unexpected host listener.
          if verify_listeners && running_image "$expected_id"; then
            ok=1
          else
            systemctl stop @P@.service || echo 'update-image: could not stop unverified client' >&2
          fi
          break
        fi
        sleep 15
      done
    fi
    [ "$ok" = 1 ] || exit 1
    trap - EXIT HUP INT TERM
    rm -f /etc/default/@P@.rollback || exit 1
    IMAGE="$new"
    # Only a pinned reference is removed: an unpinned tag may by now name the image
    # just switched to.
    [ -n "$(img_digest "$old")" ] && rm_image "$old" && echo "removed   : $(img_canon "$old")"
    status ;;
  uninstall)
    case "$MODE" in
      packet|socks) ;;
      *) echo 'uninstall: missing or invalid MODE; restore /etc/default/@P@ before removal' >&2; exit 1 ;;
    esac
    if [ "$MODE" = packet ]; then
      packet_guard @P@ @N@ 1 remove || { echo 'uninstall: foreign packet path' >&2; exit 1; }
    fi
    [ -x /usr/local/sbin/@P@-run ] || { echo 'uninstall: missing launcher' >&2; exit 1; }
    owned_container "$NAME" "$CONF_DIR" >/dev/null || exit 1
    # Do not let a queued timer or Restart=always repopulate the directory
    # during removal. The watchdog oneshot is static: stop, do not disable it.
    for unit in @P@-watchdog.timer @P@-watchdog.service @P@.service; do
      [ -e "/etc/systemd/system/$unit" ] || continue
      if [ "$unit" = @P@-watchdog.service ]; then
        systemctl stop "$unit" || exit 1
      else
        systemctl disable --now "$unit" || exit 1
      fi
      unit_state="$(systemctl show -p ActiveState --value "$unit")" || exit 1
      case "$unit_state" in
        inactive|failed) ;;
        *) echo "uninstall: $unit is not stopped; keeping the configuration" >&2; exit 1 ;;
      esac
    done
    if [ -r /etc/default/@P@ ]; then
      /usr/local/sbin/@P@-run --remove || exit 1
    fi
    remaining_id="$(owned_container "$NAME" "$CONF_DIR")" || exit 1
    [ -z "$remaining_id" ] || { echo "uninstall: $NAME still exists; keeping configuration" >&2; exit 1; }
    if [ -r /etc/default/@P@ ]; then
      retire_metrics /etc/default/@P@ @P@ || { echo 'uninstall: cannot retire old metrics' >&2; exit 1; }
      if [ -n "${METRICS_DIR:-}" ] && [ -e "$METRICS_DIR" ]; then
        trusted_metrics_dir "$METRICS_DIR" || { echo 'uninstall: unsafe metrics directory' >&2; exit 1; }
        rm -f -- "$METRICS_DIR/@P@.prom" || exit 1
      fi
    fi
    if [ "$MODE" = packet ]; then
      remove_packet_path packet || { echo 'uninstall: packet cleanup failed; keeping configuration for retry' >&2; exit 1; }
    fi
    rm -f /etc/systemd/system/@P@.service \
          /etc/systemd/system/@P@-watchdog.service \
          /etc/systemd/system/@P@-watchdog.timer
    systemctl daemon-reload
    systemctl reset-failed @P@.service @P@-watchdog.service >/dev/null 2>&1
    # Docker refuses while anything else references the image, which is fine. Both the
    # digest and the tag are ours to drop: a reinstall pulls them again.
    if [ -n "$IMAGE" ]; then rm_image "$IMAGE" || echo "note: image $IMAGE kept"; fi
    rm -f /etc/logrotate.d/@P@
    rm -f /usr/local/sbin/@P@-run /usr/local/sbin/@P@-watchdog \
          /usr/local/sbin/@P@-prestart \
          /usr/local/sbin/@P@-advance-region /usr/local/sbin/@P@-gemini-check \
          /usr/local/sbin/@P@-youtube-check \
          /etc/default/@P@ /var/lib/@P@-watchdog.state /var/lib/@P@-watchdog.seen \
          /var/log/@P@-watchdog.log
    rm -rf /opt/@P@
    # Safe while running: bash holds the inode open.
    rm -f /usr/local/sbin/@P@
    # "Removed" is claimed only after looking at the disk.
    left=""
    for p in /usr/local/sbin/@P@ /usr/local/sbin/@P@-run \
             /usr/local/sbin/@P@-prestart \
             /usr/local/sbin/@P@-watchdog /usr/local/sbin/@P@-gemini-check \
             /usr/local/sbin/@P@-youtube-check \
             /usr/local/sbin/@P@-advance-region /etc/default/@P@ \
             /etc/systemd/system/@P@.service \
             /etc/systemd/system/@P@-watchdog.service \
             /etc/systemd/system/@P@-watchdog.timer \
             /var/lib/@P@-watchdog.state /var/lib/@P@-watchdog.seen \
             /var/log/@P@-watchdog.log /opt/@P@ /etc/logrotate.d/@P@ ; do
      [ -e "$p" ] && left="$left $p"
    done
    docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$NAME" && left="$left container:$NAME"
    [ -n "$left" ] && { echo "removed, but these remain:$left" >&2; exit 1; }
    echo "removed: units, container, packet path, config, state, log — and this CLI itself" ;;
  *) echo "usage: @P@ {status|verify|routing [--country-exit [--failover N] [--inbound TAG]]|rotate|region <CC>|pool '<CC CC …>'|update /path/to/psiphon_install.sh|update-image [--check] [REF]|speed|gemini [--direct]|notify-test|logs [n]|watchdog [n]|uninstall}" ;;
esac
CLI
chmod 755 "/usr/local/sbin/$P"

# ---- units ------------------------------------------------------------------
put "/etc/systemd/system/$P.service" <<'U1'
[Unit]
Description=@P@ egress tunnel for xray
After=docker.service network-online.target
Requires=docker.service

[Service]
ExecStart=/usr/local/sbin/@P@-run
ExecStop=/usr/local/sbin/@P@-run --stop
Restart=always
RestartSec=10
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
U1

put "/etc/systemd/system/$P-watchdog.service" <<'U2'
[Unit]
Description=@P@ liveness and burned-exit watchdog
After=@P@.service

[Service]
Type=oneshot
# Last-resort bound across a rotation and its recheck, below the CLI's 600s lock wait.
TimeoutStartSec=540
TimeoutStopSec=15
ExecStart=/usr/local/sbin/@P@-watchdog
U2

# Five minutes from the END of a run: a run that rotates goes on to check the new tunnel,
# and the next check of a tunnel that passed or read slow comes five minutes after that.
put "/etc/systemd/system/$P-watchdog.timer" <<'U3'
[Unit]
Description=Run the @P@ watchdog 5 minutes after its last run ended

[Timer]
OnBootSec=5min
OnUnitInactiveSec=5min
AccuracySec=30s

[Install]
WantedBy=timers.target
U3

systemctl daemon-reload
unverified=1
systemctl enable $P.service >/dev/null 2>&1
# restart, not "enable --now": on a reinstall the service is already active and would
# keep running with the previous parameters. The restart brings a fresh tunnel, and the
# watchdog does not carry the old one's failures over to it.
systemctl restart $P.service
if [ "$WATCHDOG" = 1 ]; then
  systemctl enable --now $P-watchdog.timer
else
  # Off on a reinstall too, not merely left unstarted: a timer enabled before keeps
  # firing otherwise. A run in progress is stopped with it.
  systemctl disable --now "$P-watchdog.timer" || die "cannot disable $P-watchdog.timer"
  systemctl stop "$P-watchdog.service" || die "cannot stop $P-watchdog.service"
  timer_state="$(systemctl show -p ActiveState --value "$P-watchdog.timer")"
  timer_enabled="$(systemctl show -p UnitFileState --value "$P-watchdog.timer")"
  [[ "$timer_state" = inactive && "$timer_enabled" = disabled ]] || die "watchdog timer is not disabled and inactive"
fi

# ------------------------------------------------------------------- verify --
say "waiting for the tunnel"
# Watch the unit, not just the log: with Restart=always a container that cannot start
# loops as "activating", and waiting on the log alone ends in a silent exit 0.
TUNNEL_UP=0
for _ in $(seq 1 60); do
  systemctl is-active --quiet $P.service || break
  docker logs "$NAME" 2>&1 | grep -q '"noticeType":"Tunnels"' && { TUNNEL_UP=1; break; }
  sleep 2
done

if [ "$TUNNEL_UP" = 0 ] && ! systemctl is-active --quiet $P.service; then
  echo >&2
  printf '\033[1;31mERROR:\033[0m the tunnel never started.\n' >&2
  journalctl -u $P.service -n 40 --no-pager 2>/dev/null \
    | grep -iE 'error|failed|cannot|denied' | tail -5 | sed 's/^/    /' >&2
  # Stopped rather than left hammering docker every 10s while you read this.
  systemctl stop $P.service >/dev/null 2>&1 || true
  echo >&2
  echo "    The service is stopped, not looping. Fix the cause and re-run this" >&2
  echo "    installer, or '$P uninstall' to remove what was written." >&2
  exit 1
fi

if [ "$TUNNEL_UP" = 0 ]; then
  say "no tunnel after 120s, but the service is alive — leaving it to keep trying"
  say "watch it with:  $P logs"
fi
sleep 3

# Load-bearing: the client listens on its proxies' addresses and nowhere else — on the
# packet path, nowhere at all. On the host's network a wildcard is an open proxy, so the
# service is stopped rather than left running.
verify_listeners || die "client listener check failed; stopping unverified service"
unverified=0

# The previous watchdog may still need its browser helper if the upgrade
# fails. Retire it only after the new client and its listeners are verified.
if [ "$IMPERSONATE_YOUTUBE" = 0 ] && [ "$IMPERSONATE_GEMINI" = 0 ] && [ -e "$CI_DIR" ]; then
  rm -rf "${CI_DIR:?}"
  say "curl-impersonate removed: neither --impersonate-youtube nor --impersonate-gemini is on"
fi

# Remove only the previous collectors recorded in this instance's env.
if grep -q '^# retire-metrics: ' "$ENVF"; then
  retire_metrics "$ENVF" "$P" || die "cannot retire old metrics; pending list retained"
  env_tmp="$(mktemp "$ENVF.tmp.XXXXXX")"
  sed '/^# retire-metrics: /d' "$ENVF" > "$env_tmp"
  mv -f "$env_tmp" "$ENVF"; env_tmp=""
fi

echo
/usr/local/sbin/$P status
echo
if [ "$MODE" = packet ]; then
  # interface: bound to the device, a connection carries either family and fails rather
  # than leaving from the host's address. ForceIPv4v6: a name with an A record goes over
  # IPv4, one without over IPv6, and an address the client sent goes as it came. Without a
  # strategy, on a host with an IPv6 default route, every new connection by name tried IPv6
  # first and on an exit without IPv6 waited 0.3 s for the fallback (measured 2026-12-19).
  say "xray outbound — the packet path:"
  cat <<OUT
    {
      "tag": "$TUN_TAG",
      "protocol": "freedom",
      "streamSettings": {
        "sockopt": {
          "interface": "$TUN_DEV",
          "domainStrategy": "ForceIPv4v6"
        }
      }
    }
OUT
  printf '    An outbound from 2.1 or older, with "sendThrough": "%s", still works, over IPv4\n' "$TUN_ADDR"
  printf '    alone: it cannot reach an IPv6 address at all. This one carries both.\n'
else
  say "xray outbound — the SOCKS5:"
  cat <<OUT
    {
      "tag": "$OUT_TAG",
      "protocol": "socks",
      "settings": {
        "address": "$BIND",
        "port": $SOCKS_PORT
      }
    }
OUT
fi
if [ -n "$PATH_GONE" ]; then
  printf '\033[1;33m    !! %s (%s) is gone. Replace an outbound that uses it with the one\n' "$PATH_GONE" "$PATH_OLD"
  printf '       above, or it carries nothing.\033[0m\n'
fi
if [ "$XRAY_UNREACHED" = 1 ]; then
  printf '\033[1;33m    !! container %s is not on the host network, so this outbound will not work\n' "'$XRAY_CT'"
  printf '       from it. Put it on the host network, or install with --socks.\033[0m\n'
fi
if [ "${BIND_CHANGED:-0}" = 1 ]; then
  printf '\033[1;33m    !! this run MOVED the address (%s -> %s), so the outbound above is\n' "$OLD_BIND" "$BIND"
  printf '       NOT what your panel has. Update it now, or the tunnel carries nothing.\033[0m\n'
fi
if [ "${SOCKS_CHANGED:-0}" = 1 ]; then
  printf '\033[1;33m    !! this run MOVED the SOCKS port (%s -> %s), so the outbound above is\n' "$OLD_SOCKS" "$SOCKS_PORT"
  printf '       NOT what your panel has. Update it now, or the tunnel carries nothing.\033[0m\n'
fi
if [ "$SEEK_GL_RU" = 1 ]; then
  printf '\033[1;33m    !! --seek-gl-ru: route nothing but YouTube to this outbound. Google places\n'
  printf '       the exit in Russia: Gemini and AI Studio refuse it.\033[0m\n'
fi
say "manage with:  $P {status|verify|routing|rotate|region <CC>|pool '<CC CC …>'|speed|logs|watchdog|gemini|notify-test|update FILE|update-image|uninstall}"
