# 🧾 On-Call Lab Journal — Regional Health

**Engineer:** Sharon Otieno  **Date:** 2026-08-11

This is your investigation notebook. You are on call for the Regional Health
platform and working the [incident queue](./incidents/README.md). For each
incident you will:

1. **Hypothesis** — from the ticket symptoms alone, predict the cause *before*
   you run anything.
2. **Observation** — record real evidence: k6 output, Grafana/Prometheus
   metrics, `EXPLAIN ANALYZE` plans, lock views, `docker stats`, container logs.
3. **Root cause & mechanism** — explain *why* it happens. Name the database/OS
   mechanic yourself and show the capacity math.
4. **Fix & verify** — make the change, re-run the reproduction, and record the
   before/after.

> There is no answer key. A claim without evidence isn't a diagnosis. "It felt
> slow" is not an observation; `p(95)=1840ms, http_req_failed=32%` is.

---

## How to capture evidence

- **k6:** copy the summary block (`http_req_duration`, `http_req_failed`,
  `iterations`, `vus`).
- **MySQL:** `docker compose exec mysql-db mysql -uroot -plabpassword capacity_lab`
  then run `EXPLAIN ANALYZE ...`, `SHOW CREATE TABLE ...`,
  `SHOW ENGINE INNODB STATUS\G`, or query `performance_schema` / `sys`.
- **Metrics:** Grafana panels or raw Prometheus at http://localhost:9090.
- **Memory / restarts:** `docker stats`, `docker compose logs -f capacity-api`.

Useful Prometheus queries:
```promql
# Throughput (req/s) by route
sum(rate(http_requests_total[1m])) by (route)

# p95 latency by route
histogram_quantile(0.95, sum(rate(http_request_duration_seconds_bucket[1m])) by (le, route))

# Application heap in use
nodejs_heap_size_used_bytes

# DB errors by code
sum(rate(db_errors_total[1m])) by (code)
```

---

## Baseline — steady state (do this first)
*Run:* `k6 run load-tests/00-baseline.js` (healthy system, no incident)

Capture the control group you'll compare every incident against.

| Metric              | Value |
|---------------------|-------|
| Requests/sec (RPS)  | 48.4 req/s |
| p50 latency         | 6.16 ms |
| p95 latency         | 158.4 ms |
| p99 latency         | 203.9 ms |
| Error rate          | 0.00% (0/1500) |
| Peak API heap used  | 35.7 MiB / 160 MiB limit (22.3%) |

Full k6 + `docker stats` output: [`evidence/baseline-k6.txt`](./evidence/baseline-k6.txt)

> SLOs you'll hold the incidents to (target p95, max error rate, RPS floor):
> p95 < 200ms (matches the k6 threshold already in `00-baseline.js`), error rate < 1%, sustained RPS ≥ 45 req/s at 50 concurrent VUs (baseline floor, minus a small margin).

---

## Investigation — OPS-2201
*Ticket:* [Patient name search unusably slow at shift change](./incidents/OPS-2201.md)
*Reproduce:* `k6 run load-tests/reproduce-OPS-2201.js`

### Hypothesis
> From the symptoms alone (fast when isolated, collapses under concurrent
> searches, other endpoints unaffected), I think the cause is
> a missing index on `last_name` forcing a full table scan per search,
> because a full scan is cheap enough to absorb when only one caller is
> waiting on it, but becomes the bottleneck once many callers compete for the
> same finite DB/connection resources at once. I want to specifically check
> whether "other endpoints unaffected" holds up under evidence, since the API
> shares one connection pool across all routes.

