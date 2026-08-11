# 🩹 Scar Log — Regional Health On-Call Lab

## OPS-2201 — Patient search does a full table scan and returns 10,000 rows for a 50-row list

- **S — Symptom:** shift-change patient search collapsed under concurrency —
  p95 latency 53.69s (vs. 158ms baseline), throughput capped at 3.63 req/s
  (vs. 48.4/s baseline), 0% errors (requests just hung).
- **C — Cause:** `last_name` had no index (`EXPLAIN`: `type=ALL`, 98,191 rows
  scanned/request) and the seed data has only 10 distinct last names for
  100,000 patients, so every search matched ~10,000 rows and the query
  (`SELECT *`) shipped all of them — ~3.7MB per response. With the app's
  2-connection pool (see OPS-2202), that ~0.52s-per-request cost meant a
  hard throughput ceiling of `2/0.52s ≈ 3.85 req/s`, matching the measured
  3.63 req/s almost exactly.
- **A — Action:** added `idx_last_name`; changed the query to explicit
  columns + `LIMIT 50` instead of `SELECT *` over every match.
- **R — Result:** p95 53.69s → 489ms (**110×**), throughput 3.63 → 611.8 req/s
  (**168×**). Rows examined per query: 98,191 → 50.
- **Scar / lesson:** the ticket claimed `/api/patients/recent` "is always
  fast, even when search is dying" — that was **false**; it shares the same
  pool and its median jumped to 15.3s during the storm. Always test a
  reporter's "unaffected" claim, don't just take it as a control group for
  free. A payload-size-per-response panel would have caught the 10,000-row
  responses long before the ticket was filed.
