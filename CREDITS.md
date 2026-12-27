# Credits

## Base — [Chara-Freedom/vps-psiphon](https://github.com/Chara-Freedom/vps-psiphon)

This fork is based on **v2.5** (2026-12-25), commit
[`f39bee88fec116032ae45b6dc2917024b886fcc3`](https://github.com/Chara-Freedom/vps-psiphon/tree/f39bee88fec116032ae45b6dc2917024b886fcc3).
We keep the [original installer's name](https://github.com/Chara-Freedom/vps-psiphon/blob/f39bee88fec116032ae45b6dc2917024b886fcc3/psiphon_install.sh)
so it can be compared directly with [our version](psiphon_install.sh).
Copyright (c) 2026 Chara Freedom. The [upstream MIT license](https://github.com/Chara-Freedom/vps-psiphon/blob/f39bee88fec116032ae45b6dc2917024b886fcc3/LICENSE)
and copyright notice are preserved in [LICENSE](LICENSE).

Upstream wrote the installer, systemd lifecycle, Xray packet and SOCKS paths,
region and tunnel pools, and the watchdog that judges an exit's usefulness as
well as its reachability. This includes the country and mismatch checks,
Gemini and YouTube checks, throughput measurement, rotation and rechecking the
new tunnel. The one-path-per-instance model, dual-stack TUN routing and the
separation of a fresh install from `--update` also come from upstream.

For the design and measurements, see the upstream v2.5 documentation in
[English](https://github.com/Chara-Freedom/vps-psiphon/blob/f39bee88fec116032ae45b6dc2917024b886fcc3/README.md)
or [Russian](https://github.com/Chara-Freedom/vps-psiphon/blob/f39bee88fec116032ae45b6dc2917024b886fcc3/README-RU.md).
Use the [English](README.md) or [Russian](README-RU.md) instructions here for
this fork: its installer and update commands differ.

## What the fork adds

- A local, operator-reviewed installer for CLI `update`, migration of fork
  settings, and compatibility with the old first-install loopback/no-HTTP pair.
- A Docker image pinned by digest, explicit `update-image` checks and a rollback
  if the new image cannot carry a request. Memory, PID and log limits bound the
  resources each instance can use.
- English and Russian Telegram notifications, forum topics, quiet alerts and a
  warning for a persistently inconclusive Gemini check.
- A `--min-throughput` flag for the watchdog's floor, `PROBE_URLS` for service
  refusals (403/451), and Prometheus textfile metrics for node_exporter.
- Mode-specific `routing` and `verify`, packet-only [country exits](country_exit.sh)
  with optional Xray failover, and hardlink reuse of curl-impersonate across instances.

## Other sources

- [DenFiord/remnascripts](https://github.com/DenFiord/remnascripts) (MIT) inspired
  the image pin, container limits and use of Bats and ShellCheck. The watchdog's
  exit-quality model is from Chara Freedom, not HealthGuard.
- [Vinton777/remnawave-psiphon-installer](https://github.com/Vinton777/remnawave-psiphon-installer)
  provided the routing recipe behind the panel guidance in `vps-psiphon routing`.
- [Psiphon-Labs/psiphon-tunnel-core](https://github.com/Psiphon-Labs/psiphon-tunnel-core) — the client.
- [swarupsengupta2007/psiphon-docker](https://github.com/swarupsengupta2007/psiphon-docker) — the container image.
- [lexiforest/curl-impersonate](https://github.com/lexiforest/curl-impersonate) — browser TLS handshakes for optional captcha checks.

Psiphon Inc. operates the third-party network. Traffic you route through it is
carried by their infrastructure under their terms of service and privacy policy.
