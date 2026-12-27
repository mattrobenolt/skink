# skink

A fast terminal markdown viewer built with Zig 0.17 and libvaxis. It renders one
document, follows the terminal's own colors, and opens links, images, code, and
tables in place.

<p>
  <img alt="skink CLI demo" src="docs/assets/skink-demo.gif" width="840" />
</p>

## Features

- Markdown: headings, paragraphs, emphasis, code spans and fences, lists,
  task lists, tables, blockquotes, GFM alerts, footnotes, front matter, and
  HTML blocks such as README logos.
- Syntax highlighting for common fence languages with the terminal palette.
- Inline images through the Kitty graphics protocol with zlib-compressed RGB
  pixels, and a half-block fallback on other terminals. Animated GIFs play
  through Kitty animation controls on terminals that support them.
- OSC 8 hyperlinks, keyboard link selection with Tab, mouse hover and click,
  internal document links, heading anchors, and back and forward history.
- Search with live highlighting, an outline sidebar, column width control,
  image toggle, help overlay, and reload on file change.
- Terminal theme colors from OSC 4, with palette color 0 and 7 as the
  background and foreground fallback when OSC 10 and 11 do not answer.
- Blended surface tints for code, quotes, alerts, tables, selections, and
  matches, computed from the probed background and foreground.
- Program Status Protocol (OSC 7501): reports the document as `idle`, reports
  errors on failed opens, and clears the record on a user quit.
- Program Resume Protocol (OSC 7577): when Rex provides `OSC7577_TOKEN`,
  reports the command that reopens the current document and clears it on a
  user quit. The token is removed from the `xdg-open` child environment.

## Install

```sh
nix profile add github:mattrobenolt/skink
```

## Build

The flake provides Zig 0.17.1 with zls, ziglint, zigdoc, just, and hyperfine.
The Nix package builds from the dependency hashes in `build.zig.zon.nix`.

```sh
nix develop
zig build -Doptimize=fast -Dstrip
./zig-out/bin/skink README.md
```

Print the laid-out text without the viewer, or read from stdin:

```sh
./zig-out/bin/skink --plain --width 100 README.md
cat README.md | ./zig-out/bin/skink --plain -
```

Run tests and lint:

```sh
just test
just lint
```

## Keys

- `j` / `k`: scroll down or up one line.
- `space` / `b`: scroll down or up one page.
- `d` / `u`: scroll down or up half a page.
- `g` / `G`: go to the top or bottom.
- `/` or `f`: find text. `n` and `N` select the next and previous match.
- `Esc`: clear the search, clear link focus, or close the outline.
- `t`: toggle the outline sidebar.
- `Tab` / `Shift-Tab`: cycle links. `Enter` follows the selected link.
- `H` / `L`: go back or forward through followed links.
- `i`: toggle images.
- `<` / `>` / `=`: narrow, widen, or reset the text column.
- `r`: reload the file.
- `?`: show the help overlay.
- `q` or `Ctrl-C`: quit.

Mouse motion highlights links. A left click follows a link. The wheel scrolls.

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
to the Kitty graphics protocol. The viewer also supports RGBA data URIs and
relative local files. `<picture>` elements choose dark or light sources from
the terminal background, and `<img>` width and height attributes set the
display size while preserving the image aspect ratio. Images align left by
default; HTML `align`, `text-align`, and `<center>` set center or right
alignment for images inside them. SVG text uses the embedded Liberation Sans
regular and bold faces.

## Demo

`examples/kitchen-sink.md` exercises every current feature. It is the
reproducible input for the benchmarks below.

```sh
zig-out/bin/skink examples/kitchen-sink.md
```

## Limits

- `mermaid` blocks render as highlighted code, not diagrams.
- SVG images render shapes, paths, text, gradients, patterns, markers, masks,
  filters, nested SVG, and CSS through `baskingspot/svg`. `<foreignObject>`,
  `vector-effect`, and external resources linked by an SVG are not loaded.
  Input is capped at 16 MiB, and the raster target is capped at 2048 pixels per
  side.
- Animated GIFs animate only through Kitty graphics animation on Kitty 0.20 or
  later. Frames are sampled when needed to stay within the terminal image
  storage budget. The half-block fallback shows the first frame.
- Math stays as source text with a code-like style.
- The parser covers CommonMark plus the GFM features listed above. Lazy
  blockquote continuation and some rare emphasis combinations are simplified.
- Internal document links open Markdown or text files in the viewer. External
  links call `xdg-open` on Linux and `open` on macOS.
- Reading position is kept per open viewer and per navigation entry. It is not
  saved between runs.

## Rex integration

The viewer speaks both Rex terminal protocols.

- `OSC 7501` reports `state=idle:app=skink` with the document title and file
  name after each open, reload, or internal navigation. A failed open reports
  `state=error`. Pressing `q` or `Ctrl-C` sends `state=clear`.
- `OSC 7577` reports a resume command when `OSC7577_TOKEN` is present in the
  environment. The command is `skink` (or its absolute path) plus the
  absolute document path, with the current directory and a SHA-256 `mac`.
  The report is refreshed when internal navigation changes the document and
  cleared when the user quits. Resuming reopens the document at the top. No
  reading position or state file is saved between invocations.
- The resume record is not cleared when the process receives `SIGHUP`,
  `SIGTERM`, or loses its terminal. The token is not passed to `xdg-open`.

## Performance

Measured on this host with a fast build. TUI numbers are the time from
spawn to the first complete synchronized frame in a 120x40 pty, using
`bench/paint.zig` to answer terminal queries. The 2 MB corpus is 34,551 lines.

| Benchmark                          |    skink |     leaf |      glow |
| :--------------------------------- | -------: | -------: | --------: |
| kitchen-sink demo, TUI first frame |   4.0 ms |  45.7 ms |   30.4 ms |
| kitchen-sink demo, peak RSS        |  4.9 MiB | 49.4 MiB |  37.1 MiB |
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

## Development

Read `AGENTS.md` for the repository conventions. Dependencies come from
`build.zig.zon`; `cli` and `stdx.stdio` handle flags and buffered output, `image`
decodes images, `compress` supplies zlib, `vaxis` handles the terminal, and
`testingx` runs the tests.
