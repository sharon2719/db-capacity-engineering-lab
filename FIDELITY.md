# FIDELITY.md — where the emulator lied to you

Two of these were empirically verified this session against a real dependency
(Aiven, LocalStack's own service docs). The rest are anticipated from
LocalStack's documented EC2 behavior and the assignment's own hints, but
**not yet empirically confirmed against a live LocalStack deployment** — that
requires `LOCALSTACK_AUTH_TOKEN` and a Linux/Codespace environment, neither of
which was available for this pass. Marking that distinction explicitly rather
than presenting anticipated behavior as verified fact is the whole point of
this document.

## Managed MySQL version drift (Aiven, not LocalStack) — VERIFIED
- **What happened:** The brief originally specified RDS MySQL `8.0`. Aiven's
  console provisioned MySQL `8.4.8` by default for a new service — there was
  no `8.0` option offered at creation time, only whatever current version
  Aiven ships.
- **How I detected it:** Connected directly with the `mysql` CLI over TLS and
  ran `SELECT VERSION()` — returned `8.4.8`, not `8.0.x`.
- **What I'd verify on real AWS/RDS:** If this project ever moved to real RDS
  MySQL, I'd pin the engine version explicitly in Terraform
  (`engine_version = "8.0"`) since RDS *does* let you choose, unlike Aiven's
  default-only free tier — and re-test the schema/seed against 8.0 specifically,
  since 8.4 changed some defaults (e.g. `sql_require_primary_key`,
  `sql_generate_invisible_primary_key`) that could silently affect DDL.

## LocalStack's "EC2 instance" is a Docker container running a real Ubuntu 22.04 image — ANTICIPATED (from docs), NOT YET LIVE-VERIFIED
- **What LocalStack does (per its own docs, `docs.localstack.cloud/aws/services/ec2`):**
  `RunInstances` creates a Docker container named `localstack-ec2.<InstanceId>`
  booted from one of three pre-downloaded AMIs (Ubuntu 22.04 is
  `ami-df5de72bdb3b`). User-data is written to
  `/var/lib/cloud/instances/<InstanceId>/` inside that container and executed
  by the container's own cloud-init, with output logged to
  `/var/log/cloud-init-output.log`.
- **How I detected it:** Read LocalStack's EC2 documentation directly rather
  than assume Docker-backed EC2 works like a lightweight VM — this materially
  changed the Terraform design (the instance boots the real Ubuntu AMI; the
  app's own image is a *separate* artifact `docker run` by user-data, not the
  boot AMI itself, contrary to my first assumption).
- **What I'd verify on real AWS:** That user-data behaves identically on a
  real Ubuntu 22.04 AMI's actual cloud-init (timing, retry behavior on
  transient network failures during `apt-get update`, and whether IMDS-based
  credential retrieval — untestable on LocalStack, see below — actually works
  end to end for the IAM role attached).

## The Docker socket is mounted *inside* every LocalStack EC2 instance — ANTICIPATED, NOT YET LIVE-VERIFIED
- **What LocalStack does:** Per its docs, every instance gets
  `/var/run/docker.sock` mounted inside it "to make Docker-in-Docker use cases
  possible." A `docker run` executed by user-data therefore creates a
  **sibling** of the instance container on the host's Docker daemon, not a
  child process contained within the instance's own namespace.
- **How I detected it:** Documentation review, not yet an actual deployment —
  this is exactly why user-data doesn't try to pull the app image from a
  registry: it relies on the app image already being present in the *shared*
  Docker daemon (built by the same CI job, on the same runner) rather than
  assuming instance-level isolation that doesn't exist here.
- **What I'd verify on real AWS:** Real EC2 has no Docker socket by default at
  all — user-data would need to install Docker Engine itself first (a real
  `apt-get install docker.io` step), and the app container really would be a
  child of that instance, with real network/process isolation. The whole
  "shared daemon, no registry needed" shortcut this lab relies on **does not
  exist on real AWS** — that's the single biggest transfer gap in this design.

## IMDS has no `iam/security-credentials/` endpoint — PER ASSIGNMENT HINT, NOT YET LIVE-VERIFIED
- **What LocalStack does:** Community reports (and the assignment brief
  itself) say LocalStack's IMDS emulation doesn't expose instance-profile
  credentials the way real EC2 does.
- **How I'd detect it myself:** `curl http://169.254.169.254/latest/meta-data/iam/security-credentials/`
  from inside the running instance and compare against what real EC2 returns.
  Not yet run — no live instance exists this session.
- **What I'd verify on real AWS:** That the `aws_iam_role`/`aws_iam_instance_profile`
  actually grants the app process usable temporary credentials via IMDSv2,
  and that revoking the role's policy actually removes access within the
  expected propagation window.

## Only the `default` security group is meaningfully enforced, and ingress rules apply only at instance creation — PER ASSIGNMENT HINT, NOT YET LIVE-VERIFIED
- **What LocalStack is reported to do:** Custom security groups can be
  attached, but their rules don't govern runtime traffic the way real AWS
  does; and editing an existing SG's rules doesn't retroactively open/close
  ports on an already-running instance.
- **How I'd verify it myself:** Deploy, curl a port that should be blocked per
  the SG, then edit the SG to allow it and curl again *without* recreating the
  instance — if the port opens without recreation, that confirms the
  emulation is faithful; if it doesn't, that's the documented gap.
- **What I'd verify on real AWS:** That the same SG edit actually does
  propagate live on real EC2 (it does, near-instantly) — meaning any
  incident runbook that says "just tighten the SG" would need a caveat added
  specifically for the LocalStack dev-loop ("you'll need to recreate the
  instance here, unlike in prod").

## `storage_encrypted` / EBS `encrypted = true` is accepted but not enforced — PER ASSIGNMENT HINT, NOT YET LIVE-VERIFIED
- **What LocalStack is reported to do:** Terraform's plan/apply succeeds and
  the attribute reads back as `true`, but no actual encryption is applied
  underneath.
- **How I'd verify it myself:** There's no clean way to inspect "is this
  actually encrypted" from outside a real cloud provider's control plane —
  the practical detection is simply that LocalStack has no encryption-at-rest
  subsystem at all for local Docker volumes, so the attribute is necessarily
  cosmetic there.
- **What I'd verify on real AWS:** That the encrypted root volume actually
  uses a real KMS key and that snapshot/restore of that volume preserves
  encryption — genuinely testable only on real AWS.

## ELBv2 health checking behavior is undocumented — WHY WE DIDN'T RELY ON IT
- **What LocalStack does:** Routes traffic but doesn't document active
  health-checking or unhealthy-target removal, especially against
  Docker-gateway-addressed targets (per the assignment brief itself).
- **How this shaped the design:** Rather than discover this the hard way
  during grading, the architecture puts nginx (with a real `auth_request`
  gate on `/readyz`) in front of the app for all real traffic; the `aws_lb`
  resources exist purely as IaC to be written and scanned, never load-bearing.
- **What I'd verify on real AWS:** That the ALB's target-group health check
  actually deregisters an unhealthy target within the expected interval, and
  that connection draining behaves as configured during a deploy.
