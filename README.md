# skink

A fast terminal markdown viewer built with Zig 0.17 and libvaxis. It renders one
document, follows the terminal's own colors, and opens links, images, code, and
tables in place.

## Features

- Markdown: headings, paragraphs, emphasis, code spans and fences, lists,
  task lists, tables, blockquotes, GFM alerts, footnotes, front matter, and
  HTML blocks such as README logos.
- Syntax highlighting for common fence languages with the terminal palette.
- Inline images through the Kitty graphics protocol with zlib-compressed RGB
  pixels, and a half-block fallback on other terminals.
- OSC 8 hyperlinks, keyboard link selection with Tab, mouse hover and click,
  internal document links, heading anchors, and back and forward history.
- Search with live highlighting, an outline sidebar, column width control,
  image toggle, help overlay, and reload on file change.
- Terminal theme colors from OSC 4, with palette color 0 and 7 as the
  background and foreground fallback when OSC 10 and 11 do not answer.
- Blended surface tints for code, quotes, alerts, tables, selections, and
  matches, computed from the probed background and foreground.

## Build

The flake provides Zig 0.17.1 with zls, ziglint, zigdoc, just, and hyperfine.

```sh
nix develop
zig build -Doptimize=ReleaseFast -Dstrip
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

Images are decoded with the `baskingspot/image` decoders, scaled to the pane's
cell grid, composited on the terminal background, compressed with zlib, and
sent as RGB pixels to the Kitty graphics protocol. The viewer also supports
RGBA data URIs and relative local files.

## Limits

- `mermaid` blocks render as highlighted code, not diagrams.
- Math stays as source text with a code-like style.
- The parser covers CommonMark plus the GFM features listed above. Lazy
  blockquote continuation and some rare emphasis combinations are simplified.
- Internal document links open Markdown or text files in the viewer. External
  links call `xdg-open` on Linux and `open` on macOS.
- Reading position is kept per open viewer and per navigation entry. It is not
  saved between runs.

## Performance

Measured on this host in a ReleaseFast build:

- 2 MB markdown corpus, 34,551 lines: parse 11 ms, layout 38 ms.
- 1.5 KB document in a 100x30 pty: first byte 1.2 ms, full first frame 3.0 ms.
- 2 MB document in the same pty: first byte 2.2 ms, full first frame 138 ms.
- 3 seconds idle: 0 bytes written and 0.0 s CPU.

The parser and layout hold a regression test for long indented list
continuations.

## Development

Read `AGENTS.md` for the repository conventions. Dependencies come from
`build.zig.zon`; `cli` and `stdx.stdio` handle flags and buffered output, `image`
decodes images, `compress` supplies zlib, `vaxis` handles the terminal, and
`testingx` runs the tests.
