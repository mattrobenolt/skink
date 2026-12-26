#!/usr/bin/env bash
# Record docs/assets/skink-demo.gif against the kitchen-sink example.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if ! command -v vhs >/dev/null 2>&1 || [ -z "${SKINK_DEMO_FONT_DIR:-}" ]; then
  echo "record-demo.sh requires the demo devShell: nix develop .#demo --command ./scripts/record-demo.sh" >&2
  exit 1
fi

zig build -Doptimize=fast -Dstrip

TMPDIR_DEMO="$(mktemp -d "${TMPDIR:-/tmp}/skink-demo.XXXXXX")"
cleanup() {
  rm -rf "$TMPDIR_DEMO"
}
trap cleanup EXIT

mkdir -p "$TMPDIR_DEMO/bin" "$TMPDIR_DEMO/fc-cache" "$ROOT/docs/assets"

# Expose a clean `skink` command inside VHS so the recording stays uncluttered.
cat >"$TMPDIR_DEMO/bin/skink" <<SHIM
#!/usr/bin/env bash
exec "$ROOT/zig-out/bin/skink" "\$@"
SHIM
chmod +x "$TMPDIR_DEMO/bin/skink"

export PATH="$TMPDIR_DEMO/bin:$PATH"

cat >"$TMPDIR_DEMO/fonts.conf" <<FONTS
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  <dir>$SKINK_DEMO_FONT_DIR</dir>
  <cachedir>$TMPDIR_DEMO/fc-cache</cachedir>
</fontconfig>
FONTS
export FONTCONFIG_FILE="$TMPDIR_DEMO/fonts.conf"
export TERM="xterm-256color"
export COLORTERM="truecolor"

vhs "$ROOT/scripts/demo.tape"
ls -lh "$ROOT/docs/assets/skink-demo.gif"
