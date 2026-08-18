'use strict';

// =============================================================================
// secrets.js — resolve DB credentials from AWS Secrets Manager at boot.
//
// AWS_ENDPOINT_URL is set when running against LocalStack and unset on real
// AWS — the SDK picks the right target either way. There is no isLocalStack
// branch here on purpose.
// =============================================================================

const { SecretsManagerClient, GetSecretValueCommand } = require('@aws-sdk/client-secrets-manager');

let cached = null; // { arn, versionId, creds }
let lastError = null;

function buildClient() {
  return new SecretsManagerClient({
    endpoint: process.env.AWS_ENDPOINT_URL || undefined,
    region: process.env.AWS_REGION || 'us-east-1',
  });
}

async function loadDbCredentials() {
  const arn = process.env.DB_SECRET_ARN;

  if (!arn) {
    const creds = {
      engine: 'mysql',
      username: process.env.MYSQL_USER || 'root',
      password: process.env.MYSQL_PASSWORD || 'labpassword',
      host: process.env.MYSQL_HOST || 'mysql-db',
      port: Number(process.env.MYSQL_PORT || 3306),
      dbname: process.env.MYSQL_DATABASE || 'capacity_lab',
    };
    cached = { arn: 'env', versionId: 'n/a', creds };
    lastError = null;
    // eslint-disable-next-line no-console
    console.log('db credentials resolved source=env (DB_SECRET_ARN unset)');
    return creds;
  }

  try {
    const client = buildClient();
    const result = await client.send(new GetSecretValueCommand({ SecretId: arn }));
    const creds = JSON.parse(result.SecretString);
    cached = { arn: result.ARN || arn, versionId: result.VersionId, creds };
    lastError = null;
    // eslint-disable-next-line no-console
    console.log(`db credentials resolved source=secrets-manager arn=${cached.arn} version=${cached.versionId}`);
    return creds;
  } catch (err) {
    lastError = err.message || String(err);
    cached = null;
    throw err;
  }
}

function getSecretSource() {
  if (cached) {
    return { arn: cached.arn, versionId: cached.versionId, resolved: true };
  }
  return {
    arn: process.env.DB_SECRET_ARN || 'env',
    versionId: 'n/a',
    resolved: false,
    error: lastError,
  };
}

module.exports = { loadDbCredentials, getSecretSource };
