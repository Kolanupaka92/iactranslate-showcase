# iactranslate: inventory to running servers in another cloud

I designed and built **iactranslate**, a platform that turns an infrastructure inventory into
reviewed Infrastructure-as-Code and then moves the servers. This repository is a public overview
of the work: what it does, how it is built, and what it has done on real cloud accounts. The
source code is private.

- Product: [iactranslate.com](https://iactranslate.com)
- Documentation: [docs.iactranslate.com](https://docs.iactranslate.com)

## What it does

```
inventory (RVTools, Hyper-V, CMDB, CSV, an existing cloud fleet)
  → normalize → classify · right-size · plan the network → validate
  → Terraform / OpenTofu, Pulumi or CloudFormation
  → a resumable migration playbook: landing zone, replicate, test, cut over, finalize, clean up
```

- **Any source to any target.** AWS, Azure, Google Cloud, Oracle Cloud, DigitalOcean, Nutanix AHV
  and Proxmox VE behind one canonical model, so a new source or target needs no pipeline change.
- **Deterministic.** Templates emit the code; optional AI makes only structured, validated
  decisions. The same input gives the same output, and CI validates the output against the real
  providers.
- **Right-sized and costed.** Sizes from real utilization when present; an unbiased cross-cloud
  recommendation with explicit weights.
- **Landing zone included.** Network, subnets, security groups and load balancers for every
  multi-instance tier, rendered for each cloud.
- **Migration as code.** One generated script drives each cloud's native mover (AWS Application
  Migration Service, Azure Migrate, Google Migrate to Virtual Machines) phase by phase, resumes
  after any stop, and restores what the movers leave out, such as load-balancer membership.
- **Delivery artifacts.** Migration waves, a Jira / Azure DevOps / ServiceNow backlog, and
  hybrid-connectivity scaffolding from observed network flows.

## Architecture

```mermaid
flowchart LR
  U[Engineer] --> C[Console<br/>Next.js on Vercel]
  U --> CLI[CLI]
  C --> API[API<br/>FastAPI on Cloud Run]
  CLI --> Core
  API --> Core[Translation core<br/>Python: parse, normalize,<br/>agents, validate, render]
  API --> DB[(Cloud SQL)]
  Core --> IaC[Terraform · Pulumi ·<br/>CloudFormation]
  Core --> PB[Migration playbook]
  PB --> AWS[AWS MGN]
  PB --> AZ[Azure Migrate]
  PB --> GCP[Google Migrate to VMs]
```

The full architecture, with the pipeline, the plug-in model, the migration playbook, the
platform and the delivery pipeline, is in **[architecture.md](architecture.md)**.

| Go deeper | What is there |
|---|---|
| [Architecture](architecture.md) | Overview image and eight diagrams, from inventory to cutover call by call |
| [Runbooks (MOPs)](runbooks/README.md) | Step-by-step procedures with checks and rollback for Azure, Google Cloud, AWS and the API release |
| [Troubleshooting guide](troubleshooting/README.md) | 17 real scenarios: symptom, diagnosis, root cause, fix and prevention |
| [Case study](case-studies/azure-linux-windows.md) | Linux and Windows to Azure, with screenshots |
| [Code samples](code-samples/README.md) | Real Bash, Python, tests and CI from the private codebase, with notes on what each shows |

Decisions are recorded as 120+ architecture decision records.

## Proven on real accounts

| Date (2026) | Route | Servers | Result |
|---|---|---|---|
| 24 Nov | Generated Google Cloud project | 16 resources | Applied first time, verified, destroyed |
| 4 Dec | AWS → Google Cloud | 2 Ubuntu web servers (one with a data disk) and Windows Server 2022 | Every phase unattended in 56 minutes; load balancer answered 30 of 30 requests, 15 from each web server; servers adopted into OpenTofu with no replacements; full cleanup in 2 minutes |
| 6 Dec | Google Cloud → AWS (MGN, Free plan, up to replication) | 2 Ubuntu servers | Agents over ssh, both ready for test in about an hour; full cleanup in 2 minutes |
| 6 Dec | Google Cloud → Azure | Linux web servers behind a load balancer | Cutover and finalize; load balancer answering from both |
| 11 Dec | Google Cloud → Azure | RHEL 9 (httpd) and Windows Server 2022 (IIS) in one run | Tested inside Azure, cut over in 13 minutes, load balancer split 10/10; both clouds cleaned up |

The latest run is written up with screenshots: **[Linux and Windows to Azure](case-studies/azure-linux-windows.md)**.

## Skills this work shows

- **Cloud platforms:** AWS, Azure and Google Cloud networking, compute and identity; native
  migration services (MGN, Azure Migrate, Migrate to VMs).
- **Infrastructure as Code:** Terraform / OpenTofu across five clouds and two on-premises
  hypervisors, Pulumi, CloudFormation; state adoption after migration.
- **Automation:** idempotent, resumable shell and Python workflows over cloud CLIs and REST APIs;
  safe cleanup in dependency order.
- **Platform engineering:** FastAPI service on Cloud Run, Next.js console on Vercel, Cloud SQL,
  CI that validates generated code against real providers, container images through GitHub
  Container Registry and Artifact Registry.
- **Engineering practice:** architecture decision records, runbooks per cloud, a test suite that
  drives the playbooks against fake cloud tools, security scanning in CI.

## Stack

Python · FastAPI · Next.js · React · Terraform / OpenTofu · Pulumi · CloudFormation · Google Cloud
Run · Cloud SQL · Vercel · GitHub Actions · AWS · Azure · Google Cloud

Author: Sai Kolanupaka
