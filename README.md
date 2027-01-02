# skink

**A fast terminal Markdown viewer in Zig.** Keep one document in view, keep the
terminal's own colors, and render the whole file — tables, links, SVG, and
animated GIFs — in one quick TUI.

<p align="center">
  <img alt="skink CLI demo" src="docs/assets/skink-demo.gif" width="840" />
</p>

## Why skink

- **It opens now.** A 2 MB, 34,551-line document paints its first frame in
  53 ms and stays under 22 MiB RSS. Leaf takes 75 ms and 60 MiB. Glow takes
  1.3 s and 214 MiB.
- **It belongs in your terminal.** Skink asks the terminal for its foreground,
  background, and ANSI palette through OSC 4, 10, and 11. Surface colors are
  blended from that palette, so code, quotes, alerts, tables, and selections
  sit inside both light and dark themes.
- **Images are part of the document.** PNG, JPEG, GIF, WebP, and SVG images
  render through the Kitty graphics protocol. Other terminals get a half-block
  fallback. Animated GIFs play through Kitty animation controls and respect
  the terminal image storage budget. Remote images load in the background
  after the first frame.
- **SVG is real SVG.** Text, shapes, paths, gradients, patterns, markers,
  masks, filters, nested SVG, and CSS render through the resvg-compatible
  `baskingspot/svg` renderer. Press `z` to inspect a diagram. Skink draws the
  visible part from the SVG at each zoom level, up to 64×.
- **Rex knows what is open.** OSC 7501 reports the document status. OSC 7577
  reports a signed resume command when Rex supplies a token.
- **It keeps up while you edit.** `skink -r doc.md` reloads the document when
  the file changes. Linux watches with inotify and macOS watches with kqueue,
  so idle ticks do not poll the file.
- **It works without a terminal too.** `--plain` renders laid-out text to
  stdout and accepts stdin.

## Install

```sh
brew install --cask mattrobenolt/stuff/skink    # macOS
nix profile add github:mattrobenolt/skink       # macOS or Linux
mise use -g github:mattrobenolt/skink           # macOS or Linux
```

