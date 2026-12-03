# Platforma on GCP (GKE) — Runbook

Reference for the GCP installer: sizes, quotas, GPU, auth, updates, teardown and
troubleshooting. For concepts and a step-by-step first install, see
[Quick start: GCP](https://docs.platforma.bio/installation/kubernetes/quick-start-gcp)
and [Architecture](https://docs.platforma.bio/installation/architecture). The AWS
counterpart is the [AWS runbook](../aws/README.md).

The installer creates two Infrastructure Manager (IM) deployments in one IM
location. It applies them in this order:

| IM deployment | Terraform module | Creates |
|---|---|---|
| `<DEPLOYMENT_NAME>-infra` | [`terraform-infra/`](terraform-infra/) | VPC + Cloud NAT, GKE Standard cluster (private nodes) and node pools, Filestore, GCS bucket, service accounts + Workload Identity, Artifact Registry pull-through cache, quota requests, static IP, Cloud DNS A record, Certificate Manager cert |
| `<DEPLOYMENT_NAME>-platforma` | [`terraform-platforma/`](terraform-platforma/) | Kueue, AppWrapper, batch ComputeClass, Platforma Helm release, secrets, Gateway + HTTPRoute |

`DEPLOYMENT_NAME` defaults to `platforma`, max 17 characters (the cluster is
`<DEPLOYMENT_NAME>-cluster`, and GKE caps cluster names at 25).

## Three install paths

| Tier | Audience | How |
|---|---|---|
| **1. Cloud Shell** | Non-IT user | [Open in Cloud Shell](https://shell.cloud.google.com/cloudshell/editor?cloudshell_git_repo=https://github.com/milaboratory/platforma-helm&cloudshell_workspace=infrastructure/gcp/cloudshell&cloudshell_tutorial=tutorial.md). The tutorial opens in the side panel. `install.sh` collects ~10 inputs and submits both IM deployments. ~25 min. |
| **2. Local CLI** | DevOps / IT admin | Run [`cloudshell/install.sh`](cloudshell/install.sh) from your own terminal. Same script, same result. Pre-fill any prompt with an env var. |
| **3. Local Terraform** | Power user / CI | `tofu apply` the two modules against your own GCS state backend. No IM. See [`advanced-installation.md`](advanced-installation.md). |

## Prerequisites

- A GCP project with billing enabled.
- The [operator role set](permissions.md#permissions-for-the-operator-the-google-user-running-the-scripts)
  for the Google user who runs the scripts. Project **Owner** also works.
  It includes `roles/config.admin` (Infra Manager Admin), which `install.sh`
  needs on every run, the first install too: it applies the deployments and
  can lock and edit their Terraform state. `install.sh` checks these
  permissions before it changes anything.
- A Cloud DNS managed zone for your domain. See [`domain-guide.md`](domain-guide.md).
- A Platforma license key.
- `gcloud` SDK (preinstalled in Cloud Shell).

## Deployment sizes

`deployment_size` sets the per-job cap, the cluster-wide batch envelope (Kueue
ClusterQueue quota), the UI pool max, the Filestore default capacity and the
quota values the installer requests. Source of truth:
`terraform-infra/presets.tf` and `terraform-platforma/presets.tf`.

| Size | Per-job cap | Backing shape | Batch vCPU | Batch memory (GiB) | UI nodes max |
|---|---|---|---:|---:|---:|
| `small`  | 62 vCPU / 484 GiB  | `n2d-highmem-64` |  320 |  1645 |  4 |
| `medium` | 94 vCPU / 731 GiB  | `n2d-highmem-96` |  640 |  3290 |  8 |
| `large`  | 94 vCPU / 731 GiB  | `n2d-highmem-96` | 1280 |  6580 | 16 |
| `xlarge` | 126 vCPU / 824 GiB | `n2-highmem-128` | 2560 | 13160 | 16 |

- The per-job cap is the backing node's measured *allocatable* (GKE 1.35:
  486 / 733 / 826 GiB, 64 / 96 / 128 vCPU) minus 2.
- The chart passes the cap as `--runner-max-cpu-request` /
  `--runner-max-memory-request`. A larger request is **reduced** to the cap (the
  backend logs a warning) and can then be OOM-killed.
- Do not raise the cap above the node's allocatable. Such a job passes Kueue
  admission and then stays `Pending` forever. The chart does not check this.

> **AWS parity:** the per-job caps match AWS only at `small`. At `medium` and
> `large` AWS allows 733 GiB (GCP 731). At `xlarge` AWS allows 973 GiB
> (`r8i.32xlarge`) and GCP 824 GiB, because the largest GCP N2 highmem shape is
> `n2-highmem-128` (864 GiB nominal). GKE reserves memory by a tiered
> percentage; EKS reserves `255 MiB + 11 MiB × maxPods + 100 MiB`.

### Batch nodes

- There are no static batch pools. The `platforma-batch` **ComputeClass**
  creates node pools when batch pods appear and scales them to zero when idle.
  Cluster-wide Node Auto-Provisioning is off (it defaults to E2, which cannot
  give the memory:CPU ratio batch jobs need).
- The Kueue envelope above is the only cap on concurrent batch work. The
  ComputeClass has no ceiling.
- Batch nodes carry the taint `dedicated=batch:NoSchedule` and the label
  `role=batch`. Pods select them with
  `nodeSelector: cloud.google.com/compute-class=platforma-batch`.
- Machine priority (`batch_machine_priorities`, kept identical in both
  `presets.tf` files), smallest first, `n2d-*` before `n2-*` at each step:
  `highmem-8` → `standard-16` → `highmem-16` → `standard-32` → `highmem-32` →
  `standard-64` → `highmem-64` → `highmem-80` → `highmem-96` →
  `n2-highmem-128`. At equal vCPU the standard shape comes first, because real
  requests run ~4.6-5.4 GiB/vCPU and CPU is what binds.
- `n2-*` is the fallback when `n2d-*` is stocked out in the zone.
- `whenUnsatisfiable: ScaleUpAnyway`: when no listed shape is available, GKE
  [may create an E2 pool](https://docs.cloud.google.com/kubernetes-engine/docs/concepts/about-custom-compute-classes).
  E2 caps at 128 GiB, so it can take a mid-sized job at lower throughput. Watch
  for unexpected machine types after a stockout. The fix is to add shapes to
  the priority list.
- `activeMigration.optimizeRulePriority` is off, so running jobs are never
  evicted to repack them.
- To add a machine family, see the recipe in
  [`advanced-installation.md`](advanced-installation.md).

### Quotas

The installer requests these via the Cloud Quotas API on first run:

| Size | Filestore (GiB) | CPUs (global) | N2D CPUs (region) | N2 CPUs (region) | PD SSD GB (region) | Filestore Zonal GiB (region) | Instances (region) | In-use IPs (region) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `small`  | 1024 |  512 |  512 |  512 |  4096 | 1024 |  32 | 16 |
| `medium` | 2048 | 1024 | 1024 | 1024 |  8192 | 2048 |  48 | 16 |
| `large`  | 4096 | 2048 | 2048 | 2048 | 16384 | 4096 |  64 | 24 |
| `xlarge` | 8192 | 4096 | 4096 | 4096 | 32768 | 8192 | 128 | 32 |

- `small` / `medium` usually auto-approve in seconds. `xlarge` often needs
  Google review (24-72 h).
- PD SSD and instance quotas assume an average batch node of ≥32 vCPU (small:
  10 nodes × 200 GiB = 2000 GiB against 4096 GiB). A wave of very small jobs
  can exhaust `SSD-TOTAL-GB` before the Kueue envelope fills, which leaves pods
  `Pending` on `QUOTA_EXCEEDED`. Raise those two quotas if you see it.
- If the project already has user-managed quota preferences, the installer
  skips them (the API rejects duplicate creates) and warns when one is below the
  preset.

## GPU Support (Opt-Out)

GPU node pools are on by default (`ENABLE_GPU=true`). Set `ENABLE_GPU=false` to
skip them.

| SKU | Shapes | VRAM | Typical use |
|---|---|---|---|
| **L4** | `g2-standard-4` / `8` / `12` / `16` / `32` | 24 GiB | inference, smaller training, image/video |
| **RTX PRO 6000** (Blackwell) | `g4-standard-6` / `12` / `24` / `48` | 96 GiB | larger training, big-VRAM batch jobs |

- One node pool per shape, one GPU job per node (`nvidia.com/gpu: 1`). Pools
  scale from zero.
- Routing uses the node label `platforma.bio/gpu-memory-gib` (24 or 96). Jobs
  that need ≤24 GiB land on L4, larger ones on RTX PRO 6000.
- GKE installs the **LATEST** GPU drivers.

### Zones

`install.sh` runs `terraform-infra/gcptest.sh` per SKU and writes
`gpu_l4_pools` / `gpu_rtx_pro_6000_pools` (`machine-shape → [zones]`): every
zone in `REGION` that offers each shape. Discovery is non-fatal:

- A shape offered in no zone is dropped.
- A SKU offered nowhere in the region is skipped, with a warning.
- With no GPU SKU in the region, the cluster installs CPU-only.

L4 usually has 2-3 zones with the full ladder. RTX PRO 6000 is narrower (in
`us-central1` only `us-central1-b` has the full G4 ladder). `europe-north1`
has RTX PRO 6000 but not L4.

### GCP GPU quotas (auto-requested)

When `ENABLE_GPU=true`, `quotas.tf` requests these regional quotas:

| SKU | Cloud Quotas quota ID (+ dimensions) | Requested value |
|---|---|---|
| L4 | `NVIDIA-L4-GPUS-per-project-region` | `small` 8 / `medium` 16 / `large` 32 / `xlarge` 64 |
| RTX PRO 6000 | `GPUS-PER-GPU-FAMILY-per-project-region`, `gpu_family=NVIDIA_RTX_PRO_6000` | `small` 4 / `medium` 8 / `large` 16 / `xlarge` 32 |

RTX PRO 6000 has no dedicated per-SKU quota. Like B200/H100/H200, it uses the
per-GPU-family quota.

- **`install.sh` pre-flight:** it always requests the quota for each SKU the
  region offers. If the current quota is below the size's need, it creates no
  pools for that SKU in this run and prints how to enable it. Re-run
  `install.sh` after Google approves the request.
- **Plain Terraform:** the pools are created empty and consume no GPU quota
  until a GPU pod scales them up. A pending request only keeps GPU jobs
  `Pending`.
- If the effective quota is already above the preset, the request is skipped.
- `ENABLE_QUOTA_AUTO_REQUEST=false` turns off all quota requests. Then request
  GPU quota yourself.

Track requests (the installer prints this command at the end):

```bash
gcloud beta quotas preferences list --project=YOUR_PROJECT \
  --format='table(name.basename(),quotaConfig.preferredValue,dimensions,reconciling)'
```

The Console tab `/iam-admin/quotas` → "Increase requests" is the legacy system
and does **not** list these requests.

To add GPU to a deployment installed with `ENABLE_GPU=false`, re-run
`install.sh` with `ENABLE_GPU=true` and your previous env vars (see
[Updates](#updates)). Existing CPU pools are not touched.

### GPU Kueue queue

The batch ClusterQueue has a separate `gpu` flavor. Its quota is sized so the
regional GPU quota, not Kueue, is the binding limit:

| Size | GPU count | GPU vCPU | GPU memory (GiB) |
|---|---:|---:|---:|
| `small`  | 12 |  448 |  1792 |
| `medium` | 24 |  896 |  3584 |
| `large`  | 48 | 1792 |  7168 |
| `xlarge` | 96 | 3584 | 14336 |

GPU jobs skip the ProvisioningRequest admission check (it applies to the CPU
batch flavor only). GPU scale-ups go through the normal scheduler → Cluster
Autoscaler path, because `best-effort-atomic-scale-up` often refuses GPU
scale-ups that a plain MIG resize would satisfy.

### Ensure cluster routes GPU tasks properly

Add the **GPU Detection** block and run it with default settings. The first run
can take 10-15 minutes, because GPU nodes start slower than CPU nodes.

## Cost notes

Idle cost (no jobs, `small`, europe-west1 list prices):

| Component | $/hour idle |
|---|---|
| GKE Standard control plane | $0.10 |
| Platforma pool (1× `n2d-standard-16`) | $0.80 |
| System pool (1× `n2d-standard-4`) | $0.20 |
| Filestore Zonal 1 TiB | $0.40 |
| Static IP + Cloud DNS records + Cert Manager | ~$0 |
| **Idle total** | **~$1.50/hour (~$1,080/month)** |

- The backend runs alone on the Platforma pool (`platforma_pool_machine_type`,
  default `n2d-standard-16`). The system pool (`system_pool_machine_type`,
  default `n2d-standard-4`) hosts Kueue, AppWrapper, controllers and CoreDNS.
- The UI pool scales from zero. Batch nodes exist only while jobs run.
- Filestore Zonal SSD is the cost floor (~$300/month at 1 TiB). `BASIC_HDD`
  (~$200/month) is too slow for real bioinformatics workloads.

Batch node prices:

| Machine type | vCPU / RAM | Approx. $/hour | Notes |
|---|---|---|---|
| `n2d-highmem-8`   | 8 / 64 GiB    | ~$0.53 | smallest batch shape |
| `n2d-standard-16` | 16 / 64 GiB   | ~$0.70 | |
| `n2d-highmem-16`  | 16 / 128 GiB  | ~$1.05 | |
| `n2d-standard-32` | 32 / 128 GiB  | ~$1.40 | |
| `n2d-highmem-32`  | 32 / 256 GiB  | ~$2.10 | |
| `n2d-standard-64` | 64 / 256 GiB  | ~$2.75 | |
| `n2d-highmem-64`  | 64 / 512 GiB  | ~$4.20 | hosts `small` max jobs (62 / 484) |
| `n2-highmem-64`   | 64 / 512 GiB  | ~$4.70 | Intel fallback on n2d stockout |
| `n2d-highmem-80`  | 80 / 640 GiB  | ~$5.25 | |
| `n2d-highmem-96`  | 96 / 768 GiB  | ~$6.30 | hosts `medium` / `large` max jobs (94 / 731) |
| `n2-highmem-128`  | 128 / 864 GiB | _n/a_¹ | hosts `xlarge` max jobs (126 / 824), largest shape |

¹ Not verified against the GCP SKU catalogue. Check the pricing calculator.

Discounts (spot, commit, SUD) apply separately. The priority list is an
availability fallback, not a sizing menu: small pods bin-pack onto an existing
large node instead of creating a small pool.

## Authentication

Every deployment has the **admin** password login: username `platforma`,
password generated and stored in Secret Manager
(`<DEPLOYMENT_NAME>-cluster-admin-password`). No variable creates or removes
it. Add any combination of these sources:

| Source | Turned on by | Inputs |
|---|---|---|
| SSO (OIDC, PKCE) | `sso_provider` = `google` / `entra` / `oidc` | see below |
| LDAP | non-empty `ldap_server` (`LDAP_SERVER`) | direct-bind (`ldap_bind_dn` template) or search-bind (`ldap_search_rules`, `ldap_search_user`, password `LDAP_SEARCH_PASSWORD`; see [Secrets](#secrets)) |
| Local users | `enable_local_users = true` (`ENABLE_LOCAL_USERS`) | htpasswd file (`HTPASSWD_FILE`), required, no auto-generation; see [Secrets](#secrets) |

| `sso_provider` | Required inputs | Predefined / optional |
|---|---|---|
| `google` | `google_client_id`, client secret (`GOOGLE_CLIENT_SECRET`; see [Secrets](#secrets)) | issuer `https://accounts.google.com`, scopes, prompt |
| `entra`  | `entra_tenant_id`, `entra_client_id` | issuer `https://login.microsoftonline.com/{tenant}/v2.0` |
| `oidc`   | `oidc_issuer` (`https` only), `oidc_client_id` | `oidc_scopes`, `oidc_resource`, `oidc_prompt`, `oidc_user_id_claim`, `oidc_groups_claim` |

- `entra` and `oidc` need a public PKCE client. Only `google` takes a client
  secret.
- The installer rejects missing required inputs and a non-`https` issuer
  before it deploys.
- `subject-token-source`, `jwt-algorithm` and `redirect-port` use backend
  defaults. Override them with `additional_extra_args` (Tier 3).

Build the htpasswd file with bcrypt (`-B`). `-c` creates the file and
overwrites it, so use it for the first user only:

```bash
htpasswd -cB ~/htpasswd alice    # first user
htpasswd -B  ~/htpasswd bob      # more users; omit -c or the file is wiped
export ENABLE_LOCAL_USERS=true HTPASSWD_FILE=~/htpasswd
```

To add a user later, append to the file and re-run `install.sh`. The
`platforma-htpasswd-provided` secret updates on the next revision.

**Admin role** is granted per source: `sso_admin_users`, `ldap_admin_users`,
`local_admin_users` (`SSO_ADMIN_USERS`, ...). Each takes a semicolon-separated
list of full-match regexps and applies only to logins from that source.

The installer refuses `AUTH_METHOD` and `ADMIN_USERS`. Use `SSO_PROVIDER`,
`LDAP_SERVER`, `ENABLE_LOCAL_USERS` and the three `*_ADMIN_USERS` variables.

> **Switching an existing instance's login source (e.g. LDAP→SSO) is a manual
> operation.** See the [LDAP→SSO migration runbook](../ldap-to-sso-migration.md).
> The installer does not automate it, and it carries identity-remap, lockout
> and session-loss risks.

## Data libraries

Read-only buckets with input data (e.g. FASTQ). Without them, only the demo
dataset is available.

| Type | Same project | Cross-project / cross-cloud |
|---|---|---|
| `gcs` | Workload Identity. Terraform grants `platforma-server` `roles/storage.objectViewer` on the bucket. Job pods have no Google identity: the backend reads the library. List it in `data_libraries`. | Set `project_id` on the entry. In the bucket's project, grant `platforma-server@<deployment-project>.iam.gserviceaccount.com` `roles/storage.objectViewer` before you install (the deployer SA cannot grant across projects). Or use HMAC keys in `access_key` / `secret_key`. |
| `s3` | n/a | IAM access keys |

The demo data library (`enable_demo_data_library`, `ENABLE_DEMO`, default
`true`) mounts the public MiLaboratories S3 bucket, the same one AWS installs
use. Turn it off in production if users should not see it.

## Files

- [`terraform-infra/`](terraform-infra/) — infra module. [`presets.tf`](terraform-infra/presets.tf) (sizes, quotas), [`variables.tf`](terraform-infra/variables.tf), [`quotas.tf`](terraform-infra/quotas.tf), `gcptest.sh` (GPU zone discovery).
- [`terraform-platforma/`](terraform-platforma/) — app module. [`presets.tf`](terraform-platforma/presets.tf) (Kueue envelopes), [`variables.tf`](terraform-platforma/variables.tf).
- [`cloudshell/`](cloudshell/) — [`tutorial.md`](cloudshell/tutorial.md), [`install.sh`](cloudshell/install.sh), [`teardown.sh`](cloudshell/teardown.sh).
- [`domain-guide.md`](domain-guide.md) — Cloud DNS zone and delegation.
- [`permissions.md`](permissions.md) — operator and deployer-SA roles.
- [`advanced-installation.md`](advanced-installation.md) — Tier-3 local Terraform.

## Updates

Every update creates a new IM revision (or a new `tofu apply`) on the existing
state. The database and workspace on Filestore survive. Background:
[Backups and updates](https://docs.platforma.bio/installation/kubernetes/backups-and-updates).

After an update, use the `teardown.sh` of the same (new) version. An older
`teardown.sh` deletes all data (see [Tearing down](#tearing-down)).

| Change | How |
|---|---|
| New backend release | Check out a newer release tag and re-deploy. The pod restarts with ~15-30 s of gRPC interruption. The Desktop App reconnects. |
| Data libraries | Pass the **full** list (existing + new) and re-deploy. Omitted libraries are removed. |
| Add / remove a login source | Change the vars and re-deploy. Moving users to or from SSO needs the [LDAP→SSO migration runbook](../ldap-to-sso-migration.md). |
| Resize | Change `deployment_size` and re-deploy. New quota requests are submitted. |
| `region`, `cluster_name`, `zone_suffix`, `filestore_tier` | Forces recreation. Treat as destroy + re-install. |

### Path 1 — re-run `install.sh` (Tier 1 / Tier 2)

`install.sh` finds the existing deployments and creates new revisions. It
prompts for every input again. To skip prompts, export the values you used
last time:

```bash
export PROJECT_ID=your-gcp-project
export DEPLOYMENT_NAME=platforma
export IM_LOCATION=europe-west1
export REGION=europe-west1
export ZONE_SUFFIX=b
export DEPLOYMENT_SIZE=small
export CONTACT_EMAIL=ops@yourcompany.bio
export LICENSE_KEY='E-XXXXXXXXX...'
export INGRESS_ENABLED=true
export DOMAIN_NAME=platforma.yourcompany.bio
export DNS_ZONE_NAME=yourcompany-bio
export SSO_PROVIDER=none
export LDAP_SERVER='ldaps://ldap.yourcompany.bio:636'
export LDAP_START_TLS=false
export LDAP_BIND_DN=''                                         # search-bind mode
export LDAP_SEARCH_RULES='(uid=%u)|ou=users,dc=yourcompany,dc=bio'
export LDAP_SEARCH_USER='cn=svc-platforma,ou=services,dc=yourcompany,dc=bio'
export LDAP_SEARCH_PASSWORD='...'
export ENABLE_LOCAL_USERS=false
export ENABLE_DEMO=true

# Full list, INCLUDING existing libraries — omitted ones are dropped.
export DATA_LIBRARIES_YAML='
- name: existing-lib
  type: gcs
  bucket: existing-bucket
- name: new-lib
  type: gcs
  bucket: new-bucket
'

git pull        # or check out a release tag
bash infrastructure/gcp/cloudshell/install.sh
```

For production, pin a chart release tag (e.g. `v3.3.10`, same as
`charts/platforma/Chart.yaml: version`). The backend release pipeline pushes
these tags.

Optional env vars:

| Variable | Effect |
|---|---|
| `ENABLE_QUOTA_AUTO_REQUEST=false` | Create no `QuotaPreference` at all. Use when the pre-flight warns that a request would lower an effective quota by more than 10% (`QUOTA_DECREASE_TOO_LARGE`), or when you manage quotas yourself. |
| `GCS_FORCE_DESTROY=true` | Let Terraform delete the primary bucket with data in it. Default `false`. |
| `ENABLE_GPU=false` | Skip all GPU pools and the Kueue GPU queue. Default `true`. |
| `DNS_ZONE_PROJECT` | Project of the Cloud DNS zone, when it is not the deployment project. |
| `PLATFORMA_IMAGE_OVERRIDE` | Run a different backend image. |
| `ASSUME_YES=true` | Skip the confirmation prompt. |

The IM inputs live in the uploaded bundle (`inputs.auto.tfvars.json`), so
change them by re-running `install.sh`.

### Path 2 — Tier-3 local Terraform

Edit `terraform.tfvars` in each module and `tofu apply`. State is in your own
GCS bucket and inputs are git-trackable. See
[`advanced-installation.md`](advanced-installation.md).

### Rollbacks

- **Tier 1 / Tier 2:** check out the `platforma-helm` release you installed
  before (`git checkout <tag>`) and re-run `install.sh` with the same answers.
  A backend downgrade also needs a database restore first: see
  [Backups and updates](https://docs.platforma.bio/installation/kubernetes/backups-and-updates).
- **Tier 3:** revert the tfvars change and `tofu apply`.

Both keep the cluster and data.

### Secrets

No secret value goes to Terraform: not to the tfvars of the Infrastructure
Manager source bundle (kept with every revision) and not to the Terraform
state. `install.sh` keeps the values in Secret Manager
(`<DEPLOYMENT_NAME>-cluster-<name>`: `platforma-master-secret`,
`admin-password`, `license-key`, `htpasswd`, `ldap-search-password`,
`google-client-secret`, `datasource-<library>-access-key` / `-secret-key`).
After the infra deployment it creates the namespace `platforma` and the
Kubernetes Secrets with `kubectl`. The modules get only the Secret names.

On an installation made by an older version, `install.sh` first removes the
namespace, the Kubernetes Secrets, the admin password and the master-secret
data source from the Terraform state of `<DEPLOYMENT_NAME>-platforma`
(lock, export state, edit, import, unlock, with checks), so that the apply
does not delete them. The master secret and the admin password stay and are
used again. Values that an older version wrote to the state stay in the old
state revisions.

These secrets are customer data too (the master secret protects the
encrypted data in the database). `teardown.sh` keeps them by default and
lists them with their delete commands. `DELETE_ALL_DATA=true` (or
`--delete-all-data`) deletes them, the master secret too, and checks that
they are gone. `install.sh` labels them `platforma-installation=<CLUSTER_NAME>`;
secrets of older versions are found by their exact names.

## Tearing down

> **Use the `teardown.sh` of the same version.** After an update, tear down
> with the `teardown.sh` from the checkout you updated with (or newer). A
> `teardown.sh` from a release before this change deletes all data: the
> bucket, the Filestore workspace and the database disk.

Tier 1 / Tier 2:

```bash
bash infrastructure/gcp/cloudshell/teardown.sh
```

It reads `PROJECT_ID`, `DEPLOYMENT_NAME` (default `platforma`), `IM_LOCATION`
(default `europe-west1`), `CLUSTER_NAME`, `PLATFORMA_NAMESPACE` and
`DELETE_ALL_DATA`, shows the mode, and asks you to type a confirmation phrase.

**By default the teardown keeps the customer data:**

| Kept resource | Why |
|---|---|
| Primary GCS bucket (`platforma-<CLUSTER_NAME>-*`) with its objects | Primary storage |
| Filestore instance `<CLUSTER_NAME>-workspace` | Workspace |
| VPC network `<RESOURCE_NAME_PREFIX>-vpc` (default `platforma-vpc`), its private service access range and peering | The Filestore instance is attached to them; they cannot be deleted while it exists |
| Database persistent disk | Database |

Everything else is deleted. At the end, the script shows the names of the kept
resources and the commands that delete them.

To keep the data, the operator needs `roles/config.admin` (Infra Manager
Admin): the script locks the infra deployment and exports and imports its
Terraform state (`config.deployments.lock`, `getLock`, `getState`,
`updateState`, `unlock`) and `compute.disks.setLabels` (to label the kept
database disk). The script checks these permissions first and stops
before it changes anything if one is missing. See
[`permissions.md`](permissions.md). The kept resources cost money
until you delete them.

To delete the data too, set `DELETE_ALL_DATA=true` (or give the flag
`--delete-all-data`):

```bash
DELETE_ALL_DATA=true bash infrastructure/gcp/cloudshell/teardown.sh
```

This also deletes data that an earlier teardown kept, when no IM deployment is
left: it finds the bucket, the Filestore instance (and its VPC network, PSA
range and peering) and the database disk by their labels and names, deletes
them, and checks that they are gone. If something stays, it lists it and exits
with an error.

The kept database disk has the labels `platforma-installation=<CLUSTER_NAME>`
and `platforma-component=database` (from the storage class, and set again by
`teardown.sh` before the cluster is deleted, because GKE then removes its own
`goog-k8s-*` labels). A database disk without these labels, without users, and
created for a `*-database` PVC is not deleted: the script lists it and exits
with an error, because it can belong to another installation.

The script:

1. Scales Platforma to 0. Sets reclaim policy `Retain` on the database PV
   (`Delete` if you delete all data). Deletes the chart's PVCs
   (`platforma-database`, `platforma-logs`, `platforma-workspace`). The
   database disk stays; the logs disk is deleted. The workspace PV only points
   to Filestore, so the Filestore data stays.
2. Deletes `<DEPLOYMENT_NAME>-platforma`. This releases the Gateway resources
   before the cert map goes.
3. **Keep the data:** removes the kept resources from the Terraform state of
   `<DEPLOYMENT_NAME>-infra` (`lock`, `export-statefile`, edit,
   `import-statefile`, `unlock`), so the delete does not touch them.
   **Delete all data:** empties the primary bucket.
4. Deletes `<DEPLOYMENT_NAME>-infra` (cluster, node subnet, Cloud NAT, IAM,
   cert, DNS record; with all data: also bucket, Filestore and network).

A healthy teardown takes ~10 min per deployment. The script is idempotent: if
Cloud Shell disconnects, re-run it.

New installs put the database on the `platforma-database-retain` storage class
(`pd-ssd`, reclaim policy `Retain`), so the database disk also stays when the
namespace or the PVC is deleted outside `teardown.sh`. An install from an older
version keeps `premium-rwo` (a PVC cannot change its class); `teardown.sh` sets
`Retain` on its PV.

**Install after a teardown that kept data.** `install.sh` does not reuse the
kept resources. For a new install (no `<DEPLOYMENT_NAME>-infra` deployment) it
checks for a kept bucket, Filestore instance or VPC network with the names it
would create, and stops before it creates anything. Then either delete the kept
data, or install with another `DEPLOYMENT_NAME` (and another
`RESOURCE_NAME_PREFIX` if the VPC network is kept).

Tier 3: `tofu destroy` (platforma module first, then infra). The bucket has
`force_destroy = false` unless `gcs_force_destroy = true`, so a non-empty
bucket blocks the destroy. Empty it first:

```bash
gcloud storage rm -r 'gs://platforma-<cluster_name>-XXXXXXXX/**'
```

The Cloud DNS zone from [`domain-guide.md`](domain-guide.md) is not managed by
these modules and stays.

### Why `teardown.sh` exists (and what happens without it)

The chart marks its PVCs `helm.sh/resource-policy: keep`, so `helm uninstall`
keeps the data. With a raw `gcloud infra-manager deployments delete`:

1. The Helm release is uninstalled, but the PVCs stay `Bound`.
2. The `kubernetes.io/pv-protection` finalizer blocks PV deletion.
3. After the 30 min `helm_release.timeout`, Terraform fails with
   `Error uninstalling release: context deadline exceeded`. The cluster,
   Filestore and network stay.
4. A non-empty bucket also fails the infra destroy (`force_destroy` is
   `false`).

`teardown.sh` removes the PVCs (after it sets `Retain` on the database PV) and
removes the kept data from the Terraform state (or empties the bucket, if you
delete all data), so the destroy finishes in one pass. A raw delete also
deletes the Filestore workspace.

## Troubleshooting

### Deployment stuck in CREATING for >30 min

Open `https://console.cloud.google.com/infra-manager/deployments?project=YOUR_PROJECT`,
then the deployment → **Resources** to see what is pending. For a failed Cloud
Build run, follow the Console link to the Terraform output.

### `Permission denied` on a specific resource

The deployer service account is missing a role. Find the permission in
[`permissions.md`](permissions.md) and grant the role.

### Quota errors during cluster scale-up

Job pods are `Pending` with `Insufficient cpu` or `quota_exceeded` events. The
size needs more quota than the project has.

- If the installer requested it: wait for approval (small bumps are fast,
  large ones 24-72 h).
- If user-managed preferences are below the preset: raise them at
  `https://console.cloud.google.com/iam-admin/quotas?project=YOUR_PROJECT`.

### Cert validation stuck

```bash
gcloud certificate-manager certificates describe <DEPLOYMENT_NAME>-cluster-cert \
  --location=global --project=YOUR_PROJECT
dig +short CNAME _acme-challenge.platforma.yourcompany.bio
```

`state: PROVISIONING` for >30 min means DNS validation has not propagated. The
`dig` must return a `*.authorize.certificatemanager.goog.` hostname. If it is
empty, wait 5-15 min and check the zone delegation
([`domain-guide.md`](domain-guide.md)).

### Desktop App: "no healthy upstream" or "service unavailable"

The load-balancer health check fails. Check:

```bash
gcloud compute backend-services list --global --project=YOUR_PROJECT \
  --format="table(name,protocol)"
```

A backend with `protocol: H2C` must be present. If only `HTTP` shows, the gRPC
backend protocol is not declared yet. On first provision this is usually
transient: wait a few minutes.

### Pod CrashLoopBackOff With "unknown flag"

The `platforma` pod restarts, its log shows `unknown flag '<name>'` /
`Invalid command line options`, and the startup probe never passes. The chart
passes a flag the image does not know. This happens when you install the chart
from an unreleased commit (e.g. `main`) whose templates are ahead of the
default `appVersion` image. Fix: install a released chart version, or set
`PLATFORMA_IMAGE_OVERRIDE` to an image built from the same commit.
