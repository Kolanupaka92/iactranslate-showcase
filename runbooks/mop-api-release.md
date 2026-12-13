# MOP-API-RELEASE: release the API to Cloud Run

| | |
|---|---|
| **Purpose** | Ship a new API version with no stored keys and a one-command rollback |
| **Trigger** | A commit on `main` whose CI run passed every job |
| **Duration** | About 2 minutes |
| **Rollback** | Shift 100% of traffic back to the previous revision |

## Flow

```mermaid
flowchart TD
  A([Commit on main]):::user --> B[CI: tests, IaC validation,<br/>security scans]:::chk
  B --> C[Image built, scanned,<br/>signed with cosign]:::sec
  C -->|workload identity| D[(Artifact Registry<br/>api:&lt;commit&gt;)]:::data
  D --> E[deploy_api.sh &lt;commit&gt;]:::ship
  E --> F[New Cloud Run revision]:::ship
  F --> G{/health}:::gate
  G -->|200| H([Live]):::done
  G -->|fails 10×| I[Stop · print rollback]:::rb
  I --> J[update-traffic<br/>previous revision = 100%]:::rb

  classDef user fill:#fef3c7,stroke:#d97706,color:#451a03
  classDef chk fill:#dbeafe,stroke:#2563eb,color:#172554
  classDef sec fill:#ede9fe,stroke:#7c3aed,color:#2e1065
  classDef data fill:#f1f5f9,stroke:#475569,color:#0f172a
  classDef ship fill:#fae8ff,stroke:#c026d3,color:#4a044e
  classDef gate fill:#fff7ed,stroke:#ea580c,color:#431407
  classDef done fill:#dcfce7,stroke:#16a34a,color:#052e16
  classDef rb fill:#fee2e2,stroke:#dc2626,color:#450a0a
```

## Steps

| # | Step | Verify |
|---|---|---|
| 1 | Confirm the commit's CI run passed every job | `publish-image` succeeded |
| 2 | Confirm the image exists | `gcloud artifacts docker images describe …/api:<commit>` returns a digest |
| 3 | Run `scripts/deploy_api.sh <commit>` | It records the current revision, tags the image `latest`, deploys |
| 4 | Health check (automatic) | `/health` answers 200 within 30 s; the script prints the new revision at 100% traffic |
| 5 | Smoke test | Console signs in; a sample project generates |

## Rollback

```bash
gcloud run services update-traffic <service> --to-revisions=<previous-revision>=100 --region <region>
```

The deploy script prints this command with the real values when the health check fails, so the
rollback needs no lookup.

## Security notes

- CI authenticates to Google Cloud through workload identity federation, limited to the `main`
  branch of one repository; the service account can only write images.
- No long-lived key exists for CI to leak.
- Images are signed with cosign (keyless) and scanned with Trivy before they are published.

Author: Sai Kolanupaka