Prebuilt archives for macOS arm64, Linux arm64, and Linux x86_64 live on the
[releases page](https://github.com/mattrobenolt/skink/releases). The Nix
package builds a static binary from the dependency hashes in
`build.zig.zon.nix`.

Build from source with Zig 0.17.1:

```sh
nix develop
zig build -Doptimize=fast -Dstrip
./zig-out/bin/skink README.md
```

Print the laid-out text without the viewer:

```sh
./zig-out/bin/skink --plain --width 100 README.md
cat README.md | ./zig-out/bin/skink --plain -
```

## Terminals

Skink needs a 24-bit color terminal with UTF-8 and mouse support. It asks the
terminal for its palette through OSC 4, 10, and 11, and falls back to a plain
palette when the terminal does not answer. Skink detects the Kitty graphics
protocol at startup and uses the half-block fallback when the terminal does not
support it.

| Terminal                               | Images              | Animated GIFs |
| :------------------------------------- | :------------------ | :------------ |
| Kitty, 0.20 and later                  | Kitty graphics      | yes           |
| Ghostty, 1.4 and later                 | Kitty graphics      | yes           |
| WezTerm                                | Kitty graphics      | first frame   |
| iTerm2, 3.6 and later                  | Kitty graphics      | first frame   |
| Konsole, 22.04 and later               | Kitty graphics      | first frame   |
| Warp                                   | Kitty graphics      | first frame   |
| foot, Alacritty, GNOME Terminal, xterm | half-block fallback | first frame   |
| Terminal.app, macOS 26 and later       | half-block fallback | first frame   |

Ghostty before 1.4 and kitty before 0.20 show the first frame of an animated
GIF. Terminal.app before macOS 26 lacks 24-bit color and is not supported.
Inside tmux, screen, or Zellij, expect the half-block fallback unless the
multiplexer passes Kitty graphics through.

### Herdr app

The [Herdr desktop app](https://github.com/herdrdev/herdr-app) runs terminals in
`herdr-core` and draws panes with `libghostty-vt`. It does not need a
Kitty-capable outer terminal. Skink works inside Herdr app with these
differences:

- Static images use Kitty graphics and render directly in the app.
- Animated GIFs show the first frame.
- Mouse drag selection, OSC 52 copy, bracketed paste, links, and OSC 8 work.
- OSC 7501 reports update Herdr's terminal status.
- OSC 7577 resume reports let Herdr restart skink after a core restart.
- OSC 9;4 progress is ignored. The in-pane loading placeholder and footer
  spinner still show.
- OSC 52 copy requires the Herdr `clipboard_write` setting, which is on by
  default.

The Herdr TUI multiplexer (`herdr`) runs inside another terminal. It consumes
OSC 7501 reports and does not forward OSC 9;4 progress. Static images need a
Kitty-capable outer terminal, and animated GIFs show the first frame.

## Numbers

Measured on this host with a fast build. TUI numbers are the time from spawn to
the first complete synchronized frame in a 120x40 pty. The harness uses
`bench/paint.zig` to answer terminal queries.

| Benchmark                          |    skink |     leaf |      glow |
| :--------------------------------- | -------: | -------: | --------: |
| kitchen-sink demo, TUI first frame |   3.5 ms |  45.7 ms |   30.4 ms |
| kitchen-sink demo, peak RSS        |  5.2 MiB | 49.4 MiB |  37.1 MiB |
| 2 MB corpus, TUI first frame       |  52.9 ms |  74.8 ms | 1316.9 ms |
| 2 MB corpus, peak RSS              | 21.1 MiB | 60.5 MiB | 214.1 MiB |
| kitchen-sink full render to stdout |   0.8 ms |        - |   23.9 ms |
| 2 MB corpus full render to stdout  |  48.6 ms |        - | 1376.1 ms |

The full-render comparison uses `skink --plain --width 100` against
`glow -s dark -w 100`. Leaf has no non-interactive render mode. Run
`just compare FILE` for the TUI comparison and `just compare-render FILE` for
the output comparison.

On the 2 MB corpus, parse takes 11 ms and layout takes 34 ms. A 1.5 KB
document paints in 2.5 ms in the pty harness. Idle for 3 seconds emits 0 bytes
and uses 0.0 s CPU.

## Features

- Markdown: headings, paragraphs, emphasis, code spans and fences, lists,
  task lists, tables, blockquotes, GFM alerts, footnotes, front matter, and
  HTML blocks such as README logos.
- Syntax highlighting for common fence languages with the terminal palette.
- H1 titles render as a tinted masthead band. Terminals that report Kitty text
  sizing support draw the H1 at double size instead. H2 headings sit next to
  their text. Only `--plain` draws a rule under each H2.
- The terminal title shows the document title, its parent directory when that
  differs from the program name, and a `- skink` suffix.
- Mermaid fenced blocks render as SVG diagrams through `baskingspot/mermaid`.
  Invalid diagrams show their source and an error in the block header.
  The `▲` badge counts these blocks.
- OSC 8 hyperlinks, keyboard link selection with Tab, mouse hover and click,
  internal document links, heading anchors, and back and forward history.
- Mouse drag selects document text and copies it through OSC 52 on release.
  Terminal paste inserts clipboard text into the find prompt. Confirmations
  such as `Copied` and `Reloaded` replace the key hint for a few seconds.
  Only warnings and errors appear above the document as toasts.
- Search with live highlighting, an outline sidebar with section tracking,
  column width control, image toggle, and a grouped key reference. When the
  outline is closed, the status bar shows the section after its heading leaves
  the screen. The scroll position appears only for documents that need more
  than one screen.
- Opt-in live reload (`-r` or `--reload`) watches the open document with
  inotify on Linux and kqueue on macOS. In-place saves and atomic replacements
  both reload the view.
- Remote images in Markdown and HTML `<img>`/`<picture>` elements fetch after
  the first frame and use the same raster, SVG, and animation paths as local
  files. While an image loads, its placeholder shows `loading`, the footer
  shows a spinner, and OSC 7501 reports `working`.
- Small terminals stay inside the pane. Long code lines wrap at spaces when
  possible, long URLs and words split at the column edge, and table columns
  share the width by content size.
- `<picture>` elements choose dark or light image sources from the terminal
  background. `<img>` width and height attributes set the display size while
  preserving the image aspect ratio. HTML `align`, `text-align`, and `<center>`
  align images left, center, or right.
- Program Status Protocol (OSC 7501): reports the document as `idle`, reports
  errors on failed opens, and clears the record on a user quit.
- Program Resume Protocol (OSC 7577): when Rex provides `OSC7577_TOKEN`,
  reports the command that reopens the current document and clears it on a
  user quit. The token is removed from the `xdg-open` child environment.

## Demo

`examples/kitchen-sink.md` exercises every current feature. It is the
reproducible input for the benchmarks above. The README demo records
`examples/demo.md` with `just demo`.

```sh
./zig-out/bin/skink examples/kitchen-sink.md
```

## Keys

- `j` / `k`: scroll down or up one line.
- `Space` / `b`: scroll down or up one page.
- `d` / `u`: scroll down or up half a page.
- `g` / `G`: go to the top or bottom.
- `!`: jump to the next diagram error. A click on the `▲` badge does the same.
  The status bar shows the source line of the opening fence.
- `/` or `f`: find text. `n` and `N` select the next and previous match.
- `Esc`: clear the search, clear link focus, or close the outline.
- `t`: toggle the outline sidebar.
- `Tab` / `Shift-Tab`: cycle links. `Enter` follows the selected link.
- `H` / `L`: go back or forward through followed links.
- `i`: toggle images.
- `z`: open a visible image or diagram at full screen.
- `<` / `>` / `=`: narrow, widen, or reset the text column.
- `r`: reload the file. Start skink with `-r` to reload when the file changes.
- `?`: show the shortcuts. If the pane is too short for the full list,
  press `Space` for the next page. Press `Esc` to close help.
- `q` or `Ctrl-C`: quit.

Page, half-page, and wheel movements scroll over a few frames. Single lines
and jumps to the top or bottom take effect at once.

`skink --fps README.md` shows the frame rate in the status bar. It measures
frames that Skink sends to the terminal, not the display refresh rate.
The last value stays visible while Skink is idle.

Mouse motion highlights links. A left click follows a link. A drag selects
text. Skink copies the selection through OSC 52 on release. A terminal paste
inserts text into the find prompt.

### Image view

Click an image or press `z`. For a linked image, point at the image and press `z`.
A click on a linked image follows its link.

- `+` / `-` or the wheel: zoom in or out. The wheel keeps the point under the pointer in view.
- Arrow keys, `h` / `j` / `k` / `l`, or a drag: pan.
- `0`: fit the whole image to the pane.
- `Tab` / `Shift-Tab`: switch between images visible on the page.
- `Esc`, `z`, or `q`: return to the document at the same position.

## Layout and theme

The document is parsed once into an arena-owned tree. Layout turns that tree
into flat rows of styled spans, placed links, anchors, headings, and image
figures. Frames draw only the visible rows, and vaxis renders cell differences.

The theme query asks the terminal for its foreground, background, and ANSI
palette. When the terminal does not answer OSC 10 and 11, palette colors 0 and
7 supply the background and foreground. Surface colors blend those values. Pure
text colors use ANSI indices so the terminal chooses the final palette.

Raster images decode with `baskingspot/image`; SVG images render with
`baskingspot/svg` and `baskingspot/raster`. Both scale to the pane's cell grid,
composite on the terminal background, compress with zlib, and send RGB pixels
to the Kitty graphics protocol. SVG text uses the embedded Liberation Sans
regular and bold faces.

## Limits

- `mermaid` blocks render as SVG diagrams through `baskingspot/mermaid`.
  Invalid diagrams, unsupported SVG features, and disabled images show the
  source code instead. Mermaid source is capped at 50 KB and SVG output at
  4 MB.
- SVG images render shapes, paths, text, gradients, patterns, markers, masks,
  filters, nested SVG, and CSS through `baskingspot/svg`. `<foreignObject>`,
  `vector-effect`, and external resources linked by an SVG are not loaded.
  Input is capped at 16 MiB. Inline SVG images use at most 2048 pixels per
  side. Image view draws only the viewport, up to 4096 pixels per side and
  within the Kitty storage budget. Other terminals use two pixels per cell.
- Animated GIFs animate on Kitty 0.20 and later and Ghostty 1.4 and later. Other
  terminals show the first frame. Frames are sampled when needed to stay within
  the terminal image storage budget. Image view shows the first frame.
- Remote images load over HTTP or HTTPS after the first frame. Bodies are
  capped at 16 MiB and cached in memory for the viewer session. Failed fetches
  show the alt placeholder with a failed marker. Use `--no-remote-images` to
  disable remote fetches. An indeterminate OSC 9;4 progress indicator is active
  while remote images load.
- OSC 52 clipboard writes depend on terminal permission. Bracketed paste handles
  pasted text from the terminal.
- Math stays as source text with a code-like style.
- The parser covers CommonMark plus the GFM features listed above. Lazy
  blockquote continuation and some rare emphasis combinations are simplified.
- Internal document links open Markdown or text files in the viewer. External
  links call `xdg-open` on Linux and `open` on macOS.
- Live reload is opt-in with `-r` or `--reload`. Without the flag, press `r`
  to reload. If the native watcher cannot start, skink falls back to checking
  file metadata on ticks.
- Reading position is kept per open viewer and per navigation entry. It is not
  saved between runs.

## Rex integration

The viewer speaks both Rex terminal protocols. Rex resumes a program only when
its reported command matches a trust rule. Add this rule to
`~/.config/rex/init.lua`:

```lua
rex.set("resume.trust.skink", {
  command = { "skink", rex.match.under("~") },
})
```

The rule trusts `skink` when it opens an absolute document path under your home
directory. Documents outside that directory are not resumed. To allow another
directory, change the argument to `rex.match.under`. Run `rex config check` to
confirm the rule is in force, then run `rex config reload` to apply it.

- `OSC 7501` reports `state=working:app=skink` while remote images load, then
  returns to `state=idle:app=skink` with the document title and file name after
  each open, reload, internal navigation, or download completion. A failed open
  reports `state=error`. Pressing `q` or `Ctrl-C` sends `state=clear`.
- `OSC 9;4` uses state `3` for indeterminate progress while remote images load
  and state `0` to clear it when downloads finish or the viewer quits.
- `OSC 7577` reports a resume command when `OSC7577_TOKEN` is present in the
  environment. The command is `skink` (or its absolute path) plus the
  absolute document path, with the current directory and a SHA-256 `mac`.
  The report is refreshed when internal navigation changes the document and
  cleared when the user quits. Resuming reopens the document at the top. No
  reading position or state file is saved between invocations.
- The resume record is not cleared when the process receives `SIGHUP`,
  `SIGTERM`, or loses its terminal. The token is not passed to `xdg-open`.

## Development

Skink builds with Zig 0.17.1. The Nix flake supplies the toolchain and benchmark
tools:

```sh
nix develop
just check
zig build -Doptimize=fast -Dstrip
```

`just check` runs the tests and lint. Read `AGENTS.md` for repository
conventions and `RELEASING.md` for the release process. Dependencies are pinned
in `build.zig.zon`.
