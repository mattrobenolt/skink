#!/usr/bin/env bash
# Capture Skink in Kitty. A text-only terminal recorder loses the diagram pixels.
set -euo pipefail

: "${SKINK_DEMO_THEMES:?Run just demo from the project root}"

# On Linux, give Kitty a private X display with software OpenGL.
if [[ -n ${SKINK_DEMO_MESA:-} ]]; then
  export LIBGL_ALWAYS_SOFTWARE=1 LIBGL_DRIVERS_PATH="$SKINK_DEMO_MESA/lib/dri"
  export LD_LIBRARY_PATH="$SKINK_DEMO_MESA/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  unset SKINK_DEMO_MESA
  exec xvfb-run -a -s '-screen 0 1280x1024x24 -dpi 96' "$0"
fi

cd "$(dirname "$0")/.."
zig build -Doptimize=fast -Dstrip

work=$(mktemp -d "${TMPDIR:-/tmp}/skink-demo.XXXXXX")
cleanup() {
  if [[ -n ${pid:-} ]]; then
    kill "$pid" 2>/dev/null || true
    cat "$work/kitty.log" >&2
  fi
  rm -rf "$work"
}
trap cleanup EXIT
export XDG_CACHE_HOME="$work/cache"

rc() { kitten @ --to "unix:$work/ctrl" "$@"; }

# Wait for the new frame, not a fixed recording speed. Pans change only pixels.
frame() {
  delay_ms=$1
  local keys=$2 expected=$3
  if [[ -n $keys ]]; then rc send-text "$keys"; fi
  for _ in {1..80}; do
    sleep 0.1
    kill -0 "$pid"
    [[ $(rc get-text 2>/dev/null) == *"$expected"* ]] || continue
    rc screenshot "$work/$n.png" >/dev/null
    if (( n > 0 )) && cmp -s "$work/$n.png" "$work/$((n - 1)).png"; then continue; fi
    printf 'file %d.png\nduration %dms\n' "$n" "$delay_ms" >>"$work/frames"
    n=$((n + 1))
    return
  done
  echo "No new frame with '$expected' after '$keys'" >&2
  exit 1
}

record() {
  local theme=$1 name=$2 n=0 delay_ms
  : >"$work/frames"
  kitty --listen-on "unix:$work/ctrl" --config "$SKINK_DEMO_THEMES/$theme.conf" \
    -o allow_remote_control=socket-only -o linux_display_server=x11 \
    -o remember_window_size=no -o initial_window_width=72c -o initial_window_height=22c \
    -o 'font_family=JetBrains Mono' -o font_size=13.5 -o disable_ligatures=always \
    -o window_padding_width=12 -o dim_opacity=0.75 -o cursor_blink_interval=0 \
    "$PWD/zig-out/bin/skink" examples/demo.md >"$work/kitty.log" 2>&1 &
  pid=$!

  frame 2400 ''     'Webhook delivery'
  frame 1600 i      'flowchart LR'
  frame 1000 i      'Webhook delivery'
  frame  680 z      'Fit'
  frame  160 +      '125%'
  frame  160 +      '150%'
  frame  160 +      '200%'
  frame  120 l      '200%'
  frame  120 l      '200%'
  frame  120 l      '200%'
  frame 1800 l      '200%'
  frame  920 '\e'   'Webhook delivery'
  frame  800 '\t'   '#duplicate-events'
  frame 2600 '\r\e' 'RETURNING'
  rc send-text q
  wait "$pid"
  pid=

  # Only encode changes. GIF uses centiseconds for the last frame delay.
  ffmpeg -loglevel error -f concat -i "$work/frames" -fps_mode vfr \
    -filter_complex 'split[a][b];[a]palettegen[p];[b][p]paletteuse=dither=none' \
    -loop 0 -final_delay "$((delay_ms / 10))" "$work/$name.gif"
}

record Catppuccin-Mocha skink-demo
record Dayfox skink-demo-light
mkdir -p docs/assets
mv "$work"/*.gif docs/assets/
ls -lh docs/assets/skink-demo*.gif
