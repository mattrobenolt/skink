# skink

**A fast terminal Markdown viewer in Zig.** Keep one document in view, keep
the terminal's own colors, and render Markdown with tables, links, alerts, and
syntax highlighting in one quick TUI.

## Tables

| Feature | What it does |
|:--------|:-------------|
| Search | Live highlights, `n` jumps matches |
| Outline | Jump through headings with `t` |
| Tables | Measure columns and wrap long cells |
| Width | `<` and `>` tune the column |
| Links | Follow documents and anchors |

> [!TIP]
> Press `?` for keys and `q` to quit.

## Highlighting

```zig
const std = @import("std");

pub fn main() !void {
    const message = "hello, skink";
    var count: u32 = 42; // comments stay quiet
    std.debug.print("{s} {d}\n", .{ message, count });
}
```

```typescript
const path = /skink\/[a-z]+/gi;
const label = `hello, ${user.name}`;

export function greet(user: { name: string }): string {
  return label;
}
```

```bash
# install and run
export SKINK_HOME="$HOME/.config/skink"
zig build -Doptimize=fast -Dstrip --prefix "$SKINK_HOME"
./zig-out/bin/skink examples/demo.md
```

## Lists and links

- [x] Tables, alerts, and task lists
- [x] Search with live highlights
- [x] Outline navigation and column width
- [ ] Close the demo and open a real document

Read [the project](https://baskingspot.dev) or jump to [the tables](#tables).
