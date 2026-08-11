'use strict';

/**
 * server.js
 * -----------------------------------------------------------------------------
 * Express API for the Regional Health admissions & patient-lookup service.
 *
 * Endpoints:
 *   GET  /api/patients/recent        Recent patients widget
 *   GET  /api/patients/search        Patient lookup by last name
 *   POST /api/hospitals/:id/admit    Admit a patient (decrement bed count)
 *   GET  /api/patients/export        Full patient export for the analytics team
 *   GET  /api/audit/ping             Mongo audit-store health probe
 *   GET  /metrics                    Prometheus metrics
 */

const express = require('express');
const client = require('prom-client');
const { getPool, getMongo } = require('./database');

const app = express();
app.use(express.json());

const PORT = Number(process.env.PORT || 3000);

// ---------------------------------------------------------------------------
// Prometheus metrics
// ---------------------------------------------------------------------------
const register = new client.Registry();
register.setDefaultLabels({ app: 'capacity-api' });

// Default process/GC/heap metrics.
client.collectDefaultMetrics({ register, gcDurationBuckets: [0.001, 0.01, 0.1, 1, 2, 5] });

const httpRequestDuration = new client.Histogram({
  name: 'http_request_duration_seconds',
  help: 'Duration of HTTP requests in seconds',
  labelNames: ['method', 'route', 'status_code'],
  buckets: [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10],
  registers: [register],
});

const httpRequestsTotal = new client.Counter({
  name: 'http_requests_total',
  help: 'Total number of HTTP requests',
  labelNames: ['method', 'route', 'status_code'],
  registers: [register],
});

const dbErrorsTotal = new client.Counter({
  name: 'db_errors_total',
  help: 'Total number of database errors by type',
  labelNames: ['route', 'code'],
  registers: [register],
});

// Per-request timing + counting middleware
app.use((req, res, next) => {
  const end = httpRequestDuration.startTimer();
  res.on('finish', () => {
    const route = req.route ? req.baseUrl + req.route.path : req.path;
    const labels = { method: req.method, route, status_code: res.statusCode };
    end(labels);
    httpRequestsTotal.inc(labels);
  });
  next();
});

// ---------------------------------------------------------------------------
// Health & metrics
// ---------------------------------------------------------------------------
app.get('/health', (_req, res) => res.json({ status: 'ok' }));

app.get('/metrics', async (_req, res) => {
  res.set('Content-Type', register.contentType);
  res.end(await register.metrics());
});

// ---------------------------------------------------------------------------
// Recent patients widget
// ---------------------------------------------------------------------------
app.get('/api/patients/recent', async (_req, res) => {
  try {
    const pool = getPool();
    const [rows] = await pool.query(
      'SELECT * FROM patients ORDER BY id DESC LIMIT 50'
    );
    res.json({ count: rows.length, data: rows });
  } catch (err) {
    dbErrorsTotal.inc({ route: '/api/patients/recent', code: err.code || 'UNKNOWN' });
    res.status(500).json({ error: err.code || 'ERROR', message: err.message });
  }
});

// ---------------------------------------------------------------------------
// Patient lookup by last name
// ---------------------------------------------------------------------------
app.get('/api/patients/search', async (req, res) => {
  const lastName = req.query.lastName || '';
  try {
    const pool = getPool();
    const [rows] = await pool.query(
      'SELECT id, first_name, last_name, email, diagnosis, created_at FROM patients WHERE last_name = ? LIMIT 50',
      [lastName]
    );
    res.json({ count: rows.length, lastName, data: rows });
  } catch (err) {
    dbErrorsTotal.inc({ route: '/api/patients/search', code: err.code || 'UNKNOWN' });
    res.status(500).json({ error: err.code || 'ERROR', message: err.message });
  }
});

