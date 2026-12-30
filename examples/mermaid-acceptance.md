# Mermaid acceptance

Representative diagrams for the Skink Mermaid integration. Every valid fence
should render through Mermaid, SVG, the embedded Liberation Sans font, and the
terminal image path. The invalid fence at the end must stay readable as code.

## Flowchart

```mermaid
---
title: Skink Mermaid acceptance
---
flowchart LR
  subgraph Input["Markdown source"]
    A[Read document] --> B{Has a mermaid fence?}
  end
  subgraph Render["Diagram pipeline"]
    C[Parse Mermaid source] --> D[Lay out nodes and edges]
    D --> E[Emit SVG with text labels]
  end
  B -- Yes --> C
  B -- No --> F[Keep the highlighted code block]
  E --> G[Render SVG through Skink]
  G --> H[Draw in the terminal]
```

## Sequence

```mermaid
sequenceDiagram
  autonumber
  participant U as User
  participant S as Skink
  participant M as Mermaid renderer
  participant G as SVG and font
  U->>S: Open a document with diagrams
  S->>M: Render fenced Mermaid source
  M-->>S: SVG bytes
  S->>G: Parse SVG and rasterize with Liberation Sans
  G-->>S: RGBA pixels
  S-->>U: Draw with Kitty graphics or half-block cells
  Note over S,G: Long labels should stay inside their boxes
  S->>S: Keep source as fallback when rendering fails
```

## Class

```mermaid
classDiagram
  class Document {
    +path: string
    +blocks: Block[]
    +parse(source) Document
  }
  class ImageRef {
    +source: ImageSource
    +alt: string
    +probe() Dims
  }
  class Renderer {
    +render(source) SVG
    +rasterize(svg) RGBA
  }
  Document "1" --> "*" ImageRef : contains
  Renderer ..> Document : renders diagrams
```

## State

```mermaid
stateDiagram-v2
  [*] --> Idle
  Idle --> Parsing : open file
  Parsing --> Rendering : mermaid fence found
  Rendering --> Ready : pixels ready
  Rendering --> Parsing : fallback source
  Ready --> [*]
```

## Entity relationship

```mermaid
erDiagram
  DOCUMENT ||--o{ BLOCK : contains
  BLOCK ||--o| DIAGRAM : renders_to
  DIAGRAM ||--|| IMAGE_REF : stores
  IMAGE_REF {
    string source
    string alt
  }
```

## Pie

```mermaid
pie showData
  title Mermaid acceptance split
  "Flowchart" : 42
  "Sequence" : 28
  "Class and state" : 19
  "Fallback" : 11
```

## Gantt

```mermaid
gantt
  title Mermaid acceptance schedule
  dateFormat YYYY-MM-DD
  axisFormat %b %d
  section Layout
  Parse diagram :a1, 2026-01-01, 2d
  Measure labels :after a1, 2d
  section Render
  Emit SVG :2026-01-05, 2d
  Rasterize with font :2d
```

## XY chart

```mermaid
xychart-beta
  title "Diagram render budget"
  x-axis [flowchart, sequence, class, state, pie, gantt]
  y-axis "Milliseconds" 0 --> 20
  bar [6, 4, 5, 3, 2, 4]
  line [6, 4, 5, 3, 2, 4]
```

## Mindmap

```mermaid
mindmap
  root((Skink))
    Markdown
      Tables
      Links
    Diagrams
      Mermaid
      SVG fonts
    Terminal
      Kitty
      Half-block
```

## Readable fallback

```mermaid
this is not a diagram
```

The fence above should remain visible as source instead of becoming a blank
image.
