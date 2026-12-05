# Credits

This project is not original work. It is a copy of one upstream project, with ideas
taken from two others, and our own additions on top. All of them deserve the credit;
the bugs are ours.

## Base — [Chara-Freedom/vps-psiphon](https://github.com/Chara-Freedom/vps-psiphon) (MIT)

Effectively all of the code here is theirs: `psiphon_install.sh` is their file, taken at
**v1.5** (`81bb52b`, 2026-12-02) and kept under the same name on purpose, so that diffing
this copy against upstream stays a one-line command and improvements can flow back.

What we did not change, because it is the best thing about that project: the watchdog
does not merely ask *is the tunnel alive* — it asks *is this exit still worth having*. It
weighs Google's country verdict on the address, a mismatch between that verdict and the
server's own country, a deny-list of sanctioned regions, the captcha Google shows
browsers, the answer Gemini itself gives, and a throughput floor — and rotates on the
answer.

That distinction is not academic. While deploying across three nodes we twice drew exits
that Google geolocates to **RU** — on a fast, healthy, perfectly reachable tunnel. For
anyone running a VPN out of that country, such an exit is worse than no tunnel. Liveness
probes call it healthy. This watchdog rotated it.

Also theirs, and worth naming because it is not obvious: failures belong to the tunnel
they were counted on; every rotation starts the client on an empty config directory so it
draws a server afresh; the regions are written from the env file at every start; and
one tunnel now serves two paths — a SOCKS5 and a packet path — with the measurements
that justify the second (v1.4).

## Our additions on top of v1.5

None of these replace a mechanism upstream has; each closes a hole the mechanisms above
leave open. The reasoning is in the README, section "What this copy adds".

- **The image is pinned by digest**, and `update-image` moves the pin in the open, with a
  rollback if the new build carries no traffic. Upstream ships a moving `:latest`.
  The habit came from the project below.
- **Ceilings on the container** — `--memory`, `--pids-limit`, log rotation — so a leaking
  tunnel cannot take the node down with it. On a 1 GB node the OOM killer reaches for
  xray, not psiphon. Same source.
- **Telegram alerts**, in English or Russian, on every rotation with its reason and when
  a rotation did not bring the tunnel back; the token never on a command line.
- **`PROBE_URLS`** — the services the exit is actually for, fetched through it; a 403 or
  451 rotates at once. Google refuses single Psiphon exits per service while every other
  check reads green; on 2026-10-19 that cost hours of a broken Gemini on a healthy tunnel.
- **Prometheus metrics**, which is how a slow decline becomes visible before a user
  complains.
- **`routing`** — the panel rules the outbound is useless without, including the scoped
  pair for tunnelling one service rather than everything.
- **`verify`** — exposure judged by a real SOCKS handshake, because a TCP-connect probe
  cannot tell a tarpitted port from an open one.
- A few fault-tolerance rules of our own: a Gemini reply that names no place still counts
  as served, and a check that settles nothing for three hours raises one alert instead of
  leaving refusals undetected for days.

## Hardening ideas — [DenFiord/remnascripts](https://github.com/DenFiord/remnascripts) (MIT)

A markedly more engineered project (bats tests, CI, `SECURITY.md`, a "container
contract" verified before start and stop). We took two of its habits — pin the image by
digest instead of `:latest`, and cap the container — and its testing posture: the bats
suite and `tests/lint.sh` here run on every push.

We did not adopt its health model: its HealthGuard probes reachability
(`generate_204`, cloudflare trace, github) and rotates after two failures. That is a
liveness check, and it would have kept both RU exits described above.

## Routing recipe — [Vinton777/remnawave-psiphon-installer](https://github.com/Vinton777/remnawave-psiphon-installer)

A full node bootstrap that wires Remnawave through the panel API, and a consumer of
vps-psiphon rather than a competitor to it. Its routing block is the piece both other
projects leave to the reader, and getting it wrong produces an internet that half works.
`vps-psiphon routing` prints it, with the reasoning attached.

## Upstream software

- [Psiphon-Labs/psiphon-tunnel-core](https://github.com/Psiphon-Labs/psiphon-tunnel-core) — the client
- [swarupsengupta2007/psiphon-docker](https://github.com/swarupsengupta2007/psiphon-docker) — the image, built from source in CI
- [lexiforest/curl-impersonate](https://github.com/lexiforest/curl-impersonate) — the browser handshake the captcha checks use

Psiphon is a third-party network operated by Psiphon Inc. Traffic routed through it is
carried by their infrastructure under their terms of service and privacy policy. That is
a deliberate choice you are making on behalf of your users.
