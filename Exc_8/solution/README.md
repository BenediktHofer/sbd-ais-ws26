## Benedikt Hofer

# Exercise 8: The crash report, live

A Spark streaming query counts severe crashes per user and 10-second interval
and writes an alert to `crash_alerts` when a user has more than 2. The
**on-call engineer** needs the alert ≤ 20 s after the interval ends (p95), the
**operations team** a correct report (≥ 99 %). The catch: 5 % of the records
arrive up to 30 s late.

**The example** (watermark 5 s, `append`) fails the operations team (88.7 %
correct): crashes later than ~5 s are dropped by the watermark, and `append`
writes every row only once, so a row is never corrected.

<br>

## 1. Decision: B — alert early, correct later

```python
def start_query():
    records = read_stream().withWatermark("event_time", "30 seconds")
    return write_alerts(crash_report(records), mode="update")
```

- **Watermark 30 s** = the maximum lateness, so no late crash is dropped.
- **`update`** sends an alert in the micro-batch that sees the 3rd crash and a
  new version (same key, higher count) whenever the count changes.

**Why not A or C?** A (watermark 30 s, `append`) sends every alert only after
≥ 30 s, which is too slow for the on-call engineer. C works, but needs two code
paths, and the fast stream and the batch report can disagree. B serves both
teams with one query.

**Costs:**
- Every reader must handle several messages per key: the pager keeps the
  **first**, the operations team the **latest**.
- The first alert may show a count that is later raised (3 → 4). A row is
  final only once the watermark has passed it (≈ 30 s later).
- ≈ 3× more state than the example.
- Alerts and report cannot disagree, because both come from the same messages.

<br>

## 2. The query in Spark

Each **micro-batch** (≈ 2 s) reads the new Kafka offsets, adds the crashes to
the counts per (interval, user) in the **state**, writes the changed rows to
Kafka, and only then notes the batch in the **checkpoint**. The **watermark**
(newest event time − 30 s) decides when an interval is complete and its state
can be dropped.

**Delay** (`ui-delay.png`): Batch Duration ≈ 2 s and Global Watermark Gap
≈ 32 s (30 s + one batch). In `update` mode the gap does **not** delay alerts:
a page goes out one micro-batch after the 3rd crash arrives, so **p50 = 0.3 s**.
The slowest 5 % are problems whose 3rd crash itself arrived late, which gives
**p95 = 19.5 s**.

![delay](ui-delay.png)

**State** (`ui-state.png`): ≈ 2,400 state rows (one count per interval and user,
≈ 4 open intervals = 10 s window + 30 s watermark). Every ~10 s, about 640 rows
of the oldest interval are removed. **Late rows dropped: 0**, so nothing is
lost. The example kept ≈ 760 rows but dropped 248 late rows.

![state](ui-state.png)

**Restart** (`ui-runs.png`): both of my runs have the **same ID** but a **new
Run ID**. The failed run stopped at batch 25: batch 26 was written to Kafka but
not committed. The restart reused the checkpoint (offsets, commit log, state,
watermark) and ran batch 26 again with the same records, which produced the
same messages twice (the *repeats*).

![runs](ui-runs.png)

The checkpoint behaves like **Exercise 7's architecture A (state file)**:
output and position are saved in two separate steps, so a crash between them
causes duplicates (at-least-once).

<br>

## 3. The pager

The pager pages only for the **first** message per key. In my run it ignored
163 of 821 messages:
- **26 repeats**: batch 26 was written again after the restart.
- **137 updates**: in `update` mode a new count (e.g. a 4th or late crash)
  creates a new message for the same problem.

**Without its `if`**, every message would be a page: 821 pages for 658
problems. The engineer would be paged again after every restart and on every
count change.

<br>

## 4. Output of `check_all`

```
THE CHECK: 260,000 log records in 130 s, 13,015 of them late (by up to 30 s);
           your query was stopped once and restarted from its checkpoint.
THE TRUTH: 658 problems (a user with more than 2 severe crashes in one 10-second interval) in 8 intervals,
           counted over every record written, late ones included.

ON-CALL ENGINEER: a page at most 20 s after the interval ends, for 95 % of the problems
  delay of the page after the interval ends             p50 0.3 s · p95 19.5 s        MET
  problems paged                                        658 of 658 (100.0 %)
  messages in crash_alerts → pages                      821 → 658
    ignored: repeats (written again after the restart)  26
    ignored: updates (a new count, same problem)        137

OPERATIONS TEAM: a correct report, at least 99 % of the rows right, late records included
  rows correct (right problem, right count)             658 of 658 (100.0 %)          MET
    missing: a problem not in the report                0
    wrong count                                         0
    extra: in the report, but not a problem             0
  read from                                             ops_view(messages)

RESULT: on-call engineer served (p95 19.5 s, needs ≤ 20 s) · operations team served (100.0 % correct, needs ≥ 99 %)
```
