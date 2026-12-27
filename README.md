# psiphon-egress

[Русский](README-RU.md) · [Credits](CREDITS.md) · [MIT](LICENSE)

Psiphon as an additional exit for Xray / Remnawave. This is a fork of
[Chara-Freedom/vps-psiphon v2.5](https://github.com/Chara-Freedom/vps-psiphon/tree/f39bee88fec116032ae45b6dc2917024b886fcc3).
Systemd runs the client in Docker. The watchdog checks both the tunnel and the
services reached through it. The fork adds a pinned image, container limits,
Telegram alerts, service probes, metrics and Xray routing helpers.

**Already installed?** [Migrate from 1.5](#migrate-from-15-to-25) or
[update 2.5](#update-25). Running the installer **without `--update` resets
options**, even on an existing instance. For a new host, see [Fresh install](#fresh-install).

Use a **reviewed local copy of this fork**. Verify the files against your trusted
revision, then run the examples as root from that directory. The
[upstream source](https://github.com/Chara-Freedom/vps-psiphon/blob/f39bee88fec116032ae45b6dc2917024b886fcc3/psiphon_install.sh)
is for comparison, not for updating this fork. The installer can still pull an
image and optional dependencies. Psiphon traffic is identifiable and crosses a
third-party network; choose the host and the traffic you route accordingly.

## Choose one path per instance

| Mode | Xray connects to | When to use it |
|---|---|---|
| `--packet` (default) | TUN device, `freedom` outbound, no local proxies | TCP and UDP, including long silences while a model works. One tunnel. Requires Linux 5.7+, `/dev/net/tun` and Xray in the host network namespace. |
| `--socks` | Local SOCKS5 instead of TUN; optional HTTP proxy | TCP only. Works with bridged Xray and without TUN. Supports `--tunnel-pool`. Psiphon can close an idle SOCKS connection after about 30 seconds. |

`--instance N` selects 1–99. Instance 1 is `vps-psiphon`; instance 2 is
`vps-psiphon-2`, with its own CLI, env file, units, watchdog and exit. To use
both paths on one host, install **two different instances**.

## Migrate from 1.5 to 2.5

1. **Back up before changing anything.** Save a restorable host snapshot and
   the matching Xray panel profile. Keep the previous fork installer, image
   digest, `/etc/default/vps-psiphon` (or `-N`), instance scripts, systemd units,
   `/opt/vps-psiphon` data and timer state. Protect the backup like the `0600`
   env file: it may contain a bot token. A restart drops live connections.
2. Check **every consumer** of that instance, including fallback routes. In 1.5
   both paths could exist and no `MODE` was stored. If both are used, move one
   to a separate instance and verify it **before** removing its old path.
3. Replace `N` with the instance number and run **one** command below. Without
   a choice the installer stops before making changes. Do not add other flags.

| Current consumer | Command to keep that path |
|---|---|
| Xray `freedom` with `sendThrough` or a packet country exit | `bash ./psiphon_install.sh --update --instance N --packet` |
| Xray `socks` or a consumer of the local proxies | `bash ./psiphon_install.sh --update --instance N --socks` |

`--update` keeps the settings relevant to the selected path. **A stored
`BULK_TEST_MB=4` or `BULK_TEST_MB=8` becomes `2` on update**, even if set by
hand. `BULK_TEST_MB=0` stays off: no bulk download and no slow-tunnel threshold.
The other health checks remain enabled if the watchdog is on.

Compare the printed outbound with the panel, remove references to the retired
path and [verify the result](#xray-routing-and-verification) before migrating the
next instance. Existing IPv4 `sendThrough` works in packet mode. Check actual
client traffic, not just the service state.

**Rollback:** divert traffic to a working exit, restore the pre-change snapshot
and matching panel profile, then check the old service, timer and client route.
Restoring just the env file or rolling back the Docker image does not restore
1.5's two paths. The installer does not roll back a migration for you.

## Update 2.5

Back up as above. With `MODE` already stored, use **one** of these equivalent
forms for instance 1:

```bash
bash ./psiphon_install.sh --update --instance 1
```

```bash
vps-psiphon update /path/to/psiphon_install.sh
```

For instance 2 use `--update --instance 2` or `vps-psiphon-2 update /path/to/psiphon_install.sh`.
The CLI runs a local file of this fork and does not fetch another installer.
It checks for a fork marker, **not** a signature. Verify the file yourself. `--update --instance N` reads the saved mode, current pool country,
image pin, limits, watchdog, notification, probe and metric settings from the
instance env file, subject to the 4/8 MB rule above. Do not pass a mode or
configuration flags on a 2.5 update. To change the installation options,
provide the **full** set on a fresh install. [Image updates](#docker-and-image-updates)
are separate.

If the saved `IMAGE` is a floating tag, `--update` resolves the running
container's image ID to a matching repository digest and pulls **only that
build**. If it cannot verify the digest, or a 2.5 SOCKS configuration is
incomplete, restore the saved settings before retrying. Changing the build
is a separate `update-image` operation.

An update stops on a conflicting HTTP port or an instance identity mismatch instead of changing the port or selecting another instance. The caller’s `NAME` is ignored. Before stopping or removing a container, the launcher verifies the instance’s own directory is mounted at `/config`.

During `--update`, manual browser checks from 1.5 remain available even if the timer is disabled. A new install still rejects watchdog-only flags with `--no-watchdog`. Changing or disabling metrics removes only this instance’s old `.prom` file after verification.

## Fresh install

Requires root, Linux with systemd, Bash, a running Docker daemon, curl,
iproute2 (`ip`, `ss`) and `flock`. Check the mode requirements above.
A fresh run writes settings from the supplied options and defaults. Omitted
options, including a custom image pin, alerts and limits, are **not inherited**.

```bash
# Instance 1: packet path, rotate through three countries
bash ./psiphon_install.sh --instance 1 --packet --region 'DE,NL,FR'

# Optional, separate instance 3: SOCKS5 only, for Xray on the host network
bash ./psiphon_install.sh --instance 3 --socks --no-http --bind-loopback --region NL
```

`--no-http` and `--bind-loopback` configure **SOCKS mode only**. Compatibility
exception: on the **first install only**, the old `--no-http --bind-loopback`
pair without an explicit mode is treated as packet mode, with no proxy. It is
not a migration shortcut. Use `--packet` alone for packet mode and explicitly
select `--socks` for a proxy.

### Countries, ports and pools

- `--region DE` requests one exit country; `--region 'DE,NL,FR'` advances on
  rotation. Empty means auto. `--device-region CC` changes the client-reported
  region, not the exit. Check current availability with
  `docker logs vps-psiphon 2>&1 | grep AvailableEgressRegions | tail -1`.
- With `--socks`, `--socks-port` defaults to `1080 + N - 1` and `--http-port`
  to `8080 + N - 1`. An occupied SOCKS or explicitly selected HTTP port stops
  installation. An occupied default HTTP port can move to the next free port.
  `--no-http` disables HTTP entirely.
- By default the proxies listen on the Docker bridge gateway (often
  `172.17.0.1`, falling back to `127.0.0.1` without a gateway). Use the gateway
  for bridged Xray: its own loopback is not the host. `--bind-loopback` selects
  `127.0.0.1`; `--bind ADDR` selects an interface's first IPv4 address. These
  proxies have **no authentication**. Do not expose them on a public address
  or publish wildcard Docker ports.
- `--socks --tunnel-pool N` keeps 1–32 tunnels (default 1) in **one** country.
  Connections can have different exit IPs. Rotation restarts the entire pool.
  This is different from a list of countries or an active/passive standby.

## Xray routing and verification

See [both outbound examples](xray-outbound.json), but use the installer output
for the actual instance. `routing` prints guidance; it **does not edit the panel**. Add the outbound **and** matching rules to the
Xray profile. For instance 1 in packet mode the outbound is:

```json
{
  "tag": "psiphon-tun",
  "protocol": "freedom",
  "streamSettings": {
    "sockopt": { "interface": "vps-psiphon", "domainStrategy": "ForceIPv4v6" }
  }
}
```

Route both TCP and UDP for the selected services to this outbound.
The TUN addresses are `10.9.N.2` and, where enabled, `fd00:10:9:N::2`.
The device and source rules use table `5100 + N`; do not change the host's
main default route. `ForceIPv4v6` prefers IPv4 for names. An IPv6 destination
also needs IPv6 on the exit. The old `"sendThrough": "10.9.1.2"` with
`ForceIPv4` remains compatible **for IPv4 only**.

For the SOCKS example above the tag is `psiphon-out-3`, protocol `socks`,
address `127.0.0.1`, port `1082`. Never send UDP to SOCKS. Keep DNS separate
and, for services that must use TCP, scope the UDP rejection and the TCP rule
to the same domains (for example `geosite:google-gemini`). Otherwise QUIC can
leave directly. Check rule order and the actual `DIRECT` and `BLOCK` tags.

```bash
vps-psiphon routing
vps-psiphon verify
vps-psiphon status
```

Use the instance-specific CLI, e.g. `vps-psiphon-3 verify`. In packet mode
`verify` checks the TUN device and a request via its IPv4 address. In SOCKS
mode it inspects SOCKS and enabled HTTP listeners and tries a real SOCKS
request. Both modes require a completed HTTP 200 response from ipify containing
a valid IPv4 address. A local check alone cannot prove external access is closed. From a
separate machine, test **your own** host and actual port; the following request
must **fail**. A TCP connect (`nc -z`) alone is not a SOCKS handshake.

```bash
curl --max-time 20 --socks5-hostname node.example.com:1082 https://api.ipify.org
```

### Dedicated country exits

[Country setup](country_exit.sh) and `routing --country-exit` are **packet only**.
Use unused instance numbers for a new primary and optional standby in the same
country. The helper calls the adjacent installer as a **fresh install**, not
an update. Preview the commands first:

```bash
bash ./country_exit.sh --region US --primary 2 --standby 6 --dry-run
```

If both numbers are free, omit `--dry-run` to install. If they already serve
that country, migrate them individually and just print the routing JSON:

```bash
vps-psiphon-2 routing --country-exit --failover 6 --inbound VLESS-XHTTP-PS-US
```

The country-exit JSON uses IPv4 `sendThrough` for compatibility.
Without `--failover` the inbound goes to one outbound. With it the snippet
uses `burstObservatory`, a `leastLoad` balancer and the standby as `fallbackTag`.
Country tags now use `psiphon-exit-N-tun` even for instance 1. Xray matches
selectors by prefix: `psiphon-exit-2-tun` cannot select instance 20. This does
not change ordinary `routing` tags (`psiphon-tun`, `psiphon-tun-2`, …).
Regenerate the country snippet and replace its outbounds, selectors and rule
references together in the panel. Keep unrelated routes intact. The installer
does not edit existing profiles. Check both exits and test failover.
The helper defaults to `--memory 256m`, `--bulk-test-mb 2`, `--min-throughput 800`
(500 for distant regions such as JP and SG), `--tg-alerts failures` and both
browser checks. Its `--no-impersonate` skips both checks.

## Watchdog and service probes

The timer runs five minutes after the previous run ends. The watchdog uses
the selected path. A dead or stalled tunnel, a denied or mismatched country,
a confirmed Gemini refusal or a detected browser captcha can trigger immediate
rotation. It checks a replacement without waiting another five minutes. Slow
readings belong to the tunnel being checked; a new one starts at zero.

| Option | Effect |
|---|---|
| `--bulk-test-mb N` | Cloudflare speed download, default 2 MB. About 18 GB/month for that download alone at one per five minutes; other checks and pools add traffic. `0` disables the download **and** slow-tunnel decisions. |
| `--min-throughput N` | `MIN_THROUGHPUT_KBPS`, default 800 KB/s, measured after the first byte. A missing or undersized bulk sample skips this decision; YouTube page speed is not substituted. `0` disables the floor, not the download. |
| `--turbo` | Rotate after one slow check instead of two consecutive slow checks. Do not combine with `--bulk-test-mb 0`. |
| `--deny-regions 'CC …'` | Reject Google's country verdicts in `RU BY IR SY CU KP CN VE` by default. `''` clears the list. Do not request a country you deny. |
| `--seek-gl-ru` | For a dedicated YouTube path: look for Google's `GL=RU`, skip the normal deny list and Gemini check. No default Gemini URL probe on fresh setup. Do not combine with `--impersonate-gemini`. |
| `--impersonate-youtube`, `--impersonate-gemini` | Independent, off by default. Use curl-impersonate for browser captcha checks. |
| `--no-watchdog` | Disable the timer. Omit watchdog-only options such as thresholds and browser checks. |

With browser checks enabled, another instance on the same filesystem can reuse
an existing `/opt/vps-psiphon*/curl-impersonate` build via hardlinks (`cp -al`).
Do not edit linked binaries in place. Otherwise the installer can download a
build and check its SHA-256.

`--probe-urls 'https://gemini.google.com/app https://example.org/'` sets
`PROBE_URLS` to a space-separated HTTPS list. The default is just
`https://gemini.google.com/app`; `--probe-urls ''` disables these probes, not
the separate Gemini check. A GET through the tunnel is limited to 64 KiB.
The probe list shares 40 seconds. The first **403 or 451** ends the list
and triggers immediate rotation; redirects, timeouts and 5xx are
not service refusals. `status` uses the same 40-second budget and marks unvisited
URLs as `skipped`. The probes select the instance path explicitly, even when
`NO_PROXY` or a proxy is set in the environment.

At most one rotation runs per timer invocation. The replacement is checked immediately. If it still fails (including an outage or a repeated 403/451), the failure stays in the metrics until the next check. A manual change or install holds the instance lock; a timer tick during the change is skipped.

SOCKS5 pool sampling has one 60-second budget across the country and speed
passes (at most 32 requests per pass; 4 MiB per country page). An incomplete
sample covers only the exits reached. The watchdog service has a 540-second
limit including rotation and recheck, below the CLI's lock wait.

### Telegram and metrics

- Supply `VPSPSI_TG_TOKEN` from a secret store and pass `--tg-chat ID` (numeric
  ID or `@channel`). Prefer this over `--tg-token TOKEN`, which can expose the
  token in history or process arguments. The notifier passes the stored token
  to curl via stdin. Use `--tg-thread ID` for a forum topic and `--tg-lang ru` for
  Russian instead of English. Notifications go directly, not via the tunnel.
  Check delivery in the chat with `vps-psiphon notify-test`.
- `--tg-alerts all` (default) reports each rotation and its reason. Quiet mode
  `--tg-alerts failures` skips recovered rotations but alerts if the new tunnel
  does not answer, rotation fails (including stop or region change), or Gemini
  checks stay inconclusive (`GEMINI_STALE_CHECKS=18`).
  Rotations remain in the log. An inconclusive Gemini check alone does not rotate.
  A successful HTTP 204 confirms recovery even if ipify is unavailable.
- `--metrics-dir DIR` must point to an existing absolute directory for the
  node_exporter textfile collector. The default is
  `/var/lib/node_exporter/textfile_collector` if present; `--metrics-dir ''`
  disables it. Use a root-owned directory readable but not writable by the
  collector. Its parent directories must be trusted, without symlinks or
  writable components. The watchdog checks the path before publishing
  `vps-psiphon.prom` by atomic rename.
  Instance 2 uses `vps-psiphon-2.prom` and prefix `vps_psiphon_2_`.

Metrics include `vps_psiphon_up`, `vps_psiphon_check_ok`, `vps_psiphon_failures`,
`vps_psiphon_throughput_kbps`, `vps_psiphon_target_refused`,
`vps_psiphon_country_info{gl="XX"}`, `vps_psiphon_last_check_timestamp_seconds`
and `vps_psiphon_gemini_result` (0 served, 1 refused, 2 inconclusive, 3 captcha,
4 denied). Some values appear only when measured. For a SOCKS5 pool, throughput is the minimum across measured exits.

## Docker and image updates

The client runs on the host network as `1000:1000`, with `/dev/net/tun` only
in packet mode. Default limits are `--memory 512m`, `--pids-limit 256`,
`LOG_MAX_SIZE=10m` and `LOG_MAX_FILE=3` for Docker logs. On hosts with logrotate,
`/etc/logrotate.d/vps-psiphon` rotates the watchdog log weekly.

The default `swarupsengupta2007/psiphon:latest` image is pinned by digest. In
`IMAGE=repo:tag@sha256:…` the digest selects the build; the tag is tracked for
updates. `--image REF` overrides it. A moving tag alone loses reproducibility.
Before pulling over a floating tag, the CLI checks the running container's
image ID and repository digest. If they cannot be matched, it refuses the
pull. A real update pins the rollback digest before the tag can move.

- `vps-psiphon update-image --check` pulls the tracked tag to compare digests.
  This can change the local image cache, **not** the saved pin or running service.
  If the installed image has no digest, `--check` refuses to pull: replacing
  its floating tag would change what runs on the next restart.
- `vps-psiphon update-image` moves the pin if the digest changed and restarts the
  tunnel. Before switching it saves the pinned env as a hard link with suffix
  `.rollback`. If image ID, HTTP 204 or listener verification fails, the CLI
  restores the env by renaming it and restarts the previous image. If that
  rename fails, it attempts to stop and disable the client and timer. Restore
  the saved env, verify the old digest and re-enable only the units previously
  enabled. This is **not** an installer rollback.
- `vps-psiphon update-image repo:v3` also changes the tracked tag. An explicit
  `repo@sha256:…` in the same repository keeps the tracked tag.

The launcher requires `timeout` from coreutils. Template extraction uses the
client memory and PID limits, a 30-second timeout and a maximum of 1 MiB.
Only the optional tunnel protocol log needs Python 3. The reader
runs as UID 1000 and checks at most 8 MiB of the client's BoltDB. An unavailable
reader, a link or an unreadable database does not interrupt health checks.

## Operations

| Command | Purpose |
|---|---|
| `vps-psiphon status` | Inspect the region, exit, Google's verdict and service probes. |
| `vps-psiphon rotate` | Restart with a fresh server selection; advance the region pool if set. |
| `vps-psiphon region JP` | Change the current country (`auto` for automatic). A configured pool still applies on rotation. |
| `vps-psiphon pool 'DE NL FR'` | Set a rotation pool; `pool ''` clears it. |
| `vps-psiphon gemini` | Check Gemini via the tunnel; `gemini --direct` compares the host path. |
| `vps-psiphon speed` | Download 50 MB once and then in four parallel streams. |
| `vps-psiphon logs 50`, `vps-psiphon watchdog 30` | Inspect the client and watchdog logs. |
| `vps-psiphon uninstall` | Remove this instance. First move its traffic and remove panel references. If the env or mode is missing, restore the env before removal. |

Instance 1 installs `/usr/local/sbin/vps-psiphon` and its helpers,
`vps-psiphon.service`, `vps-psiphon-watchdog.service` and `.timer` under
`/etc/systemd/system`. Its config is under `/opt/vps-psiphon/config`, with
`/var/log/vps-psiphon-watchdog.log` and `/var/lib/vps-psiphon-watchdog.{state,seen}`.
The settings in `/etc/default/vps-psiphon` are sourced by root. Keep them private.

For local development, see [ShellCheck](tests/lint.sh) and the [Bats suite](tests/).
For the upstream design and measurements, see [Credits](CREDITS.md).
