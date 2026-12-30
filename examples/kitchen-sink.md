---
title: Skink Kitchen Sink
description: A tour of everything skink renders.
---

# Skink Kitchen Sink

A single document that exercises the viewer: **strong**, *emphasis*,
***bold italic***, ~~strikethrough~~, `inline code`, and
[links](https://baskingspot.dev) such as [reference links][ref] and
autolinks <https://example.com> and https://example.com/bare.

Escaped \*asterisks\* stay literal. Known entities decode: &copy;, &mdash;,
and &rarr; become ©, —, and →. Unknown ones such as &bogus; stay literal.
Math stays as source: $E = mc^2$ and $$a^2 + b^2 = c^2$$.

A hard break follows this line.  
This is the next line.

[ref]: https://baskingspot.dev "Baskingspot"

## Images

A relative image with a link around it:

[![Skink logo](assets/skink.png)](https://baskingspot.dev)

A plain image:

![Skink logo](assets/skink.png)

A tiny data URI image:

![teal and gold](data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAAKUlEQVR42mP4cKyka992CCKGzUCSaiCbgSTVUBtIchXDqB9G/UAlPwAAHSEJ37V0WIIAAAAASUVORK5CYII=)

A vector image that follows the terminal background:

<p>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/skink-dark.svg" />
    <source media="(prefers-color-scheme: light)" srcset="assets/skink.svg" />
    <img alt="Skink vector icon" src="assets/skink.svg" height="48" />
  </picture>
</p>

An image that does not exist shows its alt text: ![missing image](assets/does-not-exist.png)

<p align="center">An HTML block with <strong>inline HTML</strong> is read as markdown text.</p>

## Lists

- First bullet with a long line that wraps across the column and continues
  under the hanging indent.
  - Nested bullet with [a link](next.md)
    - Third level bullet
- Second bullet

1. First ordered item
2. Second ordered item
   - Mixed nested bullet
3. Third ordered item

A second ordered list starts at nine:

9. Ninth item
10. Tenth item
11. Eleventh item

- [x] Completed task
- [ ] Open task
  - [x] Nested completed task

## Quotes and alerts

> A plain blockquote with a second line that wraps to test the continuation
> row style.
>
> > A nested blockquote inside it.

> [!NOTE]
> Notes use the terminal's accent color and a blended background.

> [!TIP]
> Tips are a different alert color.

> [!IMPORTANT]
> Important details stand out.

> [!WARNING]
> Warnings use a triangle marker.

> [!CAUTION]
> Cautions use the error color.

## Code

```zig
const std = @import("std");

pub fn main() !void {
    const message = "hello, skink";
    var count: u32 = 42;
    std.debug.print("{s} {d}\n", .{ message, count }); // comment
}
```

```json
{
  "name": "skink",
  "fast": true,
  "features": ["links", "tables", "images"],
  "count": 3
}
```

```bash
# install and run
zig fetch --save https://baskingspot.dev/stdx/v0.10.0.tar.gz
zig build -Doptimize=fast -Dstrip
./zig-out/bin/skink examples/kitchen-sink.md
```

```diff
--- a/old.md
+++ b/new.md
@@ -1,3 +1,3 @@
-very slow renderer
+faster renderer
 unchanged line
```

```html
<p class="lead">A small HTML fence for highlighting.</p>
```

```yaml
name: skink
speed: fast
features:
  - images
  - tables
```

```typescript
type Theme = "dark" | "light";

function greet(name: string): string {
  return `hello, ${name}`;
}
```

## Tables

| Feature | Speed | Notes |
|:--------|------:|:-----:|
| Parse | 0.05 ms | single pass |
| Layout | 0.12 ms | wrapped rows |
| Images | fast | zlib-compressed RGB pixels |
| Long cell that must wrap inside its column | 7 | centered |

| Left | Center | Right |
|:-----|:------:|------:|
| `code` | **bold** | 1 |
| *italic* | ~~gone~~ | 22 |
| [link](next.md) | plain | 333 |

## Mermaid and math

```mermaid
graph LR
    A[Markdown] --> B[Parse]
    B --> C[Layout]
    C --> D[Terminal]
```

Mermaid blocks render as diagrams through `baskingspot/mermaid`. Inline math
like $x = \frac{-b \pm \sqrt{b^2 - 4ac}}{2a}$ and display math
$$\int_0^\infty e^{-x^2} dx = \frac{\sqrt{\pi}}{2}$$ stay as source.

## Navigation and outline

Jump to [the tables](#tables) or open [the next document](next.md).
Headings in this file fill the outline sidebar.

[^note]: A footnote definition with a second line.
    This continuation stays inside the footnote paragraph.

[^second]: Another footnote, referenced from the paragraph below.

A sentence with a footnote reference[^note] and another[^second].

---

That is the kitchen sink.
