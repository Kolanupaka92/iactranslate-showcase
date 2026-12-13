# Troubleshooting guide

Real problems diagnosed while running migrations on live AWS, Azure and Google Cloud accounts,
and on the platform's own delivery pipeline. Each one is written as I would hand it to an on-call
engineer: the symptom, how it was narrowed down, the root cause, the fix, and what was automated
so it does not need a person next time.

Every scenario below is resolved, and its fix is part of the migration playbooks or the
[runbooks](../runbooks/README.md).

## Triage map

```mermaid
flowchart TD
  S([Something failed]):::start --> Q1{Which stage?}:::gate
  Q1 -->|appliance / agent| A[Registration and discovery]:::area
  Q1 -->|replication| B[Identity and permissions]:::area
  Q1 -->|test or cutover| C[Networking after the move]:::area
  Q1 -->|cleanup| D[Async deletes and ordering]:::area
  Q1 -->|long wait hangs| E[Client side: sleep, session expiry]:::area
  Q1 -->|CI / release| F[Pipeline and plan features]:::area

  A --> A1[AZ-01 CPU check · AZ-02 MFA ·<br/>AZ-03 Linux validation · AZ-04 password chars]:::ref
  B --> B1[AZ-05 storage identity · AWS-02 token expiry ·<br/>GCP-01 service account · GCP-02 logging]:::ref
  C --> C1[AZ-06 security group and LB pool ·<br/>GCP-03 LB excluded · AZ-07 source left running]:::ref
  D --> D1[AZ-08 paired clouds · GEN-02 orphaned disks]:::ref
  E --> E1[GEN-01 wait stalls after sleep ·<br/>AWS-02 install outlives session]:::ref
  F --> F1[GEN-03 private repo scanning · AWS-01 MGN init ·<br/>AWS-03 import licensing]:::ref

  classDef start fill:#fee2e2,stroke:#dc2626,color:#450a0a
  classDef gate fill:#fff7ed,stroke:#ea580c,color:#431407
  classDef area fill:#dbeafe,stroke:#2563eb,color:#172554
  classDef ref fill:#f1f5f9,stroke:#475569,color:#0f172a
```

## How I approach each one

```mermaid
flowchart LR
  A[Read the exact<br/>error and job log]:::s --> B[Compare intended state<br/>with actual state]:::s
  B --> C[Change one variable<br/>and retest]:::s
  C --> D[Root cause<br/>written down]:::s
  D --> E[Fix in code<br/>+ a test that fails without it]:::d
  E --> F[Runbook and<br/>known-issue updated]:::d

  classDef s fill:#dbeafe,stroke:#2563eb,color:#172554
  classDef d fill:#dcfce7,stroke:#16a34a,color:#052e16
```

## Index

