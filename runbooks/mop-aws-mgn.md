# MOP-AWS-MGN: move servers to AWS with Application Migration Service

| | |
|---|---|
| **Purpose** | Move servers from Google Cloud, Azure or on-premises into a planned AWS landing zone |
| **Method** | AWS Application Migration Service (MGN), servers imported from the plan so each lands with the planned type, subnet and security group |
| **Automation** | `handoff/playbook.sh`, phases `preflight → mgn-setup → import → agents → replicate → test → cutover → finalize` |
| **Proven** | 6 Dec 2026: two Ubuntu servers from Google Cloud, agents installed over SSH, both ready for test in about an hour; full cleanup in 2 minutes |
| **Rollback** | Sources keep running; MGN cutover can be reverted until finalize |

## Flow

```mermaid
flowchart TD
  A[MGN setup<br/>service roles · replication template]:::step --> B[Landing zone<br/>servers excluded]:::step
  B --> C[Import plan as CSV<br/>type · subnet · SG · tags per server]:::step
  C --> D[Install agent per source<br/>joins its imported record]:::step
  D --> E[Replicate<br/>until READY_FOR_TEST]:::step
  E --> F[Test launch<br/>status checks 2/2]:::step
  F --> G{Go?}:::gate
  G -->|trial| X[Clean up trial]:::rb
  G -->|go| H[Cutover · finalize]:::cut
  H --> I[Adopt into Terraform]:::done

  classDef step fill:#dbeafe,stroke:#2563eb,color:#172554
  classDef gate fill:#fff7ed,stroke:#ea580c,color:#431407
  classDef cut fill:#fae8ff,stroke:#c026d3,color:#4a044e
  classDef done fill:#dcfce7,stroke:#16a34a,color:#052e16
  classDef rb fill:#fee2e2,stroke:#dc2626,color:#450a0a
```

## Steps

| # | Step | Command / action | Verify |
|---|---|---|---|
| 1 | Initialize MGN once per account and Region | Service roles under `/service-role/`, then `create-replication-configuration-template` | `aws mgn list-waves` answers without `UninitializedAccountException` |
| 2 | Landing zone without the servers | `tofu apply` with `handoff/exclude.args` | No `aws_instance` or volumes in the plan |
| 3 | Import the plan | Upload `handoff/mgn-import.csv`; `start-import` | `list-imports` = `SUCCEEDED`; each launch template holds the planned type, subnet, SG and tags; right-sizing `NONE` |
| 4 | Install the agent | Over SSH, with `--user-provided-id <inventory name>` and 1-hour credentials from a scoped role, passed on stdin | `describe-source-servers` lists one server per name |
| 5 | Replicate | Data plane over public IP, TCP 1500 out | `lifeCycle.state` = `READY_FOR_TEST` |
| 6 | Test | `start-test` | Instance matches the plan; status checks 2/2; console output clean |
| 7 | Cut over and finalize | `start-cutover`, `finalize-cutover` in the window | Servers running; sources stopped by the owner |
| 8 | Adopt into Terraform | Import the new instances | Plan shows no replacements |

## Trial cleanup

`cleanup-trial` removes, only for this project: source servers (disconnect, delete), the
application and wave, replication servers, staging disks, their security group and snapshots,
launch templates, the import bucket, the agent-install role, MGN's base volume and snapshot when
the playbook set MGN up, then `tofu destroy` of the landing zone. Proven 6 Dec 2026: 21
resources removed in 2 minutes.

Author: Sai Kolanupaka
