# Skink reference

`skink [options] <file.md | ->` opens a local file or reads Markdown from
stdin. The input limit is 64 MiB. Skink resolves relative paths from the
file's directory. For stdin, it uses the current directory.

## Options

| Option | Effect |
| :----- | :----- |
| `-r`, `--reload` | Reload the document on each save. |
| `-m N`, `--measure N` | Limit the text column to `N` cells. |
| `--no-images` | Show alt text and Mermaid source. |
| `--no-remote-images` | Skip HTTP and HTTPS image requests. |
| `-p`, `--plain` | Write formatted text to stdout without the viewer. |
| `-w N`, `--width N` | Set the width for `--plain` (default: 100 cells). |
| `--stats` | Print parse and layout times to stderr on exit. |
| `--fps` | Show the frame rate in the status bar. |
| `-h`, `--help` | Show usage. |
| `-V`, `--version` | Print the version. |

With `-r`, Skink watches for edits and atomic file replacements. It uses
inotify on Linux and kqueue on macOS. If the watcher cannot start, Skink
checks file metadata on each timer tick. Live reload does not apply to stdin.

`--fps` measures frames that Skink sends to the terminal, not the display
refresh rate. The last value stays visible while Skink is idle.

## Keys

| Keys | Action |
| :--- | :----- |
| `j` / `k` or `↓` / `↑` | Move down or up one line. |
| `Space` / `b` | Move down or up one page. |
| `d` / `u` | Move down or up half a page. |
| `g` / `G` | Go to the top or bottom. |
| `/` or `f` | Find text. Matches appear as you type. |
| `n` / `N` | Jump to the next or previous match. |
| `t` | Toggle the outline. |
| `Tab` / `Shift-Tab` | Select the next or previous link. |
| `Enter` | Follow the selected link. |
| `H` / `L` | Go back or forward between documents. |
| `i` | Toggle images and diagrams. |
| `z` | Open a visible image or diagram at full screen. |
| `!` | Jump to the next diagram error. |
| `<` / `>` | Narrow or widen the text column. |
| `=` | Reset the column width. |
| `r` | Reload the file. |
| `Esc` | Clear the search, link focus, or outline. |
| `?` | Show the shortcuts. Press `Space` for the next page. |
| `q` or `Ctrl-C` | Quit the viewer. |

Page moves and wheel scrolls take a few frames. Single lines and direct jumps
take effect at once. The status bar shows the current section after its
heading leaves the screen. Short documents have no position indicator.

In the outline, use `j` or `k` to select a heading. Press `Enter` to jump to
it. Press `Esc` to return focus to the document without a jump.

A click follows a link. Skink opens local Markdown and text files in the
viewer. It opens external links with `xdg-open` on Linux or `open` on macOS.
Document history retains the position in each file until you quit.

A drag selects text. On release, Skink copies the selection through OSC 52
if the terminal permits it. The search prompt accepts bracketed paste.

### Image view

Click an image or press `z`. For a linked image, point at it and press `z`.
A click on a linked image follows the link.

| Keys | Action |
| :--- | :----- |
| `+` / `-` | Zoom in or out. |
| Mouse wheel | Zoom at the pointer. |
| Arrows, `hjkl`, or drag | Pan. |
| `0` | Fit the whole image to the pane. |
| `Tab` / `Shift-Tab` | Switch between images visible on the page. |
| `Esc`, `z`, or `q` | Return to the document at the same position. |

## Markdown

The [kitchen sink](../examples/kitchen-sink.md) shows the supported Markdown
features. Skink parses CommonMark with GitHub extensions. Some emphasis rules
and lazy blockquote continuations differ from CommonMark.

- Code fences use syntax colors from the terminal palette. Math stays as source text.
- Tables share the available width by cell content. Long words and URLs wrap at the column edge.
- Skink renders task lists and GitHub alerts. It numbers footnotes in reference order.
- A `title` in the front matter takes precedence over the first heading for the window title.
- Links support heading anchors, document paths, and OSC 8 hyperlinks.
- HTML support includes `<img>`, `<picture>`, line breaks, and alignment.
  Image dimensions preserve the aspect ratio.

### Mermaid

Skink converts a `mermaid` fence to SVG with `baskingspot/mermaid`. Each
fence accepts up to 50 KB of source and 4 MB of SVG output. The
[diagram examples](../examples/mermaid-acceptance.md) include a deliberate
error at the end.

If a diagram fails, Skink shows the source with the error in the block header.
The `▲` badge counts failures. A click on the badge or a press of `!` moves
to the next error. The status bar shows the line number of the opening fence.

### Images