| ID | Cloud | Scenario | Category |
|---|---|---|---|
| [AZ-01](#az-01-replication-appliance-fails-its-cpu-check-on-8-vcpus) | Azure | Replication appliance fails its CPU check on 8 vCPUs | Sizing |
| [AZ-02](#az-02-appliance-registration-refused-without-mfa) | Azure | Appliance registration refused without MFA | Identity |
| [AZ-03](#az-03-linux-server-fails-validation-three-errors-three-causes) | Azure | Linux server fails validation: three errors, three causes | Networking · auth |
| [AZ-04](#az-04-appliance-rejects-a-generated-password) | Azure | Appliance rejects a generated password | Input validation |
| [AZ-05](#az-05-replication-fails-storage-account-does-not-allow-key-auth) | Azure | Replication fails: storage account does not allow key auth | Identity · propagation |
| [AZ-06](#az-06-migrated-server-has-no-security-group-and-is-not-behind-the-load-balancer) | Azure | Migrated server has no security group and is not behind the load balancer | Networking |
| [AZ-07](#az-07-cutover-leaves-the-source-server-running) | Azure | Cutover leaves the source server running | Data consistency |
| [AZ-08](#az-08-cleanup-fails-cannotunregisterpairedcloudspresent) | Azure | Cleanup fails: `CannotUnregisterPairedCloudsPresent` | Async deletes |
| [AWS-01](#aws-01-mgn-stays-account-not-initialized) | AWS | MGN stays "Account not initialized" | Service setup |
| [AWS-02](#aws-02-agent-install-fails-at-the-last-step-expiredtokenexception) | AWS | Agent install fails at the last step: `ExpiredTokenException` | Credentials |
| [AWS-03](#aws-03-mgn-import-rejects-linux-servers) | AWS | MGN import rejects Linux servers | Data contract |
| [GCP-01](#gcp-01-test-clone-fails-user-does-not-have-access-to-service-account) | Google | Test clone fails: "does not have access to service account" | IAM |
| [GCP-02](#gcp-02-migrated-servers-cannot-write-logs) | Google | Migrated servers cannot write logs | IAM · observability |
| [GCP-03](#gcp-03-load-balancer-missing-after-the-landing-zone-apply) | Google | Load balancer missing after the landing-zone apply | IaC dependencies |
| [GEN-01](#gen-01-a-long-wait-never-finishes) | All | A long wait never finishes | Client side |
| [GEN-02](#gen-02-empty-data-disks-billed-next-to-the-migrated-ones) | All | Empty data disks billed next to the migrated ones | Cost · IaC |
| [GEN-03](#gen-03-ci-security-job-fails-after-the-repository-goes-private) | CI | CI security job fails after the repository goes private | Pipeline |

---

## AZ-01: Replication appliance fails its CPU check on 8 vCPUs

- **Symptom:** the Azure Migrate appliance installer stops at "Memory and CPU validation failed"
  on an 8-vCPU VM.
- **Diagnosis:** the requirement says 8 cores. The VM's OS showed 4 cores with 2 threads each:
  the check counts **physical** cores, and the hosting cloud exposes vCPUs as hyperthreads.
- **Root cause:** vCPU ≠ core on hyperthreaded instance types.
- **Fix:** 16 vCPUs (8 physical cores), 16 GB, and 600 GB free for the cache.
- **Prevention:** the runbook's pre-check table states the requirement in physical cores.

## AZ-02: Appliance registration refused without MFA

- **Symptom:** the appliance shows a successful sign-in, then its first deployment fails with
  "you tried to create, update or delete Azure resources without authenticating through MFA".
  Retrying fails the same way.
- **Diagnosis:** two constraints collide. The appliance uses a device-code sign-in, which
  directory security defaults block; with security defaults off, nothing asks for MFA, and Azure
  now requires MFA for every write. The retry reused the same token.
- **Root cause:** the sign-in method and the platform's MFA enforcement are incompatible by
  default.
- **Fix:** keep security defaults off only for the registration and enable per-user MFA for the
  signing-in account; sign out on the appliance, sign in with a new code and complete MFA, then
  retry. Once the vault lists the appliance, restore security defaults: the appliance uses its
  own certificate identities from then on.
- **Prevention:** written into the runbook as a timed exception with the restore step.

## AZ-03: Linux server fails validation: three errors, three causes

A good example of peeling layers: each fix revealed the next error.

```mermaid
flowchart TD
  E1[WMI error]:::e -->|credential type<br/>was Windows| F1[Add as Linux, user root]:::f
  F1 --> E2[TimedOut]:::e
  E2 -->|firewall allowed SSH<br/>from admin IP only| F2[Allow appliance IP on 22<br/>at higher priority]:::f
  F2 --> E3[Permission denied]:::e
  E3 -->|stored password ≠ root's| F3[Reset root password,<br/>password auth from appliance only]:::f
  F3 --> OK([Validated]):::ok

  classDef e fill:#fee2e2,stroke:#dc2626,color:#450a0a
  classDef f fill:#dbeafe,stroke:#2563eb,color:#172554
  classDef ok fill:#dcfce7,stroke:#16a34a,color:#052e16
```

- **Diagnosis tools:** the appliance's validation message, the source's firewall rules, and
  `journalctl -u sshd` on the source to see whether the attempt arrived at all.
- **Security note:** password login is allowed only from the appliance's address
  (`Match Address` in `sshd_config.d`), and only for the migration.
- **Prevention:** the runbook's pre-checks now include SSH from the appliance's address to every
  Linux source, at a higher priority than any deny rule.

## AZ-04: Appliance rejects a generated password

- **Symptom:** "Incorrect input which contains the following special characters: '>' and '<'".
- **Root cause:** the appliance form rejects those characters; the cloud's password generator can
  produce them.
- **Fix:** regenerate until the password has neither. Kept out of chat and shell history.

## AZ-05: Replication fails: storage account does not allow key auth

- **Symptom:** error 28176, "does not allow key based authentication and it does not have vault
  Managed System Identity configured".
- **Diagnosis:** the cache storage account had shared-key access disabled (a good default), so
  Site Recovery must use the vault's managed identity, which did not exist. After granting it,
  an immediate retry still failed.
- **Root cause:** a missing identity, then RBAC propagation delay: new role assignments take
  minutes to apply.
- **Fix:** give the vault a system-assigned identity with Contributor and Storage Blob Data
  Contributor **on the cache account only**, then wait before replicating.
- **Prevention:** the replication script does both and waits 5 minutes after new grants.

## AZ-06: Migrated server has no security group and is not behind the load balancer

- **Symptom:** the test VM's NIC had no network security group; after cutover the web servers
  were not in the load balancer's backend pool.
- **Diagnosis:** compared the planned NIC (with its NSG and pool links) with the NIC Site
  Recovery actually attached. They were different objects; the planned one sat unused.
- **Root cause:** Site Recovery creates its own NIC, and its API has no field for a security group
  or a backend pool.
- **Fix:** exclude the planned NIC from the landing-zone apply; after test and after cutover, the
  playbook attaches each migrated NIC to its planned security group and, for load-balanced tiers,
  its backend pool.
- **Result:** in the 11 Dec run the load balancer answered 10 of 10 requests, split across both
  servers.

## AZ-07: Cutover leaves the source server running

- **Symptom:** cutover with `performShutdown: true` succeeded, but the sources kept running. The
  job's "Shut down the virtual machine" task ended in state `Other`, with no error.
- **Root cause:** Azure only shuts down sources it manages through a hypervisor; servers added as
  physical are skipped silently. Any write after the last sync would be lost.
- **Fix:** stop the source applications before cutover.
- **Prevention:** the playbook's cutover confirmation now requires it explicitly.

## AZ-08: Cleanup fails: `CannotUnregisterPairedCloudsPresent`

- **Symptom:** removing the appliance's fabric failed: it "contains one or more clouds/protection
  groups that are configured for protection".
- **Diagnosis:** the container mappings had been deleted a second earlier; listing them showed
  they still existed.
- **Root cause:** Azure deletes mappings asynchronously. The delete call returns before the
  resource is gone.
- **Fix:** wait until every mapping is gone (bounded, up to 20 minutes) before removing the
  fabric.
- **Prevention:** a test fakes the API so a mapping lingers after its delete, and the fabric
  removal fails while it exists. The test fails on the old code and passes on the new. Proven on
  a real account the same day.

## AWS-01: MGN stays "Account not initialized"

- **Symptom:** `initialize-service` eventually succeeds, but every other call returns
  `UninitializedAccountException`.
- **Root cause:** MGN needs six service roles and a replication template. The console makes them;
  the CLI does not.
- **Fix:** create the roles under `/service-role/`, then the replication template.
- **Prevention:** the playbook's `mgn-setup` phase creates both, and removes them at cleanup only
  if it created them.

## AWS-02: Agent install fails at the last step: `ExpiredTokenException`

- **Symptom:** the agent built its driver and installed, then failed at "Syncing the source
  server".
- **Diagnosis:** the installer log showed the registration call rejected with an expired token.
  The install had taken 18 minutes; the sign-in session lasts 15.
- **Fix:** a dedicated role with only the agent-installation policy, assumed for one hour, with
  the credentials passed on standard input (never in a file or shell history); the role is
  deleted after the install.

## AWS-03: MGN import rejects Linux servers

- **Symptom:** `start-import` ended `FAILED` with nothing created; `list-import-errors` said
  "LI licensing is not supported for Linux" for each Linux row.
- **Root cause:** the import CSV set license-included for every row; MGN allows it only for
  Windows.
- **Fix:** license-included for Windows, empty for Linux. Re-import created the wave, application
  and server.

## GCP-01: Test clone fails: "does not have access to service account"

- **Symptom:** the clone failed after two minutes with `CLONE_ERROR`, naming the tier's service
  account and Migrate to VMs' service agent.
- **Root cause:** to attach a service account to a VM, the caller needs `serviceAccountUser` on
  it, and the migration runs as Google's service agent.
- **Fix:** grant the agent `roles/iam.serviceAccountUser` on each planned tier account, and
  nothing else.
- **Prevention:** the hand-off writes the grant script; the playbook runs it before the first
  clone.

## GCP-02: Migrated servers cannot write logs

- **Symptom:** the serial log repeated `Permission 'logging.logEntries.create' denied`; nothing
  reached Cloud Logging.
- **Root cause:** each tier's service account was created with no roles (least privilege), which
  also removed the log and metric writer roles every VM needs.
- **Fix:** grant exactly `logging.logWriter` and `monitoring.metricWriter` per tier, in
  Terraform and Pulumi. Verified on the next run: no denials.

## GCP-03: Load balancer missing after the landing-zone apply

- **Symptom:** applying the landing zone with the servers excluded created no instance group,
  backend service or forwarding rule.
- **Root cause:** OpenTofu skips everything that depends on an excluded resource, and the load
  balancer depends on its servers.
- **Fix:** after cutover, import the migrated servers into the project's addresses and plan the
  load balancer around them. The script refuses to continue if the plan would replace or destroy
  anything.
- **Result:** the plan created the target pool and forwarding rules, changed servers in place
  only, and the load balancer answered from both web servers.

## GEN-01: A long wait never finishes

- **Symptom:** a phase kept waiting for 2.5 hours although the cloud showed the condition met; the
  script's processes were idle.
- **Root cause:** the laptop running it slept; an HTTP call in flight across the sleep never
  returned.
- **Fix:** stop and rerun the phase: phases are resumable and it finished in seconds.
- **Prevention:** the runbook keeps the machine awake (`caffeinate -i`) or runs the playbook on a
  server.

## GEN-02: Empty data disks billed next to the migrated ones

- **Symptom:** after the landing-zone apply, an empty, unattached data disk existed for each
  planned one, and the mover then copied the real disks.
- **Root cause:** a data disk does not reference its machine, so excluding the machine did not
  exclude its disks.
- **Fix:** the exclusion list now includes each machine's data disks and attachments on every
  cloud. Verified on the next real run: no extra disks; the migrated data disk kept its files.

## GEN-03: CI security job fails after the repository goes private

- **Symptom:** after making the repository private, the security job went red although every
  scan passed. Because the image publish depends on it, no image was published.
- **Diagnosis:** the failing step was the SARIF upload: "Code scanning is not enabled for this
  repository". Code scanning and build attestations are not available for private repositories on
  the free plan.
- **Fix:** run the upload and the attestation only while the repository is public. The scans
  still gate the build.
- **Related change:** the image moved from the public container registry to Artifact Registry,
  pushed by CI through workload identity federation with no stored key.

Author: Sai Kolanupaka
