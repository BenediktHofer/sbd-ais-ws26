## Benedikt Hofer

# Exercise 9: The dashboard, on demand

Apache Pinot reads the Kafka topic `logs` itself and answers SQL when a screen
asks (*pull*). The dashboard has two panels, **crash report** (users with more
than 2 severe crashes per 10-second interval) and **error rate** (records per
10-second interval and status), on 50 screens that refresh every 5 s (10
refreshes/s). Each panel must be **fast** (p95 ≤ 100 ms), **scale** (≤ 1,000,000
records touched per query), be **fresh** (≤ 5 s), be **correct** (≥ 99 %), and
**new questions** must still be answered from the raw records in `logs`.

**The example** (raw records, no index) is fresh, correct and answers new
questions, but it is **neither fast nor scalable**. Under load, the screens
stopped after 8 s because queries piled up: 79 of 81 crash reports and 61 of 81
error rates took over 5 s. Each panel touches every record:

| Example | records touched | spent on |
|---|---|---|
| crash report | 2,327,349 (2,312,615 values scanned in the filter, 14,734 read) | **finding**: `REGEXP_LIKE` on every `content` to find ~15k crashes |
| error rate | 2,240,000 (0 scanned, 2,240,000 read) | **counting**: no `WHERE`, every record read and counted into ~100 rows |

<br>

## 1. My design: one rollup table for both panels (C)

```python
schema = copy.deepcopy(SCHEMA)
logs = realtime_table(schema)                                    # raw records, as in the example

rollup = realtime_table(ROLLUP_SCHEMA, "interval_start")         # 2nd table on the same topic
rollup["ingestionConfig"] = ROLLUP_INGESTION                     # transforms + COUNT(*) -> records
rollup["tableIndexConfig"]["noDictionaryColumns"] = ["records"]
TABLES = [(schema, logs), (ROLLUP_SCHEMA, rollup)]
```

```sql
-- CRASH_REPORT
SELECT interval_start, crash_user, SUM(records) AS crash_count
FROM logs_rollup WHERE crash_user <> ''
GROUP BY interval_start, crash_user HAVING SUM(records) > 2 LIMIT 100000

-- ERROR_RATE
SELECT interval_start, status, SUM(records) AS records
FROM logs_rollup GROUP BY interval_start, status LIMIT 100000
```

**Where the work happens: at write time, in `logs_rollup`.** When Pinot reads a
record from Kafka, it does the work of both panels once for that record:

- **Crash report (a finding problem):** an *ingestion transform* decides once
  whether the record is a severe crash. If it is, `crash_user` is the user;
  otherwise it is `''`. The expensive regex now runs once per record at
  ingestion, not 10 times per second over the whole log.
- **Error rate (a counting problem):** *ingestion aggregation*
  (`COUNT(*)` → `records`) merges all records with the same
  (`interval_start`, `status`, `crash_user`) into one row, already in the
  consuming segment.

Many rows become few: **2,480,000 records → 21,522 rollup rows (≈ 115×)**. Both
panels then only sum pre-counted rows. `logs` keeps the raw records without an
index, only for new questions.

**Why one table for both panels:** both panels group by the same 10-second
interval. Their keys (status, severe-crash user) fit into one small row key, so
one extra Kafka consumer and one table serve both. Unlike a star-tree, the
rollup is also compact in the **consuming** segments, so the newest records are
cheap too.

**Rejected alternative: B, a star-tree inside `logs`** (measured with
`check_all`). It meets all five requirements too, but it does more work for the
same answer. Pinot builds the star-tree only when it **seals** a segment, so the
4 consuming segments (up to 4 × 100,000 records) are still read record by record
on every refresh:

| (topic ≈ 2.1 M records) | crash report touched | error rate touched | p95 under load |
|---|---|---|---|
| B: star-tree in `logs` | 230,261 | 220,186 | 50 / 43 ms |
| C: rollup table (mine) | 12,462 | 6,297 | 55 / 43 ms |

B reads 18–35× more. This amount does not grow with the log, but it grows with
partitions × flush threshold, and B's segments are ~10 % larger per record
(star-tree + 2 extra columns). **A, indexes**, was rejected without a
measurement: an index makes *finding* cheaper but cannot count. The error rate
has no `WHERE`, so it would still read all 2.2 M records.

**What it costs:**
- **Storage:** `logs` stores every raw record (475 MB of sealed segments for
  2.48 M records). `logs_rollup` stores only 21,522 rows, still in its consuming
  segments (none sealed yet, since it never reaches 100,000 rows).
- **Ingestion:** Pinot reads the topic **twice**, once per table, and evaluates
  the regex transform on every record.
- **The rollup grows with time, not with records:** about 4 × (3 statuses +
  crash users) rows per interval, and the 4 partitions each hold their own row
  for a key. A dashboard that runs for months should filter
  `interval_start > now - X`.
- **Fixed rules:** the rollup stores only what was planned. A new panel next
  month, for example *crashes of any severity*, cannot be answered from
  `logs_rollup`. I would add a column (e.g. `any_crash_user` with a transform
  without the severity condition) or create a new rollup table, and let Pinot
  **re-read the topic** (`auto.offset.reset: smallest`). That works only while
  Kafka still keeps the records (retention). Records ingested before the change
  keep the old values. Until then, the panel can run on `logs` directly (slow,
  but correct).

<br>

## 2. Inside Pinot

