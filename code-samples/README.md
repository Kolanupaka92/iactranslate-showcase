# Code samples

Real files from the private iactranslate repository, copied as they are (only the CI excerpt
has project identifiers replaced). They were picked to show how I write production code: the
reasoning goes in the file, failure modes are handled on purpose, and behavior is proved by
tests that do not need a cloud account.

| File | Language | What it shows |
|---|---|---|
| [migration-playbooks/common.sh](migration-playbooks/common.sh) | Bash | The framework every migration playbook shares: health checks that list every failure before anything changes (vCPU quota, sizes offered, Linux and Windows source servers over SSH with their running services saved for after cutover), resumable phases with a state file, remembered settings, bounded waits, explicit confirmation before changes, and a network apply that refuses any plan that would replace or destroy |
| [migration-playbooks/azure.sh](migration-playbooks/azure.sh) | Bash | The Azure Migrate playbook: each phase checks Azure's allowed operations before acting, so a rerun is safe; cleanup removes resources in dependency order and waits for asynchronous deletes |
| [migration-playbooks/aws.sh](migration-playbooks/aws.sh) | Bash | The AWS Application Migration Service playbook: sets MGN up (service roles, replication template), imports the plan so each server lands with its planned type, subnet and security group, installs agents over SSH with short-lived credentials, and cleans up only what this project made |
| [migration-playbooks/gcp.sh](migration-playbooks/gcp.sh) | Bash | The Google Migrate to Virtual Machines playbook: drives the REST API from source creation through replication, test clone and cutover, then adopts the migrated servers into OpenTofu without replacing them |
| [tests/test_playbook_excerpt.py](tests/test_playbook_excerpt.py) | Python · pytest | Playbooks tested end to end against fake `az`, `gcloud`, `aws`, `tofu` and `curl` binaries. One test proves a cloud key moves only through pipes, never a command line; the AWS tests check MGN setup, that preflight stops on every failed health check before changing anything, and that cleanup removes MGN's resources before the network; the Azure test fakes a background delete and asserts the cleanup order |
| [security/crypto.py](security/crypto.py) | Python | Envelope encryption for uploaded inventories: AES-256-GCM with a per-file key from HKDF, the header bound as authenticated data, and a fail-closed design with its limits stated |
| [api/idempotency.py](api/idempotency.py) | Python | Idempotency keys for the API: in-flight retries get 409, a reused key with a different body gets 422, keys are scoped per user, and the table is bounded against abuse |
| [plugins/sources_base.py](plugins/sources_base.py) | Python | The plug-in interface every inventory source implements, with defensive reading: row caps applied before parsing (measured to stop a memory blow-up) and zip-bomb checks on spreadsheets |
| [ci/publish-image.yml](ci/publish-image.yml) | GitHub Actions | Image publish only after every job passes; keyless Google sign-in through workload identity federation; cosign keyless signing |

## Follow one migration from design to proof

Each route was run end to end on real cloud accounts. For each one you can read the script, the
procedure it automates, the problems it handles and the result.

| Route | Playbook | Runbook | Problems it handles | Result |
|---|---|---|---|---|
| AWS → Google Cloud | [gcp.sh](migration-playbooks/gcp.sh) | [MOP-GCP-M2VM](../runbooks/mop-gcp-m2vm.md) | [GCP-01 to GCP-03](../troubleshooting/README.md#gcp-01-test-clone-fails-user-does-not-have-access-to-service-account) | 3 servers, every phase unattended in 56 min, load balancer 30 of 30 |
| Google Cloud → Azure | [azure.sh](migration-playbooks/azure.sh) | [MOP-AZ-MIGRATE](../runbooks/mop-azure-migrate.md) | [AZ-01 to AZ-08](../troubleshooting/README.md#az-01-replication-appliance-fails-its-cpu-check-on-8-vcpus) | RHEL 9 + Windows Server 2022, cut over in 13 min, load balancer 10 of 10 ([case study](../case-studies/azure-linux-windows.md)) |
| Google Cloud → AWS | [aws.sh](migration-playbooks/aws.sh) | [MOP-AWS-MGN](../runbooks/mop-aws-mgn.md) | [AWS-01 to AWS-03](../troubleshooting/README.md#aws-01-mgn-stays-account-not-initialized) | 2 servers ready for test in about an hour, cleanup in 2 min |

All three share [common.sh](migration-playbooks/common.sh). The playbooks read inputs that the
private generator writes for each project (the landing-zone IaC, the exclusion list, the per-server
migration bodies), so they are shown here to read, not to run on their own.

## Patterns worth looking for

- **Design notes at the top of each file** explain the threat or failure being handled and what
  is deliberately out of scope.
- **Safe to run twice.** Every phase and cleanup step checks real state first.
- **Fail closed.** Missing encryption with a key configured stops startup; a risky plan stops the
  apply; a missing confirmation stops the change.
- **No secrets on command lines.** Keys move through pipes from the cloud that issues them to the
  one that needs them, and a test checks it.
- **Tests that simulate the cloud's behavior**, including its slow and asynchronous parts, so a
  regression is caught in CI rather than during a migration.

Author: Sai Kolanupaka
