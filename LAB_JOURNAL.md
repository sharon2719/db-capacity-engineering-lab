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
> I think the cause is the admit handler holding an exclusive row lock on the
> hospital row for far longer than the write itself needs — likely because
> some slow step (the code's comment mentions notifying an external bed
> registry) runs *inside* the transaction, before commit — and the failure
> will show up as a real database error (a lock-wait timeout), since InnoDB
> would eventually give up waiting rather than stall forever.

### Observation (evidence)
> Full detail: [`evidence/OPS-2203-before.txt`](./evidence/OPS-2203-before.txt)
> ```sql
> SELECT COUNT(*) FROM performance_schema.data_lock_waits;  -> 190 waiters
> SELECT wait_age, locked_table, locked_index, locked_type, waiting_lock_mode,
>        waiting_query, blocking_pid FROM sys.innodb_lock_waits LIMIT 5;
>   locked_table=hospitals  locked_index=PRIMARY  locked_type=RECORD
>   waiting_lock_mode=X,REC_NOT_GAP
>   waiting_query: UPDATE hospitals SET available_beds = available_beds - 1 WHERE id = 1
>   wait_age growing past 6-7s (innodb_lock_wait_timeout=5s)
> ```
> Direct curl at 60-200 concurrent same-hospital admits reproduced two real
> error bodies:
> `{"error":"ER_LOCK_WAIT_TIMEOUT","message":"Lock wait timeout exceeded; try restarting transaction"}`
> `{"error":"ERROR","message":"Queue limit reached."}`
| Metric                     | Value | vs. baseline |
|----------------------------|-------|--------------|
| p95 / p99 latency (expected_response, 500 VUs) | 55.07s / 58.96s | baseline 158ms / 204ms |
| Max successful admits/sec  | ~1.8/s (theoretical, matches measured 86 successes/30s ≈ 2.9/s during ramp) | vs. 48.4/s baseline RPS on a cheap read |
| DB error(s) + code         | `ER_LOCK_WAIT_TIMEOUT` (106 occurrences) + pool `"Queue limit reached."` (26,700) | n/a |
| Error rate                 | 99.73% (32,456 / 32,542) | baseline 0.00% |

