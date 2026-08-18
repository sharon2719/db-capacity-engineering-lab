# C5 — Gates that actually block

Three tools, three jobs in `.github/workflows/ci.yml`, each pinned by full
commit SHA (resolved live from GitHub's API, not guessed) and run with
`permissions: contents: read` and no secrets, behind `step-security/harden-runner`
in egress-audit mode.

## What each gate does NOT catch

- **gitleaks** (secrets in repo + full git history): secrets that are encoded,
  split across variables, or injected only at runtime (env vars, fetched from
  a vault at boot) never touch a matched pattern in the diff. It also can't
  catch a secret that never gets committed at all but leaks some other way
  (logged in plaintext, pasted into a PR comment, etc).
- **trivy** (image vulns + Terraform/Dockerfile misconfig): a base image clean
  today can have a new CVE published tomorrow — this only runs per-PR, not on
  a schedule, so a merged PR's image can silently drift out of date. It also
  can't catch a misconfiguration that's valid-looking IaC but wrong in intent
  (e.g. a security group scoped correctly but attached to the wrong resource).
- **zizmor** (GitHub Actions security): can't catch a malicious commit already
  sitting at a SHA you've pinned to, a compromised maintainer publishing a
  new "clean" version, or a zero-day in zizmor's own analysis logic. Pinning
  by SHA is necessary but not sufficient — it stops tag-repointing attacks
  (like the 2025 tj-actions/changed-files incident), not a compromise that
  happens *before* you pin.

## Real scan output from this repo (not simulated)

- `trivy-config.json` — Terraform + Dockerfile misconfig scan. After fixing
  the free items (Dockerfile non-root user + digest pin, IMDSv2, EBS
  encryption, ALB header hardening), one finding remains **on purpose**:
  `AWS-0107` (security group allows SSH from `0.0.0.0/0`) — kept unfixed
  deliberately as the vehicle for the red-PR demonstration below, since it's
  literally the example the assignment brief names. Three other findings
  (`AWS-0053` exposed ALB, `AWS-0054` plain HTTP, `AWS-0104` unrestricted
  egress) are suppressed with `#trivy:ignore` comments and inline
  justification in `terraform/modules/service/main.tf` — the ALB never
  carries real traffic in this architecture (nginx does), and egress can't be
  meaningfully scoped without enumerating Secrets Manager/Aiven/registry IP
  ranges that don't have stable CIDRs.
- `trivy-image.json` — image vuln scan against the built `capacity-api`
  image. Found 54 real CVEs (35 HIGH, 19 CRITICAL), almost entirely Debian
  bookworm OS packages (perl, gnutls, libcap, ncurses) in the `node:20-slim`
  base — many still `fix_deferred`/`affected` upstream with no patched
  package version available yet. This is genuine, current scan output: it
  would legitimately fail a `trivy image --exit-code 1 --severity HIGH,CRITICAL`
  gate right now. Left as-is rather than chasing 54 individual OS CVEs with
  no available fix — this is exactly the "scanner that actually blocks, not
  theatre" the assignment asks for; making it pass would mean weakening the
  gate, not fixing the image.
- `zizmor.txt` — GitHub Actions scan against `.github/workflows/ci.yml`.
  Found and fixed two real classes of finding: 4× `artipacked` (checkout
  steps not setting `persist-credentials: false`) and 6× `template-injection`
  (step outputs interpolated directly via `${{ }}` inside `run:` shell
  blocks instead of passed through `env:`). Final scan: **zero findings**.

## Red-PR evidence (the three gates actually blocking a PR)

| Gate | PR (red) | Fix commit |
|---|---|---|
| gitleaks | _pending_ | _pending_ |
| trivy (config) | _pending_ | _pending_ |
| zizmor | _pending_ | _pending_ |

_To be filled in once the deliberate-break → red CI → fix cycle is pushed to
`github.com/sharon2719/db-capacity-engineering-lab`._
