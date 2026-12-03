# Permissions reference — GCP (GKE) install / update / teardown

Two principals need different permissions:

| Principal | Who / what it is | Section |
|---|---|---|
| **The operator** | The Google user (or CI principal) who runs `install.sh` (install and updates) and `teardown.sh`. | [below](#permissions-for-the-operator-the-google-user-running-the-scripts) |
| **The deployer SA** | `platforma-im-deployer@<project>`, the service account Infrastructure Manager runs Terraform under. It creates every GCP resource. | [Fine-grained role set for the deployer SA](#fine-grained-role-set-for-the-deployer-sa) |

Everything inside the Terraform modules runs as the deployer SA. The operator
needs only what the scripts do directly with `gcloud` and `kubectl`: create the
deployer SA, submit the IM deployments, pre-stage the master secret and, on
teardown, delete the chart's PVCs.

## Permissions for the operator (the Google user running the scripts)

Grant on the **deployment project**. Install and update need the same set.
Teardown also needs the two `container.*` roles.

| Role | Why the scripts need it | Script operation | install / update | teardown |
|---|---|---|:--:|:--:|
| `roles/billing.viewer` | Pre-flight check that billing is enabled. | `gcloud beta billing projects describe` | ✅ | |
| `roles/serviceusage.serviceUsageAdmin` | Enable the bootstrap APIs (`config`, `cloudquotas`) and create the Infrastructure Manager service identity. | `gcloud services enable …`; `gcloud beta services identity create` | ✅ | |
| `roles/dns.reader` | List Cloud DNS zones and read the zone's nameservers for the delegation pre-check. | `gcloud dns managed-zones list` / `describe` | ✅ | |
| `roles/cloudquotas.viewer` | Detect existing quota preferences and read effective limits (collision and >10%-decrease pre-checks). | `gcloud [beta] quotas preferences/info describe` | ✅ | |
| `roles/iam.serviceAccountAdmin` | Create the `platforma-im-deployer` service account on first run. | `gcloud iam service-accounts create` / `describe` | ✅ | |
| `roles/resourcemanager.projectIamAdmin` | Bind the deployer SA's role(s) on the project, including the default `roles/owner` grant. See [the note below](#the-rolesowner-grant-note). | `gcloud projects add-iam-policy-binding` | ✅ | |
| `roles/iam.serviceAccountUser` **on the deployer SA** | `actAs` the deployer SA when submitting / deleting the IM deployments (`apply --service-account=…`). | `gcloud infra-manager deployments apply` / `delete` | ✅ | ✅ |
| `roles/config.admin` | Create, describe, update and delete the Infrastructure Manager deployments. **Teardown (default, keeps the data):** lock the infra deployment and export / import its Terraform state: `config.deployments.lock`, `config.deployments.getLock`, `config.deployments.getState`, `config.deployments.updateState`, `config.deployments.unlock`. `teardown.sh` checks them before it changes anything. `DELETE_ALL_DATA=true` does not need them. | `gcloud infra-manager deployments apply` / `describe` / `delete` / `lock` / `export-lock` / `export-statefile` / `import-statefile` / `unlock` | ✅ | ✅ |
| `roles/secretmanager.admin` | **Install:** keep every secret value in Secret Manager (master secret, admin password, license key, sign-in secrets, data-library keys): create the secrets, add versions, read them for the Kubernetes Secrets. **Teardown with `DELETE_ALL_DATA=true`:** delete these secrets and check that they are gone. The default teardown lists them. | `gcloud secrets create` / `versions add` / `versions access` / `describe` / `list` / `delete` | ✅ | ✅ |
| `roles/storage.admin` | **Install:** list the buckets by label (`storage.buckets.list`), also to find a bucket that an earlier teardown kept. **Teardown, only to delete all data:** empty the bucket before the infra destroy (`storage.objects.list` + `storage.objects.delete`). A custom role must include all three. | `gcloud storage buckets list`; `gcloud storage rm -r` | ✅ | ✅ |
| `roles/container.clusterViewer` | List clusters and fetch credentials so `kubectl` works during teardown. | `gcloud container clusters list` / `get-credentials` | | ✅ |
| `roles/container.developer` (install) | Create the namespace `platforma` and the Kubernetes Secrets after the infra deployment (no secret value goes to Terraform). | `gcloud container clusters get-credentials`; `kubectl apply` (namespace, secrets) | ✅ | |
| `roles/config.admin` (every install run, the first one too) | Apply the deployments and edit the `-platforma` Terraform state (remove the namespace and the Secrets that an older version left there): `config.deployments.create`, `update`, `get`, `list`, `delete`, `lock`, `getLock`, `getState`, `updateState`, `unlock`. `install.sh` checks all of them before it changes anything. | `gcloud infra-manager deployments lock` / `export-lock` / `export-statefile` / `import-statefile` / `unlock` | ✅ | |
| `compute.disks.setLabels` (in `roles/compute.storageAdmin`, Editor, Owner) | **Teardown (default, keeps the data):** label the kept database disk (`platforma-installation=<cluster>`, `platforma-component=database`) before the cluster is deleted; GKE removes its own labels then. `teardown.sh` checks it with the Infrastructure Manager permissions. | `gcloud compute disks add-labels` | | ✅ |
| `roles/file.editor`, `roles/compute.storageAdmin`, `roles/compute.networkAdmin`, `roles/servicenetworking.networksAdmin` (or Owner) | **Teardown with `DELETE_ALL_DATA=true` after an earlier teardown kept the data:** delete the kept Filestore instance, database disk, PSA range, peering and VPC network. The keep-mode summary also lists them (`compute.disks.list`, `file.instances.list`). | `gcloud filestore instances delete`; `gcloud compute disks delete`; `gcloud compute addresses delete`; `gcloud services vpc-peerings delete`; `gcloud compute networks delete` | | ✅ |
| `roles/container.developer` | Scale the Platforma Deployment to zero, set the reclaim policy of the database PV, delete the retained PVCs and strip their finalizers. Supersedes `clusterViewer`. Use `roles/container.admin` if your Kubernetes RBAC needs the wider scope. | `kubectl scale` / `patch pv` / `delete pvc` / `patch pvc` | | ✅ |

### Manual Helm recovery needs more than `container.developer`

`teardown.sh` needs only the set above: the deployer SA removes the chart's
RBAC during `terraform destroy`. A **manual** `helm uninstall` (e.g. to clear a
failed release) deletes `roles` / `rolebindings` directly, which
`container.developer` cannot do (`container.roles.delete` /
`container.roleBindings.delete`). Run it as project **Owner** or with
`roles/container.admin`.

### The `roles/owner`-grant note

`install.sh` grants the deployer SA **`roles/owner`**. The operator does **not**
need to be a project Owner for that: `resourcemanager.projects.setIamPolicy`
(in `roles/resourcemanager.projectIamAdmin`) may grant `roles/owner` to a
service account. The "grant Owner through the Console and accept an email
invitation" rule applies only to user accounts.

Two cases change this:

- **Delegated role grants / org policy.** If your organization limits which
  roles a `projectIamAdmin` may grant, the Owner grant can fail even for a
  service account. Use the fine-grained role set below.
- **No-Owner projects (regulated).** Give the deployer SA the
  [fine-grained role set](#fine-grained-role-set-for-the-deployer-sa) instead.
  `install.sh` always grants Owner today, so remove that binding afterwards
  (see [Apply the fine-grained role set](#apply-the-fine-grained-role-set)).

### Grant the operator role set

Least-privilege operator. Run once as a project Owner or Org Admin:

```bash
PROJECT_ID=your-project
OPERATOR="user:you@yourcompany.com"        # or "serviceAccount:ci@..." for CI
DEPLOYER_SA="platforma-im-deployer@${PROJECT_ID}.iam.gserviceaccount.com"

# Project-level roles the operator needs for install / update / teardown.
# compute.storageAdmin: label the kept database disk (default teardown).
# file.editor, compute.networkAdmin, servicenetworking.networksAdmin: delete
# kept data with DELETE_ALL_DATA=true after an earlier teardown kept it.
for role in \
  roles/billing.viewer \
  roles/serviceusage.serviceUsageAdmin \
  roles/dns.reader \
  roles/cloudquotas.viewer \
  roles/iam.serviceAccountAdmin \
  roles/resourcemanager.projectIamAdmin \
  roles/config.admin \
  roles/secretmanager.admin \
  roles/storage.admin \
  roles/container.clusterViewer \
  roles/container.developer \
  roles/compute.storageAdmin \
  roles/file.editor \
  roles/compute.networkAdmin \
  roles/servicenetworking.networksAdmin
do
  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="${OPERATOR}" --role="${role}" \
    --condition=None --quiet >/dev/null
done

# actAs on the deployer SA (scoped to the SA, not the whole project).
# The deployer SA must exist first — install.sh creates it, or create it
# manually with the snippet in the deployer-SA section below.
gcloud iam service-accounts add-iam-policy-binding "${DEPLOYER_SA}" \
  --member="${OPERATOR}" \
  --role=roles/iam.serviceAccountUser \
  --project="${PROJECT_ID}" --quiet
```

> **Verification status:** this list comes from a static trace of every
> `gcloud` / `kubectl` call that `install.sh` and `teardown.sh` make as the
> operator. To confirm it, run install → re-run → teardown with only these
> roles. A `PERMISSION_DENIED` names the missing permission.

## Service accounts

| Service account | Used by | Role |
|---|---|---|
| `platforma-im-deployer@<project>.iam.gserviceaccount.com` | Infrastructure Manager (the deployer SA) | Provisions all infrastructure. Needs the roles below. |
| `platforma-server@<project>.iam.gserviceaccount.com` | Platforma server pod (Workload Identity) | Read/write the primary GCS bucket. Sign URLs. |

The deployer SA creates the runtime SA during apply and grants it its
narrower roles. Job pods get no Google service account and no Google Cloud
permission: the backend moves all data. The `platforma-` prefix is `resource_name_prefix` (default
`platforma`).

## Fine-grained role set for the deployer SA

| Role | Why needed |
|---|---|
| `roles/serviceusage.serviceUsageAdmin` | Enable GCP APIs (`compute`, `container`, `file`, etc.) |
| `roles/compute.networkAdmin` | Create VPC, subnet, static IPs, service-networking peering, Cloud Router + Cloud NAT (private-node egress) |
| `roles/container.admin` | Create the GKE cluster + node pools, full kubectl/Helm access via OIDC |
| `roles/file.editor` | Create Filestore instance |
| `roles/storage.admin` | Create primary GCS bucket + grant the server SA `storage.objectAdmin` on it |
| `roles/dns.admin` | Create A + CNAME records inside the Cloud DNS managed zone |
| `roles/certificatemanager.editor` | Create DNS authorization, managed cert, cert map + entry |
| `roles/secretmanager.admin` | Create the auto-generated admin password secret + version |
| `roles/iam.serviceAccountAdmin` | Create the runtime service account (`platforma-server`) |
| `roles/iam.serviceAccountTokenCreator` | Grant `roles/iam.serviceAccountTokenCreator` to the server SA on itself (needed for GCS signBlob during URL signing) |
| `roles/resourcemanager.projectIamAdmin` | Add IAM bindings at the project level (Workload Identity bindings, runtime-SA project roles) |
| `roles/cloudquotas.admin` | Submit `QuotaPreference` requests for the deployment-size preset |
| `roles/artifactregistry.admin` | Create the quay.io pull-through cache repository (`<prefix>-containers`) and grant the server SA `artifactregistry.reader` on it (the Google Batch path; job pods have no Google identity) |

## Apply the fine-grained role set

Run once when you bootstrap the project:

```bash
PROJECT_ID=your-project
SA_EMAIL=platforma-im-deployer@${PROJECT_ID}.iam.gserviceaccount.com

# Create the SA (no-op if it already exists)
gcloud iam service-accounts create platforma-im-deployer \
  --display-name="Platforma Infrastructure Manager deployer" \
  --project="${PROJECT_ID}" --quiet 2>/dev/null || true

# Grant the fine-grained role set
for role in \
  roles/serviceusage.serviceUsageAdmin \
  roles/compute.networkAdmin \
  roles/container.admin \
  roles/file.editor \
  roles/storage.admin \
  roles/dns.admin \
  roles/certificatemanager.editor \
  roles/secretmanager.admin \
  roles/iam.serviceAccountAdmin \
  roles/iam.serviceAccountTokenCreator \
  roles/resourcemanager.projectIamAdmin \
  roles/cloudquotas.admin \
  roles/artifactregistry.admin
do
  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="serviceAccount:${SA_EMAIL}" \
    --role="${role}" \
    --condition=None --quiet >/dev/null
done
```

> **Not implemented yet:** an env var to stop `install.sh` from granting
> `roles/owner` (planned name `SKIP_DEPLOYER_SA_OWNER_GRANT`). `install.sh`
> always grants Owner today. After the install, remove that binding:
>
> ```bash
> gcloud projects remove-iam-policy-binding "${PROJECT_ID}" \
>   --member="serviceAccount:${SA_EMAIL}" --role="roles/owner" --condition=None
> ```

## Cross-project Cloud DNS zone

If the Cloud DNS zone is in another project (e.g. a central network project),
the deployer SA needs `roles/dns.admin` on **that** project:

```bash
DNS_PROJECT=your-network-project
gcloud projects add-iam-policy-binding "${DNS_PROJECT}" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role=roles/dns.admin \
  --condition=None
```

- **Tier 1 / Tier 2:** export `DNS_ZONE_PROJECT=<dns-project>`. `install.sh`
  passes it to Terraform (`dns_zone_project`) and uses it for the delegation
  pre-check.
- **Tier 3:** set `dns_zone_project` in the `terraform-infra` tfvars.

The operator also needs `roles/dns.reader` on the DNS project for that
pre-check.

## Org-level constraints to know about

- **`iam.disableServiceAccountKeyCreation`**: no effect. The installer creates
  no service-account JSON keys (Workload Identity for the server SA, the
  IM-supplied identity for the deployer).
- **`iam.allowedPolicyMemberDomains`** (Domain Restricted Sharing): no effect
  on the deployer's grants, which stay in your org. It matters only for data
  libraries in S3 or cross-tenant GCS buckets that would need `allUsers` or
  external-domain bindings.
- **VPC Service Controls perimeter**: the deployer SA must reach all GCP
  service endpoints (`storage.googleapis.com`, `container.googleapis.com`,
  etc.). Put those services on the perimeter's allow-list.

## Verifying the role set is sufficient

Run the installer against a project where the deployer SA has only the
fine-grained roles (no `roles/owner`). A `Permission denied` error names the
missing permission. Add the matching role.

The role list was validated with `deployment_size=small`,
`ingress_enabled=true`, the generated admin password and the demo data library.
New variables or resources may need more roles. Keep this list in sync with
`terraform-infra/*.tf` and `terraform-platforma/*.tf`.
