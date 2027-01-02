# Webhook delivery

A **timeout** does not mean the webhook failed. The receiver can save the
event even if the response never reaches the worker.

```mermaid
flowchart LR
  Q[(Delivery queue)] --> W[POST /webhooks] --> R{Outcome?}
  R -->|2xx| D(Delivered)
  R -->|Timeout| B(Retry later)
  R -->|410| S(Unsubscribe)

  style D fill:#c5efd6,stroke:#40a270,color:#154628
  style B fill:#ffe0b5,stroke:#df983f,color:#643710
  style S fill:#ffd2dc,stroke:#d35b77,color:#682337
```

> [!TIP]
> Use `event_id` to [ignore duplicates](#duplicate-events). Each retry carries the same ID.

## Retry schedule

| Attempt      |  Delay | Time since first attempt |
| :----------- | -----: | -----------------------: |
| First retry  |   30 s |                    00:30 |
| Second retry |  2 min |                    02:30 |
| Final retry  | 10 min |                    12:30 |

## Duplicate events

A unique index on `event_id` lets the first insert win.

```sql
INSERT INTO inbox (event_id, payload)
VALUES ($1, $2)
ON CONFLICT (event_id) DO NOTHING
RETURNING event_id;
```

Return `200 OK` even if the event is a duplicate.
