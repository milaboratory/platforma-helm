# Platforma on AWS EKS — Terraform

Plain HashiCorp Terraform (also runs under OpenTofu) that deploys Platforma on a new EKS cluster. It reproduces the [CloudFormation template](../cloudformation/README.md) (`cloudformation-eks-1-35.yaml`) as two modules applied in order. For the architecture and the guided AWS install, see [docs.platforma.bio/installation/architecture](https://docs.platforma.bio/installation/architecture) and [quick-start-aws](https://docs.platforma.bio/installation/kubernetes/quick-start-aws).

## When to use this path

Both paths produce the same cluster, controllers and Platforma release. Use Terraform when you manage AWS as code and want a deployment you can read, diff and adapt.

- **Greenfield only.** The modules create and own a new EKS cluster. Do **not** point them at a cluster you already manage. For that, see [advanced-installation.md](../cloudformation/advanced-installation.md).
- **Bring-your-own VPC is supported.** See [Networking](#networking-greenfield-or-bring-your-own-vpc).

## Why two modules

| Module | Creates | Providers |
|--------|---------|-----------|
| `infra` | VPC (optional), EKS cluster + node groups, IAM/IRSA roles, EFS, S3, ECR pull-through cache, ACM certificate | `aws` only |
| `platforma` | In-cluster controllers (Kueue, AppWrapper, Cluster Autoscaler and, with ingress, ALB Controller + External DNS) and the Platforma Helm release | `aws`, `kubernetes`, `helm`, `kubectl` |

The Kubernetes/Helm providers need a cluster that **already exists**. `platforma` reads the cluster endpoint, IAM role ARNs, EFS id and ACM cert through plan-time `data` sources, so its providers get concrete values. Each module has its own state and is `plan`/`apply`-able on its own.

## Prerequisites

| Requirement | Notes |
|-------------|-------|
| Terraform ≥ 1.5 or OpenTofu ≥ 1.6 | Commands show `terraform`. Substitute `tofu` for OpenTofu |
| AWS CLI v2 on `PATH` | The `kubernetes`/`helm`/`kubectl` providers authenticate with `aws eks get-token`. The AZRebalance step also calls the CLI |
| AWS credentials | Create EKS, EC2/VPC, EFS, S3, IAM, ACM and ECR resources. See [permissions.md](../cloudformation/permissions.md) |
| Route53 hosted zone | Required when `ingress_enabled = true` (default). DNS-validates the ACM certificate. External DNS manages the record. No zone: see [domain-guide.md](../cloudformation/domain-guide.md) |
| Platforma license key | [platforma.bio/getlicense](https://platforma.bio/getlicense) or [licensing@milaboratories.com](mailto:licensing@milaboratories.com) |
| kubectl (optional) | For credentials and inspection after apply |

## State backend

Neither module declares a `backend` block. Add your own before the first apply:

```hcl
# backend.tf in each module directory
terraform {
  backend "s3" {
    bucket         = "my-tf-state"
    key            = "platforma/infra.tfstate"      # ...and platforma.tfstate
    region         = "eu-central-1"
    dynamodb_table = "my-tf-locks"
  }
}
```

State holds secrets (license key, htpasswd hash, data-library keys). Use an encrypted, access-controlled backend.

## Quickstart

### Step 1 — infrastructure

```bash
cd infra
cp terraform.tfvars.example terraform.tfvars
$EDITOR terraform.tfvars          # set region, domain_name, route53_zone_id, ...

terraform init
terraform plan
terraform apply                   # ~15-20 min (EKS + node groups)
```

The bucket name has a random suffix. The platforma module needs it:

```bash
terraform output -raw s3_bucket_name
```

### Step 2 — pre-stage the master secret

The platforma module reads the Platforma **master secret** from an SSM SecureString parameter. It is the chart's root key for DB encryption of sensitive data and for signing user sessions and resource signatures (see `masterSecret` in `charts/platforma/values.yaml`).

> **Rotating the master secret invalidates all DB-encrypted secrets and all active sessions.** Treat it as a long-lived root key.

Terraform does **not** create the parameter or generate the value. It reads the latest version. The value must be base64 and decode to at least 32 bytes, or the plan fails.

```bash
PARAM_NAME="/${CLUSTER_NAME}/platforma/master-secret"

# Generate a fresh 32-byte value (or pipe in your own payload to pin a
# known secret).
aws ssm put-parameter \
  --name "${PARAM_NAME}" \
  --type SecureString \
  --region "${AWS_REGION}" \
  --value "$(openssl rand -base64 32)"

# Wire it into the platforma module.
cat >> platforma/terraform.tfvars <<EOF
master_secret_ssm_parameter_name = "${PARAM_NAME}"
EOF
```

`master_secret_ssm_parameter_name` has no default: `terraform plan` fails without it. The CloudFormation deployer does this step itself inside CodeBuild.

### Step 3 — controllers + Platforma

```bash
cd ../platforma
cp terraform.tfvars.example terraform.tfvars
$EDITOR terraform.tfvars          # match Step 1's shared identifiers;
                                  # set s3_bucket_name (from above) + license_key
                                  # (master_secret_ssm_parameter_name already
                                  # appended by Step 2)

terraform init
terraform plan                    # needs AWS creds AND an applied Step 1
terraform apply                   # ~5-10 min
```

> These shared identifiers **must be identical** in both `terraform.tfvars` files: `region`, `cluster_name`, `platforma_namespace`, `helm_release_name`, `deployment_size`, `enable_gpu`, `ingress_enabled`, `domain_name`, `route53_zone_id`, `data_libraries`. The IRSA trust policies, ACM cert, ECR cache and Kueue quotas from Step 1 are keyed to them.

### Step 4 — connect

```bash
terraform output                  # platforma_url + how to fetch the password

# htpasswd auto-generated a 'platforma' user; fetch the password:
eval "$(terraform output -raw htpasswd_password_command)"
```

Connect the Desktop App to `platforma_url`. DNS and the ALB take a few minutes after apply. Next steps: [after-installation](https://docs.platforma.bio/installation/kubernetes/after-installation).

## Master secret operations

**Rotation.** Add a new version out-of-band. Terraform reads the latest version on the next plan. No state import is needed. Rotation invalidates DB-encrypted data and active sessions.

```bash
aws ssm put-parameter \
  --name "${PARAM_NAME}" \
  --type SecureString \
  --overwrite \
  --region "${AWS_REGION}" \
  --value "$(openssl rand -base64 32)"

terraform apply
```

**State loss.** SSM is the source of truth. Rebuilding Terraform state does not rotate the secret.

**Backup.** Save the value off-cluster before you delete the parameter, if you may restore the stack with DB-encrypted data:

```bash
aws ssm get-parameter \
  --name "${PARAM_NAME}" \
  --with-decryption \
  --region "${AWS_REGION}" \
  --query Parameter.Value --output text > /path/to/secure/backup
```

**Destroy.** `terraform destroy` does not touch the parameter (Terraform does not own it). Delete it explicitly:

```bash
aws ssm delete-parameter --name "${PARAM_NAME}" --region "${AWS_REGION}"
```

## Networking: greenfield or bring-your-own VPC

| Mode | Settings |
|------|----------|
| New VPC (default) | Leave `vpc_id` empty. Creates a VPC (`vpc_cidr`, default `10.0.0.0/16`) with public + private subnets in 3 AZs |
| Existing VPC | Set `vpc_id`, exactly **3 private** subnet IDs (nodes + EFS mount targets) and **3 public** subnet IDs (internet-facing ALB), one per AZ. EFS places one mount target per AZ and EKS spreads nodes across AZs |

## Customization

| Variable | Default | Effect |
|----------|---------|--------|
| `deployment_size` | `small` | `small`/`medium`/`large`/`xlarge`. Sets node-group MaxSize and Kueue ClusterQueue quotas. Per-job ceiling per size: small 62 vCPU / 484 GiB, medium and large 94 / 733 GiB, xlarge 126 / 973 GiB |
| `enable_gpu` | `true` | Scale-from-zero GPU node groups (no cost when idle). Set `false` in regions without g6/g6e capacity |
| `kueue_provisioning_request_enabled` | `true` | Kueue admits a batch job only after the Cluster Autoscaler confirms nodes for it. `false` admits on Kueue quota alone |
| `auth_method` | `htpasswd` | `htpasswd` auto-generates one `platforma` user (password in SSM at `/<cluster>/platforma/users-password`) unless you set `htpasswd_content` (bcrypt, e.g. `htpasswd -nB user`). `ldap` uses the chart's LDAP support (`ldap_*` variables) |
| `data_libraries` | — | External S3 buckets shown in the Desktop App. Entries without `access_key` use the Platforma IRSA role (bucket must be in this account). Entries with credentials become Kubernetes Secrets. Pass the **same list** to both modules |
| `enable_demo_data_library` | `true` | Adds MiLaboratories' read-only demo dataset |
| `s3_intelligent_tiering` | `true` | Moves the objects of the primary bucket to S3 Intelligent-Tiering: an object not read for 30 days costs less, and less again after 90 days. Instant tiers only, so Platforma reads every object as before. S3 charges about $0.01 per 1,000 objects moved, once, and about $0.0025 per 1,000 objects a month for monitoring; objects under 128 KB stay in S3 Standard. Incomplete multipart uploads are aborted after 7 days either way. The module owns the lifecycle rules of the bucket: an apply replaces rules set by hand |
| `chart_version` | `4.1.2` | Chart from `oci://ghcr.io/milaboratory/platforma-helm/platforma` |
| `chart_local_path` | `""` | Install from a local chart directory or `.tgz` (development, air-gapped) |
| `platforma_image` | `""` | Overrides the container image |
| `additional_extra_args` | `[]` | Extra server flags, appended after the module-managed flags (e.g. `--default-docker-registry`). One whole argument per element, starting with `-`, e.g. `["--some-flag=value"]` |

Custom image registries: backend 4.2.0+ runs only images from trusted registries. Add yours with `--trusted-docker-registry` (matched by host). `--default-docker-registry` targets are always trusted.

**AZRebalance.** The `infra` module suspends the ASG AZRebalance process on every multi-AZ node group. Otherwise AWS terminates a node with running (non-retryable) jobs when the autoscaler empties an AZ. The AWS provider cannot set this on a managed node group's ASG, so it runs `aws autoscaling suspend-processes` via `local-exec` (idempotent). The AWS CLI must be installed where `terraform apply` runs.

## Controllers-only mode

Set `deploy_platforma = false` in the platforma module to install only the controllers (Kueue, AppWrapper, Cluster Autoscaler, ingress stack). Re-apply with `deploy_platforma = true` and a `license_key` to add Platforma.

## Upgrades

- **Platforma chart:** bump `chart_version` and apply the platforma module. `--atomic` rolls back a failed upgrade.
- **Controllers / Kubernetes:** versions are pinned in [`platforma/controllers.tf`](platforma/controllers.tf) and the infra module. Bump and re-apply. The header comments say what must move together.

See also [backups-and-updates](https://docs.platforma.bio/installation/kubernetes/backups-and-updates).

## Teardown

Destroy in reverse order:

```bash
terraform -chdir=platforma destroy
terraform -chdir=infra destroy
```

The primary S3 bucket holds user results and is **retained** (`s3_force_destroy = false`, like CloudFormation's Retain policy). Empty it by hand, or set `s3_force_destroy = true` before destroy.

## Relationship to the CloudFormation template

Same EKS version, controller versions, node-group shapes, GPU scale-from-zero tags, Kueue quotas and Platforma values. Differences are mechanical:

- No CodeBuild or Lambda. Terraform's `helm` and `kubectl` providers apply Helm and manifests.
- htpasswd hashes use Terraform's `bcrypt()` (the chart consumes bcrypt), not CloudFormation's apr1 hashing.
- The AppWrapper `install.yaml` is checked against a pinned SHA-256 before apply. Then the controller image is replaced with our patched build and its memory raised (`appwrapper_image`, `appwrapper_controller_memory_limit`, `appwrapper_controller_memory_request`). The CloudFormation buildspec does the same with `sed`.

Versions are copied from the template. Header comments in each file say what to keep in sync on a bump.
