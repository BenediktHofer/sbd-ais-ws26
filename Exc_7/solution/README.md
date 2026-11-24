## Benedikt Hofer

# Exercise 7: From the log to the lake

A batch job copies the Kafka topic `logs` into a data lake (Parquet files),
every few minutes. Each run **reads** the new records, **writes** them into
the lake, and **remembers** where it stopped.

**Your task:** choose how the job remembers where it stopped, implement it in
about five lines, and show that no record is ever missing or copied twice,
even if a run stops halfway.

**Setup:** A generator writes log records into the Kafka topic `logs` (4
partitions). A Spark batch job reads the new offsets of each partition and
stores them as Parquet files in the lake folder (`data/lake/logs/`). A DuckDB
checker then verifies that every record (partition + offset) is in the lake
exactly once.

<br>

---

## Part 1 

1. **Run the example** (section 1 of the notebook). It copies the whole topic
   twice. Why does the checker fail?

**Answer:**
The example job does not remember where it stopped. `read_new(None)` always
starts at offset 0, so the second run copies all 2,000,000 records again.
Every record is then in the lake twice. The checker counts **2,000,000
duplicates**, so `Exactly once: FAIL`.

<br>

---

2. **Choose an architecture:**
   - **A — State file:** the job saves where it stopped in a small file
     after writing.
   - **B — The lake is the truth:** the job finds where it stopped in the
     lake itself; it writes each run to a staging folder first, then moves
     it into the lake in one step.
   - **C — Remove duplicates when reading:** the lake may contain duplicates;
     readers use a view that keeps each record once.

**Answer:**
I chose **B: the lake is the truth**.

- **A:** The data and the position are saved in two separate steps. A crash
  between them leaves the state file out of date, so the next run writes the
  same records again. That gives duplicates.
- **C:** The duplicates stay in the lake. Every reader has to remove them, and
  anyone who reads the files directly gets wrong numbers.
- **B:** The position is read from the lake itself, so there is only one source
  of truth. `publish()` is a single rename, so a run is either completely in
  the lake or not at all.

<br>

---

3. **Implement** `run_once()` (section 3 of the notebook) with the building
   blocks listed there.

**Answer:**
```python
# Architecture B: the lake is the truth
def run_once():
    start = lake_position()          # 1. where we stopped, read from the lake
    new = read_new(start)            # 2. read what is new
    run = write_files(new, STAGING)  # 3. write it where readers can't see it yet
    publish(run)                     #    then move it into the lake in one step
    # 4. nothing to save: the lake itself is the position
```

**Why it works:**

| Situation | What happens |
|---|---|
| First run | The lake is empty, so the job reads everything and publishes it. |
| New records | The job starts at the end of the lake and reads only the new records. |
| Nothing new | There is nothing to write or publish. The lake stays the same. |
| Stops **while** writing | Half a run is in `STAGING`, but nothing was published. The next run deletes the leftovers and does the run again. |
| Stops **after** writing | The run is in `STAGING`, but was never published. The next run reads the same records again and publishes them. |

The data only reaches the lake in the last step, and that step is atomic. A
crash before `publish` means the run never happened, and the next run simply
repeats it.

<br>

---

4. **Check** it (section 4): `check_all(run_once)` tests five situations,
   including runs that stop halfway. For C: `check_all(run_once, lake_sql=DEDUP_SQL)`.

**Answer:**
`check_all(run_once)`, with the normal lake view and no deduplication:

```
situation                                 in lake  duplicates  missing  not loaded    run  check
-----------------------------------------------------------------------------------------------
1 first run                             2,000,000           0        0           0  21.7s  PASS
2 new records arrive, run again         2,100,000           0        0           0  12.2s  PASS
3 nothing new, run again                2,100,000           0        0           0   0.1s  PASS
4 run stops WHILE writing: right after  2,100,000           0        0     100,000         PASS
  ... then the next run                 2,200,000           0        0           0   7.8s  PASS
5 run stops AFTER writing: right after  2,200,000           0        0     100,000         PASS
  ... then the next run                 2,300,000           0        0           0   6.4s  PASS
-----------------------------------------------------------------------------------------------
Exactly once after every run: YES
```

There are 0 duplicates and 0 missing records in every situation. Right after
each crash, 100,000 records are "not loaded". That is not an error: the next
run loads them.
