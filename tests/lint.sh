#!/usr/bin/env bash
# Lints the installer and every script it writes. The generated ones live as heredocs,
# which shellcheck sees only as text, so they are rendered first.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
for t in RUN ADV GEM YTC WD CLI; do
  bash tests/render.sh "$t" > "$tmp/$t.sh"
done
shellcheck -S warning -s bash psiphon_install.sh country_exit.sh tests/lint.sh tests/render.sh "$tmp"/*.sh
echo "shellcheck: clean"
