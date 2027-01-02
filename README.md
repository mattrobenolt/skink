# skink

**Read Markdown in your terminal, diagrams and all.** Skink turns `mermaid`
blocks into diagrams you can zoom and pan. It needs no browser or Node.js.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/skink-demo-light.gif" />
    <img src="docs/assets/skink-demo.gif"
         alt="Skink shows a webhook flowchart, its Mermaid source and a 2× view of the retry path." />
  </picture>
</p>

## Install

Skink ships as a [single binary](https://github.com/mattrobenolt/skink/releases/latest)
for macOS on Apple silicon and Linux on arm64 or x86_64.

Choose one package manager:

```sh
brew install --cask mattrobenolt/stuff/skink   # macOS
nix profile add github:mattrobenolt/skink      # macOS or Linux
mise use -g github:mattrobenolt/skink          # macOS or Linux
```

## Try the demo

Open the [webhook guide](examples/demo.md) from the recording:

```sh
curl -fsSL https://raw.githubusercontent.com/mattrobenolt/skink/main/examples/demo.md | skink -
```

`i` switches between the flowchart and its Mermaid source. `z` opens the
chart full screen. `+` zooms in and `l` pans right. `Esc` takes you back to
the same line.

In Kitty or Ghostty, the labels stay sharp at 64×. Skink redraws the visible
part of the SVG at each zoom level. [Terminals without Kitty graphics](docs/reference.md#terminals)
use half-block characters instead.

## Everyday use

```sh
skink README.md                      # Open a file
skink -r README.md                   # Refresh on each save
git show HEAD~1:README.md | skink -  # Read the previous revision
skink --plain --width 80 README.md   # Write formatted text to stdout
```

Skink uses your terminal palette for code and tables. It also picks the light
or dark version of a `<picture>` to match your background. The demo above
uses this feature.

Kitty and Ghostty can play animated GIFs inline. Remote images load after
the first frame. `--no-remote-images` disables those downloads.

| Keys | Action |
| :--- | :----- |
| `j`, `k` | Scroll down or up one line. |
| `t` | Open the outline. Press `Enter` to jump to a section. |
| `/`, `n`, `N` | Find text. Jump to the next or previous match. |
| `Tab` | Select the next link. Press `Enter` to follow it. |
| `H`, `L` | Go back or forward between documents. |
| `!` | Jump to the next broken diagram. The footer shows its line number. |
| `?`, `q` | Show the shortcuts or quit. |

[All keys](docs/reference.md#keys) · [Image controls](docs/reference.md#image-view) ·
[Markdown](docs/reference.md#markdown) · [Rex integration](docs/reference.md#rex-integration)

## Startup

Skink opened the webhook guide in **8.8 ms**, diagram included. The table
shows averages over 50 runs after 20 warmups on Linux arm64 (Neoverse V3).

| Viewer | Startup | Peak memory |
| :----- | ------: | ----------: |
| Skink 0.5.0 (`48457e6`) | 8.8 ms | 9.2 MiB |
| Leaf 0.22.4 | 54.0 ms | 50.6 MiB |
| Glow 3.1.0 | 26.3 ms | 26.1 MiB |

[The harness](bench/paint.zig) runs each viewer in a 120×40 pseudo-terminal.
It stops at the end of the first synchronized frame or after 3 ms without
output. Times include the harness but exclude the terminal display time.

## Development

The Nix flake supplies Zig 0.17.1 and the benchmark tools.

```sh
nix develop
just check
just release
./zig-out/bin/skink examples/kitchen-sink.md
just compare examples/demo.md
```

`just demo` records both themes in Kitty.

[Command reference](docs/reference.md) · [Repository conventions](AGENTS.md) ·
[Release process](RELEASING.md)
