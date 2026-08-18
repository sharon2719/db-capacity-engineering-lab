'use strict';

/**
 * database.js
 * -----------------------------------------------------------------------------
 * Connection factories for MySQL and MongoDB.
 *
 * MySQL config comes from Secrets Manager (via secrets.js) at boot, not from
 * hardcoded env vars — see initPool().
 */

const fs = require('fs');
const mysql = require('mysql2/promise');
const { MongoClient } = require('mongodb');
const { loadDbCredentials } = require('./secrets');

const MONGO_URI = process.env.MONGO_URI || 'mongodb://mongo-db:27017';
const MONGO_DB_NAME = process.env.MONGO_DB || 'capacity_lab';

// ---------------------------------------------------------------------------
// MySQL pool (singleton, built from resolved secret at boot)
// ---------------------------------------------------------------------------
let pool;
let poolConfig;

async function initPool() {
  const creds = await loadDbCredentials(); // throws if Secrets Manager fetch fails

  poolConfig = {
    host: creds.host,
    port: Number(creds.port || 3306),
    user: creds.username,
    password: creds.password,
    database: creds.dbname,

    // Sized from measured load: with ~5ms/query service time, 2 connections
    // capped throughput at ~400 req/s (c/W) with unbounded queueing, so cheap
    // requests could wait behind hundreds of others (OPS-2202). 20 connections
    // is still a small fraction of MySQL's max_connections (151 by default).
    // queueLimit bounds how many callers wait for a free connection instead of
    // queueing forever -- once the queue is full, mysql2 rejects immediately.
    waitForConnections: true,
    connectionLimit: 20,
    queueLimit: 100,
    connectTimeout: 10_000,
    maxIdle: 20,
    idleTimeout: 60_000,
    enableKeepAlive: true,
  };

  // Aiven requires TLS; the local docker-compose MySQL doesn't use it, so
  // this only activates when MYSQL_SSL_CA is set (the committed Aiven CA --
  // not a secret, it's a public cert, so it ships in the image rather than
  // going through Secrets Manager).
  if (process.env.MYSQL_SSL_CA) {
    poolConfig.ssl = { ca: fs.readFileSync(process.env.MYSQL_SSL_CA), rejectUnauthorized: true };
  }

  pool = mysql.createPool(poolConfig);
  return pool;
}

function getPool() {
  if (!pool) throw new Error('DB pool not initialized — call initPool() at boot');
  return pool;
}

// Raw stats off the underlying callback-based pool mysql2/promise wraps.
function getPoolStats() {
  const raw = pool && pool.pool;
  if (!raw) return null;
  return {
    total: raw._allConnections?.length ?? null,
    free: raw._freeConnections?.length ?? null,
    queued: raw._connectionQueue?.length ?? null,
    limit: poolConfig?.connectionLimit ?? null,
  };
}

function isPoolSaturated() {
  const stats = getPoolStats();
  if (!stats || stats.limit == null) return false;
  return stats.total >= stats.limit && stats.free === 0 && stats.queued > 0;
}

async function checkDb(timeoutMs = 1000) {
  if (!pool) return { ok: false, reason: 'POOL_NOT_INITIALIZED' };
  try {
    await Promise.race([
      pool.query('SELECT 1'),
      new Promise((_, reject) => setTimeout(() => reject(new Error('DB_CHECK_TIMEOUT')), timeoutMs)),
    ]);
    return { ok: true };
  } catch (err) {
    return { ok: false, reason: err.code || err.message };
  }
}

// ---------------------------------------------------------------------------
// MongoDB client (singleton, lazily connected)
// ---------------------------------------------------------------------------
let mongoClient;
let mongoDb;

async function getMongo() {
  if (!mongoDb) {
    mongoClient = new MongoClient(MONGO_URI, {
      maxPoolSize: 5,
      serverSelectionTimeoutMS: 5_000,
    });
    await mongoClient.connect();
    mongoDb = mongoClient.db(MONGO_DB_NAME);
  }
  return mongoDb;
}

// ---------------------------------------------------------------------------
// Graceful shutdown helpers
// ---------------------------------------------------------------------------
async function closeAll() {
  if (pool) {
    try { await pool.end(); } catch (_) { /* ignore */ }
    pool = undefined;
  }
  if (mongoClient) {
    try { await mongoClient.close(); } catch (_) { /* ignore */ }
    mongoClient = undefined;
    mongoDb = undefined;
  }
}

module.exports = {
  MONGO_URI,
  MONGO_DB_NAME,
  initPool,
  getPool,
  getPoolStats,
  isPoolSaturated,
  checkDb,
  getMongo,
  closeAll,
};
