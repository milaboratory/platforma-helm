# Advanced installation — local Terraform without Infrastructure Manager

Tier-3 path: run `tofu apply` on the two modules yourself. You own state and
authentication. For the one-click setup, see [README.md](README.md) and
[Quick start: GCP](https://docs.platforma.bio/installation/kubernetes/quick-start-gcp).

Use this path when you need:

- Terraform state in your own GCS bucket.
- Fast iteration. Each IM apply adds ~3-5 min (bundle upload + Cloud Build).
- Integration into your own CI (Atlantis, Spacelift, GitHub Actions).
- A fork of the modules, or settings that `install.sh` does not expose.

| | Local Terraform (this doc) | Infrastructure Manager |
|---|---|---|
| State backend | Your GCS bucket | IM-managed |
| Authentication | gcloud ADC | IM deployer service account |
| Audit trail | Your CI / git | IM Console (Revisions) |
| Rollback | `tofu apply` older tfvars | Check out the earlier release tag and re-run `install.sh` |

Both paths use the same modules: [`terraform-infra/`](terraform-infra/) and
[`terraform-platforma/`](terraform-platforma/).

## Prerequisites

- `gcloud` SDK, OpenTofu or Terraform **≥ 1.5** (IM runs Terraform 1.5.7),
  `kubectl`, `helm`.
- A GCP project with billing enabled.
- A Cloud DNS managed zone. See [domain-guide.md](domain-guide.md).
- A Platforma license key.
- Project **Owner**, or the [fine-grained role set](permissions.md#fine-grained-role-set-for-the-deployer-sa)
  on your own account.

## Setup

### 1. Authenticate gcloud and bind ADC quota project

```bash
PROJECT_ID=your-gcp-project

gcloud auth login
gcloud auth application-default login
gcloud auth application-default set-quota-project "${PROJECT_ID}"
gcloud config set project "${PROJECT_ID}"
```

Without the ADC quota project, the Cloud Quotas resources fail with "user
project required".

### 2. Create a GCS state backend bucket

```bash
TFSTATE_BUCKET=your-project-tfstate

gcloud storage buckets create "gs://${TFSTATE_BUCKET}" \
  --project="${PROJECT_ID}" \
  --location=europe-west1 \
  --uniform-bucket-level-access

gcloud storage buckets update "gs://${TFSTATE_BUCKET}" --versioning
```

Keep versioning on. It protects against state corruption.

### 3. Clone the repo

```bash
git clone https://github.com/milaboratory/platforma-helm.git
# For production, pin a chart release tag (same as charts/platforma/Chart.yaml: version):
# git clone -b v3.3.10 https://github.com/milaboratory/platforma-helm.git
cd platforma-helm/infrastructure/gcp
```

### 4. Stage the secrets in Secret Manager

No secret value goes through Terraform (not to tfvars, not to the state). You
keep the values in Secret Manager and, after the infra apply, write the
Kubernetes Secrets yourself (step 6). See [Master secret](#master-secret).

```bash
CLUSTER_NAME=platforma-cluster
openssl rand -base64 32 | gcloud secrets create "${CLUSTER_NAME}-platforma-master-secret" \
  --project="${PROJECT_ID}" --replication-policy=automatic --data-file=-
openssl rand -base64 30 | tr -d '/+=\n' | cut -c1-24 | gcloud secrets create "${CLUSTER_NAME}-admin-password" \
  --project="${PROJECT_ID}" --replication-policy=automatic --data-file=-
printf '%s' 'E-XXXXXXXXX...' | gcloud secrets create "${CLUSTER_NAME}-license-key" \
  --project="${PROJECT_ID}" --replication-policy=automatic --data-file=-
```

### 5. Apply the infra module

```bash
cd terraform-infra
tofu init \
  -backend-config="bucket=${TFSTATE_BUCKET}" \
  -backend-config="prefix=infrastructure/gcp/infra"
$EDITOR terraform.tfvars
```

```hcl
project_id      = "your-gcp-project"
region          = "europe-west1"      # default
zone_suffix     = "b"                 # default
cluster_name    = "platforma-cluster" # default, max 25 chars
deployment_size = "small"             # small | medium | large | xlarge
contact_email   = "ops@yourcompany.bio"  # required while quota auto-request is on

ingress_enabled = true                # default false in this module
domain_name     = "platforma.yourcompany.bio"
dns_zone_name   = "yourcompany-bio"   # Cloud DNS zone resource name
```

```bash
tofu plan -out=tfplan
tofu apply tfplan
```

`terraform.tfvars` is gitignored. Full variable list:
[`terraform-infra/variables.tf`](terraform-infra/variables.tf).

### 6. Create the namespace and the Kubernetes Secrets

The platforma module only names these Secrets. Create them before its apply
(`install.sh` does the same in `create_k8s_secrets`):

```bash
gcloud container clusters get-credentials "${CLUSTER_NAME}" \
  --location=europe-west1-b --project="${PROJECT_ID}"
kubectl create namespace platforma
sm() { gcloud secrets versions access latest --secret="${CLUSTER_NAME}-$1" --project="${PROJECT_ID}"; }
# The admin login name: admin_username in terraform-platforma (default "platforma").
ADMIN_USERNAME="${ADMIN_USERNAME:-platforma}"

kubectl -n platforma create secret generic platforma-master-secret \
  --from-file=master-secret=<(sm platforma-master-secret)
kubectl -n platforma create secret generic platforma-license \
  --from-file=MI_LICENSE=<(sm license-key)
kubectl -n platforma create secret generic platforma-admin-htpasswd \
  --from-file=htpasswd=<(printf '%s:%s\n' "${ADMIN_USERNAME}" "$(sm admin-password | openssl passwd -apr1 -stdin)")
# The demo data library (enable_demo_data_library, default true); its keys are public:
DEMO_ACCESS_KEY=AKIAXOL6R5EBCOHXV7PC                      # gitleaks:allow
DEMO_SECRET_KEY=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  # gitleaks:allow
kubectl -n platforma create secret generic platforma-datasource-milabs-demo-data \
  --from-literal=access-key="${DEMO_ACCESS_KEY}" --from-literal=secret-key="${DEMO_SECRET_KEY}"
```

Optional Secrets, each with its flag in the platforma module:

| Secret (keys) | Flag | For |
|---|---|---|
| `platforma-htpasswd-provided` (`htpasswd`) | `htpasswd_provided = true` | `enable_local_users` |
| `platforma-ldap-search-password` (`password`) | `ldap_search_password_set = true` | `ldap_search_user` |
| `platforma-sso-client-secret` (`client-secret`) | `google_client_secret_set = true` | `sso_provider = "google"` |
| `platforma-datasource-<name>` (`access-key`, `secret-key`) | `has_credentials = true` in the `data_libraries` entry | an S3 library with keys |

### 7. Apply the platforma module

**An installation made with an older version** has the namespace, the
Kubernetes Secrets and the admin password in the Terraform state of this
module. This version does not manage them, so the next `tofu apply` would
delete them (the namespace holds the database PVC). Remove them from the state
first; this deletes nothing:

```bash
cd terraform-platforma
tofu state list | grep -E '^(kubernetes_namespace\.platforma|kubernetes_secret\.|random_password\.admin|google_secret_manager_secret(_version)?\.admin_password|data\.google_secret_manager_secret_version\.master_secret)' \
  | while read -r addr; do tofu state rm "${addr}"; done
```

The namespace and the old Secrets stay, with the same names. Create only the
new `platforma-admin-htpasswd` Secret (step 6) from the admin password, which
stays in Secret Manager as `${CLUSTER_NAME}-admin-password`. Set
`ADMIN_USERNAME` to the `admin_username` of the installation if it is not the
default `platforma`.

The platforma module finds the cluster, service accounts, bucket and Filestore
through data sources, so the infra apply must finish first. Pass the same
shared values (`project_id`, `region`, `zone_suffix`, `cluster_name`,
`deployment_size`, `ingress_enabled`, `domain_name`, `data_libraries`,
`enable_gpu`, and any `kueue_*` overrides) to both modules.

```bash
GCS_BUCKET=$(tofu output -raw gcs_bucket)
FILESTORE=$(tofu output -raw filestore_instance_name)
cd ../terraform-platforma
tofu init \
  -backend-config="bucket=${TFSTATE_BUCKET}" \
  -backend-config="prefix=infrastructure/gcp/platforma"
$EDITOR terraform.tfvars
```

```hcl
project_id      = "your-gcp-project"
region          = "europe-west1"
zone_suffix     = "b"
cluster_name    = "platforma-cluster"
deployment_size = "small"
ingress_enabled = true
domain_name     = "platforma.yourcompany.bio"

gcs_bucket              = "<GCS_BUCKET>"   # infra output
filestore_instance_name = "<FILESTORE>"    # infra output
```

```bash
tofu plan -out=tfplan
tofu apply tfplan
```

The first apply of both modules takes ~20 min. The last minutes are the Helm
rollout. The chart comes from `charts/platforma` in your checkout unless you set
`helm_chart_repository` (OCI URL) and `platforma_chart_version`.

### 8. Connect the Desktop App

Outputs of the platforma module:

```
platforma_url               = "https://platforma.yourcompany.bio"
default_username            = "platforma"
password_secret_console_url = "https://console.cloud.google.com/security/secret-manager/..."
password_retrieve_command   = "gcloud secrets versions access latest --secret=platforma-cluster-admin-password ..."
```

Wait for `state: ACTIVE` on the TLS cert (5-15 min after apply):

```bash
gcloud certificate-manager certificates describe "${CLUSTER_NAME}-cert" \
  --location=global --project="${PROJECT_ID}"
```

Then follow [After installation](https://docs.platforma.bio/installation/kubernetes/after-installation).

## Common customizations

Unless noted, the variables below belong to `terraform-platforma`.

### Custom data libraries (mixed GCS + S3)

Set `data_libraries` in **both** modules. The infra module grants access to
same-project GCS buckets. For an S3 library with keys, create the Secret
`platforma-datasource-<name>` (step 6) and set `has_credentials = true`.

```hcl
enable_demo_data_library = true   # default true

data_libraries = [
  # Same-project GCS: Workload Identity. The infra module grants
  # platforma-server roles/storage.objectViewer.
  { name = "internal-bam", type = "gcs", bucket = "my-co-bam" },

  # Cross-project GCS: set project_id, and grant
  # platforma-server@<deployment-project> roles/storage.objectViewer
  # on the bucket in the other project before applying.
  { name = "shared-fastq", type = "gcs", bucket = "shared-co-fastq",
    project_id = "shared-data-project" },

  # External S3: IAM access keys.
  { name = "vendor-data", type = "s3", bucket = "vendor-bucket",
    region = "us-east-1",
    has_credentials = true },   # Secret platforma-datasource-vendor-data
]
```

### Authentication

Every deployment has the **admin** login (username `admin_username`, default
`platforma`) with a generated password in Secret Manager. No variable removes
it. Read the password with `tofu output password_retrieve_command`.

`sso_provider`, `ldap_server` and `enable_local_users` combine:

```hcl
sso_provider         = "google"
google_client_id     = "12345-abc.apps.googleusercontent.com"
google_client_secret_set = true   # Secret platforma-sso-client-secret (step 6)

ldap_server          = "ldaps://ldap.yourcompany.bio:636"
ldap_bind_dn         = "cn=%u,ou=users,dc=yourcompany,dc=bio"

enable_local_users   = true
htpasswd_provided    = true   # Secret platforma-htpasswd-provided (step 6)

# Admin role per source: semicolon-separated full-match regexps.
sso_admin_users   = "alice@example.com;^ops-.*$"
ldap_admin_users  = "svc-admin"
local_admin_users = ""
```

The apply fails, naming the line to fix, when:

| Condition | Fix |
|---|---|
| `auth_method` (deprecated) set beside `sso_provider`, `enable_local_users` or a `*_admin_users` variable | Remove `auth_method`. Map `ldap` → `ldap_server`, `htpasswd` → `enable_local_users`, `google` / `entra` / `oidc` → `sso_provider`. |
| `--admin-user=` in `additional_extra_args` | Move each pattern to `sso_admin_users`, `ldap_admin_users` or `local_admin_users`. |
| `enable_local_users = true` without `htpasswd_provided` | Create the Secret `platforma-htpasswd-provided` and set `htpasswd_provided = true`. |
| `htpasswd_provided` without `enable_local_users = true` (or legacy `auth_method = "htpasswd"`) | Add `enable_local_users = true`. This also applies to older deployments that only supplied an htpasswd file. |
| `sso_admin_users` without `sso_provider`, `ldap_admin_users` without `ldap_server`, `local_admin_users` without `enable_local_users = true` | Turn on the matching source. |

Changing the set of auth sources re-derives the JWT signing key. Every user
signs in again after that apply.

#### LDAP authentication

```hcl
ldap_server      = "ldaps://ldap.yourcompany.bio:636"
ldap_start_tls   = false

# Direct-bind (usernames map predictably to DNs):
ldap_bind_dn     = "cn=%u,ou=users,dc=yourcompany,dc=bio"

# OR search-bind:
# ldap_search_rules    = ["(uid=%u)|ou=users,dc=yourcompany,dc=bio"]
# ldap_search_user     = "cn=svc-platforma,ou=services,dc=yourcompany,dc=bio"
# ldap_search_password_set = true   # Secret platforma-ldap-search-password (step 6)
```

#### Pre-bcrypted htpasswd (single-team production)

```hcl
enable_local_users = true
htpasswd_provided  = true
```

The file goes to a Kubernetes Secret, not to Terraform:

```sh
kubectl -n platforma create secret generic platforma-htpasswd-provided \
  --from-file=htpasswd=./htpasswd --dry-run=client -o yaml | kubectl apply -f -
```

Build the file with bcrypt (`-B`, required by the chart). `-c` creates and
overwrites, so use it for the first user only:

```bash
htpasswd -cB ./htpasswd alice    # first user, prompts for the password
htpasswd -B  ./htpasswd bob      # more users; omit -c or the file is wiped
htpasswd -cbB ./htpasswd alice 'S3cret!'   # non-interactive; lands in shell history
```

Edit the file and apply the Secret again to add or remove users.

#### SSO (OIDC) authentication

PKCE auth-code flow. Only Google takes a client secret.

```hcl
# Google Workspace: issuer, scopes and prompt are predefined.
sso_provider         = "google"
google_client_id     = "12345-abc.apps.googleusercontent.com"
google_client_secret_set = true   # Secret platforma-sso-client-secret (step 6)
```

```hcl
# Microsoft Entra ID: issuer derived from the tenant.
sso_provider    = "entra"
entra_tenant_id = "00000000-0000-0000-0000-000000000000"
entra_client_id = "11111111-2222-3333-4444-555555555555"
```

```hcl
# Any OIDC provider. Optional fields default to backend values.
sso_provider       = "oidc"
oidc_issuer        = "https://idp.example.com/oidc"   # https only
oidc_client_id     = "<client-id>"
oidc_scopes        = "openid profile email"   # optional
oidc_resource      = ""                        # optional
oidc_prompt        = ""                        # optional
oidc_user_id_claim = ""                        # optional
oidc_groups_claim  = ""                        # optional
```

Override `subject-token-source`, `jwt-algorithm` and `redirect-port` through
`additional_extra_args`. The chart's flat `auth.sso.*` block is not available
here: the module writes `auth.providers`, and the chart refuses both schemes
together.

> **Switching an existing instance's auth method (e.g. LDAP→SSO) is a manual
> operation.** See the [LDAP→SSO migration runbook](../ldap-to-sso-migration.md).
> It carries identity-remap, lockout and session-loss risks.

**Before you apply on an existing SSO deployment:** every user must have
completed at least one SSO login under the current configuration, so the
record carries a verified email. Otherwise the first login under the new scheme
creates a second account, and nothing merges the two.

### Master secret

The master secret is the root key of the Platforma security layer. It protects
DB-encrypted secrets and user-session trust (chart value `masterSecret` in
`charts/platforma/values.yaml`).

> **Rotating the master secret invalidates all DB-encrypted secrets and all
> user sessions.** Treat it as a long-lived root key.

- Terraform does not read or write it. The value is in Secret Manager and in
  the Kubernetes Secret `platforma-master-secret` (key `master-secret`), which
  you create (step 6). It is never in tfvars or in the Terraform state.
- `install.sh` stages it as `<DEPLOYMENT_NAME>-cluster-platforma-master-secret`
  and writes the Kubernetes Secret on every run.
- `tofu destroy` does not touch the secret.

Rotate (deliberately):

```bash
openssl rand -base64 32 | gcloud secrets versions add "${SECRET_NAME}" \
  --project="${PROJECT_ID}" \
  --data-file=-
# Then write the Kubernetes Secret again (step 6) and restart the backend:
kubectl -n platforma rollout restart deployment platforma
```

Back up before you delete it, if you may restore the stack with its encrypted
data:

```bash
gcloud secrets versions access latest \
  --secret="${SECRET_NAME}" \
  --project="${PROJECT_ID}" > /path/to/secure/backup
gcloud secrets delete "${SECRET_NAME}" --project="${PROJECT_ID}"
```

### Cross-project Cloud DNS zone

`terraform-infra`:

```hcl
domain_name      = "platforma.yourcompany.bio"
dns_zone_name    = "yourcompany-bio"
dns_zone_project = "your-network-services-project"   # zone lives here
```

Your account (or the deployer SA) needs `roles/dns.admin` on the DNS project.

### Custom batch capacity

The `platforma-batch` ComputeClass creates batch nodes on demand (see
[README: Batch nodes](README.md#batch-nodes)). `deployment_size` sets the Kueue
envelope and the per-job cap. Override them individually, with the same value
in both modules:

```hcl
deployment_size = "large"

ui_pool_max_nodes      = 8       # preset large = 16
workspace_capacity_gb  = 8192    # preset large = 4096

# Per-job cap. Defaults: small 62 / 484Gi, medium and large 94 / 731Gi,
# xlarge 126 / 824Gi (allocatable of n2d-highmem-64 / n2d-highmem-96 /
# n2-highmem-128 minus 2). Lowering is always safe:
kueue_max_job_cpu     = 62
kueue_max_job_memory  = "484Gi"

# Cluster-wide batch envelope (Kueue ClusterQueue quota).
kueue_batch_queue_cpu    = 1500
kueue_batch_queue_memory = "8000Gi"
```

> A cap above the largest node's allocatable is not rejected. Kueue admits the
> job and it stays `Pending` forever. For a larger cap, move to a larger
> `deployment_size` (largest default shape: `n2-highmem-128`, 826 GiB
> allocatable). Requests above the cap are reduced to it and may be OOM-killed.

To add a machine family to the ComputeClass:

1. Edit `batch_machine_priorities` in **both** `terraform-infra/presets.tf` and
   `terraform-platforma/presets.tf` (keep the blocks identical).
2. Add the `<FAMILY>-CPUS` quota request in `terraform-infra/quotas.tf` and the
   `<family>_cpus_quota` preset key.
3. Add the `PRESET_<FAMILY>_CPUS` table in `cloudshell/install.sh` (the recipe
   is in a comment there).

`batch_pool_max_nodes_overrides` is deprecated and does nothing. Use the
`kueue_batch_queue_*` variables.

#### Batch nodes in several zones

By default batch nodes are created only in the cluster zone, and a stockout
there (`GCE out of resources`) makes batch jobs wait. To allow other zones of
the region (no cluster recreation):

```hcl
batch_zones = ["us-central1-a", "us-central1-b", "us-central1-c", "us-central1-f"]
```

- Only batch nodes spread. The control plane and the system, UI and Platforma
  pools stay in the cluster zone.
- Batch pods read the zonal Filestore across zones. This is billed as
  inter-zone traffic.
- Requires GKE 1.33.1-gke.1545000 or later.

#### Turning off ProvisioningRequest admission

By default Kueue admits a batch job only after the autoscaler confirms nodes
through a ProvisioningRequest. To admit on Kueue quota alone (pods wait as
`Pending` during scale-up):

```hcl
kueue_provisioning_request_enabled = false
```

### Skip quota auto-request

`terraform-infra`. Skip single requests that collide with existing
user-managed `QuotaPreference` records:

```hcl
skip_quota_requests = ["cpus_global", "n2d_cpus_region", "n2_cpus_region", "pd_ssd_region"]
```

Or turn off all requests and manage quotas yourself:

```hcl
enable_quota_auto_request = false
```

### GPU pools

GPU is on by default (`enable_gpu = true`, both modules). Set it to `false` in
both modules to skip GPU.

```hcl
# terraform-infra. Optional per-shape pool maps ({machine-shape = [zones]}).
# install.sh discovers them with gcptest.sh. Here, set them or run gcptest.sh
# yourself. A shape you omit gets no pool. {} turns the SKU off.
# Unset (null) = the full default ladder in the primary zone.
gpu_l4_pools = {
  "g2-standard-4"  = ["us-central1-a", "us-central1-b", "us-central1-c"]
  "g2-standard-8"  = ["us-central1-a", "us-central1-b"]
  "g2-standard-16" = ["us-central1-b"]
}
gpu_rtx_pro_6000_pools = {
  "g4-standard-6" = ["us-central1-b"]
}

# terraform-platforma. Optional GPU ClusterQueue caps. Defaults scale with
# deployment_size (see README "GPU Kueue queue").
# kueue_gpu_queue_count   = 12
# kueue_gpu_queue_cpu     = 448
# kueue_gpu_queue_memory  = "1792Gi"
```

GPU quotas are requested automatically with the other quotas (see
[README: GPU Support](README.md#gpu-support-opt-out)). The pools start empty and
use no GPU quota, so a pending request does not fail the apply. GPU jobs stay
`Pending` until Google approves it. With `enable_quota_auto_request = false`,
request the quota yourself.

To add GPU to an existing deployment, set `enable_gpu = true` and re-apply both
modules. Existing CPU pools and the batch queue are not touched.

### Extra Platforma server args

The module always sets `--default-docker-registry` (the Artifact Registry
pull-through cache). `additional_extra_args` is appended after it:

```hcl
additional_extra_args = ["--some-flag=value", "--another-flag"]
```

Each element must be one whole argument that starts with `-`. Validation
rejects a flag and its value split across two elements.

Backend 4.2.0+ runs job images only from trusted registries, matched by host.
The default Platforma registry and the `--default-docker-registry` target are
always trusted. For images from another registry, add
`--trusted-docker-registry=<host>` (repeat the flag for several registries).

## Updates

Edit `terraform.tfvars` and re-apply the module that owns the change (both for
shared values):

```bash
tofu plan -out=tfplan
tofu apply tfplan
```

Chart values, Kueue quotas and scaling limits change in place. `region`,
`cluster_name`, `zone_suffix` and `filestore_tier` force recreation. Read the
plan.

## Destruction

Destroy `terraform-platforma` first, then `terraform-infra`:

```bash
(cd terraform-platforma && tofu destroy)
(cd terraform-infra && tofu destroy)
```

- The chart's PVCs are marked `keep`. If the destroy hangs on PV finalizers,
  delete the PVCs in the `platforma` namespace first (see
  [README: Why teardown.sh exists](README.md#why-teardownsh-exists-and-what-happens-without-it)).
- The bucket has `force_destroy = false` unless `gcs_force_destroy = true`. A
  non-empty bucket fails the infra destroy. Empty it first:
  `gcloud storage rm -r 'gs://platforma-<cluster_name>-XXXXXXXX/**'`.
- `tofu destroy` deletes all data. To keep the bucket, the Filestore workspace
  and its network, remove them from the state first (as `teardown.sh` does):
  `tofu state rm google_storage_bucket.primary google_filestore_instance.workspace google_compute_network.vpc google_compute_global_address.private_service_access google_service_networking_connection.psa`.
  The database disk uses the `platforma-database-retain` storage class
  (reclaim policy `Retain`) and stays after the destroy.
- The Cloud DNS zone is not managed by these modules.
- The master secret stays in Secret Manager.

## Troubleshooting

- **First-apply quota errors**: new quotas take seconds (small) to days
  (`xlarge`, Google review). Re-apply when they land.
- **`Permission denied` on a resource**: your account is missing a role. Find
  the permission in [permissions.md](permissions.md).
- **Platforma apply fails reading the cluster**: the infra module has not
  finished, or `cluster_name` / `region` / `zone_suffix` differ between the
  modules.
- **Helm release failure**: `kubectl logs -n platforma -l app.kubernetes.io/name=platforma`.
  Common causes: a missing required value, an invalid license key, or a service
  account not yet propagated (retry).
- **Cert validation stuck**: see [README: Cert validation stuck](README.md#cert-validation-stuck).
