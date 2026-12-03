# Cloud Shell tutorial — Platforma on GCP

Tier-1 quickstart. Opens in Google Cloud Shell, collects ~10 inputs, submits
two Infrastructure Manager deployments (`<DEPLOYMENT_NAME>-infra`, then
`<DEPLOYMENT_NAME>-platforma`) and waits for them. ~25 min. Reference for sizes,
GPU, auth, updates and teardown: [GCP runbook](../README.md).

## Open in Cloud Shell

[![Open in Cloud Shell](https://gstatic.com/cloudssh/images/open-btn.svg)](https://shell.cloud.google.com/cloudshell/editor?cloudshell_git_repo=https://github.com/milaboratory/platforma-helm&cloudshell_workspace=infrastructure/gcp/cloudshell&cloudshell_tutorial=tutorial.md)

## Files

| File | Purpose |
|---|---|
| [`tutorial.md`](tutorial.md) | Cloud Shell walkthrough in the side panel |
| [`install.sh`](install.sh) | Collects inputs, creates the deployer SA, keeps the secret values in Secret Manager, submits the infra deployment, creates the namespace and the Kubernetes Secrets with kubectl, submits the platforma deployment, waits for them. No secret value goes to Terraform. |
| [`im-state.sh`](im-state.sh) | Helpers that `install.sh` sources: remove resources from the Terraform state of an IM deployment (lock, export, edit, import, unlock, with checks) |
| [`teardown.sh`](teardown.sh) | Deletes the chart's retained PVCs, the platforma deployment, then the infra deployment. Keeps the primary bucket, the Filestore workspace (with its VPC network) and the database disk unless `DELETE_ALL_DATA=true` (or `--delete-all-data`) is set. A raw `gcloud infra-manager deployments delete` hangs ~30 min on PV finalizers. |

## Running outside Cloud Shell

`install.sh` runs anywhere with `gcloud` configured for the target project.
Pre-fill any prompt with its env var:

```bash
export PROJECT_ID=my-project
export DEPLOYMENT_NAME=platforma     # max 17 chars
export REGION=europe-west1
export ZONE_SUFFIX=b
export DEPLOYMENT_SIZE=small
export DOMAIN_NAME=platforma.mycompany.bio
export DNS_ZONE_NAME=mycompany-bio
export CONTACT_EMAIL=ops@mycompany.bio
export ENABLE_DEMO=true
export LICENSE_KEY=E-XXXXX...
./install.sh
```

Auth env vars: `SSO_PROVIDER` (+ `GOOGLE_*` / `ENTRA_*` / `OIDC_*`),
`LDAP_SERVER` (+ `LDAP_*`), `ENABLE_LOCAL_USERS` + `HTPASSWD_FILE`, and the
admin-role regexps `SSO_ADMIN_USERS`, `LDAP_ADMIN_USERS`, `LOCAL_ADMIN_USERS`
(semicolon-separated full-match regexps, e.g.
`SSO_ADMIN_USERS='alice@example\.com;.*@admins\.example\.com'`; for SSO the
login is the email). `AUTH_METHOD` and `ADMIN_USERS` are refused. Full list:
[runbook, Updates](../README.md#updates).

## Deployment size presets

Values per size: [runbook, Deployment sizes](../README.md#deployment-sizes).
Source of truth: [`terraform-infra/presets.tf`](../terraform-infra/presets.tf)
and [`terraform-platforma/presets.tf`](../terraform-platforma/presets.tf). When
you change a preset, also update:

- The lookup tables in [`install.sh`](install.sh) (`PRESET_CPUS_GLOBAL`,
  `PRESET_N2D_CPUS`, `PRESET_N2_CPUS`, `PRESET_PD_SSD_GB`, `PRESET_INSTANCES`,
  `PRESET_FILESTORE_GB`, `PRESET_GPU_L4`, `PRESET_GPU_RTX_PRO_6000`). They
  drive the detect / warn-if-too-low logic.
- The tables in [`../README.md`](../README.md) and [`tutorial.md`](tutorial.md).

### Quota collision handling

The Cloud Quotas API rejects duplicate `QuotaPreference` creates and has no
DELETE. `install.sh`:

1. Lists existing preferences (`gcloud beta quotas preferences list`).
2. Adds each match to `skip_quota_requests`.
3. Warns and asks for confirmation when an existing `preferredValue` is below
   the preset.

## Versioning and updates

The IM bundle is assembled from the local checkout that runs `install.sh`.
There is no separate publishing step.

| Audience | Ref |
|---|---|
| Cloud Shell button (default) | `main`, always latest |
| Pinned production | a chart release tag like `v3.3.10`: append `&cloudshell_git_branch=v3.3.10` to the URL |
| Fork | your own branch |

The backend release pipeline pushes one chart release tag per chart version
(`charts/platforma/Chart.yaml: version`). The GCP bundle ships under the same
tag.

To update, re-open Cloud Shell (it re-clones the configured ref) and re-run
`install.sh`. It creates new IM revisions. To roll back, check out the `platforma-helm` release you installed before (`git checkout <tag>`) and re-run `install.sh` with the same answers.
