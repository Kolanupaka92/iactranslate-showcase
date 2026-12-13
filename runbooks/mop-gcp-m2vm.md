# MOP-GCP-M2VM: move servers to Google Cloud with Migrate to Virtual Machines

| | |
|---|---|
| **Purpose** | Move servers from AWS (also Azure and VMware) into a planned Google Cloud landing zone, then bring them under OpenTofu |
| **Method** | Google Migrate to Virtual Machines, driven through its REST API |
| **Automation** | `handoff/playbook.sh`, phases `preflight → prepare → source → replicate → test → cutover → adopt → finalize` |
| **Proven** | 4 Dec 2026: two Ubuntu 24.04 web servers (one with a data disk) and Windows Server 2022 from AWS; every phase unattended in 56 minutes; load balancer answered 30 of 30, 15 from each web server; adopted with no replacements |
| **Rollback** | Sources keep running until cutover stops them; start them again and point traffic back |

## Flow

```mermaid
sequenceDiagram
  autonumber
  participant PB as Playbook
  participant TF as OpenTofu
  participant M as Migrate to VMs API
  participant AWS as AWS source
  participant GCE as Compute Engine

  PB->>TF: apply landing zone (servers, LB, data disks excluded)
  PB->>M: enable API, grant agent serviceAccountUser
  PB->>M: create AWS source (scoped IAM user, tag filter)
  M->>AWS: fetch inventory (tagged servers)
  PB->>M: create migrating VM per server (planned zone, type, subnet, tags, SA)
  PB->>M: startMigration
  M->>AWS: snapshot and copy disks
  loop until lastSync set and no error
    PB->>M: GET migratingVm
  end
  PB->>M: test clone
  M->>GCE: test instance
  PB->>GCE: check zone, type, subnet, labels, serial log
  PB->>M: delete clone, then cutover
  M->>AWS: stop source, final sync
  M->>GCE: production instance
  PB->>TF: import servers, plan builds the LB around them
  TF->>GCE: apply (in-place only, no replacement)
```

## Pre-checks

| Check | Pass when |
|---|---|
| Source OS | On Google's supported list (Amazon Linux 2023 is not) |
| Source access | AWS IAM user with only Google's documented policy (describe, tag, snapshot; deletes conditioned on Google's tag) |
| Tagging | Each server to move carries the inventory tag |
| Target identity | Migrate to VMs service agent has `serviceAccountUser` on each planned tier service account |
| Telemetry | Each tier service account has log and metric writer roles |

## Steps

| # | Step | Verify |
|---|---|---|
| 1 | Apply the landing zone with servers, load balancer and data disks excluded | No instances or data disks in the plan; second plan clean |
| 2 | Enable `vmmigration.googleapis.com`; run the grant script | Agent has `serviceAccountUser` on each tier account, nothing else |
| 3 | Add the AWS source; wait for **Active** | `fetchInventory` lists each tagged server with its `vmId` |
| 4 | Create each migrating VM from its generated body | Read back: target defaults stored as written |
| 5 | Start replication | `lastSync` has a time; `error` empty |
| 6 | Test clone | Planned zone, type, subnet, tags, service account, labels, no external IP; serial log shows the guest agent started |
| 7 | Delete the clone; **cut over** in the window | Source stopped by the mover; instance running in the planned subnet |
| 8 | Adopt: import servers and plan the load balancer around them | Plan creates the LB, changes servers in place only, destroys nothing |
| 9 | Apply the adopt plan | Health check healthy within ~1 min; LB answers from each web server; a new plan shows no changes |

## Rollback

| When | Action |
|---|---|
| Before cutover | Delete the clone and migrating VMs; sources never stopped |
| After cutover | Start the AWS sources, point traffic back; the Google servers can stay stopped for a second attempt |

## Evidence to keep

- Phase timings (56 minutes end to end on 4 Dec).
- Adopt plan output showing zero replacements.
- Load-balancer responses per backend (30 of 30, 15 each).
- Cleanup listing in AWS and Google Cloud.

Author: Sai Kolanupaka
