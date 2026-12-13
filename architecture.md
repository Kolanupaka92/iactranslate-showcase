# Architecture

How iactranslate is built, from the inventory a customer uploads to servers running in another
cloud. Every component below exists in the private codebase and has been run on real AWS, Azure
and Google Cloud accounts.

![iactranslate architecture overview](images/architecture-overview.svg)

1. [System view](#1-system-view)
2. [Translation pipeline](#2-translation-pipeline)
3. [Plug-in model: any source to any target](#3-plug-in-model-any-source-to-any-target)
4. [Migration playbook](#4-migration-playbook)
5. [A cutover, call by call](#5-a-cutover-call-by-call)
6. [Platform and security](#6-platform-and-security)
7. [Delivery pipeline](#7-delivery-pipeline)
8. [Design principles](#8-design-principles)

Operational material: **[runbooks (MOPs)](runbooks/README.md)** and the
**[troubleshooting guide](troubleshooting/README.md)**.

## 1. System view

```mermaid
flowchart TB
  ENG([Migration engineer]):::user

  subgraph Edge["Vercel"]
    CON[Console<br/>Next.js · React]:::edge
    DOCS[Docs site]:::edge
  end

  subgraph GCP["Google Cloud"]
    API[API<br/>FastAPI on Cloud Run]:::gcp
    SQL[(Cloud SQL<br/>PostgreSQL)]:::data
    AR[(Artifact Registry)]:::data
  end

  subgraph Core["Translation core · Python library"]
    PIPE[Pipeline]:::core
    AG[Decision agents]:::core
    REN[Renderers]:::core
  end

  subgraph Out["Generated project"]
    IAC[Terraform / OpenTofu<br/>Pulumi · CloudFormation<br/>Bicep · CDK · Kubernetes]:::out
    PB[Migration playbook]:::out
    DEL[Waves · backlog ·<br/>reports · diagrams]:::out
  end

  subgraph Clouds["Target clouds"]
    MGN[AWS Application<br/>Migration Service]:::aws
    AZM[Azure Migrate]:::azure
    M2VM[Google Migrate<br/>to Virtual Machines]:::gcp
  end

  ENG --> CON --> API
  ENG -->|CLI| PIPE
  API --> PIPE
  API --> SQL
  AR -->|signed image| API
  PIPE --> AG
  PIPE --> REN
  REN --> IAC & PB & DEL
  PB --> MGN & AZM & M2VM

  classDef user fill:#fef3c7,stroke:#d97706,color:#451a03,stroke-width:2px
  classDef edge fill:#ede9fe,stroke:#7c3aed,color:#2e1065
  classDef gcp fill:#dbeafe,stroke:#2563eb,color:#172554
  classDef core fill:#dcfce7,stroke:#16a34a,color:#052e16,stroke-width:2px
  classDef out fill:#fae8ff,stroke:#c026d3,color:#4a044e
  classDef aws fill:#ffedd5,stroke:#ea580c,color:#431407
  classDef azure fill:#e0f2fe,stroke:#0284c7,color:#082f49
  classDef data fill:#f1f5f9,stroke:#475569,color:#0f172a
  style Edge fill:#faf5ff,stroke:#a78bfa
  style GCP fill:#eff6ff,stroke:#93c5fd
  style Core fill:#f0fdf4,stroke:#86efac
  style Out fill:#fdf4ff,stroke:#f0abfc
  style Clouds fill:#fff7ed,stroke:#fdba74
```

The core is one Python library. The CLI and the API are two thin ways in, so a run from the
console and a run from a laptop produce the same project byte for byte.

## 2. Translation pipeline

```mermaid
flowchart TD
  IN[/Inventory file<br/>RVTools · Hyper-V · CMDB · CSV ·<br/>Kubernetes · live cloud fleet/]:::io --> DET[Detect source format]:::step
  DET --> PARSE[Parse with the source plug-in]:::step
  PARSE --> NORM[Normalize to the canonical model]:::step
  NORM --> PERF[Apply performance history<br/>percentile utilization]:::step
  PERF --> MASK{De-identify?}:::gate
  MASK -->|yes| DEID[Mask names, IPs, hosts<br/>before any AI call]:::sec
  MASK -->|no| AGENTS
  DEID --> AGENTS
  subgraph AGENTS[Decision agents · rule engine or AI, same interface]
    CLS[Classify workload tier]:::agent
    RS[Right-size]:::agent
    NET[Plan network and subnets]:::agent
  end
  AGENTS --> PLAN[(Immutable migration plan)]:::data
  PLAN --> POL{Policy gate<br/>org rules}:::gate
  POL -->|deny| STOP[Stop with the violations]:::stop
  POL -->|pass / warn| HYB[Hybrid connectivity<br/>from observed flows]:::step
  HYB --> BUILD[Render the project]:::step
  BUILD --> VAL[Validate output<br/>fmt · validate · provider checks]:::sec
  VAL --> ZIP[/Project zip: IaC · landing zone · playbook ·<br/>waves · backlog · cost · reports/]:::io

  classDef io fill:#fef3c7,stroke:#d97706,color:#451a03
  classDef step fill:#dbeafe,stroke:#2563eb,color:#172554
  classDef gate fill:#fff7ed,stroke:#ea580c,color:#431407
  classDef agent fill:#dcfce7,stroke:#16a34a,color:#052e16
  classDef sec fill:#ede9fe,stroke:#7c3aed,color:#2e1065
  classDef data fill:#f1f5f9,stroke:#475569,color:#0f172a
  classDef stop fill:#fee2e2,stroke:#dc2626,color:#450a0a
  style AGENTS fill:#f0fdf4,stroke:#86efac
```

- **Agents decide; templates write.** An agent returns a structured decision (a tier, a size, a
  subnet layout) that is validated against a schema. Code is only ever emitted by templates, so
  output is deterministic and reviewable.
- **AI is optional.** Each agent has a rule-engine implementation; the AI provider is a drop-in
  alternative behind the same interface. With AI off, nothing leaves the machine.
- **The plan is immutable** once built. Policy, hybrid analysis and rendering read it and never
  change it, so every artifact describes the same plan.

## 3. Plug-in model: any source to any target

```mermaid
flowchart LR
  subgraph Sources
    S1[VMware / RVTools]:::src
    S2[Hyper-V]:::src
    S3[Generic CSV / CMDB]:::src
    S4[Kubernetes]:::src
    S5[AWS · Azure · GCP fleet]:::src
  end
  CM(((Canonical<br/>model))):::core
  subgraph Targets
    T1[AWS]:::aws
    T2[Azure]:::azure
    T3[Google Cloud]:::gcp
    T4[Oracle Cloud]:::tgt
    T5[DigitalOcean]:::tgt
    T6[Nutanix AHV]:::tgt
    T7[Proxmox VE]:::tgt
  end
  S1 & S2 & S3 & S4 & S5 --> CM
  CM --> T1 & T2 & T3 & T4 & T5 & T6 & T7

  classDef src fill:#fef3c7,stroke:#d97706,color:#451a03
  classDef core fill:#dcfce7,stroke:#16a34a,color:#052e16,stroke-width:3px
  classDef aws fill:#ffedd5,stroke:#ea580c,color:#431407
  classDef azure fill:#e0f2fe,stroke:#0284c7,color:#082f49
  classDef gcp fill:#dbeafe,stroke:#2563eb,color:#172554
  classDef tgt fill:#f1f5f9,stroke:#475569,color:#0f172a
  style Sources fill:#fffbeb,stroke:#fcd34d
  style Targets fill:#f8fafc,stroke:#cbd5e1
```

Each source implements `parse`; each target implements sizing catalogs, network rules, pricing
and templates. Adding one is a new module with no change to the pipeline: N sources and M targets
cost N + M plug-ins, not N × M translators.

## 4. Migration playbook

The generated project includes one script per target cloud. It drives the cloud's own migration
service, phase by phase, and records each finished phase so a rerun continues where it stopped.

```mermaid
flowchart TD
  STATE[(Phase state file)]:::data -.resume after any stop.-> PRE
  PRE[Preflight<br/>tools · identity · quotas]:::prep --> LZ[Landing zone<br/>network · subnets · security · load balancers]:::prep
  LZ --> SET[Register servers<br/>agent or appliance per server]:::prep
  SET --> REP[Replicate<br/>wait for initial sync]:::move
  REP --> TST[Test<br/>launch test servers, check in-guest]:::move
  TST --> GO{Go / no-go}:::gate
  GO -->|trial run| CLN[Clean up trial<br/>remove everything in dependency order]:::clean
  GO -->|go| CUT[Cut over<br/>production servers running in target]:::cut
  CUT --> FIN[Finalize<br/>restore load-balancer pools, tags, monitoring]:::cut
  FIN --> ADP[Adopt<br/>import servers into IaC state, no replacement]:::done

  classDef data fill:#f1f5f9,stroke:#475569,color:#0f172a
  classDef prep fill:#dbeafe,stroke:#2563eb,color:#172554
  classDef move fill:#ede9fe,stroke:#7c3aed,color:#2e1065
  classDef gate fill:#fff7ed,stroke:#ea580c,color:#431407
  classDef cut fill:#fae8ff,stroke:#c026d3,color:#4a044e
  classDef done fill:#dcfce7,stroke:#16a34a,color:#052e16,stroke-width:2px
  classDef clean fill:#fef3c7,stroke:#d97706,color:#451a03
```

| Cloud | Native mover | Phases |
|---|---|---|
| AWS | Application Migration Service | preflight → MGN setup → import → agents → replicate → test → cutover → finalize |
| Azure | Azure Migrate (agent-based) | preflight → project → appliance → replicate → test → cutover → finalize |
| Google Cloud | Migrate to Virtual Machines | preflight → prepare → source → replicate → test → cutover → adopt → finalize |

- **Resumable and idempotent.** Each phase checks the cloud's real state before acting, so a
  rerun after a network drop or a closed laptop is safe.
- **Waits on real conditions.** Long operations poll the cloud API for the state the next step
  needs, with bounded timeouts.
- **Fills the movers' gaps.** Native movers copy disks, not the surroundings; the playbook
  re-attaches load-balancer membership and security rules, then adopts the servers into
  OpenTofu state.
- **Cleanup in dependency order.** Servers, disks and NICs, then IaC-managed network, then the
  migration service's own registrations, waiting for each layer to be gone before the next.
- **Tested without a cloud.** The test suite runs every playbook against fake cloud CLIs and
  REST endpoints that simulate slow and failing operations.

## 5. A cutover, call by call

The Azure cutover from the 11 December run (RHEL 9 and Windows Server 2022, moved from Google
Cloud), as the playbook drives it:

```mermaid
sequenceDiagram
  autonumber
  actor Eng as Engineer
  participant PB as Playbook
  participant SR as Azure Site Recovery
  participant VM as Migrated servers
  participant NET as Planned network
  participant LB as Load balancer

  Eng->>PB: playbook.sh cutover
  PB->>Eng: Confirm: source apps stopped?
  Eng-->>PB: yes
  PB->>SR: unplannedFailover (each server)
  loop until Commit is allowed
    PB->>SR: GET allowed operations
  end
  SR-->>VM: servers created from replicated disks
  PB->>SR: failoverCommit (each server)
  loop until CompleteMigration is allowed
    PB->>SR: GET allowed operations
  end
  PB->>NET: attach each NIC to its planned security group
  PB->>LB: add web servers to the backend pool
  Eng->>LB: HTTP requests to the public address
  LB-->>Eng: answers from both servers (10 / 10)
  Eng->>PB: playbook.sh finalize
  PB->>SR: remove replication (MigrationComplete)
```

## 6. Platform and security

```mermaid
flowchart LR
  B([Browser]):::user -->|HTTPS| CON[Console]:::edge
  CON -->|session| API
  subgraph API[FastAPI service on Cloud Run]
    AUTH[Sign-in<br/>password · OIDC · SAML]:::sec
    RBAC[Organizations<br/>and roles]:::sec
    RL[Rate limits]:::ctl
    IDEM[Idempotency keys]:::ctl
    JOBS[Background jobs]:::ctl
    AUD[Audit log]:::sec
    NOTE[Notifications<br/>email · Slack]:::ctl
  end
  API --> SQL[(PostgreSQL)]:::data
  RL -.optional.-> REDIS[(Redis)]:::data
  JOBS --> CORE[Translation core]:::core
  API --> MET[Metrics]:::ctl

  classDef user fill:#fef3c7,stroke:#d97706,color:#451a03
  classDef edge fill:#ede9fe,stroke:#7c3aed,color:#2e1065
  classDef sec fill:#fee2e2,stroke:#dc2626,color:#450a0a
  classDef ctl fill:#dbeafe,stroke:#2563eb,color:#172554
  classDef data fill:#f1f5f9,stroke:#475569,color:#0f172a
  classDef core fill:#dcfce7,stroke:#16a34a,color:#052e16
  style API fill:#f8fafc,stroke:#94a3b8
```

- **Multi-tenant:** organizations, role-based access, and an audit trail of every action.
- **Enterprise sign-in:** OIDC and SAML alongside passwords.
- **Safe retries:** idempotency keys on writes, so a client retry never runs a job twice.
- **Uploads handled defensively:** inventories are encrypted at rest (AES-256-GCM envelope),
  malformed files return a clear client error, and server paths are never echoed back.

## 7. Delivery pipeline

```mermaid
flowchart LR
  PUSH([Push to main]):::user --> LINT[Lint]:::chk
  PUSH --> TEST[Tests<br/>Python 3.9 – 3.15]:::chk
  PUSH --> INT[PostgreSQL and Redis<br/>integration tests]:::chk
  PUSH --> TFV[Generated Terraform<br/>validated per cloud]:::chk
  PUSH --> RR[Every renderer<br/>run end to end]:::chk
  PUSH --> WEB[Console build<br/>and tests]:::chk
  PUSH --> SEC[Security<br/>bandit · pip-audit · trivy]:::sec
  LINT & TEST & INT & TFV & RR & WEB & SEC --> PUB[Build, scan and sign image<br/>cosign keyless]:::sec
  PUB -->|workload identity,<br/>no stored key| AR[(Artifact Registry)]:::data
  AR --> DEPLOY[Deploy script<br/>new Cloud Run revision]:::ship
  DEPLOY --> SMOKE{Health check}:::gate
  SMOKE -->|fail| RB[Stop and print the<br/>rollback to the previous revision]:::stop
  SMOKE -->|pass| LIVE([Live]):::done

  classDef user fill:#fef3c7,stroke:#d97706,color:#451a03
  classDef chk fill:#dbeafe,stroke:#2563eb,color:#172554
  classDef sec fill:#ede9fe,stroke:#7c3aed,color:#2e1065
  classDef data fill:#f1f5f9,stroke:#475569,color:#0f172a
  classDef ship fill:#fae8ff,stroke:#c026d3,color:#4a044e
  classDef gate fill:#fff7ed,stroke:#ea580c,color:#431407
  classDef stop fill:#fee2e2,stroke:#dc2626,color:#450a0a
  classDef done fill:#dcfce7,stroke:#16a34a,color:#052e16,stroke-width:2px
```

- **No stored cloud keys.** CI signs in to Google Cloud with workload identity federation, scoped
  to the main branch of one repository, and can only write images.
- **Only checked images ship.** The image is built and pushed only after every job passes, and
  deploys reference it by commit.
- **Generated code is tested like hand-written code.** CI renders the sample estate for each
  cloud and runs the real providers' validation on the output.

## 8. Design principles

- **Deterministic over clever.** Same input, same output; AI makes bounded decisions, never code.
- **One canonical model.** Every source and target meets in the middle.
- **Migration as code.** The cutover is a script that can be reviewed, rerun and audited, not a
  checklist.
- **Decisions are written down.** 120+ architecture decision records explain each choice and its
  trade-offs.
- **Prove it on real accounts.** Each migration route was run end to end on real cloud accounts
  before being called supported. See the [results](README.md#proven-on-real-accounts) and the
  [case study](case-studies/azure-linux-windows.md).

Author: Sai Kolanupaka
