# Runbooks (methods of procedure)

Each runbook is written the way I run changes in production: scope and prerequisites, numbered
steps with a check after each one, a rollback, and the evidence to keep. They are the procedures
the iactranslate playbooks automate, so each one can also be done by hand when a step needs a
person.

| ID | Runbook | Proven |
|---|---|---|
| MOP-AZ-MIGRATE | [Move servers to Azure with Azure Migrate](mop-azure-migrate.md) | 11 Dec 2026: RHEL 9 + Windows Server 2022 from Google Cloud, end to end with cleanup |
| MOP-GCP-M2VM | [Move servers to Google Cloud with Migrate to Virtual Machines](mop-gcp-m2vm.md) | 4 Dec 2026: 3 servers from AWS, cut over and adopted into OpenTofu in 56 min |
| MOP-AWS-MGN | [Move servers to AWS with Application Migration Service](mop-aws-mgn.md) | 6 Dec 2026: 2 servers from Google Cloud through replication, cleaned up in 2 min |
| MOP-API-RELEASE | [Release the API to Cloud Run](mop-api-release.md) | Every release |

Related: the [troubleshooting guide](../troubleshooting/README.md) for what to do when a check
fails.

## How every migration runbook is shaped

```mermaid
flowchart TD
  A[Pre-checks<br/>go / no-go]:::pre --> B[Landing zone<br/>without the servers]:::step
  B --> C[Register and<br/>replicate]:::step
  C --> D[Test in the target<br/>in-guest checks]:::step
  D --> E{Change window<br/>approved?}:::gate
  E -->|no| R[Clean up trial]:::rb
  E -->|yes| F[Cut over]:::cut
  F --> G[Restore pools, security,<br/>monitoring]:::cut
  G --> H[Verify and<br/>hand over]:::done
  F -.problem.-> RB[Roll back:<br/>sources still intact]:::rb

  classDef pre fill:#fef3c7,stroke:#d97706,color:#451a03
  classDef step fill:#dbeafe,stroke:#2563eb,color:#172554
  classDef gate fill:#fff7ed,stroke:#ea580c,color:#431407
  classDef cut fill:#fae8ff,stroke:#c026d3,color:#4a044e
  classDef done fill:#dcfce7,stroke:#16a34a,color:#052e16
  classDef rb fill:#fee2e2,stroke:#dc2626,color:#450a0a
```

Principles across all of them:

- **The source is the rollback.** Nothing on the source is deleted until the target has been
  verified and the change is closed.
- **Build the network first, without the servers.** The landing zone is applied from IaC with the
  servers excluded, so the mover places each server into a network that already passed review.
- **Every step has a check.** A step is done when its check passes, not when its command returns.
- **Least privilege, short-lived.** Temporary roles and credentials are created for one step and
  removed after it.

Author: Sai Kolanupaka