// ---------------------------------------------------------------------------
// Admit a patient to a hospital (decrement available beds).
// We update the bed count, then notify the regional bed registry that the
// count changed before finalizing, so the two systems stay consistent.
// ---------------------------------------------------------------------------
app.post('/api/hospitals/:id/admit', async (req, res) => {
  const hospitalId = Number(req.params.id);
  const pool = getPool();
  try {
    // Single atomic, auto-committed statement: the row lock is held only for
    // this update, not for the external notify call below. The guard keeps
    // the decrement safe against going negative under concurrent admits.
    const [result] = await pool.query(
      'UPDATE hospitals SET available_beds = available_beds - 1 WHERE id = ? AND available_beds > 0',
      [hospitalId]
    );
    if (result.affectedRows === 0) {
      return res.status(409).json({ error: 'NO_BEDS_AVAILABLE', hospitalId });
    }

    res.json({ status: 'admitted', hospitalId });

    // Notify the external regional bed registry after the bed count is
    // already committed, so a slow/failed registry call can no longer hold
    // the hospital row's lock. Trade-off: the local count and the registry
    // are no longer updated atomically -- a failed notify here needs a retry
    // path (e.g. outbox table) to stay eventually consistent; for now we log it.
    notifyBedRegistry(hospitalId).catch((err) => {
      dbErrorsTotal.inc({ route: '/api/hospitals/:id/admit:notify', code: err.code || 'UNKNOWN' });
      console.error(`bed registry notify failed for hospital ${hospitalId}: ${err.message}`);
    });
  } catch (err) {
    dbErrorsTotal.inc({ route: '/api/hospitals/:id/admit', code: err.code || 'UNKNOWN' });
    res.status(500).json({ error: err.code || 'ERROR', message: err.message });
  }
});

// Stand-in for the external registry client used by the admit flow.
function notifyBedRegistry(_hospitalId) {
  return new Promise((r) => setTimeout(r, 500));
}

// ---------------------------------------------------------------------------
// Full patient export for the analytics/ETL team.
// ---------------------------------------------------------------------------
app.get('/api/patients/export', async (req, res) => {
  const pool = getPool();
  const BATCH_SIZE = 1000;

  // Pull the table in bounded keyset-paginated batches instead of one
  // SELECT * over the whole table. Each batch is an ordinary pool.query()
  // call -- the same safe, fully pool-managed API every other route uses --
  // so peak memory is O(BATCH_SIZE) regardless of table size, and a client
  // disconnect just stops the next batch from being written; no raw
  // connections or driver internals to manage or leak.
  res.setHeader('Content-Type', 'application/json');
  res.write('{"data":[');
  let first = true;
  let count = 0;
  let lastId = 0;
  try {
    for (;;) {
      if (req.destroyed || res.destroyed) break;
      const [rows] = await pool.query(
        'SELECT * FROM patients WHERE id > ? ORDER BY id LIMIT ?',
        [lastId, BATCH_SIZE]
      );
      if (rows.length === 0) break;
      for (const row of rows) {
        const ok = res.write((first ? '' : ',') + JSON.stringify(row));
        first = false;
        count += 1;
        // If the client is reading slower than we're fetching, wait for the
        // socket to drain before pulling more batches -- otherwise a slow
        // consumer still lets us buffer the whole export in Node's internal
        // write queue, which defeats the point of paginating the DB side.
        if (!ok) {
          await new Promise((resolve) => {
            res.once('drain', resolve);
            res.once('close', resolve);
          });
        }
      }
      lastId = rows[rows.length - 1].id;
      if (rows.length < BATCH_SIZE) break;
    }
    res.end(`],"count":${count}}`);
  } catch (err) {
    dbErrorsTotal.inc({ route: '/api/patients/export', code: err.code || 'UNKNOWN' });
    res.end();
  }
});

// ---------------------------------------------------------------------------
// Mongo audit-store health probe
// ---------------------------------------------------------------------------
app.get('/api/audit/ping', async (_req, res) => {
  try {
    const db = await getMongo();
    const result = await db.command({ ping: 1 });
    res.json({ mongo: result });
  } catch (err) {
    res.status(500).json({ error: 'MONGO_ERROR', message: err.message });
  }
});

// ---------------------------------------------------------------------------
// Boot
// ---------------------------------------------------------------------------
app.listen(PORT, () => {
  // eslint-disable-next-line no-console
  console.log(`capacity-api listening on :${PORT} (metrics at /metrics)`);
});