Skink supports PNG, JPEG, GIF, WebP, and SVG. A `<picture>` element can supply
separate light and dark images through `prefers-color-scheme`. Skink uses the
terminal background to select one.

Remote downloads start after the first frame. The status bar shows a spinner
until they finish. A failed download leaves the image description in place.
Skink limits each response to 16 MiB and the in-memory cache to 64 MiB.

The SVG renderer supports shapes, paths, text, gradients, patterns, markers,
masks, filters, nested SVG, and CSS. It ignores `<foreignObject>`,
`vector-effect`, and external resources. The input limit is 16 MiB.

Inline SVGs use at most 2048 pixels per side. Image view redraws only the
visible area at up to 4096 pixels per side, within the terminal's image
budget. Raster images use a crop of the decoded pixels.

## Terminals

The viewer expects UTF-8 and 24-bit color. Skink detects the Kitty graphics
protocol at startup. Without it, each cell shows two pixels as half blocks.
Mouse actions require terminal mouse support.

| Terminal | Images | Animated GIFs |
| :------- | :----- | :------------ |
| Kitty 0.20 and later | Kitty graphics | yes |
| Ghostty 1.4 and later | Kitty graphics | yes |
| WezTerm | Kitty graphics | first frame |
| iTerm2 3.6 and later | Kitty graphics | first frame |
| Konsole 22.04 and later | Kitty graphics | first frame |
| Warp | Kitty graphics | first frame |
| foot, Alacritty, GNOME Terminal, xterm | half blocks | first frame |
| Terminal.app on macOS 26 and later | half blocks | first frame |

Older versions of Kitty and Ghostty show the first frame of a GIF.
Terminal.app before macOS 26 lacks 24-bit color. Inside tmux, screen, or
Zellij, Skink uses half blocks unless the multiplexer passes Kitty graphics
through.

If a GIF needs more space than the terminal's image budget allows, Skink
samples frames across the animation. Image view always shows the first frame.

### Layout and theme

Skink parses each document into a tree. Layout produces rows of styled text
with links, anchors, headings, and images. Each frame draws only the visible
rows. Vaxis sends the changed cells to the terminal.

Skink queries the ANSI palette with OSC 4 and the foreground and background
with OSC 10 and 11. If the terminal does not answer the latter two queries,
palette entries 7 and 0 supply those colors. Skink blends them for surfaces
such as code blocks and tables.

Terminals with OSC 66 text size support draw H1 titles at double size. Other
terminals use a tinted band. Only `--plain` draws a rule below each H2.
The window title shows the document title with a `- skink` suffix. If the
parent directory name differs from the program name, it appears before the suffix.

`baskingspot/image` decodes raster images. `baskingspot/svg` and
`baskingspot/raster` draw SVGs with embedded Liberation Sans fonts. Skink
composites the result on the terminal background. Kitty graphics use
zlib-compressed RGB pixels.

## Rex integration

Rex resumes a program only if its reported command matches a trust rule.
This example trusts `skink` with an absolute document path under your home
directory. It excludes paths outside that directory.

Add this rule to `~/.config/rex/init.lua`:

```lua
rex.set("resume.trust.skink", {
  command = { "skink", rex.match.under("~") },
})
```

Run `rex config check`. Run `rex config reload` to apply the rule.

- **Program Status (OSC 7501).** Skink reports `working` during image downloads
  and `idle` with the document title and file name after each open or reload.
  A failed open reports `error`.
- **Progress (OSC 9;4).** State `3` indicates an image download. State `0`
  clears the indicator after the download or on exit.
- **Program Resume (OSC 7577).** If Rex supplies `OSC7577_TOKEN`, Skink reports
  a command with the absolute document path, current directory, and SHA-256 MAC.
  Skink removes the token from the `xdg-open` environment. A resume opens the
  file at the top.

On `q` or `Ctrl-C`, Skink clears the status and resume reports. It leaves the
reports intact on `SIGHUP`, `SIGTERM`, or terminal loss.

## Herdr app

The [Herdr desktop app](https://github.com/herdrdev/herdr-app) uses
`herdr-core` and `libghostty-vt`. Static images use Kitty graphics without an
outer terminal. GIFs show the first frame. OSC 52 requires `clipboard_write`,
which defaults to on.

Herdr uses OSC 7501 for terminal status and OSC 7577 to restart Skink after
a core restart. It ignores OSC 9;4. The placeholder and spinner remain visible
inside the pane.

The Herdr TUI multiplexer (`herdr`) consumes OSC 7501 and does not forward
OSC 9;4. Static images require an outer terminal with Kitty graphics.
