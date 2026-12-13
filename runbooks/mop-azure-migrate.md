# MOP-AZ-MIGRATE: move servers to Azure with Azure Migrate

| | |
|---|---|
| **Purpose** | Move Linux and Windows servers (physical, or VMs in AWS or Google Cloud) into a planned Azure landing zone |
| **Method** | Azure Migrate, agent-based (Site Recovery `InMageRcm`) through a replication appliance |
| **Automation** | `handoff/playbook.sh`, phases `preflight → project → appliance → replicate → test → cutover → finalize` |
| **Proven** | 11 Dec 2026: RHEL 9 (httpd) and Windows Server 2022 (IIS) from Google Cloud in one run; cut over in 13 minutes; load balancer answered 10 of 10; both clouds cleaned up |
| **Duration** | Preparation 2–3 h (appliance); replication depends on disk size; cutover window 15–30 min |
| **Rollback** | Up to cutover: clean up the test, sources untouched. After cutover: start the source applications again and point traffic back |

## Flow

```mermaid
flowchart TD
  P0[0 · Pre-checks]:::pre --> P1[1 · Landing zone<br/>IaC, servers excluded]:::step
  P1 --> P2[2 · Migration project<br/>vault · cache · key]:::step
  P2 --> P3[3 · Replication appliance<br/>install · register]:::step
  P3 --> P4[4 · Discover servers<br/>Linux + Windows credentials]:::step
  P4 --> P5[5 · Replicate<br/>until Protected]:::step
  P5 --> P6[6 · Test migration<br/>in-guest checks]:::step
  P6 --> G{Go?}:::gate
  G -->|trial| C[10 · Clean up trial]:::rb
  G -->|go| P7[7 · Cut over]:::cut
  P7 --> P8[8 · Security groups<br/>and LB pools]:::cut
  P8 --> P9[9 · Finalize<br/>stop replication]:::done

  classDef pre fill:#fef3c7,stroke:#d97706,color:#451a03
  classDef step fill:#dbeafe,stroke:#2563eb,color:#172554
  classDef gate fill:#fff7ed,stroke:#ea580c,color:#431407
  classDef cut fill:#fae8ff,stroke:#c026d3,color:#4a044e
  classDef done fill:#dcfce7,stroke:#16a34a,color:#052e16
  classDef rb fill:#fee2e2,stroke:#dc2626,color:#450a0a
```

## 0. Pre-checks (go / no-go)

| Check | Pass when |
|---|---|
| Source OS and kernel | On Microsoft's supported list (exact kernel for Ubuntu) |
| Azure Linux agent | `WALinuxAgent` installed on each Linux source |
| Disks | 64-bit, one boot disk |
| Appliance sizing | Windows Server 2022, **8 physical cores** (16 vCPUs on hyperthreaded clouds), 16 GB, 600 GB free |
| Network | Sources reach the appliance on 443 and 9443; the appliance reaches Linux sources on 22 |
| Identity | Signed in with `az login`; the subscription and target region confirmed |
| Change record | Window approved, application owner on call, rollback agreed |

## Steps

| # | Step | Command / action | Verify |
|---|---|---|---|
| 1 | Build the landing zone without the servers | `tofu plan -out=net.tfplan $(cat handoff/exclude.args)` → review → `tofu apply net.tfplan` | Plan has no VMs, NICs or data disks; a second plan shows no changes |
| 2 | Hand the plan to the migration scripts | `tofu output -json > outputs.json`; `iactranslate handoff <project> --outputs outputs.json` | `handoff/` has one replication body per server with the planned subnet and size |
| 3 | Create the migration project | `playbook.sh --migrate-rg <rg> --credential <linux-cred> project` | Project, vault and cache account exist; registration key written |
| 4 | Install the appliance | Run Microsoft's signed installer as administrator; restart once if IIS asks | Configuration page opens on `https://localhost:44368` |
| 5 | Register the appliance | Device-code sign-in to the subscription's directory, with MFA | The vault lists the appliance's fabric |
| 6 | Add credentials and servers | One **Linux** credential (`root`) and one **Windows** administrator; each server by IP | Every server shows **Validated**; Azure lists them within ~30 min |
| 7 | Replicate | `playbook.sh … --windows-credential <win-cred> replicate` (dry run first) | Each replicated item reaches **Protected** |
| 8 | Test migration | `playbook.sh test` | Test VMs have the planned size, subnet and security group; services answer inside each guest |
| 9 | Clean up the test | Confirm the prompt at the end of the `test` phase | No `-test` VMs or NICs left; cutover is now allowed |
| 10 | **Cut over** (in the window) | Stop source applications, then `playbook.sh cutover` | Azure servers running; commit completed |
| 11 | Restore security and pools | Done by the cutover phase (`--attach-nsg`) | Each NIC in its planned security group; web servers in the backend pool |
| 12 | Verify service | HTTP to the load balancer address, 10+ requests | Answers from every web server |
| 13 | Finalize | `playbook.sh finalize` | Replication removed (`MigrationComplete`) |

## Rollback

| When | Action |
|---|---|
| Before step 10 | Run `playbook.sh cleanup-trial`; the sources were never changed |
| After step 10, before step 13 | Stop the Azure servers, start the source applications, point DNS back. Replication is still in place for a second attempt |
| After step 13 | Treat as a new migration back; keep the sources until the change is closed |

## Trial cleanup (dependency order)

Azure refuses deletes out of order, so `cleanup-trial` does them in this sequence and waits on
each:

1. Clean up any test failover.
2. Remove each replicated item.
3. Delete migrated VMs, their NICs and disks.
4. `tofu destroy $(cat handoff/exclude.args)`.
5. Delete the protection-container mappings and **wait until they are gone**.
6. Remove the appliance's fabric.
7. Delete the migration resource group.
8. Delete the appliance's app registrations in Entra ID.

## Evidence to keep

- `playbook.sh --list` output with each phase's time.
- Test VM checks: size, subnet, security group, in-guest service response.
- Load-balancer responses after cutover, per backend server.
- Cleanup proof: resource listing in both clouds showing nothing left.

Author: Sai Kolanupaka
