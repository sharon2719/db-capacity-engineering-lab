# Regional Health — Reliability On-Call Lab 🧪

A hands-on "Lab-in-a-Box" for learning **database mechanics, performance tuning,
and capacity engineering** the way you actually learn them on the job: by picking
up an incident ticket, reproducing the symptom, and investigating until you find
the root cause.

You are the on-call engineer for the **Regional Health** platform — a healthcare
API backed by MySQL. There is an [incident queue](./incidents/README.md) of open
tickets. Each ticket is a symptom report from a user or another team. **No ticket
tells you the cause, and there is no answer key in this repo.** You diagnose it
from evidence: query plans, connection behaviour, locks, and memory, observed
through Prometheus and Grafana.

> This is a training environment seeded with realistic data and realistic
> problems. Treat it like production you've just been handed.

---

## The environment

| Component        | Tech                  | Port  | Role                                  |
|------------------|-----------------------|-------|---------------------------------------|
| `capacity-api`   | Node.js + Express     | 3000  | The application under investigation   |
| `mysql-db`       | MySQL 8.0             | 3306  | Primary relational store              |
| `mongo-db`       | MongoDB 6.0           | 27017 | Audit store                           |
| `prometheus`     | Prometheus            | 9090  | Metrics scraping                      |
| `grafana`        | Grafana               | 3001  | Dashboards                            |
| load generator   | k6                    | —     | Reproduces each incident's traffic    |

---

## Quick start (3 steps)

### 1. Start the environment
```bash
docker compose up -d --build
```
Wait ~30–60s for MySQL to become healthy (`docker compose ps`).

### 2. Seed realistic data (10,000 patients, 5 hospitals — `ROW_COUNT` env var, not hardcoded)
The seed script runs *inside* the API container:
```bash
docker compose exec capacity-api bash /usr/local/bin/seed.sh
```

### 3. Open the dashboards
- **Grafana:**    http://localhost:3001  (user `admin` / pass `admin`; anonymous admin is also enabled)
- **Prometheus:** http://localhost:9090
- **API health:** http://localhost:3000/healthz (liveness) and http://localhost:3000/readyz (readiness)
- **API metrics:** http://localhost:3000/metrics

In Grafana, add Prometheus as a data source at `http://prometheus:9090`, then
chart `http_request_duration_seconds`, `http_requests_total`,
`db_errors_total`, and `nodejs_heap_size_used_bytes`. Suggested queries are in
[`LAB_JOURNAL.md`](./LAB_JOURNAL.md).

---

## Your job: work the incident queue

Open **[`incidents/README.md`](./incidents/README.md)** and pick a ticket.

The general loop for every incident:

1. **Baseline** the healthy system so you have a control group:
   ```bash
   k6 run load-tests/00-baseline.js
   ```
2. **Reproduce** the reported symptom using that ticket's script, e.g.:
   ```bash
   k6 run load-tests/reproduce-OPS-2201.js
   ```
   (Each `reproduce-OPS-XXXX.js` recreates the *traffic pattern* from ticket
   `OPS-XXXX` — it does not tell you the cause.)
3. **Investigate** with the tools below while the load runs.
4. **Diagnose, fix, and re-run** to prove the fix.
5. **Write it up** in [`LAB_JOURNAL.md`](./LAB_JOURNAL.md).

> No installed k6? Run it in Docker (Linux host networking):
> ```bash
> docker run --rm -i --network host grafana/k6 run - < load-tests/reproduce-OPS-2201.js
> ```

---

## Investigation toolbox

```bash
# Follow the application logs (crashes, errors, restarts)
docker compose logs -f capacity-api

# Live memory / CPU / restart counts per container
docker stats

# Open a MySQL shell to inspect plans, locks, and schema
docker compose exec mysql-db mysql -uroot -plabpassword capacity_lab
```

Inside the MySQL shell, techniques worth knowing:
`EXPLAIN ANALYZE <query>`, `SHOW CREATE TABLE <t>`, `SHOW ENGINE INNODB STATUS`,
and the `performance_schema` / `sys` views for locking. Which ones matter for a
given ticket is part of the exercise.

---

## Teardown
```bash
docker compose down -v
```

---

## Assignment 2 — Cloud Rehost (LocalStack)

