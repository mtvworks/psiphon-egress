# Shared by tests/psiphon.bats. The installer writes its helper scripts as heredocs, so
# the tests pull them out of psiphon_install.sh rather than keeping a second copy that
# could drift from the real one.

REPO="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
INSTALLER="$REPO/psiphon_install.sh"

# A generated script as the installer writes it, @P@ already replaced.
heredoc() { bash "$REPO/tests/render.sh" "$1" "${2:-vps-psiphon}"; }

# A top-level function of the installer, `name() {` through the first `}` at column 0.
installer_fn() { sed -n "/^$1() {/,/^}/p" "$INSTALLER"; }

# A function defined inside a generated script (WD, CLI, GEM), same shape.
heredoc_fn() { heredoc "$1" | sed -n "/^$2() {/,/^}/p"; }

# The image helpers are one-liners in the installer; the comment above them marks the block.
image_helpers() { sed -n '/^# Image references are kept/,/^}/p' "$INSTALLER"; }

# The env file the installer writes, as text: what a reinstall and the watchdog read.
env_block() { sed -n '/^cat > "$ENVF" <<EOF$/,/^EOF$/p' "$INSTALLER"; }
