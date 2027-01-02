# AGENTS.md

Working notes for coding agents in skink.

## Commands

- `just test` runs `zig build test`, which runs the test suite and the Zig
  format check.
- `just lint` runs `ziglint`, `baskingspot-lint src`, and `zig fmt --check`.
- `just check` runs the release gate: tests and lint.
- `just package` builds the Nix package from `build.zig.zon.nix`.
- `just zon2nix` regenerates `build.zig.zon.nix` after changing dependencies.
- `just demo` records light and dark GIFs in `docs/assets/` with the demo devShell.
- `zig build -Doptimize=fast -Dstrip` builds the release binary.
- `./zig-out/bin/skink --plain --stats FILE` prints parse and layout timings.
- The dev shell comes from the flake. Do not install tools globally.

## Source map

- `src/main.zig`: CLI flags through `cli.Args`, file input, plain output through
  `stdx.stdio`, and the call into the viewer.
- `src/parser.zig`: document parser built on `baskingspot/markdown` events,
  with front matter, alerts, footnote numbering, and HTML block handling.
- `src/html_inline.zig`: raw HTML fragment handling for images, pictures,
  alignment, and line breaks.
- `src/document.zig`: arena-owned AST, links, image references, footnotes, and
  slug generation.
- `src/layout.zig`: document tree to flat rows of styled spans, placed links,
  anchors, headings, diagram errors, and image figures.
- `src/theme.zig`: OSC 4, 10, and 11 probing, palette fallback, and blended
  surface colors.
- `src/highlight.zig`: single-pass token classification for fence languages.
- `src/imaging.zig`: image header probing, raster and SVG decode, embedded SVG fonts, and scaling.
- `src/remote.zig`: remote image fetch, body limit, and response cache.
- `src/watch.zig`: native file-change watcher (inotify on Linux, kqueue on macOS).
- `src/status.zig`: Program Status (OSC 7501) and Program Resume (OSC 7577)
  report encoding and resume MACs.
- `src/FrameRate.zig`: recent frame intervals for the `--fps` status display.
- `src/Scroll.zig`: interruptible page and wheel movement by elapsed time.
- `src/Zoom.zig`: image pan, zoom, and viewport rendering for SVG and raster sources.
- `src/footer.zig`: status bar layout and the click target for the problem badge.
- `src/overlay.zig`: help pages, toasts, and shadows over the document.
- `src/viewer.zig`: vaxis event loop, redraw, scrolling, search, outline,
  history, mouse handling, live reload, status reports, and Kitty animation
  plus half-block images.
- `examples/kitchen-sink.md`: sample document with Markdown features and images.
- `examples/demo.md`: self-contained webhook guide for the README demos and stdin example.
- `bench/paint.zig`: pty terminal-response driver for first-frame hyperfine runs.
- `scripts/record-demo.sh`: Kitty screenshots and FFmpeg output for the README demos.
- `nix/package.nix`: Nix package; dependencies come from generated `build.zig.zon.nix`.

## Invariants

- The parser, layout, and viewer use arenas for document and frame memory.
  Paths and image caches use the general allocator and free on document change.
- `Layout.Span.plain_offset` connects rendered spans to row plain text for
  search highlighting. Keep it set for every content span.
- `Row` backgrounds are carried by span styles. When a row background is not
  default, `finishRow` pads to the measure width.
- Format strings printed into vaxis cells must outlive `vaxis.render`. Use the
  layout arena or frame arena, never a stack buffer.
- The viewer redraws only when an event changes state. Ticks check watcher
  events for `--reload`, toast progress, and notice expiry. Other idle ticks emit no bytes.
- A layout row with `scale > 1` is an H1 drawn through OSC 66 scaled text and
  reserves a blank row below it. Fall back to plain cells when the terminal
  does not report scaled text support.
- Every loop in the parser and layout must advance or return. The list
  paragraph loop regression test guards the path that once hung.
- Status reports go to the tty writer between frames. Send `state=clear` and
  the OSC 7577 clear only for a user quit, never on terminal loss or signals.
  OSC 7577 sequence length must stay within 2048 bytes, and the MAC covers the
  body before `:mac=` plus `:` plus the token.
- Image view borrows raster pixels from the inline cache and owns its SVG tree.
  Close it before you free the cache. Allocate only the visible viewport at any zoom level.
- Image bytes use zlib-compressed RGB (`f=24,o=z`) with a custom image id from
  `vaxis.next_img_id`; placement still emits through `vaxis.Image.draw`.
- Kitty animations respect the terminal image storage budget. Rex and
  libghostty terminals use 10 MB, while Kitty and Ghostty use 320 MB. Frames
  are sampled across the timeline when the coalesced states exceed that budget.
- Use the `zig-017` skill before changing Zig code. Keep functions under 70
  lines, files below about 1,000 lines unless one type owns them, and lines at
  or below 100 bytes as enforced by `.ziglint.zon`.

## Checks before done

Run `just test` and `just lint`. For package changes, run `just package`. For
terminal changes, run the viewer in a pane and check startup, help, search,
outline, link follow, and quit. For visual changes, inspect full-color screenshots
with text. Use `kitten @ screenshot` for Kitty graphics. Use `Screenshot` in a temporary
VHS tape for the half-block fallback. The demo devShell supplies both tools.
For image changes, check both paths. Test zoom and pan with `examples/mermaid-acceptance.md`.
For demo changes, run `just demo`. Inspect both GIFs.