**How much less work** (crash report, the panel that gained the most time;
`ui-stats.png`, Query Console, after the check, topic of 2.48 M records):

| | timeUsedMs | numEntriesScannedInFilter | numDocsScanned | numEntriesScannedPostFilter | totalDocs |
|---|---|---|---|---|---|
| example (`logs`) | 1,388 | 2,591,913 | 22,796 | 45,592 | 2,480,000 |
| mine (`logs_rollup`) | 10 (119 in the screenshot, first run) | 21,522 | 21,054 | 63,162 | 21,522 |

The filter scans **120× fewer values** (2.59 M → 21.5 k), and the query is
~100–140× faster. The error rate gains even more on work: 2,480,000 → 21,522
records read (115×), 26 → 2 ms.

![stats](ui-stats.png)

**Which operator does it** (`ui-plan.png`, read from the bottom up): the plan
still ends in a `FILTER_FULL_SCAN(crash_user != '')`, followed by
`GROUP_BY(... sum(records))`. The example's plan has the same shape:
`FILTER_FULL_SCAN(regexp_like(content, '(?i)crash'))` AND
`FILTER_FULL_SCAN(severity IN ...)`, then `TRANSFORM(floor(timestamp/10000)...)`
and `GROUP_BY count(*)`. The difference is **not a faster operator but another
table**: the full scan runs over 21 k pre-counted rows instead of 2.5 M raw
records, with a cheap `!=` on a short string instead of a regex on a 20-word
sentence. The `TRANSFORM` step is also gone, because `interval_start` was
computed at ingestion. The real work happened before the query, in the
ingestion transform and aggregation.

![plan](ui-plan.png)

**Where Pinot remembers how far it has read** (`ui-segment.png`): in the
**segments themselves**. Each sealed segment's metadata (stored in ZooKeeper by
the controller) holds `segment.realtime.startOffset` = 0 and
`segment.realtime.endOffset` = 100000 for partition 0. When a segment is sealed,
the data and its end offset are committed together, and the next consuming
segment starts at that offset. Pinot uses no consumer group. After a restart, it
continues after the last sealed segment and reads the consuming part again.
This is **architecture B of Exercise 7, "the lake is the truth"**: the position
is part of the stored data and is committed in one step with it. It is not a
separate state file (A), so a crash can neither lose records nor duplicate
them.

![segment](ui-segment.png)

**Why late records count without a watermark:** nothing is ever *finalized*.
Each refresh computes the panel again from everything Pinot holds. A record
that arrives 30 s late is one more row in `logs`. In `logs_rollup`, it adds 1 to
the row of its (old) interval, or creates a new row there. The next query
includes it, so both panels were 100 % correct with 5 % late records.

**What that costs compared with Exercise 8:**
- **Work on every read:** Exercise 8 computed each result once, in advance
  (push), and kept state only until the watermark passed (≈ 2,400 state rows).
  Pinot recomputes both panels on every refresh, 10 × per second, and must keep
  **all** the data the queries need, forever. That is why the work must be
  moved to write time (rollup) to stay fast.
- **No "final" and no push:** a row of the dashboard can still change at any
  later refresh, and nobody is notified. Pinot cannot page the on-call engineer
  when an interval is complete or a user crosses 2 crashes. Someone has to ask.

<br>

## 3. Output of `check_all`

```
THE CHECK: Pinot read the topic (2,360,000 records before the check) into logs, logs_rollup in 62 s;
           then 120,000 live records in 60 s, 6,018 of them late (by up to 30 s),
           while 50 screens refreshed the dashboard every 5 s (10 refreshes/s, both panels).
THE TRUTH: counted over every live record written, late ones included, in 5 complete 10-second intervals:
           143 problems (crash report) and 15 rows (error rate).

FAST: each panel answers in at most 100 ms (p95), at 10 refreshes/s
  crash report: time per answer, 50 screens refreshing      p50 18 ms · p95 63 ms             MET
    time per answer alone (one query, nothing else running) 14 ms
  error rate: time per answer, 50 screens refreshing        p50 7 ms · p95 38 ms              MET
    time per answer alone (one query, nothing else running) 4 ms

SCALES: each panel touches at most 1,000,000 records per query (scanned to find the rows + read),
        so that it stays fast when the log grows
  crash report: records touched per query                   35,068                            MET
    values scanned to find the rows (filter)                17,726
    records read (the rows found)                           17,342
    values read to count them (aggregate)                   52,026
  error rate: records touched per query                     17,726                            MET
    values scanned to find the rows (filter)                0
    records read (the rows found)                           17,726
    values read to count them (aggregate)                   53,178

FRESH: a record counts on the dashboard at most 5 s after it was written (p95)
  delay until a live record counts (error rate)             p50 0.0 s · p95 0.1 s             MET

CORRECT: at least 99 % of the rows of each panel right, late records included
  crash report: rows right                                  143 of 143 (100.0 %)              MET
  error rate: rows right                                    15 of 15 (100.0 %)                MET

NEW QUESTIONS: answered from the table `logs` within 5 s, without changing any table
  what happened to one user? (their last 20 failures)       8 ms                              MET
  which IP addresses caused the most vulnerability alerts?  812 ms                            MET

COST: what the tables store
  logs: rows                                                2,480,000
  logs: size of its sealed segments                         475 MB
  logs_rollup: rows                                         21,522
  logs_rollup: size of its sealed segments                  none sealed yet

RESULT: fast · scales · fresh · correct · new questions answered
```
