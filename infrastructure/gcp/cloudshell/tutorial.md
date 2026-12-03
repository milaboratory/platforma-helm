# Deploy Platforma on Google Cloud

<walkthrough-disable-features toc/>

This walkthrough deploys [Platforma](https://platforma.bio) on Google Cloud with
**Infrastructure Manager** (Google's managed Terraform). The installer creates:

- A GKE Standard cluster with auto-scaling node pools (system, Platforma, UI, batch, GPU)
- Filestore (SSD) for the shared workspace
- A Cloud Storage bucket for primary results
- Workload Identity for keyless GCP API access
- Kueue + AppWrapper for batch scheduling
- HTTPS ingress (Cloud DNS + Certificate Manager + Gateway API)
- The Platforma Helm release

It takes **~20-25 minutes**.

## Prerequisites

* **A GCP project** with billing enabled. <walkthrough-project-setup billing="true"/>
* **A Cloud DNS managed zone** for your domain (e.g. `platforma.example.com`).
  See [domain-guide.md](https://github.com/milaboratory/platforma-helm/blob/main/infrastructure/gcp/domain-guide.md).
* **A Platforma license key** (`E-…`).
* **Owner role** on the project, or the
  [operator role set](https://github.com/milaboratory/platforma-helm/blob/main/infrastructure/gcp/permissions.md).
  The installer creates a deployer service account and grants it Owner.
  The operator role set includes `roles/config.admin` (Infra Manager Admin);
  the installer checks it first, before it changes anything.

## Step 1 — Pick your project

```bash
gcloud config set project <walkthrough-project-id/>
```

Check it:

```bash
gcloud config get-value project
gcloud beta billing projects describe $(gcloud config get-value project) --format='value(billingEnabled)'
```

The second command must print `True`. If it prints `False`, link a billing
account in the Console first.

## Step 2 — Confirm your domain + Cloud DNS zone

```bash
gcloud dns managed-zones list --format="table(name, dnsName)"
```

Note the **zone name** (left) and the **DNS name** (right). Example:

```
NAME              DNS_NAME
mycompany-bio     mycompany.bio.
```

Here Platforma can run at any subdomain of `mycompany.bio`, e.g.
`platforma.mycompany.bio`. The installer asks for both values.

## About deployment sizes

The size sets the largest single job, the total batch capacity and the GCP
quotas the installer requests.

| Size | Largest job | Batch vCPU / memory (GiB) | UI nodes max | Filestore (GiB) |
|---|---|---:|---:|---:|
| `small`  | 62 vCPU / 484 GiB  |  320 / 1645  |  4 | 1024 |
| `medium` | 94 vCPU / 731 GiB  |  640 / 3290  |  8 | 2048 |
| `large`  | 94 vCPU / 731 GiB  | 1280 / 6580  | 16 | 4096 |
| `xlarge` | 126 vCPU / 824 GiB | 2560 / 13160 | 16 | 8192 |

The installer requests the quotas through the Cloud Quotas API. `small` and
`medium` usually auto-approve in seconds. `xlarge` often needs Google review
(24-72 h). If your project already has user-managed quota preferences, the
installer skips them and warns when one is below what the size needs.

## Optional — GPU pools

GPU node pools (L4 + RTX PRO 6000) are **on by default**. The installer finds
the zones that offer each GPU shape and requests the GPU quotas. A GPU type
whose quota is still too low is skipped for this run. Re-run the installer after
Google approves the quota.

To install without GPU:

```bash
export ENABLE_GPU=false
```

Details: [GPU Support section in the runbook](https://github.com/milaboratory/platforma-helm/blob/main/infrastructure/gcp/README.md#gpu-support-opt-out).

## Step 3 — Run the installer

The installer asks for the remaining inputs and submits the deployment to
Infrastructure Manager.

<walkthrough-info-message>
The installer prompts interactively. To pre-fill a prompt, export the matching
environment variable before you run the script. This is useful when you re-run it.
</walkthrough-info-message>

```bash
bash install.sh
```

The script:

1. Runs pre-flight checks (billing, ADC, required APIs, DNS delegation).
2. Prompts for deployment name, region, size, domain, DNS zone, contact email,
   demo library and license key.
3. Creates the service account `platforma-im-deployer@…` and grants it Owner.
4. Submits two IM deployments from this checkout: `<name>-infra` (cluster,
   storage, network), then `<name>-platforma` (Kueue, Platforma, ingress).
5. Waits until both are **ACTIVE** (~15-25 min).
6. Prints the connection details.

### Monitoring + recovery

Cloud Shell disconnects after ~1 hour idle, and the `install.sh` wait loop
stops with it. **The deployment continues in the background.** Watch it here:

* **Infrastructure Manager** (state, revisions):
  `https://console.cloud.google.com/infra-manager/deployments?project=YOUR_PROJECT`
* **Cloud Build** (Terraform plan/apply logs, best place for errors):
  `https://console.cloud.google.com/cloud-build/builds?project=YOUR_PROJECT`

`install.sh` prints both URLs after it submits.

If a deployment fails, the IM Console shows the revision's error log. Common
cases:

* **Quota exceeded**: wait for the quota approval email, then re-run
  `bash install.sh`.
* **Cert validation pending** (slow, not a failure): the TLS certificate takes
  5-15 min after the load balancer is up.

Re-running `install.sh` is safe. It updates the existing deployments with a new
IM revision.

## Step 4 — Connect the Platforma Desktop App

When the installer finishes it prints:

1. The command to read the admin password from Secret Manager.
2. Your Platforma URL (e.g. `https://platforma.mycompany.bio`).

Check that the TLS certificate is ready (the name is `<deployment name>-cluster-cert`):

```bash
gcloud certificate-manager certificates describe <walkthrough-spotlight-pointer cssSelector="dummy">YOUR-DEPLOYMENT-NAME-cluster-cert</walkthrough-spotlight-pointer> --location=global
```

When the state is `ACTIVE`:

1. Open the Platforma Desktop App.
2. Click **Add Connection** → **Remote Server**.
3. Enter your Platforma URL.
4. Pick the **Administrator** source and log in with username `platforma` and
   the password from step 1. Other login sources you configured appear beside it.

Next: [After installation](https://docs.platforma.bio/installation/kubernetes/after-installation).

## Updating an existing deployment

Re-run `bash install.sh` with the same inputs. It updates the deployments in
place with a new IM revision. To roll back, check out the `platforma-helm` release you installed before (`git checkout <tag>`) and re-run `install.sh` with the same answers.

After an update, use the `teardown.sh` of the same (new) version. An older
`teardown.sh` deletes all data: the bucket, the Filestore workspace and the
database disk.

## Tearing down

```bash
bash teardown.sh
```

It deletes both IM deployments and the cluster. By default it **keeps the
customer data**: the primary Cloud Storage bucket with its objects, the
Filestore workspace (with the VPC network it is attached to) and the database
disk. At the end it shows their names and the commands that delete them. To
delete the data too, run `DELETE_ALL_DATA=true bash teardown.sh`. To keep the
data you need `roles/config.admin` (the script checks it first). The Cloud
DNS zone stays. Do not use a plain `gcloud infra-manager deployments delete`:
it hangs on the retained volumes and deletes the Filestore workspace.

## <walkthrough-conclusion-trophy/> All done

You have a production-ready Platforma deployment on GCP.

Next steps:

* [GCP runbook](https://github.com/milaboratory/platforma-helm/blob/main/infrastructure/gcp/README.md) for full reference
* [Power-user / advanced installation](https://github.com/milaboratory/platforma-helm/blob/main/infrastructure/gcp/advanced-installation.md) — the same deployment with local `tofu`
* [Permissions reference](https://github.com/milaboratory/platforma-helm/blob/main/infrastructure/gcp/permissions.md) for tightening the deployer service account