- **Evidence:** [`LAB_JOURNAL.md` § OPS-2201](./LAB_JOURNAL.md#investigation--ops-2201) ·
  [`evidence/OPS-2201-before.txt`](./evidence/OPS-2201-before.txt) ·
  [`evidence/OPS-2201-after.txt`](./evidence/OPS-2201-after.txt) ·
  commit `f183f0a`

---

## OPS-2202 — A 2-connection pool made a healthy, idle database look like the bottleneck

- **S — Symptom:** during a 2000-VU surge on the *cheapest* read in the API
  (`/api/patients/recent`), p95 hit 6.44s (vs. 158ms baseline) while
  `capacity-api` and `mysql-db` both sat at ~1% CPU — the database was
  genuinely idle, not the cause.
- **C — Cause:** `api/database.js` capped the shared MySQL pool at
  `connectionLimit: 2` with an unbounded queue (`queueLimit: 0`). The query
  itself took ~5ms; with only 2 "lanes," throughput plateaued at
  `2/0.005s ≈ 400 req/s` no matter how much concurrency arrived, and
  everyone else queued in application memory — a resource that lives in the
  Node process, invisible to DB-side dashboards.
- **A — Action:** raised `connectionLimit` to 20 (sized from measured service
  time via Little's Law, still <15% of MySQL's `max_connections=151`) and
  added a **bounded** `queueLimit: 100` so overload fails fast instead of
  hanging silently.
- **R — Result:** realistic load (100 VUs): 0% errors, p95 323ms. At the
  synthetic 2000-VU extreme: most callers now get a fast, explicit `5xx`
  instead of an invisible multi-second hang — a deliberate trade-off, kept
  on purpose (see journal).
- **Scar / lesson:** "the database looks idle" does **not** mean there's no
  bottleneck — it means the bottleneck isn't in the database. Always check
  the application's own resource pools (connections, worker threads, queues)
  before trusting a green DB dashboard. This same undersized pool amplified
  both OPS-2201 and OPS-2204's blast radius onto unrelated routes.
- **Evidence:** [`LAB_JOURNAL.md` § OPS-2202](./LAB_JOURNAL.md#investigation--ops-2202) ·
  [`evidence/OPS-2202-before.txt`](./evidence/OPS-2202-before.txt) ·
  [`evidence/OPS-2202-after.txt`](./evidence/OPS-2202-after.txt) ·
  commit `18fc033`

---

## OPS-2203 — A slow external call held a hospital's exclusive row lock for 500ms

- **S — Symptom:** concurrent bed admissions to the *same* hospital during a
  mass-casualty drill mostly failed — 99.73% error rate under 500 concurrent
  admits to one hospital, with real `ER_LOCK_WAIT_TIMEOUT` errors and pool
  `"Queue limit reached"` errors observed directly via `curl`.
- **C — Cause:** the admit handler ran `BEGIN → UPDATE hospitals ... WHERE
  id=? → await notifyBedRegistry() [mocked 500ms] → COMMIT`. InnoDB's
  exclusive row lock (`X,REC_NOT_GAP` on the primary key) is held for the
  *entire* transaction, so every other writer to that same row queued behind
  the full 500ms+ external call. Solo critical section ≈0.55s → theoretical
  single-row ceiling of **1.8 admits/sec, at any concurrency** — confirmed
  via `sys.innodb_lock_waits` showing 190 waiters on `hospitals.PRIMARY`.
- **A — Action:** made the decrement one atomic, auto-committed, guarded
  statement (`... AND available_beds > 0`, also fixing a latent negative-beds
  bug) and moved `notifyBedRegistry()` to run *after* commit, holding no lock.
- **R — Result:** solo latency 550ms → 13ms (**43×** shorter critical
  section); successful admits under the 500-VU storm 86 → 2,519 (**29×**);
  zero `ER_LOCK_WAIT_TIMEOUT` post-fix. Realistic scale (40 concurrent, same
  hospital): 0% errors, p95 318ms.
- **Scar / lesson:** never hold a row lock across an *external* I/O call.
  "Different hospital held up better" was a real, useful clue — different
  primary-key rows don't share a lock — and pointed straight at the
  mechanism before we ever opened `EXPLAIN`. Trade-off accepted: the local
  count and the external registry are no longer atomically consistent; a
  production version needs a retry/outbox path for that notify.
- **Evidence:** [`LAB_JOURNAL.md` § OPS-2203](./LAB_JOURNAL.md#investigation--ops-2203) ·
  [`evidence/OPS-2203-before.txt`](./evidence/OPS-2203-before.txt) ·
  [`evidence/OPS-2203-after.txt`](./evidence/OPS-2203-after.txt) ·
  commit `7370f87`

---

## OPS-2204 — Unbounded `SELECT *` OOM-killed the whole service, repeatedly

- **S — Symptom:** the nightly full-patient-export endpoint correlated with
  the service restarting over and over — caught live via `docker inspect`:
  `OOMKilled=true ExitCode=137`, RestartCount climbing 0→4 within a
  2-minute, 50-VU reproduction, 100% request failure.
- **C — Cause:** `SELECT * FROM patients` with no `LIMIT` held the entire
  ~100,000-row result *and* its full JSON serialization in memory for one
  request — O(N) memory that gets worse as the table grows. The container's
  `NODE_OPTIONS=--max-old-space-size=256` let V8 believe it had more room
  than the real 160MB cgroup limit, so the kernel OOM-killer fired before V8
  ever felt enough pressure to GC. Confirmed the ticket's "takes down other
  users too" claim: `/api/patients/recent` broke too during the storm, since
  the whole process gets SIGKILLed, not just the export request.
- **A — Action:** replaced the single query with keyset-paginated 1000-row
  batches through the ordinary `pool.query()` API, writing to the response
  as each batch arrives and awaiting `drain` for slow clients.
- **R — Result:** 0 restarts across the full reproduction (down from 4),
  memory fluctuated 26-97% but always recovered, zero server-side errors.
  Realistic scale (3 concurrent exports): 0% errors, 6.5-11.1s each.
- **Scar / lesson:** the *first* fix (raw driver streaming) traded the crash
  for a worse, silent failure — a connection leak on client disconnect that
  wedged the entire service with 0% CPU and no restarts, harder to detect
  than a crash-loop. The *second* attempt (manually destroying the raw
  connection) corrupted the pool's own bookkeeping instead. The lesson that
  actually stuck: don't reach into a driver's internals to patch a leak —
  use the same safe, already-pool-managed API everywhere, even if it's
  simpler and technically "slower." Bounded and boring beat clever and fast.
- **Evidence:** [`LAB_JOURNAL.md` § OPS-2204](./LAB_JOURNAL.md#investigation--ops-2204) ·
  [`evidence/OPS-2204-before.txt`](./evidence/OPS-2204-before.txt) ·
  [`evidence/OPS-2204-after.txt`](./evidence/OPS-2204-after.txt) ·
  commit `4b4706b`