### Root cause & mechanism
> The admit handler does `BEGIN` → `UPDATE ... WHERE id=?` (takes an InnoDB
> exclusive record lock, `X,REC_NOT_GAP`, on that hospital's primary-key row)
> → `await notifyBedRegistry()` (a **simulated 500ms external network call**)
> → `COMMIT`. The row lock is held for the *entire* transaction, including
> that unrelated external call — so every other writer targeting the same
> row must wait out the full 500ms+ before it can even attempt its own update.
> This is exactly the transactional guarantee at work: InnoDB's 2-phase
> locking holds exclusive locks until commit/rollback to guarantee
> isolation, so a second transaction literally cannot modify the same row
> until the first releases it — no amount of extra CPU, connections, or
> threads changes that, because the guarantee is about *this one row*, not
> about system capacity.
> - Measured critical section length: W ≈ **0.55s** (solo admit latency,
>   matches the mocked 500ms notify call almost exactly)
> - Theoretical max throughput for **this one row**, at any concurrency:
>   1 / W = 1 / 0.55s ≈ **1.8 admits/sec**
> Different hospitals (different primary-key rows) don't share this lock, so
> they don't contend with each other — matching the ticket's own observation
> that a different hospital "held up better."

### Fix & verify
> The change you made: removed the explicit transaction and made the bed
> decrement a single atomic, auto-committed statement —
> `UPDATE hospitals SET available_beds = available_beds - 1 WHERE id = ? AND available_beds > 0`
> (the guard also fixes a latent bug: the old code could drive beds negative)
> — then moved `notifyBedRegistry()` to run **after** the response is sent,
> with no lock held during its latency.
> Full detail: [`evidence/OPS-2203-after.txt`](./evidence/OPS-2203-after.txt)
>
> New solo latency: **~13ms** (down from ~550ms, a **~43×** shorter critical
> section). No `ER_LOCK_WAIT_TIMEOUT` observed anywhere post-fix — the lock is
> released long before the 5s timeout could ever fire.
>
> Re-measured throughput / error rate: at the ticket's literal 500-VU
> same-hospital storm, successful admits rose from 86 to **2,519** (≈**29×**
> more successful admits), matching the new 1/W prediction (1/0.013s ≈ 77/s vs.
> measured ≈84/s, within ~9%) — the row lock is *still* the ceiling for one
> hospital, we just raised that ceiling ~43-47×. Remaining failures under this
> synthetic 500-at-once load are now 100% fast `"Queue limit reached"` pool
> rejections (the OPS-2202 mechanism), not database timeouts. At a **realistic**
> drill scale (40 concurrent admits to one hospital): **0% errors**, p95=318ms,
> 157.7 req/s — a clean win.
>
> **Trade-off:** moving the registry notify outside the transaction means the
> local bed count and the external registry are no longer updated atomically.
> A failed notify after commit now just gets logged rather than rolling back
> the admission — trading strong cross-system consistency for a large
> throughput gain. A production version would want a retry/outbox mechanism
> for that notify rather than a bare log line.

---

## Investigation — OPS-2204
*Ticket:* [Nightly export crashes the service repeatedly](./incidents/OPS-2204.md)
*Reproduce:* `k6 run load-tests/reproduce-OPS-2204.js`

### Hypothesis
> Given memory spikes right before each restart and only the big export is
> affected, I think the cause is the export endpoint loading the entire
> patient table into memory in one `SELECT *` with no `LIMIT`, then building
> one giant JSON response, because the endpoint's own comment says "full
> patient export" and the ticket says it's correlated with the table's
> growth (~100,000 rows and climbing) — classic O(N) memory that gets worse
> as data grows, with no code change required to make it fail sooner.

### Observation (evidence)
> Full detail: [`evidence/OPS-2204-before.txt`](./evidence/OPS-2204-before.txt)
> ```bash
> docker stats  # MEM% hit 99.93-99.94% within ~10-20s of the reproduction starting
> docker inspect capacity-api --format '{{.State.Status}} RestartCount={{.RestartCount}} OOMKilled={{.State.OOMKilled}} ExitCode={{.State.ExitCode}}'
>   -> caught directly mid-transition: restarting RestartCount=2 OOMKilled=true ExitCode=137
> docker logs capacity-api  # only "capacity-api listening on :3000" repeated once per
>   restart -- no app-level error line; this is a hard kernel kill, not a caught error.
> ```
| Metric                          | Value | 
|---------------------------------|-------|
| Approx. payload size per request| ~24MB+ raw column data (100,000 rows × ~240 bytes/row) plus a full duplicate as the built JSON string/response buffer |
| Peak heap before crash          | pinned at 159.9/160MiB (99.9%+ MEM) within ~10-20s |
| Time-to-first-crash             | <20s into the 2-minute, 50-VU reproduction |
| Container restart count         | 0 → 4 over the full 2-minute run (`restart: unless-stopped` crash-loop) |
| GC pause trend                  | not applicable — V8's `--max-old-space-size=256` lets it believe it can grow past the container's real 160MB cgroup limit, so it never feels enough pressure to GC aggressively before the kernel OOM-killer intervenes first |

> Also tested the ticket's claim that it "takes down *other* users' requests
> too": ran the export storm (50 VUs) concurrently with `/api/patients/recent`
> (5 VUs). Result: `recent` — normally <10ms — got both outright errors (5)
> and slow successes (avg 5.85s). **Confirmed**: the whole process gets
> OOM-killed and restarted, taking every in-flight request down with it,
> regardless of which endpoint it was for.

### Root cause & mechanism
> `SELECT * FROM patients` with no `LIMIT` pulls all ~100,000 rows into one
> JS array, then `res.json()` serializes the *entire* array into one JSON
> string/buffer before sending anything — so at peak, both the row-object
> array **and** its full JSON serialization are alive in memory
> simultaneously, for a single request.
> Estimate: rows × bytes/row = 100,000 × ~240 bytes ≈ **24MB** of raw column
> data alone; accounting for the JSON string, V8 object overhead, and the
> driver's own buffers, peak memory for one export easily reaches several
> times that. With C concurrent callers (or an ETL job retrying after a
> timeout), peak resident memory ≈ C × (that per-request peak) — it does not
> take many concurrent/retried exports to exceed the 160MB local budget (or
> the 256MB production one). As live heap approaches the cgroup limit, V8
> doesn't necessarily GC harder first — here it's actively told (via
> `NODE_OPTIONS=--max-old-space-size=256`) that it has headroom the container
> doesn't actually have, so the *kernel* OOM-killer fires before V8 ever
> feels enough memory pressure to collect. The fix isn't "make the container
> bigger" — it's that this approach uses **O(N)** memory (N = table size) when
> the client only ever needs to see, and the server only ever needs to hold,
> a small bounded window of rows at a time.

### Fix & verify
> The change you made: replaced the single unbounded query with **keyset-
> paginated batches** of 1000 rows (`WHERE id > ? ORDER BY id LIMIT 1000`),
> writing rows to the response as each batch arrives via the ordinary
> `pool.query()` API, and **awaiting the response's `drain` event** before
> fetching more when the client is a slow reader — so peak memory is bounded
> by batch size, not table size, for both a fast DB and a slow client.
> Full detail: [`evidence/OPS-2204-after.txt`](./evidence/OPS-2204-after.txt)
>
> **Two dead ends on the way here, kept because they're instructive:** (1) a
> raw `mysql2` connection-streaming version fixed the crash but leaked a pool
> connection every time a client disconnected mid-stream (backpressure
> `pause()` waiting for a `drain` that a dead socket never sends) — enough
> aborted clients silently wedged the *entire* service (0% CPU, 0 restarts,
> but every route hung) — a worse failure than the crash it fixed, because
> nothing signals it. (2) Patching that by manually destroying the raw pooled
> connection on disconnect corrupted the pool's own bookkeeping instead
> (`Threads_connected` on MySQL dropped to 0 and never recovered). Discarded
> both in favor of never touching raw connection internals — the final fix
> uses only the same safe `pool.query()` every other route already uses.
>
> Re-run evidence — new peak heap: **bounded**, `docker stats` MEM%
> fluctuated 26-97% across the full 2-minute, 50-VU reproduction and
> recovered after every peak (never pinned at the ceiling). **Restarts: 0**
> (down from 4). **Error rate:** zero *server-side* errors (`db_errors_total`
> never incremented); the 72% of k6 checks that still show "failed" are k6's
> own 120s client timeout under this synthetic 50-way-concurrent load, not
> crashes or application errors. At a **realistic** scale (3 concurrent
> nightly-export callers, 30s): **0% errors**, each export completing in
> 6.5-11.1s, 0 restarts — a clean win.
>
> Trade-off: pagination means ~100 sequential query round-trips per export
> instead of one continuous stream, so it's slower per export under heavy
> concurrency, and concurrent exports now queue behind the OPS-2202
> connection pool rather than running fully in parallel. That's the correct
> trade — bounded, predictable memory and zero crashes, using infrastructure
> that's already understood, instead of a faster-but-fragile streaming
> approach that reintroduced memory or connection-leak risk.

---

## Post-incident review (synthesis)

> Rank the four incidents by **blast radius** (threat to overall availability at
> scale), justified with your measured numbers:
>
> 1. **OPS-2202 (connection pool starvation).** Broadest radius because the
>    trigger is *ordinary* traffic growth on *any* endpoint, not a special
>    action. A `connectionLimit: 2` pool shared by every route turned a
>    trivial, indexed, sub-10ms query into a system-wide outage (p95=6.44s)
>    at 2000 concurrent users — a plausible shift-change headcount for a
>    hospital-wide system — while DB and app CPU sat at ~1%, so DB-side
>    dashboards would show nothing wrong. Any future endpoint added to this
>    API inherits this ceiling automatically.
> 2. **OPS-2204 (OOM crash/restart loop).** When triggered, it takes the
>    *entire* process down — confirmed collateral damage to unrelated traffic
>    (`/api/patients/recent` broke too, med latency 5.45s, some outright
>    errors) because the kernel SIGKILLs the whole Node process, not just the
>    one request. Ranked below OPS-2202 only because the trigger is narrower
>    (someone has to call the giant unbounded export; in practice that's a
>    scheduled nightly job, not general user traffic) and the failure is at
>    least *visible* (restarts, OOMKilled=true) rather than silent.
> 3. **OPS-2201 (full scan + oversized search results).** Degrades a specific,
>    important workflow badly (p95 53.69s vs. 158ms baseline) and, via the
>    shared pool, spills over onto `recent-patients` (15.3s median during the
>    storm) — but it doesn't take the whole process down, and the mechanism
>    (missing index, `SELECT *` with no `LIMIT`) is comparatively easy to spot
>    from a query plan.
> 4. **OPS-2203 (hot-row lock contention).** Narrowest radius: confined to
>    concurrent *admissions to the same hospital row*. Other hospitals and
>    every other endpoint are unaffected (confirmed: this is a per-row
>    InnoDB lock, not a table- or service-wide resource). Still critical for
>    that one facility during a mass-casualty event, but it cannot, by
>    construction, threaten platform-wide availability the way the others can.
>
> If you could ship only **one** fix before a launch, which and why?
> The OPS-2202 pool resize (+ bounded queue). It's the highest-leverage fix
> because it's the shared substrate every other route depends on, it's
> triggerable by innocuous, everyday traffic (not a special drill or nightly
> job), and it actively *amplified* two of the other three incidents (both
> OPS-2201's and OPS-2204's collateral damage to `recent-patients` ran
> through this same 2-connection ceiling). Fixing it first also makes the
> other three easier to reason about in isolation, since their reproductions
> stop being confounded by pool queueing.
>
> For each incident, what alert or dashboard would have caught it in
> production *before* a user filed a ticket?
> - **OPS-2201:** a panel on rows-examined-vs-rows-returned per query (MySQL
>   slow query log / `performance_schema`), or simply response payload size
>   by route — either would have flagged "a routine search returns ~10,000
>   rows and scans ~98,000" long before shift change.
> - **OPS-2202:** an alert on the *application's own connection-pool queue
>   depth / wait time*, not just DB-side metrics — this incident's defining
>   feature is that every DB dashboard stays green while the app is fully
>   saturated. Alert on the specific signature: app CPU low + request latency
>   high + pool queue depth > 0 for more than a few seconds.
> - **OPS-2203:** an alert on `sys.innodb_lock_waits` row count or
>   `ER_LOCK_WAIT_TIMEOUT` rate — either would catch hot-row contention
>   building up while throughput is still only mildly degraded, well before
>   it collapses to near-zero.
> - **OPS-2204:** an alert on container memory-vs-limit ratio sustained above
>   ~80%, and on `container_restart_count` — page on the *first* restart,
>   not the fourth. `nodejs_heap_size_used_bytes` trending toward the cgroup
>   limit (not just toward `--max-old-space-size`) would have caught this
>   well before the kernel had to intervene.