The service above is A1. A2 rehosts it onto Terraform-managed infrastructure
running against [LocalStack](https://www.localstack.cloud/), with CI gates in
front of every change. See `ASSIGNMENT.md` for the full brief and
`FIDELITY.md` for where LocalStack's emulation diverges from real AWS.

### Resource sizing — what and why

| Resource | Value | Rationale |
|---|---|---|
| RDS instance class | *(N/A — replaced by Aiven, see below)* | RDS is not on LocalStack's free Hobby tier |
| Managed MySQL | Aiven MySQL, free tier | Real managed MySQL, TLS-required, free forever — swapped in per the instructor's update after RDS turned out to be Hobby-tier-unavailable |
| RDS storage | *(N/A)* | Aiven's free tier caps at 1 GiB, which is plenty for a 10,000-row dataset of a few MB |
| Multi-AZ | `false` | Single-AZ for a lab — accepting the availability trade-off; this is a training exercise, not a production SLA |
| EC2 instance type | `t3.small` (2 vCPU / 2 GiB) | Headroom for nginx + app; `t3.micro` is too tight once nginx, cloud-init, and the app container all share the instance |
| App container memory | `--memory=512m` | The cgroup ceiling that makes the OPS-2204 OOM reproducible: small enough to fail under an unbounded load, large enough for normal traffic |
| Dev machine | 8 vCPU / ~8 GB RAM (WSL2) | Meets the assignment's stated *minimum*, not the *recommended* 16 GB — under-provisioning didn't block the work, but see the note below on incident-replay latency |

**A note on dev-machine headroom:** the assignment explicitly warns that
under-provisioning "inflates your incident latencies" rather than failing
outright. Several sustained k6 runs in this session (300–400 VUs against a
shared VM also running MySQL, Mongo, Prometheus, Grafana, and Alertmanager)
produced real p95 latencies in the 0.7–1.3s range even before saturation —
consistent with that warning, and a reason to treat this session's specific
latency *numbers* as environment-flavored, even though the alert *mechanisms*
they proved are sound regardless of the underlying hardware.

### Setting up Aiven MySQL (replaces RDS)

1. Sign up free at [aiven.io](https://aiven.io) — no card required.
2. Create a MySQL service on the Free plan; wait for it to finish starting.
3. Copy host, port, user (`avnadmin`), password, and download the CA
   certificate from the service page.
4. Locally: copy `terraform/terraform.tfvars.example` → `terraform/terraform.tfvars`
   and fill in the four DB values (this file is gitignored — never commit it).
   Save the CA cert as `api/aiven-ca.pem` (this one **is** committed — it's a
   public cert, not a credential).
5. In CI: add `AIVEN_DB_HOST`, `AIVEN_DB_PORT`, `AIVEN_DB_USERNAME`,
   `AIVEN_DB_PASSWORD` as GitHub Actions repo secrets, matching what
   `.github/workflows/ci.yml` already references.

### Standing up the cloud stack

```bash
export LOCALSTACK_AUTH_TOKEN=...   # from app.localstack.cloud → Settings → Auth Tokens
make up                            # terraform apply against LocalStack + seed Aiven
make verify                        # the single command a grader runs
make destroy                       # tear down
```

Requires a Linux environment (Codespace, Linux VM, or WSL2 + native Docker
Engine — **not** Docker Desktop, which doesn't expose the bridge network
LocalStack's Docker-backed EC2 needs).

### E2 — OIDC design (no infrastructure, design only)

The CI workflow authenticates to LocalStack with static `test`/`test`
credentials (`.github/workflows/ci.yml`), which is correct for LocalStack but
would never fly against real AWS. The production path is OIDC federation —
no long-lived AWS keys stored in GitHub at all. Here's the design:

**1. The deploy job, commented, showing the production path:**
```yaml
# Production path (real AWS) — replaces the static test/test credentials
# used against LocalStack in this workflow. Requires no AWS secret in
# GitHub at all: the runner exchanges its OIDC token for short-lived
# credentials, scoped to the trust policy below.
#
# permissions:
#   id-token: write   # required for the OIDC token exchange
#   contents: read
#
# - name: Configure AWS credentials (OIDC)
#   uses: aws-actions/configure-aws-credentials@<pin-by-sha>
#   with:
#     role-to-assume: arn:aws:iam::<ACCOUNT_ID>:role/github-actions-deploy
#     aws-region: us-east-1
```

**2. The IAM trust policy**, with `sub` scoped to exactly this repo's `main` branch:
```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Federated": "arn:aws:iam::<ACCOUNT_ID>:oidc-provider/token.actions.githubusercontent.com"
      },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "token.actions.githubusercontent.com:aud": "sts.amazonaws.com"
        },
        "StringLike": {
          "token.actions.githubusercontent.com:sub": "repo:sharon2719/db-capacity-engineering-lab:ref:refs/heads/main"
        }
      }
    }
  ]
}
```

**What breaks if `sub` is `repo:<org>/*` instead:** the wildcard collapses the
trust boundary from "this one repo's main branch" to "any repository under
this GitHub org or user, on any branch, in any workflow." Any repo the org
owns — including ones with far weaker branch-protection, unreviewed
Dependabot auto-merges, or a fork-triggered `pull_request_target` workflow —
could then assume the deploy role and touch production AWS resources. It
also means a PR branch (not just `main`) could deploy, defeating the entire
point of scoping by `ref:refs/heads/main`: review-gated changes to `main`
would no longer be the only path to production credentials. A single
compromised or careless workflow anywhere in the org becomes a path to full
AWS access, not just to this one lab's account.

Good luck, on-call. 📟
