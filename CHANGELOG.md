# Changelog

## 0.5.0

- Open an image at full screen with `z` or a click. Zoom with the wheel or
  `+` and `-`. Drag to pan. SVG and Mermaid diagrams stay sharp up to 64×.
- Scroll smoothly by page, half page, or mouse wheel. Single lines and direct
  jumps stay instant. `--fps` shows the frame rate in the status bar.
- Jump to the next Mermaid error with `!` or a click on the `▲` badge.
  The status bar shows the source line of the opening fence.
- Keep the current section in view in the status bar or outline. Preserve the
  position in the document when the text wraps at a new width.
- Show the document title in the terminal and give the first heading more
  space. Group shortcuts in the help panel. Reserve popups for errors and
  warnings.
- Fix images that failed to load from absolute paths or literal data URLs.
- Update `stdx` to 0.12.0. Use the same `image` revision for standalone images
  and images inside SVG files.

## 0.4.0

- Render fenced `mermaid` blocks as diagrams through `baskingspot/mermaid`,
  `baskingspot/svg`, and the embedded Liberation Sans fonts. Invalid diagrams
  and disabled images keep the source code visible.
- Parse Markdown with `baskingspot/markdown`, replacing the hand-written block
  and inline parsers. Math and footnotes now use the library's events, and
  headings, lazy blockquotes, and strikethrough follow CommonMark and GFM.
- Improve fence syntax highlighting. Add JavaScript and TypeScript regex
  literals, Rust raw strings and lifetimes, Zig builtins and multiline strings,
  embedded HTML script and style blocks, shell variables and flags, and SQL
  case-insensitive keywords. Fix comment boundaries for Bash, YAML, and
  Dockerfiles. Highlight CSS properties, at-rules, and colors.
- Update SVG, Mermaid, raster, font, and text to v0.1.0, and include the
  Nix-packaged shed shell cache.
- Record a fresh README demo covering tables, alerts, syntax highlighting,
  search, outline navigation, and column width.

## 0.3.0

- Add opt-in live reload with `-r` or `--reload`. The viewer uses inotify on
  Linux and kqueue on macOS to reload when the open document changes.
- Include the git revision in source build versions and Nix package versions.
  Local source builds report a dirty suffix when the working tree differs from
  the commit.
- Update dependencies to stdx 0.11.0, testingx 0.7.0, html 0.1.0, and newer
  image, SVG, and libvaxis revisions. Route Kitty graphics through libvaxis's
  tmux passthrough wrapper and use its bracketed paste event.
- Refresh flake inputs and GitHub Actions pins.

## 0.2.0

- Load remote HTTP and HTTPS images in the background after the first frame.
  Bodies are capped at 16 MiB and cached in memory for the viewer session.
  Add `--no-remote-images` to disable remote fetches.
- Show remote image loading in the placeholder, footer spinner, OSC 7501
  working status, and OSC 9;4 indeterminate progress.
- Select document text with a mouse drag and copy it through OSC 52 on release.
  Bracketed paste inserts clipboard text into the find prompt.
- Keep content inside the pane on narrow terminals: wrap long words, URLs,
  code lines, and table cells, prefer space breaks in code, and size table
  columns by content.
- Close the full-screen outline after selecting an entry. Keep the outline at
  the top when opened unless the selected heading needs scrolling into view.
- Document mise installation, supported terminals, and the Rex OSC 7577 resume
  trust rule.

## 0.1.1

- Preserve image aspect ratio inside terminal cell boxes. Images no longer
  stretch vertically when the cell grid rounds past the source height.
- Document supported terminals in the README.

## 0.1.0

- Initial release of skink, a fast terminal Markdown viewer built with Zig
  0.17 and libvaxis.
- CommonMark and GFM Markdown with tables, task lists, alerts, footnotes,
  front matter, HTML blocks, `<picture>` theme sources, and image sizing.
- Raster and SVG images through Kitty graphics with zlib-compressed pixels,
  a half-block fallback, and storage-budget-aware animated GIFs.
- Terminal theme probing from OSC 4, 10, and 11 with blended surface tints,
  OSC 8 links, internal navigation and history, search, and outline.
- Rex integration through OSC 7501 program status and OSC 7577 resume reports.