### Observation (evidence)
> Investigated with `EXPLAIN`, `SHOW INDEX`, and k6. Full detail:
> [`evidence/OPS-2201-before.txt`](./evidence/OPS-2201-before.txt)
> ```
> EXPLAIN SELECT * FROM patients WHERE last_name = 'Smith';
>   type=ALL  key=NULL  rows=98191  filtered=10.00   -- full table scan
> SHOW INDEX FROM patients;  -- only the PRIMARY key on id; nothing on last_name
> SELECT COUNT(DISTINCT last_name), COUNT(*) FROM patients;
>   distinct_last_names=10   total=100000   -- every value matches ~10,000 rows
> Solo (1 VU) request: avg=548ms med=520ms p95=1.01s -- "fine when isolated" checks out
> ```
| Metric (under load)        | Value  | vs. baseline |
|-----------------------------|--------|--------------|
| p95 latency                 | 53.69s | baseline 158ms → **340×** worse |
| RPS                         | 3.63/s | baseline 48.4/s → **13×** worse |
| Error rate                  | 0.00%  | unchanged (requests hang, they don't fail) |
| Rows examined / req         | 98,191 (full table) | baseline: not applicable, but ideal is ≈50 |
| Data transferred / response | ~3.7 MB | full `SELECT *` over ~10,000 matching rows |

> **Disproving the ticket:** the report claims "recent patients... is always
> fast, even when search is dying." I ran `/api/patients/recent` (5 VUs)
> concurrently with the search storm (200 VUs). Its median latency jumped from
> <10ms (baseline) to **15.3s**, p95 **30.8s** — a >1500× regression. The claim
> is **false**: `recent` is not immune, it's just less exposed. Both routes
> share one `mysql2` pool (`connectionLimit: 2`), so `recent` queues behind the
> same two connections `search` is holding open for seconds at a time.

### Root cause & mechanism
> Two compounding mechanisms, not one:
> 1. **Missing index → full table scan.** `last_name` has no index, so MySQL
>    scans all ~98,191 rows per request (`type=ALL` in `EXPLAIN`) regardless of
>    match count.
> 2. **Terrible selectivity + unbounded payload.** The seed data has only 10
>    distinct last names for 100,000 patients (10% selectivity) — every search
>    matches ~10,000 rows, and the query is `SELECT *` (including a `notes`
>    TEXT field, ~240 bytes/row), so each response serializes/transmits ~3.7MB.
> 3. **Connection-pool serialization.** `api/database.js` caps the shared
>    MySQL pool at `connectionLimit: 2` (queue is unbounded — callers wait
>    instead of erroring). With service time W≈0.52s per (uncontended) query
>    and only 2 connections, theoretical max throughput = `c/W = 2/0.52s ≈
>    3.85 req/s`. Measured plateau: **3.63 req/s** — matches within ~6%.
>    Latency under load is queueing delay (Little's Law), not query cost:
>    with 200 concurrent callers competing for 2 "lanes," wait time grows
>    roughly linearly with elapsed time, producing the 53.69s p95.
> Ideal cost for ~100,000 rows: an index lookup for a specific patient should
> examine O(log n) ≈ tens of rows via a B-tree, not 98,191 — roughly a
> **2,000×** difference in rows touched, before even accounting for payload size.

### Fix & verify
> The change you made: (1) added `INDEX idx_last_name (last_name)` to the
> `patients` table (`data-seed/seed.sh`); (2) changed the search query in
> `api/server.js` from `SELECT *` to explicit columns (dropping the large
> `notes` field) with `LIMIT 50`, so it returns a sane page instead of every
> matching row.
> Re-run evidence — new query behaviour: `EXPLAIN ANALYZE` now shows
> `Index lookup on patients using idx_last_name`, actual rows=50,
> actual time≈0.4ms (down from a 98,191-row scan taking 500ms+).
> Full detail: [`evidence/OPS-2201-after.txt`](./evidence/OPS-2201-after.txt)
> New p95: **489ms**  New RPS: **611.8/s**  Improvement factor: **110× (p95), 168× (RPS)**
> Any trade-off introduced by your fix? Yes — p95 is still just over the 300ms
> SLO threshold. The query itself is now sub-millisecond, so the residual tail
> is pure connection-pool queueing (`connectionLimit: 2` shared by all
> routes): effective service time is now ~3.3ms/query, but 200+ concurrent
> callers still queue for only 2 connections. `recent-patients` under the same
> storm improved from 15.3s → 401ms median (~38×) but is likewise still
> pool-bound. Fixing the query was necessary but not sufficient to fully meet
> the SLO under this offered load — pool sizing is the next lever, and it's
> exactly the mechanism OPS-2202 investigates.

---

## Investigation — OPS-2202
*Ticket:* [Whole app freezes during surges, DB looks idle](./incidents/OPS-2202.md)
*Reproduce:* `k6 run load-tests/reproduce-OPS-2202.js`

### Hypothesis
> Given the query is trivial and the DB is idle yet requests pile up, I think
> the bottleneck is the application's own MySQL connection pool, because
> OPS-2201 already showed `api/database.js` caps the shared pool at
> `connectionLimit: 2` with an unbounded queue — a resource that lives in the
> Node process, not in MySQL, so MySQL's own dashboards would correctly show
> it as idle while callers pile up waiting for one of only two "lanes."

### Observation (evidence)
> Full detail: [`evidence/OPS-2202-before.txt`](./evidence/OPS-2202-before.txt)
> ```
> SHOW VARIABLES LIKE 'max_connections';  -> 151   (huge unused headroom)
> SHOW STATUS LIKE 'Threads_connected';   -> 3
> docker stats (~15s into the 2000-VU surge):
>   capacity-api  CPU 1.06%  MEM 38.83MiB/160MiB
>   mysql-db      CPU 1.14%  MEM 479.8MiB/7.68GiB
> No error/crash lines in `docker compose logs capacity-api` during the surge.
> ```
| Metric                    | Value  | vs. baseline |
|---------------------------|--------|--------------|
| Successful RPS (plateau)  | 400.9/s | baseline 48.4/s (higher because `/recent` is a cheap query, but still far below the 2000-VU offered load) |
| p95 / p99 latency         | 6.44s / 10.92s | baseline 158ms / 204ms |
| Error / timeout rate      | 0.00% | requests hang, they don't fail (unbounded queue) — **this part of the ticket ("returns 500s") did not reproduce here** |
| Avg service time per query (s) | ~0.005s (5ms) | derived: connections/throughput = 2/400.9 |

### Root cause & mechanism
> The paradox resolves once you separate "database work" from "waiting for a
> database connection." The query itself (`ORDER BY id DESC LIMIT 50` on the
> primary key) is genuinely cheap and MySQL genuinely is idle — that part of
> the ticket is **true**. But it can't run until the Node process hands it one
> of only 2 pooled connections, and with `queueLimit: 0` (unbounded), the 3rd
> through 2000th caller just wait in a FIFO line in application memory. That
> queue is the "something database-related" the app is stuck on — it's a
> resource the app imposes on itself, not a database resource, which is why
> DB-side dashboards showed nothing.
> - Measured avg service time W = **0.005 s** (5ms/query, derived above)
> - Target throughput λ = **2000 req/s** (to match the offered surge without queueing)
> - Required capacity = λ × W = 2000 × 0.005 = **10 connections** minimum to
>   avoid queueing at that offered load; chose **20** for headroom, still <15%
>   of MySQL's `max_connections=151`.
> Why does making it arbitrarily large eventually stop helping? Because the
> pool isn't the only finite resource — MySQL's own `max_connections`, CPU,
> and (as we found after fixing this) the single Node event loop's own
> per-request overhead all impose their own ceilings. Past those, a bigger
> pool just relocates where callers queue rather than removing the queue.

### Fix & verify
> The change you made: raised `api/database.js`'s pool from
> `connectionLimit: 2, queueLimit: 0` to `connectionLimit: 20, queueLimit: 100`
> — a 10× pool increase sized from the Little's-Law math above, plus a
> **bounded** queue so a surge beyond capacity fails fast instead of hanging.
> Full detail: [`evidence/OPS-2202-after.txt`](./evidence/OPS-2202-after.txt)
>
> At a **realistic** surge (100 concurrent VUs — a plausible shift-change
> headcount): **New RPS: 481.5/s  New error rate: 0.00%  New p95: 323ms**
> (clean win, no tuning needed beyond the pool resize).
>
> At the reproduction script's literal **2000-VU** extreme: New RPS ≈ 566/s
> for *successful* requests, but **New error rate: ~65%** — most callers now
> get a fast, explicit `5xx` instead of a silent multi-second hang once the
> 20-connection + 100-slot queue fills. `docker stats` now shows real work in
> both tiers (capacity-api 144.98% CPU, mysql-db 31.86% CPU — vs. ~1% each
> before), confirming the DB/app were previously idle only because work was
> stuck in a JS-side queue, not because there was no work to do.
>
> What upstream protection would make a burst degrade gracefully instead of
> collapsing? Exactly this — a **bounded queue** (`queueLimit`) that trades
> "eventually succeeds, invisibly, after seconds" for "fails fast, loudly,
> immediately." **Trade-off:** this means the ticket's own reproduction script
> (`http_req_failed: ['rate<0.05']`) now fails its threshold at 2000 VUs,
> because that threshold implicitly assumed unbounded queueing (slow-but-
> always-succeeds) counts as passing. We chose to keep the bounded queue
> anyway: failing fast under a synthetic spike far beyond any plausible
> shift-change headcount is safer than an invisible hang, and it keeps p50
> latency low for whoever *is* served rather than degrading everyone equally.

---

## Investigation — OPS-2203
*Ticket:* [Bed admissions fail with DB errors under load](./incidents/OPS-2203.md)
*Reproduce:* `k6 run load-tests/reproduce-OPS-2203.js`

### Hypothesis
> Given one-at-a-time works but concurrent admits to the *same* hospital fail,
> I think the cause is _____________________________________________________
> and the failure will show up as ______ (a DB error? a timeout? a stall?) ___.

### Observation (evidence)
> While the reproduction runs, inspect concurrent writers to one row:
> ```sql
> SELECT * FROM performance_schema.data_locks\G
> SELECT * FROM sys.innodb_lock_waits\G
> SHOW ENGINE INNODB STATUS\G   -- TRANSACTIONS section
> ```
> Paste the most telling waiter/blocker rows and the failure signature you saw
> (a DB error + code, a timeout, or stalled/near-zero throughput):
> ```
>
> ```
| Metric                     | Value | vs. baseline |
|----------------------------|-------|--------------|
| p95 / p99 latency          |       |              |
| Max successful admits/sec  |       |              |
| DB error(s) + code         |       |              |
| Error rate                 |       |              |

### Root cause & mechanism
> Explain why concurrency cannot beat serialization on a single hot row. If the
> critical section is held for W seconds per admit, what is the theoretical max
> throughput for that one row, regardless of how many callers pile on?
> 1 / W = ______ admits/sec. Where does the time in the critical section go, and
> which of the transactional guarantees is enforcing the wait? ________________

### Fix & verify
> The change you made (consider: shrinking the critical section, moving slow
> work out of the transaction, atomic guarded updates, reducing contention on
> the hot row): _____________________________________________________________
> Re-measured throughput / error rate: ______________________________________

---

## Investigation — OPS-2204
*Ticket:* [Nightly export crashes the service repeatedly](./incidents/OPS-2204.md)
*Reproduce:* `k6 run load-tests/reproduce-OPS-2204.js`

### Hypothesis
> Given memory spikes right before each restart and only the big export is
> affected, I think the cause is ___________________________________________
> because __________________________________________________________________.

### Observation (evidence)
> Watch `nodejs_heap_size_used_bytes`, GC pauses, and restarts:
> ```bash
> docker stats
> docker compose logs -f capacity-api
> ```
| Metric                          | Value |
|---------------------------------|-------|
| Approx. payload size per request|       |
| Peak heap before crash          |       |
| Time-to-first-crash             |       |
| Container restart count         |       |
| GC pause trend                  |       |

> Paste the crash / exit log lines:
> ```
>
> ```

### Root cause & mechanism
> Estimate per-row size, then the full payload: rows × bytes/row = ______ MB.
> With C concurrent callers, peak resident memory ≈ ______ MB — compare to the
> container's memory budget (160MB locally / 256MB in prod). Explain what happens
> to GC frequency, CPU, and
> throughput as live heap approaches the limit, and why the current approach
> uses O(N) memory while a better one could use far less. ____________________

### Fix & verify
> The change you made (consider: bounding how much of the result set is in
> memory at once, streaming to the response, sensible page sizes, compression):
> ____________________________________________________________________________
> Re-run evidence — new peak heap: ______  restarts: ______  error rate: ______

---

## Post-incident review (synthesis)

> Rank the four incidents by **blast radius** (threat to overall availability at
> scale), justified with your measured numbers:
> 1. ____________________________________________________________________
> 2. ____________________________________________________________________
> 3. ____________________________________________________________________
> 4. ____________________________________________________________________
>
> If you could ship only **one** fix before a launch, which and why?
> ____________________________________________________________________________
>
> For each incident, what alert or dashboard would have caught it in production
> *before* a user filed a ticket? ____________________________________________
